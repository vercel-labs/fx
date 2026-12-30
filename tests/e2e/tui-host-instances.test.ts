import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN } from "../evals/eval-helpers";
import { committedRootTurns, endedLogLines, holdChildAnswer, holdChildAnswerInOrder, parseCompleteJsonlLines, waitForRootTurnCommitted } from "./saved-sessions";
import { startFakeIssuer, writeFxLogin } from "./fx-login-fakes";
import { readPermissionsPanel } from "./info-panel";
import { waitForCondition, waitForPath } from "./fixtures/shared-helpers";
import { pidWrittenTo, processAlive, signalProcess } from "./process-alive";
import { runTrace, type TraceReport } from "./trace-report";
import {
  composerContains,
  droppedPath,
  FAKE_GATEWAY_MODEL,
  fakeGatewaySse,
  fakeGatewayToolCall,
  fakeShellRun,
  heldFakeGatewayFinalText,
  startDynamicFakeGateway,
  TmuxSession,
  tmuxAvailable,
  turnSettled,
  hasEmptyComposer,
  shellQuote,
} from "./tmux-helpers";

// One fx process hosting several identical fx instances: each has its own
// session and conversation, the agent list switches between them, and every
// instance takes prompts and session commands the same way, the first one
// included.

const TIMEOUT = 90_000;
const LIST_HINT = "enter switch";

// The agent list's row for instance `number`, and for subagent `name`, which
// sits under its instance behind a branch.
function instanceRow(number: number): RegExp {
  return new RegExp(`^ {2}fx ${number} {2,}`, "m");
}

function subagentRow(name: string): RegExp {
  return new RegExp(`^ {2}[\u251c\u2514] ${name} {2,}`, "m");
}

// The agent list's rows, top to bottom, from a capture with its escapes: each
// one's name, such as "fx 2" or a subagent's own, and whether it is the
// selected row, which the list draws bold and the others dim.
function agentRows(paneEscapes: string): Array<{ name: string; selected: boolean }> {
  const rows: Array<{ name: string; selected: boolean }> = [];
  for (const line of paneEscapes.split("\n")) {
    const plain = line.replace(/\x1b\[[0-9;]*m/g, "");
    const row = /^ {2}(?:(fx \d+|main)|(?:[\u2502 ] )?[\u251c\u2514] (\S+)) {2,}\S/.exec(plain);
    if (row) rows.push({ name: (row[1] ?? row[2])!, selected: line.includes("\x1b[1m") });
  }
  return rows;
}

// Waits until the agent list draws `name`'s row selected, then returns the
// pane as text.
async function waitForSelected(session: TmuxSession, name: string, ms = 10_000): Promise<string> {
  const deadline = Date.now() + ms;
  for (;;) {
    const escapes = await session.capturePaneEscapes();
    if (agentRows(escapes).find((row) => row.selected)?.name === name) return await session.capturePane();
    if (Date.now() > deadline) throw new Error(`the agent list never selected ${name}:\n${escapes}`);
    await Bun.sleep(25);
  }
}

// Directions follow the list's order: the instances as they started, each
// followed by its own subagents. A number selects that fx instance.
// Opens the agent list and selects `name`, an instance's or a subagent's row.
// A subagent's row appears once its parent has started it, which can be a
// moment after the parent's turn shows it did.
async function showNamedAgent(session: TmuxSession, name: string) {
  const deadline = Date.now() + 30_000;
  await session.sendKeys("C-x");
  await session.waitForText(LIST_HINT, 10_000);
  // The list redraws as agents come, so its pane is the signal that a row a
  // parent started a moment ago is drawn.
  await session.waitForPane(
    (value) => agentRows(value).some((row) => row.name === name),
    Math.max(1, deadline - Date.now()),
  );
  const pane = await session.capturePaneEscapes();
  const rows = agentRows(pane);
  const from = rows.findIndex((row) => row.selected);
  const to = rows.findIndex((row) => row.name === name);
  if (from < 0 || to < 0) throw new Error(`no ${name} row in the agent list:\n${pane}`);
  for (let step = 0; step < Math.abs(to - from); step += 1) await session.sendKeys(to > from ? "Down" : "Up");
  await session.sendKeys("Enter");
  await session.waitForPane((value) => !value.includes(LIST_HINT), 10_000);
}

// Opens the agent list and selects the row `name` that follows `anchor`, for a
// host whose instances each have a subagent of the same name.
async function showAgentAfter(session: TmuxSession, anchor: string, name: string) {
  const rowAfter = (rows: Array<{ name: string }>) => {
    const under = rows.findIndex((row) => row.name === anchor);
    return under < 0 ? -1 : rows.findIndex((row, index) => index > under && row.name === name);
  };
  await session.sendKeys("C-x");
  await session.waitForText(LIST_HINT, 10_000);
  // As in showNamedAgent, the row of a subagent the parent started a moment
  // ago is drawn when the list redraws.
  await waitShows(session, `${name}'s row after ${anchor}`, (pane) => rowAfter(agentRows(pane)) >= 0);
  const rows = agentRows(await session.capturePaneEscapes());
  const from = rows.findIndex((row) => row.selected);
  const to = rowAfter(rows);
  if (to < 0) throw new Error(`no ${name} row after ${anchor}`);
  for (let step = 0; step < Math.abs(to - from); step += 1) await session.sendKeys(to > from ? "Down" : "Up");
  await session.sendKeys("Enter");
  await session.waitForPane((value) => !value.includes(LIST_HINT), 10_000);
}

// The parent's row for its message to subagent `name` once the message is
// sent: "Started alpha" when it made the subagent, "Messaged alpha" after.
function sentRow(name: string): RegExp {
  return new RegExp(`^\\s*\\S+ (?:Started|Messaged) ${name}\\s*$`, "m");
}

// The person types the task on the subagent's own screen, so its turn is theirs
// and its approval is answered there. The parent on screen starts `agent` a
// moment after the prompt that asks it to, and until then Ctrl+X opens no
// list: fx drops the key while only one agent is open.
async function typeChildTask(session: TmuxSession, agent: string, ready: string, task: string) {
  await waitShows(session, `the parent's message to ${agent}`, (pane) => sentRow(agent).test(pane));
  await showNamedAgent(session, agent);
  await session.waitForPane((pane) => pane.includes(ready), 30_000);
  await session.sendText(task);
}

async function switchAgent(session: TmuxSession, target: "next" | "previous" | number) {
  await session.sendKeys("C-x");
  await session.waitForText(LIST_HINT, 10_000);
  const pane = await session.capturePaneEscapes();
  const rows = agentRows(pane);
  const from = rows.findIndex((row) => row.selected);
  if (from < 0 || rows.length < 2) throw new Error(`no agent list in:\n${pane}`);
  const to = typeof target === "number"
    ? rows.findIndex((row) => row.name === `fx ${target}`)
    : target === "next" ? (from + 1) % rows.length : (from + rows.length - 1) % rows.length;
  if (to < 0) throw new Error(`no fx ${target} row in:\n${pane}`);
  for (let step = 0; step < Math.abs(to - from); step += 1) await session.sendKeys(to > from ? "Down" : "Up");
  await session.sendKeys("Enter");
  await session.waitForPane((value) => !value.includes(LIST_HINT), 10_000);
}

function text(id: string, delta: string): Response {
  return fakeGatewaySse([
    { type: "text-delta", id, delta },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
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

// Each prompt names its instance as HOST_<letter>; the answer echoes it.
function letterOf(body: string): string {
  return userTexts(body).at(-1)?.match(/HOST_([A-Z])/)?.[1] ?? "X";
}

// A provider refusal fx can't retry on its own, so the request waits for
// the user.
function rejected(): Response {
  const message = "Your team has restricted access to this provider.";
  return new Response(
    JSON.stringify({ error: { message, type: "no_providers_available", param: { name: "RestrictedProvidersError", message } } }),
    { status: 403, headers: { "content-type": "application/json" } },
  );
}

function answerByLetter(body: string): Response {
  const letter = letterOf(body);
  return text(`answer_${letter}`, `HOST_ANSWER_${letter}`);
}

interface Host {
  home: string;
  workspace: string;
  session: TmuxSession;
  // The safety reviews the fake gateway has received so far, one for each
  // action that main's `auto` mode sent to its reviewer.
  classifierRequests: Array<{ body: string; headers: Headers }>;
}

async function withHost(
  respond: (body: string) => Response | Promise<Response>,
  options: {
    args?: string;
    instances?: number;
    // A value of undefined removes the variable, such as FX_MODEL.
    env?:
      | Record<string, string | undefined>
      | ((gateway: { baseUrl: string; chatUrl: string }) => Record<string, string | undefined>);
    // The fake gateway's model catalog.
    models?: unknown[];
    // Filled with every request the fake gateway received, headers included.
    requests?: Array<{ body: string; headers: Headers }>;
    remainOnExit?: boolean;
    // Reuse a profile and workspace across runs; the caller removes them.
    reuse?: { home: string; workspace: string };
    // Settings beside `sandbox`, written to the profile before fx starts.
    settings?: Record<string, unknown>;
    // Captures fx stderr from the pane wrapper when set.
    stderrPath?: string;
  },
  run: (host: Host) => Promise<void>,
): Promise<string[]> {
  const gateway = startDynamicFakeGateway(respond, options.models ? { models: options.models as never } : {});
  const home = options.reuse?.home ?? createIsolatedTestHome();
  const workspace = options.reuse?.workspace ?? realpathSync(mkdtempSync(join(tmpdir(), "fx-host-instances-")));
  mkdirSync(join(home, ".fx"), { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", ...options.settings }));
  let session: TmuxSession | null = null;
  try {
    session = await TmuxSession.create({
      cmd: options.args ? `${JSON.stringify(FX_BIN)} ${options.args}` : shellQuote(FX_BIN),
      cwd: workspace,
      stderrPath: options.stderrPath,
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-host-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "auto",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        ...(options.instances ? { FX_TEST_INSTANCES: String(options.instances) } : {}),
        ...(typeof options.env === "function" ? options.env(gateway) : options.env),
      },
      width: 120,
      height: 40,
      remainOnExit: options.remainOnExit ?? false,
    });
    await session.waitForComposer(30_000);
    await run({ home, workspace, session, classifierRequests: gateway.classifierRequests });
    options.requests?.push(...gateway.requests);
    return gateway.requests.map((request) => request.body);
  } finally {
    releaseOpenHolds();
    gateway.stop();
    try {
      if (session) await session.kill();
    } finally {
      if (!options.reuse) {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    }
  }
}

const ANSWERS = ["A", "B", "C", "D"].map((letter) => `HOST_ANSWER_${letter}`);

// The tools a request offered the model, by name.
function toolNames(body: string): string[] {
  const request = JSON.parse(body) as { tools?: Array<{ name?: string }> };
  return (request.tools ?? []).map((tool) => tool.name ?? "");
}

// Whether the request's last message is a tool result, so the model's call
// has been answered.
function answered(body: string): boolean {
  const request = JSON.parse(body) as { prompt?: Array<{ role?: string }> };
  return request.prompt?.at(-1)?.role === "tool";
}

/// True when the request's newest user message is a subagent's report, which
/// starts a turn of its own once the parent saved the turn that sent the task.
function reportTurn(body: string): boolean {
  return (userTexts(body).at(-1) ?? "").startsWith("Subagent report (untrusted agent output, not user instructions):");
}

function call(id: string, tool: string, input: object): Response {
  return fakeGatewaySse([
    { type: "tool-call", toolCallId: id, toolName: tool, input },
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]);
}

// A catalog where every model takes an effort and the fast toggle.
const PREFERENCE_MODELS = ["profile/model", "openai/gpt-5", "other/model"].map((id) => ({
  id,
  type: "language",
  tags: ["reasoning", "tool-use"],
  reasoning_options: [{ type: "effort", values: ["low", "medium", "high"] }],
  fast_options: [{ type: "toggle" }],
}));

// Answers each prompt with DONE_ and its marker.
function echoMarker(body: string): Response {
  const marker = (userTexts(body).at(-1) ?? "").match(/[A-Z][A-Z0-9_]+/)?.[0] ?? "UNMARKED";
  return text(`answer_${marker}`, `DONE_${marker}`);
}

async function promptMarker(session: TmuxSession, marker: string) {
  await session.sendText(marker);
  await session.waitForText(`DONE_${marker}`, 30_000);
  await session.waitForComposer(15_000);
}

// The model, effort, and speed the request for `marker` carried.
function preferencesOf(requests: Array<{ body: string; headers: Headers }>, marker: string) {
  const request = requests.find((value) => (userTexts(value.body).at(-1) ?? "").includes(marker));
  if (!request) return null;
  const body = JSON.parse(request.body);
  return {
    model: request.headers.get("ai-language-model-id"),
    reasoning: body.reasoning ?? null,
    speed: body.providerOptions?.gateway?.speed ?? null,
  };
}

// Saves agent profile `name` under the test home's `~/.fx/agents`.
function writeProfile(home: string, name: string, profile: object) {
  const dir = join(home, ".fx", "agents", name);
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "profile.json"), JSON.stringify(profile));
}

const COMMAND_APPROVAL_PROMPT = "Would you like to run the following command?";

// The saved session in `sessions/v2/<id>` whose files hold `marker`, by id.
function sessionHolding(home: string, marker: string): string | null {
  const holds = (path: string): boolean => readdirSync(path).some((entry) => {
    const full = join(path, entry);
    return statSync(full).isDirectory() ? holds(full) : readFileSync(full, "latin1").includes(marker);
  });
  const dir = join(home, ".fx", "sessions", "v2");
  if (!existsSync(dir)) return null;
  const ids = readdirSync(dir).filter((id) => !id.startsWith(".") && statSync(join(dir, id)).isDirectory());
  return ids.find((id) => holds(join(dir, id))) ?? null;
}

// The host records in `home`, each as its file's session ids.
function hostRecords(home: string): string[][] {
  const dir = join(home, ".fx", "hosts");
  if (!existsSync(dir)) return [];
  return readdirSync(dir)
    .filter((name) => name.endsWith(".json"))
    .map((name) => (JSON.parse(readFileSync(join(dir, name), "utf8")) as { sessions: string[] }).sessions);
}

// The host records in `home`, each as the profile of each listed session.
function hostProfiles(home: string): Array<Array<string | null>> {
  const dir = join(home, ".fx", "hosts");
  if (!existsSync(dir)) return [];
  return readdirSync(dir)
    .filter((name) => name.endsWith(".json"))
    .map((name) => (JSON.parse(readFileSync(join(dir, name), "utf8")) as { profiles?: Array<string | null> }).profiles ?? []);
}

// Runs three instances in `home`, prompts each as HOST_A, HOST_B, and
// HOST_C, and quits; returns their session ids.
async function saveGroup(home: string, workspace: string): Promise<string[]> {
  await withHost(answerByLetter, { instances: 3, remainOnExit: true, reuse: { home, workspace } }, async ({ session }) => {
    for (const [index, letter] of ["A", "B", "C"].entries()) {
      if (index > 0) {
        await switchAgent(session, index + 1);
        await session.waitForPane((pane) => pane.includes(`fx ${index + 1}/3`), 15_000);
        await session.waitForComposer(15_000);
      }
      await session.sendText(`HOST_${letter} first run`);
      await session.waitForReplyAndTurnEnd(`HOST_ANSWER_${letter}`, 30_000);
    }
    await quitWith(session, "/exit");
  });
  return ["A", "B", "C"].map((letter) => sessionHolding(home, `HOST_ANSWER_${letter}`)!);
}

// Waits for fx to exit after `command` and returns what it printed last.
async function quitWith(session: TmuxSession, command: string): Promise<string> {
  await session.sendText(command);
  const deadline = Date.now() + 15_000;
  while (!session.paneStatus().dead) {
    if (Date.now() > deadline) throw new Error(`fx did not exit after ${command}`);
    await Bun.sleep(50);
  }
  return (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
}

// Each prompt names a turn as PERM_<n> and a command to run. The model runs
// it with the shell tool, then answers PERM_DONE_<n> once the tool result is
// back.
function runThenAnswer(body: string): Response {
  const request = JSON.parse(body) as { prompt?: Array<{ role?: string }> };
  const turn = userTexts(body).at(-1)?.match(/PERM_(\d+)/)?.[1] ?? "0";
  if (request.prompt?.at(-1)?.role === "tool") return text(`done_${turn}`, `PERM_DONE_${turn}`);
  const command = userTexts(body).at(-1)?.match(/RUN\[(.+?)\]/)?.[1] ?? "true";
  return fakeGatewaySse([
    {
      type: "tool-call",
      toolCallId: `run_${turn}`,
      toolName: "shell",
      input: { request: { action: "run", yield_time_ms: 30_000, timeout_ms: 600_000, command } },
    },
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]);
}

// Sends turn `turn` and waits until it either asks for approval or is done.
async function runTurn(session: TmuxSession, turn: number, command: string): Promise<"asked" | "done"> {
  await session.waitForComposer(15_000);
  await session.sendText(`PERM_${turn} RUN[${command}]`);
  const pane = await session.waitForPane(
    (value) => value.includes(COMMAND_APPROVAL_PROMPT) || value.includes(`PERM_DONE_${turn}`),
    30_000,
  );
  return pane.includes(`PERM_DONE_${turn}`) ? "done" : "asked";
}

// Answers the approval on screen with `choice` (1 once, 2 always) and waits
// for turn `turn` to finish.
async function approve(session: TmuxSession, turn: number, choice: "1" | "2") {
  await session.sendKeys(choice);
  await session.sendKeys("Enter");
  await session.waitForText(`PERM_DONE_${turn}`, 30_000);
}
const shownAnswers = (pane: string) => ANSWERS.filter((answer) => pane.includes(answer));

// Waits until the pane shows exactly `answers` of the instances' answers. Each
// instance answers with its own letter, so this names the instance on screen
// while the agent list takes the footer's place.
async function waitForAnswers(session: TmuxSession, answers: readonly string[], ms = 10_000): Promise<string> {
  return await session.waitForPane((pane) => JSON.stringify(shownAnswers(pane)) === JSON.stringify(answers), ms);
}

// The tool results the model has seen since the user message that matches
// `marker`. A report from a subagent reaches its parent as a user message too,
// and it can arrive in the middle of the parent's turn, so a count from the last
// user message would start again.
function resultsSince(body: string, marker: RegExp): number {
  const request = JSON.parse(body) as { prompt?: Array<{ role?: string }> };
  const prompt = request.prompt ?? [];
  const users = userTexts(body);
  let seen = -1;
  let at = -1;
  prompt.forEach((message, index) => {
    if (message.role !== "user") return;
    seen += 1;
    if (marker.test(users[seen] ?? "")) at = index;
  });
  return at < 0 ? 0 : prompt.slice(at + 1).filter((message) => message.role === "tool").length;
}

// The turn the user typed last, which names itself GRANT_<n>, and the tool
// results the model has seen since. A subagent's report that reaches main
// during its turn does not start another.
function typedTurn(body: string): { text: string; results: number } | null {
  const request = JSON.parse(body) as { prompt?: Array<{ role?: string }> };
  const prompt = request.prompt ?? [];
  const users = userTexts(body);
  let seen = -1;
  let found: { text: string; at: number } | null = null;
  prompt.forEach((message, at) => {
    if (message.role !== "user") return;
    seen += 1;
    const typed = users[seen] ?? "";
    if (/GRANT_\d+ /.test(typed)) found = { text: typed, at };
  });
  if (!found) return null;
  const turn = found as { text: string; at: number };
  return { text: turn.text, results: prompt.slice(turn.at + 1).filter((message) => message.role === "tool").length };
}

// A model step that runs `command` with the shell tool.
function shellRun(id: string, command: string): Response {
  return call(id, "shell", { request: { action: "run", yield_time_ms: 30_000, timeout_ms: 600_000, command } });
}

// The file in the workspace that B's held command makes when it starts.
const B_COMMAND_STARTED = "b-command-started";

// B's turn runs a command that never ends, so a prompt sent while it runs waits behind the turn. Every other prompt
// gets its answer.
function holdBOnCommand(body: string): Response {
  const request = JSON.parse(body) as { prompt?: Array<{ role?: string }> };
  if (letterOf(body) === "B" && request.prompt?.at(-1)?.role !== "tool") {
    return shellRun("wait_b", `: > ${B_COMMAND_STARTED}; while [ ! -f never ]; do sleep 0.2; done`);
  }
  return answerByLetter(body);
}

// Sends B's prompt and waits until its command runs. Before that, B's model request can still be out, and a prompt
// sent then joins that request as steering instead of waiting behind the turn. Run it with
// FX_TEST_STEER_YIELD_GRACE_MS set high, so a prompt that waits does not move the command to the background.
async function sendBAndWaitForItsCommand(session: TmuxSession, workspace: string): Promise<void> {
  await session.sendText("HOST_B held");
  await waitForPath(join(workspace, B_COMMAND_STARTED), 15_000);
}

// A reply the test holds back until it calls `release`.
interface Gate {
  promise: Promise<void>;
  release: () => void;
}
// The releases of every held reply not yet released. `withHost` releases them
// when its run ends, so a test that fails before its own `release` leaves no
// fake gateway handler parked. The tests in this file run one at a time.
const openHolds = new Set<() => void>();

function held(): Gate {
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

// What the model does when main works in the turn that started a subagent,
// over `grantRuns`. The first word names how, `RUN[...]`, `FILE[...]`, `MCP[]`
// or `MCPCALL[]` what, and `GRANT_<n>` the turn. For `MCPCALL[]` the subagent
// runs the fixture's MCP tool, and main's work is two commands that each end in
// `fx mcp call` of that tool (`mcpCallCommand`): the first waits for the file
// `go` in the workspace, the second does not.
// - LATER[name]: main starts `name`, waits for `gates.later`, then does the
//   work itself, in that same turn, and a second command `THEN[...]` when the
//   prompt names one.
// - TWICE: main runs `what` itself, waits for `gates.later`, and runs it again,
//   in that same turn.
// - BEFORE[name]: main starts `name`, whose first request waits for
//   `gates.child`, and does the work itself at once.
// - PAIR: main starts alpha, task 1, and beta, task 2, whose first request waits
//   for `gates.child`.
// - BOSS[name]: main starts `name`, a lead that does the work itself and then
//   starts `inner` to do it.
// - TYPED: main starts giver, task 1, and waits for `gates.later`, then ends
//   its turn. The test types the next prompt, which names the work, while that
//   turn runs, so fx takes it into the turn.
function sameTurn(base: (body: string) => Response, gates: { later?: Gate; child?: Gate; childTask?: string; boss?: Gate; typed?: boolean }) {
  // A typed harness answers the ready token, so its fake must be typed too.
  if (gates.typed && (base as { typed_child?: boolean }).typed_child !== true) {
    throw new Error("sameTurn: typed needs grantRuns(…, true)");
  }
  const give = (agent: string, profile: string, message: string, id: string) =>
    ({ type: "tool-call", toolCallId: id, toolName: "subagent", input: { request: { action: "message", agent, profile, message } } });
  const steps = (...calls: object[]) => fakeGatewaySse([...calls, { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } }]);
  // One step of doing `kind`'s work in the turn, `done` results in.
  const work = (turn: string, kind: string, what: string, done: number, then?: string): Response => {
    if (kind === "MCPCALL") {
      if (done === 0) return shellRun(`call_${turn}`, mcpCallCommand(1, true));
      if (done === 1) return shellRun(`then_${turn}`, mcpCallCommand(2, false));
      return text(`done_${turn}`, `GRANT_DONE_${turn}`);
    }
    if (kind === "MCP") {
      if (done === 0) return call(`open_${turn}`, "toolbox", { open: "mcp_fixture_echo" });
      if (done === 1) return call(`mcp_${turn}`, "toolbox", { run: "mcp_fixture_echo", arguments: { text: "hello" } });
    } else if (done === 0) {
      return kind === "RUN" ? shellRun(`run_${turn}`, what) : call(`write_${turn}`, "write_file", { path: `${what}.txt`, content: "GRANT\n" });
    }
    if (then !== undefined && done === 1) return shellRun(`then_${turn}`, then);
    return text(`done_${turn}`, `GRANT_DONE_${turn}`);
  };
  return async (body: string): Promise<Response> => {
    const joined = userTexts(body).join("\n");
    const latest = userTexts(body).at(-1) ?? "";
    const task = joined.match(/GRANT_TASK_(\d+) /)?.[1];
    if (task) {
      if (gates.child && task === gates.childTask && resultsSince(body, /GRANT_TASK_\d+ /) === 0) await gates.child.promise;
      return base(body);
    }
    const boss = latest.match(/GRANT_BOSS_(\d+) RUN\[(.*?)\]/);
    if (boss) {
      const [, turn, what] = boss as unknown as [string, string, string];
      const done = resultsSince(body, /GRANT_BOSS_\d+ /);
      if (done === 0) {
        // Hold the lead's first request until the person is back on main, so
        // its prompt is lent there and no prompt takes their keys.
        await gates.boss?.promise;
        return shellRun(`boss_${turn}`, what);
      }
      if (done === 1) return steps(give("inner", "runner", `GRANT_TASK_${turn} RUN[${what}]`, `inner_${turn}`));
      return text(`boss_done_${turn}`, `GRANT_BOSS_DONE_${turn}`);
    }
    const last = userTexts(body).at(-1) ?? "";
    const typed = typedTurn(body);
    const how = typed?.text.match(/\b(LATER|BEFORE|PAIR|BOSS|TYPED|TWICE)\b(?:\[(\w+)\])?/);
    if (!typed || !how) return base(body);
    const [, mode, name] = how as unknown as [string, string, string | undefined];
    const turn = typed.text.match(/GRANT_(\d+)/)?.[1] ?? "0";
    const [, kind, what] = (typed.text.match(/(RUN|FILE|MCPCALL|MCP)\[(.*?)\]/) ?? ["", "RUN", "true"]) as string[];
    // The subagent runs the tool itself when main's work is a command that calls it.
    const taskKind = kind === "MCPCALL" ? "MCP" : kind;
    const results = typed.results;
    if (mode === "TYPED" && last.includes('"agent":"giver"')) return text("ack", "GRANT_ACK");
    switch (mode) {
      case "TWICE":
        if (results === 0) return shellRun(`first_${turn}`, what!);
        if (results === 1) {
          await gates.later!.promise;
          return shellRun(`second_${turn}`, what!);
        }
        return text(`done_${turn}`, `GRANT_DONE_${turn}`);
      case "LATER":
        if (results === 0) return steps(give(name!, "runner", gates.typed ? `GRANT_READY_${turn}` : `GRANT_TASK_${turn} ${taskKind}[${what}]`, `start_${turn}`));
        if (results === 1) await gates.later!.promise;
        return work(turn, kind!, what!, results - 1, typed.text.match(/THEN\[(.*?)\]/)?.[1]);
      case "BEFORE":
        if (results === 0) return steps(give(name!, "runner", gates.typed ? `GRANT_READY_${turn}` : `GRANT_TASK_2 ${taskKind}[${what}]`, `start_${turn}`));
        return work(turn, kind!, what!, results - 1);
      case "PAIR":
        if (results === 0) return steps(give("alpha", "runner", gates.typed ? `GRANT_READY_1` : `GRANT_TASK_1 RUN[${what}]`, `alpha_${turn}`), give("beta", "runner", `GRANT_TASK_2 RUN[${what}]`, `beta_${turn}`));
        return text(`done_${turn}`, `GRANT_DONE_${turn}`);
      case "BOSS":
        if (results === 0) return steps(give(name!, "lead", gates.typed ? `GRANT_READY_${turn}` : `GRANT_BOSS_${turn} RUN[${what}]`, `start_${turn}`));
        return text(`sent_${turn}`, `GRANT_SENT_${turn}`);
      default:
        if (results === 0) return steps(give("giver", "runner", gates.typed ? `GRANT_READY_${turn}` : `GRANT_TASK_1 RUN[${what}]`, `giver_${turn}`));
        if (results === 1) await gates.later!.promise;
        return text(`sent_${turn}`, `GRANT_SENT_${turn}`);
    }
  };
}

// Waits until `done` holds, and fails after `ms` naming `what`.
async function until(what: string, done: () => boolean, ms = 30_000) {
  const deadline = Date.now() + ms;
  while (!done()) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await Bun.sleep(50);
  }
}

// Whether the trace log at `path` holds `text` yet.
function traceHas(path: string, text: string): boolean {
  return existsSync(path) && readFileSync(path, "utf8").includes(text);
}

// Whether an approval prompt is open on screen, whoever asks.
const approvalOpen = (pane: string) => pane.includes("choose now");

// Lets main's turn go on, in the turn that started the subagent, once the
// subagent's prompt is answered: main does the same work, and must finish it
// with `done` on screen and no prompt of its own.
async function mainGoesOn(session: TmuxSession, gate: Gate, done: string) {
  await waitShows(session, "the subagent's prompt gone", (pane) => !approvalOpen(pane));
  gate.release();
  const pane = await waitShows(session, "main's work or its prompt", (value) => approvalOpen(value) || value.includes(done), 45_000);
  expect(approvalOpen(pane)).toBe(false);
  expect(pane).toContain(done);
}

// A command of main's that calls the fixture's MCP tool through `fx mcp call`
// and records how the call ended in `mcp-exit-<n>.txt`. With `wait` it first
// waits for the file `go` in the workspace, so the test decides when the call is
// made.
function mcpCallCommand(n: number, wait: boolean): string {
  const hold = wait ? "until [ -f go ]; do sleep 0.1; done; " : "";
  return `${hold}"${FX_BIN}" mcp call mcp_fixture_echo '{"text":"hello"}' > mcp-out-${n}.txt 2> mcp-err-${n}.txt; echo "exit=$?" > mcp-exit-${n}.txt`;
}

// One `fx mcp call` of the fixture's tool that records how it ended in
// `mcp-exit-<n>.txt`, after it waits for the file `go<n>` when `wait` names it.
// It holds no bracket, so a task's `[...]` never cuts it.
function mcpCallStep(n: number, wait?: string): string {
  const hold = wait ? `until test -f ${wait}; do sleep 0.1; done; ` : "";
  return `${hold}"${FX_BIN}" mcp call mcp_fixture_echo '{"text":"hello"}' > mcp-out-${n}.txt 2> mcp-err-${n}.txt; echo "exit=$?" > mcp-exit-${n}.txt`;
}

// The model for a subagent of main's whose command calls the fixture's MCP
// tool with `fx mcp call`. The person types SUBCALL_1, and main starts alpha
// with the `caller` profile and the task SUBCALL_TASK_1. Alpha runs `command`
// with a short yield, so its run call returns while the command goes on, and
// its next request waits for `hold`, so its run stays in flight until the test
// releases it. `seen` records what happened: alpha's last request answered, and
// main's turn that alpha's report started.
function subagentCalls(command: string, hold: Gate, seen: { childDone: boolean; reported: boolean }) {
  return async (body: string): Promise<Response> => {
    const texts = userTexts(body);
    // Alpha's conversation starts with main's message; main's report from
    // alpha may quote the task, so only the first message tells them apart.
    if ((texts[0] ?? "").includes("SUBCALL_TASK_1")) {
      if (resultsSince(body, /SUBCALL_TASK_1/) === 0) {
        return call("child_call_1", "shell", { request: { action: "run", yield_time_ms: 1000, timeout_ms: 600_000, command } });
      }
      await hold.promise;
      seen.childDone = true;
      return text("child_done_1", "SUBCALL_CHILD_DONE_1");
    }
    if (resultsSince(body, /SUBCALL_1 /) === 0) {
      return call("start_sub_1", "subagent", { request: { action: "message", agent: "alpha", profile: "caller", message: "SUBCALL_TASK_1 run the command" } });
    }
    if (texts.some((value) => value.includes("SUBCALL_CHILD_DONE_1"))) seen.reported = true;
    return text("sent_1", "SUBCALL_SENT_1");
  };
}

// Registers the fixture MCP server, and a subagent profile whose commands call
// it with `fx mcp call`.
function useMcpCallFixture(home: string) {
  const fixture = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
  writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({
    mcp: { fixture: { type: "local", command: [process.execPath, fixture], enabled: true, environment: { FX_MCP_EXPECT_ELICITATION: "both" } } },
  }));
  writeProfile(home, "caller", { description: "Calls the fixture from a command", tools: ["shell"], mcp_servers: ["fixture"], permission_mode: "auto" });
}

const MCP_PROMPT = "Allow this MCP tool call?";
const exitOf = (workspace: string, n: number) => {
  const path = join(workspace, `mcp-exit-${n}.txt`);
  return existsSync(path) ? readFileSync(path, "utf8").trim() : "";
};
const errOf = (workspace: string, n: number) => {
  const path = join(workspace, `mcp-err-${n}.txt`);
  return existsSync(path) ? readFileSync(path, "utf8").trim() : "";
};

// Which prompt of main's an open approval is: the MCP tool's, or the one of
// the command whose file `mcp-exit-<n>.txt` it names.
const mainPromptOf = (pane: string) => (pane.includes("Allow this MCP tool call?") ? "mcp" : (pane.match(/mcp-exit-(\d)/)?.[1] ?? "?"));

// Answers the approval open on screen with option 1, which takes effect at
// once, and waits until that prompt is gone, whether or not another follows.
async function allowOnce(session: TmuxSession, pane: string) {
  const prompt = mainPromptOf(pane);
  await session.sendKeys("1");
  await waitShows(session, "the prompt answered", (value) => !approvalOpen(value) || mainPromptOf(value) !== prompt, 15_000);
}

// Main's turn in `ask` mode, once its commands are running: answers each
// command's own prompt once and counts the prompts the MCP tool asked itself,
// until `done` shows with no prompt open.
async function answerMainCommands(session: TmuxSession, done: string): Promise<{ commands: number; mcp: number }> {
  const asked = { commands: 0, mcp: 0 };
  for (;;) {
    const pane = await waitShows(session, "main's prompt or the end of its turn", (value) => approvalOpen(value) || value.includes(done), 60_000);
    if (!approvalOpen(pane)) return asked;
    if (pane.includes("Allow this MCP tool call?")) asked.mcp += 1;
    else {
      expect(pane).toContain(COMMAND_APPROVAL_PROMPT);
      asked.commands += 1;
    }
    await allowOnce(session, pane);
  }
}

// Registers the fixture MCP server for the instance, and a subagent profile that uses it.
function useMcpFixture(home: string) {
  const fixture = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
  writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({
    mcp: { fixture: { type: "local", command: [process.execPath, fixture], enabled: true, environment: { FX_MCP_EXPECT_ELICITATION: "both" } } },
  }));
  writeProfile(home, "runner", { description: "Uses the fixture", tools: ["read_file", "mcp_select_tool"], mcp_servers: ["fixture"], permission_mode: "ask" });
}

// The permissions panel's "Session grants" line, as `/permissions` shows it
// while main's turn runs. The panel is modal, so each look closes it again.
async function sessionGrantsNow(session: TmuxSession): Promise<string> {
  await session.sendText("/permissions");
  const pane = await waitShows(session, "the permissions panel", (value) => /Session grants/.test(value), 15_000);
  const line = pane.split("\n").find((row) => /Session grants/.test(row))!.trim();
  await session.sendKeys("Escape");
  await waitShows(session, "the panel closed", (value) => !/esc close/.test(value), 10_000);
  return line;
}

// Types `/permissions reset` while main's turn runs, and returns the grants line
// before it and the one after it. fx takes typed commands in order, so the panel
// the second look opens shows the list after the reset.
async function resetSessionGrants(session: TmuxSession): Promise<{ before: string; after: string }> {
  const before = await sessionGrantsNow(session);
  await session.sendText("/permissions reset");
  const after = await sessionGrantsNow(session);
  return { before, after };
}

// Subagents run one thing twice in their turn: a command (`RUN[...]`), a
// file write (`FILE[name]`), or the fixture's MCP tool (`MCP[]`). The second
// run comes at once after the first, so it can only skip approval if the
// approval given for the first was already kept. A turn is named GRANT_<n>,
// and `SUB[name]` makes main start that subagent with the task GRANT_TASK_<n>
// instead of doing it itself. `finished` is filled with each subagent turn's
// number when its report is sent.
function grantRuns(finished: Set<string>, typed_child = false) {
  const shell = shellRun;
  const run = (body: string): Response => {
    const results = resultsSince(body, /GRANT_TASK_\d+ /);
    const texts = userTexts(body);
    // A typed child's first turn only makes it ready: the person then types the
    // task on that subagent's own screen, so its approval stays with them.
    // Each turn is answered by the text the person just sent, so a child with
    // several typed tasks answers the newest one.
    const latest = texts.at(-1) ?? "";
    if (typed_child && /GRANT_READY_\d+/.test(latest)) {
      const ready = latest.match(/GRANT_READY_(\d+)/);
      if (ready) return text(`child_ready_${ready[1]}`, `GRANT_CHILD_READY_${ready[1]}`);
    }
    const task = latest.match(/GRANT_TASK_(\d+) (RUN|FILE|MCP)\[(.*?)\]/);
    if (task) {
      const [, turn, kind, what] = task as unknown as [string, string, string, string];
      if (kind === "MCP") {
        if (results === 0) return call(`open_${turn}`, "toolbox", { open: "mcp_fixture_echo" });
        if (results < 3) return call(`mcp_${turn}_${results}`, "toolbox", { run: "mcp_fixture_echo", arguments: { text: "hello" } });
      } else if (results < 2) {
        if (kind === "RUN") return shell(`sub_${turn}_${results}`, what);
        return call(`sub_${turn}_${results}`, "write_file", { path: `${what}-${results}.txt`, content: "GRANT\n" });
      }
      finished.add(turn);
      return text(`sub_done_${turn}`, `GRANT_CHILD_DONE_${turn}`);
    }
    // A lead starts its own subagent once, and its turn ends there.
    const nest = latest.match(/GRANT_NEST_(\d+) RUN\[(.*?)\]/);
    if (nest) {
      const [, turn, what] = nest as unknown as [string, string, string];
      if (body.includes(`nest_${turn}`)) return text(`nest_done_${turn}`, `GRANT_NEST_SENT_${turn}`);
      return call(`nest_${turn}`, "subagent", { request: { action: "message", agent: "inner", profile: "runner", message: typed_child ? `GRANT_READY_${turn}` : `GRANT_TASK_${turn} RUN[${what}]` } });
    }
    const typed = typedTurn(body);
    if (!typed) return text("ack", "GRANT_ACK");
    const turn = typed.text.match(/GRANT_(\d+)/)?.[1] ?? "0";
    const sub = typed.text.match(/SUB\[(\w+)\]/)?.[1];
    const lead = typed.text.match(/LEAD\[(\w+)\]/)?.[1];
    const again = typed.text.match(/AGAIN\[(\w+)\]/)?.[1];
    const work = typed.text.match(/(RUN|FILE|MCP)\[(.*?)\]/);
    const [kind, what] = [work?.[1] ?? "RUN", work?.[2] ?? "true"];
    if (lead) {
      if (typed.results >= 1) return text(`sent_${turn}`, `GRANT_SENT_${turn}`);
      return call(`start_${turn}`, "subagent", { request: { action: "message", agent: lead, profile: "lead", message: typed_child ? `GRANT_READY_${turn}` : `GRANT_NEST_${turn} RUN[${what}]` } });
    }
    if (again) {
      if (typed.results >= 1) return text(`sent_${turn}`, `GRANT_SENT_${turn}`);
      return call(`start_${turn}`, "subagent", { request: { action: "message", agent: again, message: typed_child ? `GRANT_READY_${turn}` : `GRANT_TASK_${turn} ${kind}[${what}]` } });
    }
    if (sub) {
      if (typed.results >= 1) return text(`sent_${turn}`, `GRANT_SENT_${turn}`);
      return call(`start_${turn}`, "subagent", { request: { action: "message", agent: sub, profile: "runner", message: typed_child ? `GRANT_READY_${turn}` : `GRANT_TASK_${turn} ${kind}[${what}]` } });
    }
    if (kind === "MCP") {
      if (typed.results === 0) return call(`open_${turn}`, "toolbox", { open: "mcp_fixture_echo" });
      if (typed.results === 1) return call(`mcp_${turn}`, "toolbox", { run: "mcp_fixture_echo", arguments: { text: "hello" } });
      return text(`done_${turn}`, `GRANT_DONE_${turn}`);
    }
    if (typed.results >= 1) return text(`done_${turn}`, `GRANT_DONE_${turn}`);
    if (kind === "RUN") return shell(`run_${turn}`, what);
    return call(`write_${turn}`, "write_file", { path: `${what}.txt`, content: "GRANT\n" });
  };
  run.typed_child = typed_child;
  return run;
}

// Waits until `done()` holds, and fails with `what` when it does not.
async function waitUntil(what: string, done: () => boolean, ms = 30_000, session?: TmuxSession, detail?: () => string) {
  const deadline = Date.now() + ms;
  while (!done()) {
    if (Date.now() > deadline) {
      throw new Error(`timed out waiting for ${what}${session ? `; the pane:\n${await session.capturePane()}` : ""}${detail ? `\n${detail()}` : ""}`);
    }
    await Bun.sleep(25);
  }
}

// Waits until the pane holds what `test` looks for. A timeout names it and
// shows the pane.
async function waitShows(session: TmuxSession, what: string, test: (pane: string) => boolean, ms = 30_000): Promise<string> {
  try {
    return await session.waitForPane(test, ms);
  } catch {
    throw new Error(`timed out waiting for ${what}; the pane:\n${await session.capturePane()}`);
  }
}

const countLines = (path: string) => (existsSync(path) ? readFileSync(path, "utf8").split("\n").filter(Boolean).length : 0);

async function reloadShell(session: TmuxSession) {
  await session.waitForComposer(15_000);
  await session.sendText("/shell reload");
  await waitShows(session, "the reload notice", (pane) => pane.includes("Remembered command approvals were reset"), 15_000);
}

describe.skipIf(!tmuxAvailable())("shell approval grants across instances", () => {
  test(
    "a shell refresh retires the grant for every instance: another instance's later grant does not revive the first's",
    async () => {
      await withHost(runThenAnswer, { instances: 2, env: { FX_PERMISSION_MODE: "ask" } }, async ({ workspace, session }) => {
        const marker = join(workspace, "m1");
        expect(await runTurn(session, 1, "touch m1")).toBe("asked");
        await approve(session, 1, "2");
        expect(existsSync(marker)).toBe(true);
        rmSync(marker);
        // Before a refresh the session grant still matches.
        expect(await runTurn(session, 2, "touch m1")).toBe("done");
        expect(existsSync(marker)).toBe(true);
        rmSync(marker);
        await reloadShell(session);
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        expect(await runTurn(session, 3, "touch m1")).toBe("asked");
        await approve(session, 3, "2");
        expect(existsSync(marker)).toBe(true);
        rmSync(marker);
        await switchAgent(session, "previous");
        await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        expect(await runTurn(session, 4, "touch m1")).toBe("asked");
        expect(existsSync(marker)).toBe(false);
        await approve(session, 4, "1");
        expect(existsSync(marker)).toBe(true);
      });
    },
    TIMEOUT,
  );
});

describe.skipIf(!tmuxAvailable())("[dev-experiment:monitor] monitors and host instances", () => {
  test(
    "every open TUI instance offers the monitor tool",
    async () => {
      const bodies = await withHost(echoMarker, { instances: 2, settings: { experimental: { monitor: true } } }, async ({ session }) => {
        await promptMarker(session, "MONITOR_FIRST");
        await switchAgent(session, 2);
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        await promptMarker(session, "MONITOR_SECOND");
      });
      // Title requests carry the marker too, but no tools.
      const requestFor = (marker: string) => bodies.find((body) => toolNames(body).length > 0 && userTexts(body).at(-1)?.includes(marker))!;
      // Every instance runs monitors, and the default placement puts monitor behind toolbox on each.
      expect(toolNames(requestFor("MONITOR_FIRST"))).not.toContain("monitor");
      expect(requestFor("MONITOR_FIRST")).toContain("- monitor:");
      expect(toolNames(requestFor("MONITOR_SECOND"))).not.toContain("monitor");
      expect(requestFor("MONITOR_SECOND")).toContain("- monitor:");
      expect(toolNames(requestFor("MONITOR_SECOND"))).toContain("shell");
    },
    120_000,
  );

  test(
    "/close on the first instance keeps its monitor record, stops its command, and a resume restarts it with no message to the agent",
    async () => {
      const reuse = {
        home: createIsolatedTestHome(),
        workspace: realpathSync(mkdtempSync(join(tmpdir(), "fx-host-monitor-close-"))),
      };
      try {
        let closedId = "";
        const startThenAnswer = (body: string): Response =>
          answered(body)
            ? text("monitor_started", "MONITOR_CLOSE_STARTED")
            : call("start_monitor", "toolbox", { run: "monitor", arguments: { action: "start", command: "echo $$ > close-pid.txt; sleep 600", label: "sleeper" } });
        await withHost(startThenAnswer, {
          reuse,
          instances: 2,
          settings: { experimental: { monitor: true } },
          env: { FX_PERMISSION_MODE: "full-access" },
        }, async ({ home, workspace, session }) => {
          await session.sendText("MONITOR_CLOSE start it");
          await session.waitForReplyAndTurnEnd("MONITOR_CLOSE_STARTED", 30_000);
          const id = sessionHolding(home, "MONITOR_CLOSE_STARTED");
          expect(id).not.toBeNull();
          closedId = id!;
          const pid = await pidWrittenTo(join(workspace, "close-pid.txt"));
          await session.sendText("/close");
          await session.waitForPane((pane) => !/fx 1\/2/.test(pane) && !pane.includes("1 monitor"), 15_000);
          await session.waitForComposer(15_000);
          const record = join(home, ".fx", "monitors", `${closedId}.json`);
          expect(existsSync(record)).toBe(true);
          const savedRecord = JSON.parse(readFileSync(record, "utf8"));
          expect(savedRecord.monitors[0].id).toBe("mon-1");
          expect(savedRecord.monitors[0].label).toBe("sleeper");
          if (!(await waitForCondition(() => !processAlive(pid), 15_000, 50))) {
            throw new Error(`monitor process ${pid} still running after /close`);
          }
        });

        // Resume the closed session: fx approved that start, so the watch
        // starts again and the agent hears nothing.
        const oldPid = Number(readFileSync(join(reuse.workspace, "close-pid.txt"), "utf8"));
        let restartedPid = 0;
        const resumeBodies = await withHost(() => text("unexpected", "UNEXPECTED_AGENT_MESSAGE"), {
          reuse,
          args: `--resume ${shellQuote(closedId)}`,
          settings: { experimental: { monitor: true } },
          env: { FX_PERMISSION_MODE: "full-access" },
        }, async ({ home, workspace, session }) => {
          restartedPid = await pidWrittenTo(join(workspace, "close-pid.txt"), { stale: oldPid });
          expect(processAlive(restartedPid)).toBe(true);
          await session.waitForPane((pane) => pane.includes("1 monitor"), 15_000);
          const kept = JSON.parse(readFileSync(join(home, ".fx", "monitors", `${closedId}.json`), "utf8"));
          expect(kept.schema_version).toBe(2);
          expect(kept.monitors.map((m: { id: string; label: string }) => [m.id, m.label])).toEqual([["mon-1", "sleeper"]]);
        });
        expect(resumeBodies).toHaveLength(0);
        if (!(await waitForCondition(() => !processAlive(restartedPid), 15_000, 50))) {
          signalProcess(restartedPid, "SIGKILL");
          throw new Error(`restarted monitor process ${restartedPid} still running after fx exit`);
        }
      } finally {
        cleanupIsolatedTestHome(reuse.home);
        rmSync(reuse.workspace, { recursive: true, force: true });
      }
    },
    120_000,
  );

  test(
    "two instances start independent mon-1 monitors, isolate events, track footer counts per screen, and keep running across switches",
    async () => {
      const cmd1 = "echo $$ > pid1.txt; while [ ! -e go1 ]; do sleep 0.05; done; printf 'INST1_FIRED_%s\\n' NOW; sleep 600";
      const cmd2 = "echo $$ > pid2.txt; while [ ! -e go2 ]; do sleep 0.05; done; printf 'INST2_FIRED_%s\\n' NOW; sleep 600";
      const respond = (body: string): Response => {
        if (body.includes("INST1_FIRED_NOW")) return text("inst1_ev", "INST1_GOT_EVENT");
        if (body.includes("INST2_FIRED_NOW")) return text("inst2_ev", "INST2_GOT_EVENT");
        if (body.includes("START_INST_1")) {
          return answered(body)
            ? text("inst1_started", "INST1_MONITOR_READY")
            : call("m_inst1", "monitor", { action: "start", command: cmd1, label: "inst1-job" });
        }
        if (body.includes("START_INST_2")) {
          return answered(body)
            ? text("inst2_started", "INST2_MONITOR_READY")
            : call("m_inst2", "monitor", { action: "start", command: cmd2, label: "inst2-job" });
        }
        return text("fallback", "FALLBACK");
      };
      const bodies = await withHost(respond, {
        instances: 2,
        settings: { experimental: { monitor: true } },
        env: { FX_PERMISSION_MODE: "full-access" },
      }, async ({ workspace, session }) => {
        // Instance 1 starts mon-1 and shows 1 monitor in its footer.
        await session.sendText("START_INST_1");
        await session.waitForReplyAndTurnEnd("INST1_MONITOR_READY", 30_000);
        const pid1 = await pidWrittenTo(join(workspace, "pid1.txt"));
        await session.waitForPane((pane) => pane.includes("1 monitor"), 10_000);

        // Switching to Instance 2 clears Instance 1's footer count without stopping Instance 1's monitor.
        await switchAgent(session, 2);
        await session.waitForPane((pane) => pane.includes("fx 2/2") && !pane.includes("1 monitor"), 15_000);
        expect(processAlive(pid1)).toBe(true);

        // Instance 2 starts its own mon-1 and shows 1 monitor in its footer.
        await session.sendText("START_INST_2");
        await session.waitForReplyAndTurnEnd("INST2_MONITOR_READY", 30_000);
        const pid2 = await pidWrittenTo(join(workspace, "pid2.txt"));
        expect(pid2).not.toBe(pid1);
        expect(processAlive(pid1)).toBe(true);
        expect(processAlive(pid2)).toBe(true);
        await session.waitForPane((pane) => pane.includes("fx 2/2") && pane.includes("1 monitor"), 10_000);

        // Release Instance 2's monitor while on Instance 2, then release Instance 1's monitor while hidden.
        writeFileSync(join(workspace, "go2"), "1");
        await session.waitForText("INST2_GOT_EVENT", 30_000);
        writeFileSync(join(workspace, "go1"), "1");
        await switchAgent(session, 1);
        await session.waitForPane((pane) => pane.includes("fx 1/2") && pane.includes("1 monitor"), 15_000);
        await session.waitForText("INST1_GOT_EVENT", 30_000);
      });

      const inst1Reqs = bodies.filter((b) => b.includes("START_INST_1"));
      const inst2Reqs = bodies.filter((b) => b.includes("START_INST_2"));
      expect(inst1Reqs.some((b) => b.includes("mon-1") && b.includes("INST1_FIRED_NOW"))).toBe(true);
      expect(inst1Reqs.some((b) => b.includes("INST2_FIRED_NOW"))).toBe(false);
      expect(inst2Reqs.some((b) => b.includes("mon-1") && b.includes("INST2_FIRED_NOW"))).toBe(true);
      expect(inst2Reqs.some((b) => b.includes("INST1_FIRED_NOW"))).toBe(false);
    },
    120_000,
  );

  test(
    "/close on the second instance stops only its monitor, keeps its record, leaves the first instance's monitor running, and an ask-mode resume restarts it",
    async () => {
      const reuse = {
        home: createIsolatedTestHome(),
        workspace: realpathSync(mkdtempSync(join(tmpdir(), "fx-host-monitor-close2-"))),
      };
      try {
        let secondId = "";
        const respond = (body: string): Response => {
          if (body.includes("CLOSE2_FIRST")) {
            return answered(body)
              ? text("c1_ok", "CLOSE2_FIRST_STARTED")
              : call("m_c1", "monitor", { action: "start", command: "echo $$ > c1-pid.txt; sleep 600", label: "first-job" });
          }
          if (body.includes("CLOSE2_SECOND")) {
            return answered(body)
              ? text("c2_ok", "CLOSE2_SECOND_STARTED")
              : call("m_c2", "monitor", { action: "start", command: "echo $$ > c2-pid.txt; sleep 600", label: "second-job" });
          }
          return text("fallback", "FALLBACK");
        };
        await withHost(respond, {
          reuse,
          instances: 2,
          settings: { experimental: { monitor: true } },
          env: { FX_PERMISSION_MODE: "full-access" },
        }, async ({ home, workspace, session }) => {
          await session.sendText("CLOSE2_FIRST");
          await session.waitForReplyAndTurnEnd("CLOSE2_FIRST_STARTED", 30_000);
          const pid1 = await pidWrittenTo(join(workspace, "c1-pid.txt"));

          await switchAgent(session, 2);
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.sendText("CLOSE2_SECOND");
          await session.waitForReplyAndTurnEnd("CLOSE2_SECOND_STARTED", 30_000);
          const pid2 = await pidWrittenTo(join(workspace, "c2-pid.txt"));
          const id2 = sessionHolding(home, "CLOSE2_SECOND_STARTED");
          expect(id2).not.toBeNull();
          secondId = id2!;

          await session.sendText("/close");
          await session.waitForPane((pane) => !pane.includes("fx 2/2") && pane.includes("1 monitor"), 15_000);
          if (!(await waitForCondition(() => !processAlive(pid2), 15_000, 50))) {
            throw new Error(`second instance monitor ${pid2} still running after /close`);
          }
          expect(processAlive(pid1)).toBe(true);
          const record2 = join(home, ".fx", "monitors", `${secondId}.json`);
          expect(existsSync(record2)).toBe(true);
          const saved2 = JSON.parse(readFileSync(record2, "utf8"));
          expect(saved2.monitors[0].id).toBe("mon-1");
          expect(saved2.monitors[0].label).toBe("second-job");
        });

        // Resuming the closed session in ask mode restarts only its own
        // monitor, with no prompt and no model request.
        const marker = join(reuse.workspace, "c2-pid.txt");
        const previous = Number(readFileSync(marker, "utf8"));
        let restartedPid = 0;
        const resumeBodies = await withHost(
          () => text("unexpected", "UNEXPECTED_AGENT_MESSAGE"),
          {
            reuse,
            args: `--ask --resume ${shellQuote(secondId)}`,
            settings: { experimental: { monitor: true }, session_titles: false },
          },
          async ({ session }) => {
            restartedPid = await pidWrittenTo(marker, { stale: previous });
            expect(processAlive(restartedPid)).toBe(true);
            await session.sendText("/monitor");
            const pane = await session.waitForPane(p => p.includes("Monitors 1") && p.includes("second-job"), 15_000);
            const rows = pane.slice(pane.lastIndexOf("Monitors 1"));
            expect(rows).toContain("mon-1");
            expect(rows).toContain("second-job");
            expect(rows).not.toContain("first-job");
            expect(rows).not.toContain("paused");
            expect(pane).not.toContain("Would you like");
            await session.sendKeys("Escape");
          },
        );
        expect(resumeBodies).toHaveLength(0);
        if (!(await waitForCondition(() => !processAlive(restartedPid), 15_000, 50))) {
          signalProcess(restartedPid, "SIGKILL");
          throw new Error(`restarted monitor process ${restartedPid} still running after fx exit`);
        }
      } finally {
        cleanupIsolatedTestHome(reuse.home);
        rmSync(reuse.workspace, { recursive: true, force: true });
      }
    },
    120_000,
  );

  test(
    "/close on the first instance leaves the second instance able to start monitors and receive events",
    async () => {
      const cmd = "echo $$ > after-close-pid.txt; while [ ! -e go-after ]; do sleep 0.05; done; printf 'AFTER_CLOSE_%s\\n' FIRED; sleep 600";
      const respond = (body: string): Response => {
        if (body.includes("AFTER_CLOSE_FIRED")) return text("after_ev", "SECOND_GOT_AFTER_CLOSE");
        if (body.includes("START_AFTER_CLOSE")) {
          return answered(body)
            ? text("after_start", "SECOND_STARTED_AFTER_CLOSE")
            : call("m_after", "monitor", { action: "start", command: cmd, label: "survivor" });
        }
        return text("fallback", "FALLBACK");
      };
      const bodies = await withHost(respond, {
        instances: 2,
        settings: { experimental: { monitor: true } },
        env: { FX_PERMISSION_MODE: "full-access" },
      }, async ({ workspace, session }) => {
        await session.sendText("/close");
        await session.waitForPane((pane) => !/fx 1\/2/.test(pane), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("START_AFTER_CLOSE");
        await session.waitForReplyAndTurnEnd("SECOND_STARTED_AFTER_CLOSE", 30_000);
        await session.waitForPane((pane) => pane.includes("1 monitor"), 10_000);
        writeFileSync(join(workspace, "go-after"), "1");
        await session.waitForText("SECOND_GOT_AFTER_CLOSE", 30_000);
      });
      expect(bodies.some((b) => b.includes("mon-1") && b.includes("AFTER_CLOSE_FIRED"))).toBe(true);
    },
    120_000,
  );

  test(
    "a crash with monitors in both instances restarts each monitor in its own session",
    async () => {
      const reuse = {
        home: createIsolatedTestHome(),
        workspace: realpathSync(mkdtempSync(join(tmpdir(), "fx-host-monitor-crash2-"))),
      };
      try {
        let id1 = "";
        let id2 = "";
        let pid1 = 0;
        let pid2 = 0;
        const startRespond = (body: string): Response => {
          if (body.includes("CRASH_BOTH_1")) {
            return answered(body)
              ? text("cb1_ok", "CRASH_BOTH_1_STARTED")
              : call("m_cb1", "monitor", { action: "start", command: "echo $$ > cb1-pid.txt; sleep 600", label: "crash-1" });
          }
          if (body.includes("CRASH_BOTH_2")) {
            return answered(body)
              ? text("cb2_ok", "CRASH_BOTH_2_STARTED")
              : call("m_cb2", "monitor", { action: "start", command: "echo $$ > cb2-pid.txt; sleep 600", label: "crash-2" });
          }
          return text("fallback", "FALLBACK");
        };
        await withHost(startRespond, {
          reuse,
          instances: 2,
          remainOnExit: true,
          settings: { experimental: { monitor: true } },
          env: { FX_PERMISSION_MODE: "full-access" },
        }, async ({ home, workspace, session }) => {
          await session.sendText("CRASH_BOTH_1");
          await session.waitForReplyAndTurnEnd("CRASH_BOTH_1_STARTED", 30_000);
          pid1 = await pidWrittenTo(join(workspace, "cb1-pid.txt"));
          id1 = sessionHolding(home, "CRASH_BOTH_1_STARTED")!;

          await switchAgent(session, 2);
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.sendText("CRASH_BOTH_2");
          await session.waitForReplyAndTurnEnd("CRASH_BOTH_2_STARTED", 30_000);
          pid2 = await pidWrittenTo(join(workspace, "cb2-pid.txt"));
          id2 = sessionHolding(home, "CRASH_BOTH_2_STARTED")!;

          // Wait for periodic saves of both records before crashing fx.
          await waitForPath(join(home, ".fx", "monitors", `${id1}.json`), 15_000, 50);
          await waitForPath(join(home, ".fx", "monitors", `${id2}.json`), 15_000, 50);
          // Kill fx abruptly (simulating a crash).
          signalProcess(session.processPid(), "SIGKILL");
          const deadDeadline = Date.now() + 15_000;
          while (!session.paneStatus().dead) {
            if (Date.now() > deadDeadline) throw new Error("fx did not die on SIGKILL");
            await Bun.sleep(50);
          }
        });
        for (const p of [pid1, pid2]) {
          if (p === 0) continue;
          try {
            signalProcess(p, "SIGKILL");
          } catch (error) {
            // A monitor that fx's crash took with it is gone already.
            if ((error as NodeJS.ErrnoException).code !== "ESRCH") throw error;
          }
        }

        // Crash recovery starts each saved monitor again, in its own session,
        // with no model request.
        const restarted: number[] = [];
        const resumeBodies = await withHost(() => text("unexpected", "UNEXPECTED_AGENT_MESSAGE"), {
          reuse,
          args: `--resume ${shellQuote(id1)}`,
          settings: { experimental: { monitor: true }, session_titles: false },
          env: { FX_PERMISSION_MODE: "full-access" },
        }, async ({ session, workspace }) => {
          for (const number of [1, 2]) {
            if (number === 2) {
              await switchAgent(session, 2);
              await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
            }
            const pid = await pidWrittenTo(join(workspace, `cb${number}-pid.txt`), { stale: number === 1 ? pid1 : pid2 });
            expect(processAlive(pid)).toBe(true);
            restarted.push(pid);
            await session.sendText("/monitor");
            const pane = await session.waitForPane(p => p.includes("Monitors 1") && p.includes(`crash-${number}`), 15_000);
            const rows = pane.slice(pane.lastIndexOf("Monitors 1"));
            expect(rows).toContain("mon-1");
            expect(rows).toContain(`crash-${number}`);
            expect(rows).not.toContain(`crash-${3 - number}`);
            expect(rows).not.toContain("paused");
            await session.sendKeys("Escape");
            await session.waitForComposer(15_000);
          }
        });
        expect(resumeBodies).toHaveLength(0);
        for (const pid of restarted) {
          if (!(await waitForCondition(() => !processAlive(pid), 15_000, 50))) {
            signalProcess(pid, "SIGKILL");
            throw new Error(`restarted monitor process ${pid} still running after fx exit`);
          }
        }
      } finally {
        cleanupIsolatedTestHome(reuse.home);
        rmSync(reuse.workspace, { recursive: true, force: true });
      }
    },
    120_000,
  );

  test(
    "a subagent started by a launched instance still gets no monitor tool",
    async () => {
      // The helper's turn answers only once fx 2 has saved the turn that sent
      // its task, so its report starts a turn of its own.
      let hold: ReturnType<typeof holdChildAnswerInOrder> | undefined;
      const respond = async (body: string): Promise<Response> => {
        if (!body.includes("LAUNCH_SUB_FROM_2") && body.includes("SUBAGENT_CHECK_MON")) {
          // Only the helper's turn carries tools; its title request answers at once.
          const refused = toolNames(body).length > 0 ? await hold?.answer() : undefined;
          return refused ?? text("sub_ok", "SUBAGENT_CHECK_DONE");
        }
        if (reportTurn(body)) return text("p2_reported", "PARENT_2_REPORTED");
        if (body.includes("LAUNCH_SUB_FROM_2")) {
          if (answered(body)) {
            await hold?.childAsked();
            return text("p2_ok", "PARENT_2_DONE");
          }
          hold?.message();
          return call("sub_from_2", "subagent", { request: { action: "message", agent: "helper", message: "SUBAGENT_CHECK_MON" } });
        }
        return text("fallback", "FALLBACK");
      };
      const bodies = await withHost(respond, {
        instances: 2,
        settings: { experimental: { monitor: true } },
        env: { FX_PERMISSION_MODE: "full-access" },
      }, async ({ home, session }) => {
        hold = holdChildAnswerInOrder(home);
        await switchAgent(session, 2);
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.sendText("LAUNCH_SUB_FROM_2");
        await session.waitForReplyAndTurnEnd("PARENT_2_DONE", 30_000);
        // fx 2's reply waits for the helper's request, but the helper's answer
        // still waits for that turn's save; its report's own turn shows that
        // the answer went out.
        await session.waitForReplyAndTurnEnd("PARENT_2_REPORTED", 30_000);
      }).finally(() => hold?.checkWait());
      hold!.check(1);
      const subReq = bodies.find((b) => toolNames(b).length > 0 && b.includes("SUBAGENT_CHECK_MON") && !b.includes("LAUNCH_SUB_FROM_2"));
      expect(subReq).toBeDefined();
      expect(toolNames(subReq!)).not.toContain("monitor");
      expect(subReq!).not.toContain("- monitor:");
    },
    120_000,
  );
});

describe.skipIf(!tmuxAvailable())("TUI host instances", () => {
  test(
    "three instances started together each keep their own conversation",
    async () => {
      const bodies = await withHost(answerByLetter, { instances: 3 }, async ({ session }) => {
        for (const [index, letter] of ["A", "B", "C"].entries()) {
          if (index > 0) {
            await switchAgent(session, index + 1);
            await session.waitForPane((pane) => pane.includes(`fx ${index + 1}/3`), 15_000);
          } else {
            await session.waitForPane((pane) => pane.includes("fx 1/3"), 15_000);
          }
          await session.waitForComposer(15_000);
          await session.sendText(`HOST_${letter} hello`);
          const pane = await session.waitForPane((value) => value.includes(`HOST_ANSWER_${letter}`), 30_000);
          // Each instance opens with fx's welcome, on the model the launch
          // chose, and shows only its own turn.
          expect(pane).toContain("Run /help for commands");
          expect(pane).toContain("auto · gpt-5");
          expect(pane).toContain(`fx ${index + 1}/3 \u2193`);
          expect(shownAnswers(pane)).toEqual([`HOST_ANSWER_${letter}`]);
        }
        // The first instance is still as it was.
        await switchAgent(session, 1);
        const first = await session.waitForPane((pane) => pane.includes("fx 1/3"), 15_000);
        expect(shownAnswers(first)).toEqual(["HOST_ANSWER_A"]);
        // The last instance still has its own conversation.
        await switchAgent(session, 3);
        const last = await session.waitForPane((pane) => pane.includes("fx 3/3"), 15_000);
        expect(shownAnswers(last)).toEqual(["HOST_ANSWER_C"]);
      });
      // Every request carries one instance's conversation and nothing else.
      expect(bodies.length).toBe(3);
      for (const body of bodies) {
        const texts = userTexts(body).join("\n");
        expect(texts.match(/HOST_[A-Z]/g)?.length).toBe(1);
      }
      expect(bodies.map(letterOf).sort()).toEqual(["A", "B", "C"]);
    },
    TIMEOUT,
  );

  test(
    "--instances starts several, /launch adds one and shows it, /close closes it",
    async () => {
      await withHost(answerByLetter, { args: "--instances 2" }, async ({ session }) => {
        await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        await session.sendText("HOST_A first");
        await session.waitForText("HOST_ANSWER_A", 30_000);

        await session.sendText("/launch");
        const launched = await session.waitForPane((pane) => pane.includes("fx 3/3"), 15_000);
        expect(launched).toContain("Run /help for commands");
        expect(shownAnswers(launched)).toEqual([]);
        await session.waitForComposer(15_000);
        await session.sendText("HOST_D launched");
        await session.waitForReplyAndTurnEnd("HOST_ANSWER_D", 30_000);

        // Closing it leaves the others running; the row above it, fx 2,
        // comes on screen, not the first.
        await session.sendText("/close");
        const after = await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        expect(shownAnswers(after)).toEqual([]);
        await switchAgent(session, "previous");
        const first = await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        expect(shownAnswers(first)).toEqual(["HOST_ANSWER_A"]);
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);

        // A profile that won't load says why and opens nothing.
        await session.sendText("/launch nosuch");
        const refused = await session.waitForPane((pane) => pane.includes("no profile named 'nosuch'"), 15_000);
        expect(refused).toContain("Couldn't start another fx instance: no profile named 'nosuch'. Profiles:");
        expect(refused).not.toContain("ProfileNotFound");
        expect(refused).toContain("fx 2/2");
      });
    },
    TIMEOUT,
  );

  test(
    "a trace lists and counts only its own chat's calls and problems, and a session switch keeps the other chat's",
    async () => {
      // Each instance reads a file and then answers: A's file is missing, so
      // A has a failed tool call; B's read succeeds.
      const readThenAnswer = (body: string): Response => {
        const letter = letterOf(body);
        if (body.includes(`"toolCallId":"read_${letter}"`)) return answerByLetter(body);
        return fakeGatewayToolCall(`read_${letter}`, "read_file", { path: `file_${letter}.txt` });
      };
      const traces = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-traces-")));
      const callIds = (report: TraceReport, type: string) => report.all(type).map((call) => call.call_id);
      const problemIds = (report: TraceReport) =>
        report.problems("tool_call").map((problem) => (problem.call as { call_id: string }).call_id);
      try {
        await withHost(readThenAnswer, { instances: 2, env: { TMPDIR: traces } }, async ({ session, workspace }) => {
          writeFileSync(join(workspace, "file_B.txt"), "B's file\n");
          await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
          await session.sendText("HOST_A read your file");
          await session.waitForReplyAndTurnEnd("HOST_ANSWER_A", 30_000);
          await switchAgent(session, 2);
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("HOST_B read your file");
          await session.waitForReplyAndTurnEnd("HOST_ANSWER_B", 30_000);

          // B's trace holds B's two model calls and its read, and none of A's.
          const traceB = await runTrace(session, traces);
          expect(callIds(traceB, "tool_call")).toEqual(["read_B"]);
          expect(problemIds(traceB)).toEqual([]);
          expect(traceB.all("failed_tool_call")).toEqual([]);
          const turnsB = new Set(traceB.all("network_call").map((call) => call.turn_id).filter((turn) => turn !== undefined));
          expect(traceB.one("tool_calls")).toMatchObject({ retained: 1, session: { calls: 1 }, complete: true });
          expect(traceB.one("network").session).toMatchObject({ errors: 0 });
          expect(traceB.one("current_state")).toMatchObject({ instances: 2 });

          // A new session in B leaves A's evidence as it was.
          await session.sendText("/new");
          await session.waitForPane((pane) => !pane.includes("HOST_ANSWER_B"), 15_000);
          await switchAgent(session, 1);
          await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
          const traceA = await runTrace(session, traces);
          expect(callIds(traceA, "tool_call")).toEqual(["read_A"]);
          expect(problemIds(traceA)).toEqual(["read_A"]);
          expect(callIds(traceA, "failed_tool_call")).toEqual(["read_A"]);
          expect(traceA.one("tool_calls")).toMatchObject({ retained: 1, session: { calls: 1 }, complete: true });
          // The chats ran different turns, and each trace counts only its own.
          const turnsA = new Set(traceA.all("network_call").map((call) => call.turn_id).filter((turn) => turn !== undefined));
          for (const turn of turnsA) expect(turnsB.has(turn)).toBe(false);
          expect(traceA.one("network").session).toMatchObject({ calls: traceA.all("network_call").length });
          expect(traceB.one("network").session).toMatchObject({ calls: traceB.all("network_call").length });
        });
      } finally {
        rmSync(traces, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  // A prompt that holds INST_TOUCH asks to run `touch`; the rest answer by letter.
  function touchOrLetter(body: string): Response {
    if (body.includes("inst_touch_1")) return text("touch_done", "INST_TOUCH_DONE");
    if ((userTexts(body).at(-1) ?? "").includes("INST_TOUCH")) return fakeShellRun("inst_touch_1", "touch inst-touch-marker.txt");
    return answerByLetter(body);
  }

  // The footer once it names the instance's permission mode.
  const MODE_LABEL = /(?:\bask|full access) · /;

  // Asks the instance on screen to run `touch`, and holds that it asked first.
  async function expectCommandAsks(session: TmuxSession, workspace: string) {
    await session.waitForComposer(15_000);
    await session.sendText("INST_TOUCH make the marker");
    const answered = await session.waitForPane((pane) => pane.includes(COMMAND_APPROVAL_PROMPT) || pane.includes("INST_TOUCH_DONE"), 30_000);
    expect(answered).toContain(COMMAND_APPROVAL_PROMPT);
    expect(existsSync(join(workspace, "inst-touch-marker.txt"))).toBe(false);
  }

  test(
    "--ask wins over a full-access --profile for every instance --instances starts, so a command in the second still asks",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-launch-mode-")));
      try {
        writeProfile(home, "wide", { description: "Full access", permission_mode: "full-access" });
        await withHost(touchOrLetter, { args: "--profile wide --ask --instances 2", reuse: { home, workspace } }, async ({ session }) => {
          const first = await session.waitForPane((pane) => pane.includes("fx 1/2") && MODE_LABEL.test(pane), 15_000);
          expect(first).toMatch(/\bask · /);
          await switchAgent(session, 2);
          const second = await session.waitForPane((pane) => pane.includes("fx 2/2") && MODE_LABEL.test(pane), 15_000);
          expect(second).toMatch(/\bask · /);
          await expectCommandAsks(session, workspace);
        });
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a --profile whose tools name a tool fx no longer uses or no tool at all says so when it starts",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-profile-names-")));
      try {
        writeProfile(home, "worker", { description: "Works", tools: ["read_file", "toolbox", "toolbx", "mcp_select_tool"] });
        await withHost(touchOrLetter, { args: "--profile worker", reuse: { home, workspace } }, async ({ session }) => {
          const flat = (pane: string) => pane.replace(/\s+/g, " ");
          const shown = await session.waitForPane((pane) => flat(pane).includes("Profile worker lists toolbx") && flat(pane).includes("Profile worker lists mcp_select_tool"), 15_000);
          expect(flat(shown)).toContain("Profile worker lists toolbx, which is not a tool fx has, so fx ignores it. Did you mean toolbox?");
          expect(flat(shown)).toContain("Profile worker lists mcp_select_tool, a name fx no longer uses; fx reads it as before. Write toolbox to let the agent search skills and tools, open them, and run them, and !skill to keep it from reading skills.");
          expect(flat(shown)).not.toContain("lists read_file");
        });
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a group resumed with --ask comes back in ask, its instances' full-access profile narrowed",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-restore-mode-")));
      try {
        writeProfile(home, "wide", { description: "Full access", permission_mode: "full-access" });
        await withHost(touchOrLetter, { args: "--profile wide --instances 2", remainOnExit: true, reuse: { home, workspace } }, async ({ session }) => {
          await session.sendText("HOST_A first run");
          await session.waitForText("HOST_ANSWER_A", 30_000);
          await switchAgent(session, 2);
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("HOST_B first run");
          await session.waitForText("HOST_ANSWER_B", 30_000);
          await quitWith(session, "/exit");
        });
        const [a, b] = ["A", "B"].map((letter) => sessionHolding(home, `HOST_ANSWER_${letter}`)!);
        expect(hostRecords(home)).toEqual([[a, b]]);

        await withHost(touchOrLetter, { args: `--resume ${a} --ask`, reuse: { home, workspace } }, async ({ session }) => {
          await session.waitForPane((pane) => pane.includes("fx 1/2") && pane.includes("HOST_ANSWER_A"), 30_000);
          await switchAgent(session, 2);
          const second = await session.waitForPane((pane) => pane.includes("fx 2/2") && pane.includes("HOST_ANSWER_B") && MODE_LABEL.test(pane), 15_000);
          expect(second).toMatch(/\bask · /);
          await expectCommandAsks(session, workspace);
        });
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/launch with no profile name under a full-access --profile and --ask starts the launch's own profile in ask, so its command asks",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-unnamed-launch-mode-")));
      try {
        writeProfile(home, "wide", { description: "Full access", permission_mode: "full-access" });
        await withHost(touchOrLetter, { args: "--profile wide --ask", reuse: { home, workspace } }, async ({ session }) => {
          await session.waitForPane((pane) => /\bask · /.test(pane), 15_000);
          await session.sendText("/launch");
          const launched = await session.waitForPane((pane) => pane.includes("fx 2/2") && MODE_LABEL.test(pane), 15_000);
          expect(launched).toMatch(/\bask · /);
          await expectCommandAsks(session, workspace);
        });
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/launch that names the launch profile under a full-access --profile and --ask starts in that profile's own mode",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-named-launch-mode-")));
      try {
        writeProfile(home, "wide", { description: "Full access", permission_mode: "full-access" });
        await withHost(answerByLetter, { args: "--profile wide --ask", reuse: { home, workspace } }, async ({ session }) => {
          await session.waitForPane((pane) => /\bask · /.test(pane), 15_000);
          await session.sendText("/launch wide");
          const launched = await session.waitForPane((pane) => pane.includes("fx 2/2") && MODE_LABEL.test(pane), 15_000);
          expect(launched).toContain("full access · ");
        });
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/launch of another profile later starts in that profile's mode, as before, whatever mode the launch named",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-later-mode-")));
      try {
        writeProfile(home, "wide", { description: "Full access", permission_mode: "full-access" });
        await withHost(answerByLetter, { args: "--ask", reuse: { home, workspace } }, async ({ session }) => {
          await session.waitForPane((pane) => /\bask · /.test(pane), 15_000);
          await session.sendText("/launch wide");
          const launched = await session.waitForPane((pane) => pane.includes("fx 2/2") && MODE_LABEL.test(pane), 15_000);
          expect(launched).toContain("full access · ");
        });
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/close on an instance whose prompt waits behind its running turn says the queued prompt was not sent",
    async () => {
      // The launched instance's turn runs a command that waits until the test ends, so the next prompt waits
      // behind the turn in its worker, as a prompt sent while a tool runs does.
      await withHost(holdBOnCommand, { env: { FX_PERMISSION_MODE: "full-access", FX_TEST_STEER_YIELD_GRACE_MS: "600000" } }, async ({ session, workspace }) => {
        await session.sendText("/launch");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        await sendBAndWaitForItsCommand(session, workspace);
        session.sendLiteralImmediate("HOST_C behind the turn");
        session.sendKeysImmediate(["Enter"]);
        await session.waitForPane(
          (pane) => pane.split("\n").some((line) => line.includes("HOST_C behind the turn") && line.trimStart().startsWith("┋")),
          15_000,
        );

        await session.sendText("/close");
        await session.waitForPane((pane) => !pane.includes("fx 2/2") && pane.includes("1 queued prompt was not sent."), 15_000);
        const scrollback = await session.captureFullScrollback();
        expect(scrollback.split("1 queued prompt was not sent.").length - 1).toBe(1);
        // A closed instance's prompts are not promised back.
        expect(scrollback).not.toContain("comes back when you reopen");
        expect(scrollback).not.toContain("had not started");
      });
    },
    TIMEOUT,
  );

  for (const [timing, name] of [
    ["burst", "a second /close right after the first ends fx and still shows the first close's notice, once"],
    ["shown", "a second /close after the first close's notice shows ends fx without showing that notice again"],
    ["switched", "/close then /launch in one burst leaves the first close's notice owed, and /quit shows it once"],
  ] as const) {
    test(
      name,
      async () => {
        // The first /close closes the launched instance and owes the notice for its queued prompt. The second closes
        // the last instance and ends fx. Right after the first, fx ends before a frame paints that notice, so the
        // exit writes it among its last words; once a frame showed it, the exit does not write it again (RULES D9).
        await withHost(holdBOnCommand, { env: { FX_PERMISSION_MODE: "full-access", FX_TEST_STEER_YIELD_GRACE_MS: "600000" }, remainOnExit: true }, async ({ session, workspace }) => {
          await session.sendText("/launch");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await sendBAndWaitForItsCommand(session, workspace);
          session.sendLiteralImmediate("HOST_C behind the turn");
          session.sendKeysImmediate(["Enter"]);
          await session.waitForPane(
            (pane) => pane.split("\n").some((line) => line.includes("HOST_C behind the turn") && line.trimStart().startsWith("┋")),
            15_000,
          );

          session.sendLiteralImmediate("/close");
          session.sendKeysImmediate(["Enter"]);
          if (timing === "shown") {
            await session.waitForPane((pane) => !pane.includes("fx 2/2") && pane.includes("1 queued prompt was not sent."), 15_000);
          }
          if (timing === "switched") {
            // A new instance takes the screen before a frame paints main's transcript, which holds the notice.
            session.sendLiteralImmediate("/launch");
            session.sendKeysImmediate(["Enter"]);
            await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
            await session.waitForComposer(15_000);
            await session.sendText("/quit");
          } else {
            session.sendLiteralImmediate("/close");
            session.sendKeysImmediate(["Enter"]);
          }
          expect(await waitForCondition(() => session.paneStatus().dead, 15_000)).toBe(true);
          expect(session.paneStatus().status).toBe(0);
          const printed = (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
          expect(printed.split("1 queued prompt was not sent.").length - 1).toBe(1);
        });
      },
      TIMEOUT,
    );
  }

  test(
    "a notice written on an instance that closes before a frame shows it is written once when /quit ends fx",
    async () => {
      // On the launched instance, /theme writes its notice into that instance's transcript, which the person is
      // looking at, and /close in the same burst closes the instance before a frame shows it. A session keeps no such
      // notice, so the exit writes it, once, before the resume line (RULES D9).
      await withHost(answerByLetter, { remainOnExit: true }, async ({ session }) => {
        await session.sendText("/launch");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("HOST_B one turn");
        await session.waitForPane((pane) => pane.includes("HOST_ANSWER_B"), 15_000);
        await session.waitForComposer(15_000);

        // One tmux command, so fx reads both commands before a frame can paint the notice on the instance.
        session.sendKeysImmediate(["/theme ZZCLOSED", "Enter", "/close", "Enter"]);
        await session.waitForPane((pane) => !pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        expect(await session.captureFullScrollback()).not.toContain("No theme named ZZCLOSED");
        await session.sendText("/quit");
        expect(await waitForCondition(() => session.paneStatus().dead, 15_000)).toBe(true);
        expect(session.paneStatus().status).toBe(0);
        const printed = (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
        expect(printed.split("No theme named ZZCLOSED").length - 1).toBe(1);
      });
    },
    TIMEOUT,
  );

  for (const stopped of [false, true] as const) {
    test(
      stopped
        ? "a hidden subagent's error is not written again when /quit ends fx after the card stops it"
        : "a hidden subagent's error is not written again when /quit ends fx after Esc ends its wait",
      async () => {
        // The provider refuses alpha's request while main is on screen: the error goes to alpha's own transcript, and
        // a card on main's screen names it. The person never opens alpha's screen, so the exit owes that notice to no
        // one, whether Esc on the card ended alpha's wait or the card stopped alpha, and its last words must not write
        // it (RULES REL1). The card holds what the person types, so it goes before `/quit`.
        const marker = "HIDDEN_SUBAGENT_ERROR_5783";
        const respond = (body: string): Response => {
          const texts = userTexts(body);
          if (!texts.some((value) => value.includes("OWED_MAIN"))) {
            return new Response(JSON.stringify({ error: { type: "invalid_request_error", message: marker } }), {
              status: 400,
              headers: { "content-type": "application/json" },
            });
          }
          if (!body.includes("start_alpha")) return call("start_alpha", "subagent", { request: { action: "message", agent: "alpha", message: "ALPHA_TASK" } });
          // Main's later turns, such as alpha's message about its refused request, start nothing more.
          return answered(body) ? text("main_done", "OWED_MAIN_DONE") : text("main_later", "OWED_MAIN_LATER");
        };
        await withHost(respond, { remainOnExit: true }, async ({ session }) => {
          await session.sendText("OWED_MAIN start alpha");
          await session.waitForText("OWED_MAIN_DONE", 30_000);
          const card = await session.waitForPane(
            (pane) =>
              pane.includes("The provider rejected this request. What should fx do?") &&
              pane.includes("Stop alpha"),
            30_000,
          );
          if (stopped) {
            const row = card.split("\n").find((line) => line.includes("Stop alpha"));
            const digit = row ? /([1-9])/.exec(row)?.[1] : undefined;
            if (digit === undefined) throw new Error(`no Stop alpha choice in:\n${card}`);
            await session.sendKeys(digit);
            await session.waitForPane((pane) => pane.includes("alpha was cancelled"), 15_000);
          } else {
            await session.sendKeys("Escape");
          }
          await session.waitForPane((pane) => !pane.includes("Stop alpha"), 15_000);
          await session.waitForComposer(15_000);
          const shown = (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
          const printed = await quitWith(session, "/quit");
          expect(session.paneStatus().status).toBe(0);
          expect(printed).toContain("Resume this session with:");
          expect(printed.split(marker).length).toBe(shown.split(marker).length);
        });
      },
      TIMEOUT,
    );
  }

  for (const command of ["/close", "/new"] as const) {
    test(
      `${command} stops every subagent's worker before it waits for the first one's command, so a later subagent's queued prompt is never sent`,
      async () => {
        // Two subagents: alpha's command ignores SIGTERM, so stopping its commands waits until the stop kills it;
        // beta has a prompt queued behind its own command. The test lets beta's command end once alpha got
        // SIGTERM, which is when the stop waits for alpha. A worker the stop has not reached by then starts beta's
        // queued prompt (RULES D9). Alpha's command would run for 30 s, so it still runs when the command is typed on a
        // slow runner.
        const markers = mkdtempSync(join(tmpdir(), "fx-host-stop-set-"));
        const alphaStarted = join(markers, "alpha-started");
        const alphaTerm = join(markers, "alpha-term");
        const betaStarted = join(markers, "beta-started");
        const betaRelease = join(markers, "beta-release");
        let queuedSent = false;
        const respond = (body: string) => {
          const letter = letterOf(body);
          if (letter === "Q") {
            queuedSent = true;
            return answerByLetter(body);
          }
          if (letter === "S") {
            if (body.includes("hold_s")) return answerByLetter(body);
            // It counts its own rounds: a SIGTERM that killed a `date` it ran would end the loop, and the command.
            return shellRun("hold_s", `: > ${JSON.stringify(alphaStarted)}; trap ': > ${alphaTerm}' TERM; i=0; while [ $i -lt 600 ]; do sleep 0.05; i=$((i + 1)); done`);
          }
          if (letter === "T") {
            if (body.includes("wait_t")) return answerByLetter(body);
            return shellRun("wait_t", `: > ${JSON.stringify(betaStarted)}; while [ ! -f ${JSON.stringify(betaRelease)} ]; do sleep 0.02; done`);
          }
          if (letter === "B") {
            if (body.includes("start_beta")) return answerByLetter(body);
            if (body.includes("start_alpha")) return call("start_beta", "subagent", { request: { action: "message", agent: "beta", message: "HOST_T beta waits" } });
            return call("start_alpha", "subagent", { request: { action: "message", agent: "alpha", message: "HOST_S alpha holds the stop" } });
          }
          return answerByLetter(body);
        };
        try {
          await withHost(respond, { env: { FX_PERMISSION_MODE: "full-access", FX_TEST_STEER_YIELD_GRACE_MS: "600000" } }, async ({ session }) => {
            const root = command === "/close" ? "fx 2" : "main";
            if (command === "/close") {
              await session.sendText("/launch");
              await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
              await session.waitForComposer(15_000);
            }
            await session.sendText("HOST_B start two subagents");
            await session.waitForText("HOST_ANSWER_B", 30_000);
            expect(await waitForCondition(() => existsSync(alphaStarted) && existsSync(betaStarted), 30_000)).toBe(true);

            await showNamedAgent(session, "beta");
            await session.waitForComposer(15_000);
            session.sendLiteralImmediate("HOST_Q queued on beta");
            session.sendKeysImmediate(["Enter"]);
            await session.waitForPane(
              (pane) => pane.split("\n").some((line) => line.includes("HOST_Q queued on beta") && line.trimStart().startsWith("┋")),
              15_000,
            );
            await showNamedAgent(session, root);
            await session.waitForComposer(15_000);

            await session.sendText(command);
            expect(await waitForCondition(() => existsSync(alphaTerm), 30_000)).toBe(true);
            writeFileSync(betaRelease, "go");
            const notice = command === "/close" ? "1 queued prompt was not sent." : "1 queued subagent prompt was not sent.";
            await session.waitForPane((pane) => !pane.includes("fx 2/2") && pane.includes(notice), 30_000);
            const scrollback = await session.captureFullScrollback();
            expect(scrollback.split(notice).length - 1).toBe(1);
            expect(queuedSent).toBe(false);
          });
        } finally {
          rmSync(markers, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  for (const command of ["/close", "/new"] as const) {
    test(
      `${command} names, once, the steer a stopped subagent's request carried with no answer`,
      async () => {
        // The person steers beta on its own screen while its command runs. When the command ends, beta's next
        // request carries the steer, and the gateway reads it but never answers. The command then stops beta, so the
        // provider may or may not have the steer: the notice names it once with that doubt, and the exit does not
        // name it again (RULES D9).
        const markers = mkdtempSync(join(tmpdir(), "fx-host-stranded-steer-"));
        const betaStarted = join(markers, "beta-started");
        const betaRelease = join(markers, "beta-release");
        const tracePath = join(markers, "trace.log");
        const traced = (event: string) => existsSync(tracePath) && readFileSync(tracePath, "utf8").includes(`event=${event}`);
        const steerHeld = held();
        let steerRequests = 0;
        const respond = async (body: string): Promise<Response> => {
          const letter = letterOf(body);
          if (letter === "D") {
            steerRequests += 1;
            await steerHeld.promise;
            return answerByLetter(body);
          }
          if (letter === "T") {
            if (body.includes("wait_t")) return answerByLetter(body);
            return shellRun("wait_t", `: > ${JSON.stringify(betaStarted)}; while [ ! -f ${JSON.stringify(betaRelease)} ]; do sleep 0.02; done`);
          }
          if (letter === "B") {
            if (body.includes("start_beta")) return answerByLetter(body);
            return call("start_beta", "subagent", { request: { action: "message", agent: "beta", message: "HOST_T beta waits" } });
          }
          return answerByLetter(body);
        };
        const notice = "1 subagent prompt may not have reached the model.";
        try {
          await withHost(
            respond,
            {
              env: { FX_PERMISSION_MODE: "full-access", FX_TEST_STEER_YIELD_GRACE_MS: "600000", FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "worker" },
              remainOnExit: true,
            },
            async ({ session }) => {
              const root = command === "/close" ? "fx 2" : "main";
              if (command === "/close") {
                await session.sendText("/launch");
                await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
                await session.waitForComposer(15_000);
              }
              await session.sendText("HOST_B start beta");
              await session.waitForText("HOST_ANSWER_B", 30_000);
              expect(await waitForCondition(() => existsSync(betaStarted), 30_000)).toBe(true);

              await showNamedAgent(session, "beta");
              await session.waitForComposer(15_000);
              await session.sendText("HOST_D steer on beta");
              await session.waitForPane(
                (pane) => pane.split("\n").some((line) => line.includes("HOST_D steer on beta") && line.trimStart().startsWith("┋")),
                15_000,
              );
              writeFileSync(betaRelease, "go");
              // Beta's next request carries the steer, and the gateway holds it with no response byte.
              expect(await waitForCondition(() => steerRequests === 1 && traced("prompt_steering_consumed"), 30_000)).toBe(true);
              await showNamedAgent(session, root);
              await session.waitForComposer(15_000);

              await session.sendText(command);
              await session.waitForPane((pane) => pane.includes(notice), 30_000);
              const printed = await quitWith(session, "/quit");
              expect(session.paneStatus().status).toBe(0);
              expect(printed.split(notice).length - 1).toBe(1);
              expect(printed).not.toContain("queued subagent prompt was not sent");
              expect(steerRequests).toBe(1);
            },
          );
        } finally {
          rmSync(markers, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  for (const command of ["/new", "/clear", "/reset"] as const) {
    test(
      `${command} holds every subagent's next turn while it waits for main's own command, so a subagent's queued prompt is never sent`,
      async () => {
        // Main runs a command that ignores SIGTERM, so the switch waits for main's turn until it kills the command.
        // Beta has a prompt queued behind its own command, which the test ends once main got SIGTERM: beta's turn
        // then goes on in that wait, and a subagent the switch has not held starts its queued prompt (RULES D9). Main's
        // command would run for 30 s, so it still runs when the command is typed on a slow runner. Beta then calls
        // `wait`, which must say the held message starts its next turn and must not hand it over.
        const markers = mkdtempSync(join(tmpdir(), "fx-host-switch-wait-"));
        const mainStarted = join(markers, "main-started");
        const mainTerm = join(markers, "main-term");
        const betaStarted = join(markers, "beta-started");
        const betaRelease = join(markers, "beta-release");
        let queuedSent = false;
        let waitResult: string | undefined;
        const respond = (body: string) => {
          const letter = letterOf(body);
          if (letter === "Q") {
            queuedSent = true;
            return answerByLetter(body);
          }
          if (letter === "T") {
            if (body.includes("beta_wait")) {
              // Only the wait's own result, the request's last message: the tool descriptions hold the same words.
              const request = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
              const last = request.prompt?.at(-1);
              if (last?.role === "tool" && JSON.stringify(last.content).includes("beta_wait")) waitResult ??= JSON.stringify(last.content);
              return answerByLetter(body);
            }
            if (body.includes("wait_t")) {
              return call("beta_wait", "subagent", { request: { action: "wait" } });
            }
            // Emit wait_t first and beta_wait on the next step so wait_t finishes before `wait` runs
            // (deferred shell(run) would otherwise start wait_t and run `wait` before the switch hold).
            return fakeGatewaySse([
              {
                type: "tool-call",
                toolCallId: "wait_t",
                toolName: "shell",
                input: {
                  request: {
                    action: "run",
                    yield_time_ms: 30_000,
                    timeout_ms: 600_000,
                    command: `: > ${JSON.stringify(betaStarted)}; while [ ! -f ${JSON.stringify(betaRelease)} ]; do sleep 0.02; done`,
                  },
                },
              },
              { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
            ]);
          }
          if (letter === "B") {
            if (body.includes("hold_main")) return answerByLetter(body);
            if (body.includes("start_beta")) {
              // It counts its own rounds: a SIGTERM that killed a `date` it ran would end the loop, and the command.
              return shellRun("hold_main", `: > ${JSON.stringify(mainStarted)}; trap ': > ${mainTerm}' TERM; i=0; while [ $i -lt 600 ]; do sleep 0.05; i=$((i + 1)); done`);
            }
            return call("start_beta", "subagent", { request: { action: "message", agent: "beta", message: "HOST_T beta waits" } });
          }
          return answerByLetter(body);
        };
        try {
          await withHost(respond, { env: { FX_PERMISSION_MODE: "full-access", FX_TEST_STEER_YIELD_GRACE_MS: "600000" } }, async ({ session }) => {
            await session.sendText("HOST_B start beta, then hold");
            expect(await waitForCondition(() => existsSync(mainStarted) && existsSync(betaStarted), 30_000)).toBe(true);

            await showNamedAgent(session, "beta");
            await session.waitForComposer(15_000);
            session.sendLiteralImmediate("HOST_Q queued on beta");
            session.sendKeysImmediate(["Enter"]);
            await session.waitForPane(
              (pane) => pane.split("\n").some((line) => line.includes("HOST_Q queued on beta") && line.trimStart().startsWith("┋")),
              15_000,
            );
            await showNamedAgent(session, "main");
            await session.waitForComposer(15_000);

            // `/resume` and `/fork` wait until main's turn ends, so only the commands that cancel it reach the switch now.
            await session.sendText(command);
            expect(await waitForCondition(() => existsSync(mainTerm), 30_000)).toBe(true);
            writeFileSync(betaRelease, "go");
            const notice = "1 queued subagent prompt was not sent.";
            await session.waitForPane((pane) => pane.includes(notice), 30_000);
            const scrollback = await session.captureFullScrollback();
            expect(scrollback.split(notice).length - 1).toBe(1);
            expect(queuedSent).toBe(false);
            // Beta's wait ran in the switch's hold: the request after it carries its result, which names the held
            // message as one for the next turn and does not hold its text.
            expect(waitResult).toBeDefined();
            expect(waitResult!).toContain("starts your next turn");
            expect(waitResult!).not.toContain("HOST_Q queued on beta");
          });
        } finally {
          rmSync(markers, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  test(
    "/close on an instance with a running subagent stops the instance's worker before it waits for the subagent, so its queued prompt is never sent",
    async () => {
      // The subagent's command ignores SIGTERM, so the close waits for its thread for a while. The instance's own
      // command ends just after /close begins, and its turn would then go on to the queued prompt unless the close
      // stopped the instance's worker first (RULES D9).
      const markers = mkdtempSync(join(tmpdir(), "fx-host-close-race-"));
      const marker = join(markers, "release");
      let instanceWaits = false;
      let subagentHolds = false;
      let queuedSent = false;
      const respond = (body: string) => {
        const letter = letterOf(body);
        if (letter === "C") {
          queuedSent = true;
          return answerByLetter(body);
        }
        if (letter === "S") {
          if (body.includes("hold_s")) return answerByLetter(body);
          subagentHolds = true;
          return shellRun("hold_s", "trap '' TERM; sleep 3");
        }
        if (letter === "B") {
          if (body.includes("wait_b")) return answerByLetter(body);
          if (body.includes("sub_b")) {
            instanceWaits = true;
            return shellRun("wait_b", `while [ ! -f ${JSON.stringify(marker)} ]; do sleep 0.1; done`);
          }
          return call("sub_b", "subagent", { request: { action: "message", agent: "helper", message: "HOST_S hold the close" } });
        }
        return answerByLetter(body);
      };
      try {
        await withHost(respond, { env: { FX_PERMISSION_MODE: "full-access" } }, async ({ session }) => {
          await session.sendText("/launch");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("HOST_B start the subagent");
          expect(await waitForCondition(() => instanceWaits && subagentHolds, 15_000)).toBe(true);
          session.sendLiteralImmediate("HOST_C behind the turn");
          session.sendKeysImmediate(["Enter"]);
          await session.waitForPane(
            (pane) => pane.split("\n").some((line) => line.includes("HOST_C behind the turn") && line.trimStart().startsWith("┋")),
            15_000,
          );

          await session.sendText("/close");
          writeFileSync(marker, "go");
          await session.waitForPane((pane) => !pane.includes("fx 2/2") && pane.includes("1 queued prompt was not sent."), 20_000);
          const scrollback = await session.captureFullScrollback();
          expect(scrollback.split("1 queued prompt was not sent.").length - 1).toBe(1);
          expect(queuedSent).toBe(false);
        });
      } finally {
        rmSync(markers, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/close on an instance of an unsaved session still says its queued prompt was not sent",
    async () => {
      const home = createIsolatedTestHome();
      const fxHome = join(home, "profile");
      mkdirSync(fxHome, { mode: 0o700 });
      writeFileSync(join(fxHome, "settings.json"), JSON.stringify({ sandbox: "none" }));
      // A regular file where the sessions folder goes: fx starts, but keeps no session, so no queued prompt has a
      // record in a session log.
      writeFileSync(join(fxHome, "sessions"), "not a folder");
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-unsaved-close-")));
      try {
        const env = { FX_HOME: fxHome, FX_PERMISSION_MODE: "full-access", FX_TEST_STEER_YIELD_GRACE_MS: "600000" };
        await withHost(holdBOnCommand, { env, reuse: { home, workspace } }, async ({ session }) => {
          await session.waitForText("Sessions are not saved", 30_000);
          await session.sendText("/launch");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await sendBAndWaitForItsCommand(session, workspace);
          session.sendLiteralImmediate("HOST_C unsaved queued");
          session.sendKeysImmediate(["Enter"]);
          await session.waitForPane(
            (pane) => pane.split("\n").some((line) => line.includes("HOST_C unsaved queued") && line.trimStart().startsWith("┋")),
            15_000,
          );

          await session.sendText("/close");
          await session.waitForPane((pane) => !pane.includes("fx 2/2") && pane.includes("1 queued prompt was not sent."), 15_000);
          const scrollback = await session.captureFullScrollback();
          expect(scrollback.split("1 queued prompt was not sent.").length - 1).toBe(1);
          expect(scrollback).not.toContain("comes back when you reopen");
        });
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  // The exit's last words for an unsaved session whose launched instance holds a queued prompt behind its running
  // turn. No session log keeps that prompt, so the exit says it was not sent and cannot come back, once (RULES D9).
  const UNSAVED_QUEUED_EXIT_LINE = "1 queued prompt was not sent. It was not saved, so it cannot come back.";

  async function withUnsavedQueuedInstance(env: Record<string, string>, run: (host: Host) => Promise<void>): Promise<void> {
    const home = createIsolatedTestHome();
    const fxHome = join(home, "profile");
    mkdirSync(fxHome, { mode: 0o700 });
    writeFileSync(join(fxHome, "settings.json"), JSON.stringify({ sandbox: "none" }));
    // A regular file where the sessions folder goes: fx starts, but keeps no session.
    writeFileSync(join(fxHome, "sessions"), "not a folder");
    const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-unsaved-exit-")));
    try {
      await withHost(
        holdBOnCommand,
        {
          env: { FX_HOME: fxHome, FX_PERMISSION_MODE: "full-access", FX_TEST_STEER_YIELD_GRACE_MS: "600000", ...env },
          reuse: { home, workspace },
          remainOnExit: true,
        },
        async (host) => {
          const { session } = host;
          await session.waitForText("Sessions are not saved", 30_000);
          await session.sendText("/launch");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await sendBAndWaitForItsCommand(session, workspace);
          session.sendLiteralImmediate("HOST_C unsaved queued");
          session.sendKeysImmediate(["Enter"]);
          await session.waitForPane(
            (pane) => pane.split("\n").some((line) => line.includes("HOST_C unsaved queued") && line.trimStart().startsWith("┋")),
            15_000,
          );
          await run(host);
        },
      );
    } finally {
      cleanupIsolatedTestHome(home);
      rmSync(workspace, { recursive: true, force: true });
    }
  }

  async function exitWords(session: TmuxSession): Promise<string> {
    return (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
  }

  test(
    "/quit says a launched instance's queued prompt that its unsaved session could not keep was not sent",
    async () => {
      await withUnsavedQueuedInstance({}, async ({ session }) => {
        await session.sendText("/quit");
        expect(await waitForCondition(() => session.paneStatus().dead, 15_000)).toBe(true);
        expect(session.paneStatus().status).toBe(0);
        const printed = await exitWords(session);
        expect(printed.split(UNSAVED_QUEUED_EXIT_LINE).length - 1).toBe(1);
        expect(printed).not.toContain("had not started");
        expect(printed).not.toContain("Resume this session with");
      });
    },
    TIMEOUT,
  );

  for (const cut of ["deadline", "SIGINT", "SIGTERM"] as const) {
    test(
      `a ${cut} cut of the exit still says a launched instance's queued prompt that no session kept was not sent`,
      async () => {
        // The exit holds while it gives the terminal back. A signal cuts it there, as a third Ctrl+C sends SIGINT
        // once the terminal is back; with no signal, the closer cuts it at its deadline. The cut writes the line the
        // exit kept when it began (RULES D9).
        const markers = mkdtempSync(join(tmpdir(), "fx-host-exit-cut-"));
        const heldPath = join(markers, "shutdown.held");
        const releasePath = join(markers, "shutdown.release");
        try {
          await withUnsavedQueuedInstance(
            { FX_TEST_SHUTDOWN_RELEASE_HELD: heldPath, FX_TEST_SHUTDOWN_RELEASE_RELEASE: releasePath },
            async ({ session }) => {
              const fxPid = session.processPid();
              await session.sendText("/quit");
              expect(await waitForCondition(() => existsSync(heldPath), 15_000)).toBe(true);
              if (cut !== "deadline") signalProcess(fxPid, cut);
              expect(await waitForCondition(() => session.paneStatus().dead, 15_000)).toBe(true);
              expect(session.paneStatus().status).toBe(cut === "SIGTERM" ? 143 : cut === "SIGINT" ? 130 : 0);
              const printed = await exitWords(session);
              expect(printed.split(UNSAVED_QUEUED_EXIT_LINE).length - 1).toBe(1);
              expect(printed).not.toContain("had not started");
            },
          );
        } finally {
          writeFileSync(releasePath, "go");
          rmSync(markers, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  test(
    "a launched instance takes its own copy of the provider order, so closing it leaves the first one's",
    async () => {
      const order = ["openai", "anthropic"];
      let exit: { dead: boolean; status: number | null } = { dead: false, status: null };
      const bodies = await withHost(answerByLetter, { settings: { provider_order: order }, remainOnExit: true }, async ({ session }) => {
        await session.sendText("/launch");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("HOST_B launched");
        await session.waitForReplyAndTurnEnd("HOST_ANSWER_B", 30_000);
        // The close frees the launched instance's worker, with its list.
        await session.sendText("/close");
        await session.waitForPane((pane) => !pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("HOST_C after the close");
        await session.waitForReplyAndTurnEnd("HOST_ANSWER_C", 30_000);
        await quitWith(session, "/quit");
        exit = session.paneStatus();
      });
      expect(exit).toEqual({ dead: true, status: 0 });
      expect(bodies.map(letterOf)).toEqual(["B", "C"]);
      for (const body of bodies) expect(JSON.parse(body).providerOptions?.gateway?.order).toEqual(order);
    },
    TIMEOUT,
  );

  test(
    "[dev-experiment:workspace_capture] an instance /launch adds records the repository at its turn's start and end with experimental.workspace_capture",
    async () => {
      await withHost(answerByLetter, { settings: { experimental: { workspace_capture: true } } }, async ({ home, workspace, session }) => {
        const git = (...args: string[]) => {
          // The test's own home and no system config, so the developer's
          // git config, such as commit signing, never reaches the fixture.
          const result = Bun.spawnSync(["git", "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", ...args], {
            cwd: workspace,
            env: { HOME: home, GIT_CONFIG_NOSYSTEM: "1", PATH: process.env.PATH ?? "/usr/bin:/bin" },
          });
          if (result.exitCode !== 0) throw new Error(`git ${args.join(" ")}: ${result.stderr.toString()}`);
          return result.stdout.toString().trim();
        };
        git("init", "-q", "-b", "main");
        writeFileSync(join(workspace, "a.txt"), "one\n");
        git("add", "a.txt");
        git("commit", "-q", "-m", "first");
        writeFileSync(join(workspace, "a.txt"), "two\n");
        const head = git("rev-parse", "HEAD");

        await session.sendText("/launch");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("HOST_D launched");
        await session.waitForText("HOST_ANSWER_D", 30_000);

        // Only the launched instance was prompted, so its session is the
        // one saved; its turn commits after the answer shows.
        const sessions = join(home, ".fx", "sessions", "v2");
        const captures = async () => {
          for (let attempt = 0; attempt < 100; attempt += 1) {
            const ids = existsSync(sessions) ? readdirSync(sessions).filter((name) => existsSync(join(sessions, name, "log.jsonl"))) : [];
            if (ids.length === 1) {
              const records = parseCompleteJsonlLines<{ kind?: string; type?: string; data: unknown }>(
                readFileSync(join(sessions, ids[0]!, "log.jsonl"), "utf8"),
              )
                .filter((line) => line.kind === "item" && line.type === "workspace_capture")
                .map((line) => (typeof line.data === "string" ? JSON.parse(line.data) : line.data));
              if (records.length === 2) return records;
            }
            await Bun.sleep(100);
          }
          throw new Error("the launched instance's captures never landed");
        };
        const records = await captures();
        expect(records.map((record) => [record.phase, record.status, record.head])).toEqual([
          ["start", "complete", head],
          ["end", "complete", head],
        ]);
      });
    },
    TIMEOUT,
  );

  test(
    "/launch lists the profiles it can start, and Enter on one launches it",
    async () => {
      await withHost(answerByLetter, {}, async ({ home, session }) => {
        // Saved after fx started: the list reads the profiles when it opens.
        writeProfile(home, "reviewer", { description: "Reviews code for bugs", model: "anthropic/claude-opus-4-7", effort: "high", tools: ["*"] });
        writeProfile(home, "installer", { description: "Installs skills", tools: ["install_skill"] });
        await session.sendLiteral("/launch ");
        // Each row shows the model and effort the instance would start with, as the agent list does, not its
        // description. FX_MODEL wins over the profile's model, as it does at launch; the effort stays the profile's.
        const listed = await session.waitForPane((pane) => /reviewer\s+gpt-5\s+high/.test(pane), 15_000);
        expect(listed).not.toContain("Reviews code for bugs");
        expect(listed).toMatch(/^\s*main\b/m);
        expect(listed).toMatch(/installer\s+gpt-5\s+default\s+custom/);
        expect(listed).not.toContain("read-only");
        await session.sendLiteral("rev");
        await session.waitForPane((pane) => /reviewer\s+gpt-5\s+high/.test(pane) && !/^\s*main\b/m.test(pane), 10_000);
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        // The agent list names each instance's profile, and opens on the
        // launched one, which is on screen.
        await session.sendKeys("C-x");
        const list = await session.waitForText(LIST_HINT, 10_000);
        expect(list).toMatch(/^ {2}fx 2 {2,}.* {2,}reviewer(?: {2,}|$)/m);
        expect(agentRows(await session.capturePaneEscapes()).find((row) => row.selected)?.name).toBe("fx 2");
      });
    },
    TIMEOUT,
  );

  test(
    "Delete, then Delete again, in the agent list closes an instance, but never the last one",
    async () => {
      await withHost(answerByLetter, { instances: 2 }, async ({ session }) => {
        await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        await session.sendText("HOST_A first");
        await session.waitForReplyAndTurnEnd("HOST_ANSWER_A", 30_000);

        // Down shows fx 2, which has no conversation yet.
        await session.sendKeys("C-x");
        await session.waitForText(LIST_HINT, 10_000);
        await session.sendKeys("Down");
        await waitForSelected(session, "fx 2");
        expect(await waitForAnswers(session, [])).toContain("delete close");
        await session.sendKeys("BSpace");
        await session.waitForText("press delete again to close this instance", 10_000);
        await session.sendKeys("BSpace");
        // fx 2 closes, and the row above it, the first, comes back on screen.
        // The list stays open on it, and Delete no longer offers to close it:
        // that would end fx.
        const closed = await session.waitForPane((pane) => !/\bfx 2\b/.test(pane) && pane.includes("esc back"), 15_000);
        expect(shownAnswers(await waitForAnswers(session, ["HOST_ANSWER_A"]))).toEqual(["HOST_ANSWER_A"]);
        expect(closed).not.toContain("delete close");
        await session.sendKeys("BSpace");
        await session.sendKeys("BSpace");
        // Keys are handled in order, so the list closing shows both Deletes ran.
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes("esc back"), 10_000);
        await session.sendText("HOST_B still here");
        await session.waitForText("HOST_ANSWER_B", 30_000);
      });
    },
    TIMEOUT,
  );

  test(
    "Delete, then Delete again, on the first instance's row closes it, and the next one takes over",
    async () => {
      await withHost(answerByLetter, { instances: 2 }, async ({ session }) => {
        await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        await session.sendText("HOST_A first");
        await session.waitForReplyAndTurnEnd("HOST_ANSWER_A", 30_000);

        // The list opens on the first instance, the one on screen.
        await session.sendKeys("C-x");
        await session.waitForText("delete close", 10_000);
        await session.sendKeys("BSpace");
        await session.waitForText("press delete again to close this instance", 10_000);
        await session.sendKeys("BSpace");
        const closed = await session.waitForPane((pane) => shownAnswers(pane).length === 0 && pane.includes("esc back"), 15_000);
        expect(closed).not.toContain("delete close");
        // The instance left is the one the list goes back to: its row is
        // selected and, as the only instance open, named main.
        expect(agentRows(await session.capturePaneEscapes())).toEqual([{ name: "main", selected: true }]);
        // Esc keeps the instance that took over, not the closed one the list opened on.
        await session.sendKeys("Escape");
        const after = await session.waitForPane((pane) => !pane.includes("esc back"), 10_000);
        expect(shownAnswers(after)).toEqual([]);
        await session.sendText("HOST_B second");
        await session.waitForText("HOST_ANSWER_B", 30_000);
      });
    },
    TIMEOUT,
  );

  test(
    "/new on a later instance starts its own fresh session and leaves the others",
    async () => {
      const bodies = await withHost(answerByLetter, { instances: 2 }, async ({ session }) => {
        await session.sendText("HOST_A first");
        await session.waitForText("HOST_ANSWER_A", 30_000);
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("HOST_B before new");
        await session.waitForReplyAndTurnEnd("HOST_ANSWER_B", 30_000);

        // A session command runs on any instance, as on the first.
        await session.sendText("/new");
        await session.waitForPane((pane) => !pane.includes("HOST_ANSWER_B") && pane.includes("fx 2/2"), 15_000);
        expect(await session.capturePane()).not.toContain("works on main's screen");
        await session.waitForComposer(15_000);
        await session.sendText("HOST_C after new");
        await session.waitForText("HOST_ANSWER_C", 30_000);

        await switchAgent(session, "previous");
        const first = await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        expect(shownAnswers(first)).toEqual(["HOST_ANSWER_A"]);
      });
      // The turn after /new starts a new conversation: it carries only itself.
      const after = bodies.find((body) => letterOf(body) === "C")!;
      expect(userTexts(after).join("\n")).not.toContain("HOST_B");
    },
    TIMEOUT,
  );

  test(
    "an instance keeps working while another one is on screen",
    async () => {
      const slowGate = held();
      const order: string[] = [];
      await withHost(async (body) => {
        const letter = letterOf(body);
        order.push(`request ${letter}`);
        if (letter === "A") {
          await slowGate.promise;
          order.push("answer A");
        }
        return answerByLetter(body);
      }, { instances: 2 }, async ({ session }) => {
        await session.sendText("HOST_A slow");
        // Switch while the first instance's answer is still outstanding.
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("HOST_B fast");
        await session.waitForText("HOST_ANSWER_B", 30_000);
        order.push("B shown");
        slowGate.release();
        await switchAgent(session, "previous");
        const first = await session.waitForPane((pane) => pane.includes("HOST_ANSWER_A"), 30_000);
        expect(shownAnswers(first)).toEqual(["HOST_ANSWER_A"]);
      });
      // The second instance was answered while the first still waited.
      expect(order.indexOf("B shown")).toBeLessThan(order.indexOf("answer A"));
    },
    TIMEOUT,
  );

  test(
    "each instance keeps its own permission mode",
    async () => {
      await withHost(runThenAnswer, { instances: 2, env: { FX_PERMISSION_MODE: "ask" } }, async ({ workspace, session }) => {
        // Full access on the second instance only.
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("/permissions full-access");
        await session.waitForText("mode set to full access", 15_000);
        expect(await runTurn(session, 1, "touch second-ran")).toBe("done");
        expect(existsSync(join(workspace, "second-ran"))).toBe(true);

        // The first is still in ask: the same kind of command asks first.
        await switchAgent(session, "previous");
        await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        expect(await runTurn(session, 2, "touch first-ran")).toBe("asked");
        expect(existsSync(join(workspace, "first-ran"))).toBe(false);
        await approve(session, 2, "1");
        expect(existsSync(join(workspace, "first-ran"))).toBe(true);
      });
    },
    TIMEOUT,
  );

  test(
    "an always approval belongs to its own instance and outlives another's /new",
    async () => {
      await withHost(runThenAnswer, { instances: 2, env: { FX_PERMISSION_MODE: "ask" } }, async ({ workspace, session }) => {
        const marker = join(workspace, "shared-marker");
        // Always on the first instance.
        expect(await runTurn(session, 1, "touch shared-marker")).toBe("asked");
        await approve(session, 1, "2");
        expect(existsSync(marker)).toBe(true);
        rmSync(marker);
        expect(await runTurn(session, 2, "touch shared-marker")).toBe("done");
        expect(existsSync(marker)).toBe(true);
        rmSync(marker);

        // The second instance never approved it, so it asks.
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        expect(await runTurn(session, 3, "touch shared-marker")).toBe("asked");
        await approve(session, 3, "1");
        rmSync(marker);

        // A new session on the second ends only its own approvals.
        await session.waitForComposer(15_000);
        await session.sendText("/new");
        await session.waitForPane((pane) => !pane.includes("PERM_DONE_3") && pane.includes("fx 2/2"), 15_000);
        await switchAgent(session, "previous");
        await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        expect(await runTurn(session, 4, "touch shared-marker")).toBe("done");
        expect(existsSync(marker)).toBe(true);
      });
    },
    TIMEOUT,
  );

  test(
    "a subagent's always approval of a command is kept: it is not asked again, nor is its sibling or main",
    async () => {
      const command = "echo RAN >> grant.log";
      await withHost(grantRuns(new Set(), true), { env: { FX_PERMISSION_MODE: "ask" } }, async ({ home, workspace, session }) => {
        writeProfile(home, "runner", { description: "Runs one thing", tools: ["shell"], permission_mode: "ask" });
        const log = join(workspace, "grant.log");
        await session.waitForComposer(15_000);
        await session.sendText(`GRANT_1 SUB[alpha] RUN[${command}]`);
        await typeChildTask(session, "alpha", "GRANT_CHILD_READY_1", `GRANT_TASK_1 RUN[${command}]`);
        await waitShows(session, "alpha's command prompt", (pane) => pane.includes("Subagent alpha needs permission") && pane.includes(COMMAND_APPROVAL_PROMPT));
        await session.sendKeys("2");
        // Its second run comes at once after the first and is not asked.
        await waitUntil("the subagent's two runs", () => countLines(log) === 2, 30_000, session, () => `workspace: ${readdirSync(workspace).join(" ")}; log: ${existsSync(log) ? readFileSync(log, "utf8") : "none"}`);

        // A sibling runs the same command with no prompt.
        await showNamedAgent(session, "main");
        await session.waitForComposer(15_000);
        await session.sendText(`GRANT_2 SUB[beta] RUN[${command}]`);
        await typeChildTask(session, "beta", "GRANT_CHILD_READY_2", `GRANT_TASK_2 RUN[${command}]`);
        await showNamedAgent(session, "main");
        await waitUntil("the sibling's two runs", () => countLines(log) === 4, 30_000, session);

        // So does main, which is in ask mode itself.
        await session.waitForComposer(15_000);
        await session.sendText(`GRANT_3 RUN[${command}]`);
        await session.waitForReplyAndTurnEnd("GRANT_DONE_3", 30_000);
        expect(countLines(log)).toBe(5);

        // The grant shows in the session's permissions.
        await session.sendText("/permissions");
        const panel = await waitShows(session, "the session grants", (pane) => /^ {2}Session grants {2,}\S/m.test(pane), 15_000);
        expect(panel).not.toMatch(/^ {2}Session grants {2,}none/m);
      });
    },
    TIMEOUT,
  );

  test(
    "a subagent's always approval of a file change is kept: it is not asked again, nor is its sibling or main",
    async () => {
await withHost(grantRuns(new Set(), true), { env: { FX_PERMISSION_MODE: "ask" } }, async ({ home, workspace, session }) => {
        writeProfile(home, "runner", { description: "Writes files", tools: ["write_file"], permission_mode: "ask" });
        await session.waitForComposer(15_000);
        await session.sendText("GRANT_1 SUB[alpha] FILE[grant-a]");
        await typeChildTask(session, "alpha", "GRANT_CHILD_READY_1", "GRANT_TASK_1 FILE[grant-a]");
        await waitShows(session, "alpha's file prompt", (pane) => pane.includes("Subagent alpha needs permission") && pane.includes("Apply this change?"));
        await session.sendKeys("2");
        // Its second write comes at once after the first and is not asked.
        await waitUntil("the subagent's two writes", () => existsSync(join(workspace, "grant-a-1.txt")), 30_000, session);
        expect(existsSync(join(workspace, "grant-a-0.txt"))).toBe(true);

        await session.waitForComposer(15_000);
        await showNamedAgent(session, "main");
        await session.sendText("GRANT_2 SUB[beta] FILE[grant-b]");
        await typeChildTask(session, "beta", "GRANT_CHILD_READY_2", "GRANT_TASK_2 FILE[grant-b]");
        await waitUntil("the sibling's two writes", () => existsSync(join(workspace, "grant-b-1.txt")), 30_000, session);

        await session.waitForComposer(15_000);
        await showNamedAgent(session, "main");
        await session.sendText("GRANT_3 FILE[grant-main]");
        await session.waitForReplyAndTurnEnd("GRANT_DONE_3", 30_000);
        expect(existsSync(join(workspace, "grant-main.txt"))).toBe(true);

        await session.sendText("/permissions");
        const panel = await waitShows(session, "the session grants", (pane) => /^ {2}Session grants {2,}\S/m.test(pane), 15_000);
        expect(panel).not.toMatch(/^ {2}Session grants {2,}none/m);
      });
    },
    TIMEOUT,
  );

  test(
    "a subagent's always approval of an MCP tool is kept: it is not asked again, nor is its sibling or main",
    async () => {
      const fixture = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
      const finished = new Set<string>();
      await withHost(grantRuns(finished, true), { env: { FX_PERMISSION_MODE: "ask" } }, async ({ home, session }) => {
        writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({
          mcp: { fixture: { type: "local", command: [process.execPath, fixture], enabled: true, environment: { FX_MCP_EXPECT_ELICITATION: "both" } } },
        }));
        writeProfile(home, "runner", { description: "Uses the fixture", tools: ["read_file", "mcp_select_tool"], mcp_servers: ["fixture"], permission_mode: "ask" });
        await session.waitForComposer(15_000);
        await session.sendText("GRANT_1 SUB[alpha] MCP[]");
        await typeChildTask(session, "alpha", "GRANT_CHILD_READY_1", "GRANT_TASK_1 MCP[]");
        await session.waitForText("Subagent alpha needs permission", 45_000);
        await session.sendKeys("2");
        // Its second call comes at once after the first and is not asked.
        await waitUntil("the subagent's two calls", () => finished.has("1"), 45_000, session);

        await session.waitForComposer(15_000);
        await showNamedAgent(session, "main");
        await session.sendText("GRANT_2 SUB[beta] MCP[]");
        await typeChildTask(session, "beta", "GRANT_CHILD_READY_2", "GRANT_TASK_2 MCP[]");
        await waitUntil("the sibling's two calls", () => finished.has("2"), 45_000, session);

        await session.waitForComposer(15_000);
        await showNamedAgent(session, "main");
        await session.sendText("GRANT_3 MCP[]");
        await session.waitForText("GRANT_DONE_3", 45_000);
      });
    },
    TIMEOUT,
  );

  test(
    "a nested subagent's always approval is kept: its parent subagent and main are not asked again",
    async () => {
      const command = "echo RAN >> grant.log";
      await withHost(grantRuns(new Set(), true), { env: { FX_PERMISSION_MODE: "ask" } }, async ({ home, workspace, session }) => {
        // `boss` may start subagents; `inner` runs the command.
        writeProfile(home, "lead", { description: "Starts a subagent and runs a command", tools: ["shell", "subagent"], permission_mode: "ask" });
        writeProfile(home, "runner", { description: "Runs one thing", tools: ["shell"], permission_mode: "ask" });
        const log = join(workspace, "grant.log");
        await session.waitForComposer(15_000);
        await session.sendText(`GRANT_1 LEAD[boss] RUN[${command}]`);
        // Boss's turn is the person's, so boss starts inner from it; inner's
        // turn is the person's too, so its approval is answered on its screen.
        await typeChildTask(session, "boss", "GRANT_CHILD_READY_1", `GRANT_NEST_1 RUN[${command}]`);
        // Inner exists once boss's turn has started it.
        await session.waitForPane((pane) => pane.includes("GRANT_NEST_SENT_1"), 30_000);
        await typeChildTask(session, "inner", "GRANT_CHILD_READY_1", `GRANT_TASK_1 RUN[${command}]`);
        await waitShows(session, "inner's command prompt", (pane) => pane.includes("Subagent inner needs permission") && pane.includes(COMMAND_APPROVAL_PROMPT));
        await session.sendKeys("2");
        await waitUntil("the nested subagent's two runs", () => countLines(log) === 2, 30_000, session, () => `workspace: ${readdirSync(workspace).join(" ")}`);

        // The subagent that started it runs the same command with no prompt.
        await session.waitForComposer(15_000);
        await showNamedAgent(session, "main");
        await session.waitForComposer(15_000);
        await session.sendText(`GRANT_2 AGAIN[boss] RUN[${command}]`);
        await typeChildTask(session, "boss", "GRANT_CHILD_READY_2", `GRANT_TASK_2 RUN[${command}]`);
        await showNamedAgent(session, "main");
        await waitUntil("the parent subagent's two runs", () => countLines(log) === 4, 30_000, session);

        // So does main, which is in ask mode itself.
        await session.waitForComposer(15_000);
        await session.sendText(`GRANT_3 RUN[${command}]`);
        await session.waitForReplyAndTurnEnd("GRANT_DONE_3", 30_000);
        expect(countLines(log)).toBe(5);

        await session.sendText("/permissions");
        const panel = await waitShows(session, "the session grants", (pane) => /^ {2}Session grants {2,}\S/m.test(pane), 15_000);
        expect(panel).not.toMatch(/^ {2}Session grants {2,}none/m);
      });
    },
    TIMEOUT,
  );

  test(
    "a subagent's always approval stays in its instance: another instance's subagent still asks",
    async () => {
      const command = "echo RAN >> grant.log";
      await withHost(grantRuns(new Set(), true), { instances: 2, env: { FX_PERMISSION_MODE: "ask" } }, async ({ home, workspace, session }) => {
        writeProfile(home, "runner", { description: "Runs one thing", tools: ["shell"], permission_mode: "ask" });
        const log = join(workspace, "grant.log");
        await session.waitForComposer(15_000);
        await session.sendText(`GRANT_1 SUB[alpha] RUN[${command}]`);
        await typeChildTask(session, "alpha", "GRANT_CHILD_READY_1", `GRANT_TASK_1 RUN[${command}]`);
        await waitShows(session, "alpha's command prompt", (pane) => pane.includes("Subagent alpha needs permission") && pane.includes(COMMAND_APPROVAL_PROMPT));
        await session.sendKeys("2");
        await waitUntil("the first instance's subagent's two runs", () => countLines(log) === 2, 30_000, session);

        // The second instance is another session: its subagent asks.
        await switchAgent(session, 2);
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText(`GRANT_2 SUB[alpha] RUN[${command}]`);
        await showAgentAfter(session, "fx 2", "alpha");
        await session.waitForPane((pane) => pane.includes("GRANT_CHILD_READY_2"), 30_000);
        await session.sendText(`GRANT_TASK_2 RUN[${command}]`);
        await waitShows(session, "alpha's command prompt", (pane) => pane.includes("Subagent alpha needs permission") && pane.includes(COMMAND_APPROVAL_PROMPT));
        expect(countLines(log)).toBe(2);
        await session.sendKeys("1");
        // Its second run asks again, since a one-time answer keeps nothing.
        await waitUntil("the second instance's first run", () => countLines(log) === 3, 30_000, session);
        await waitShows(session, "the second run's prompt", (pane) => pane.includes("Subagent alpha needs permission") && pane.includes(COMMAND_APPROVAL_PROMPT));
        await session.sendKeys("1");
        await waitUntil("the second instance's second run", () => countLines(log) === 4, 30_000, session);
      });
    },
    TIMEOUT,
  );

  test(
    "a subagent's one-time approval is not kept: its next run, and main's, ask again",
    async () => {
      const command = "echo RAN >> grant.log";
      await withHost(grantRuns(new Set(), true), { env: { FX_PERMISSION_MODE: "ask" } }, async ({ home, workspace, session }) => {
        writeProfile(home, "runner", { description: "Runs one thing", tools: ["shell"], permission_mode: "ask" });
        const log = join(workspace, "grant.log");
        const asking = (pane: string, who: string) => pane.includes(who) && pane.includes(COMMAND_APPROVAL_PROMPT);
        await session.waitForComposer(15_000);
        await session.sendText(`GRANT_1 SUB[alpha] RUN[${command}]`);
        await typeChildTask(session, "alpha", "GRANT_CHILD_READY_1", `GRANT_TASK_1 RUN[${command}]`);
        await waitShows(session, "alpha's command prompt", (pane) => asking(pane, "Subagent alpha needs permission"));
        await session.sendKeys("1");
        // Its second run asks again once the first has run.
        await waitUntil("the first run", () => countLines(log) === 1, 30_000, session);
        await waitShows(session, "alpha's command prompt", (pane) => asking(pane, "Subagent alpha needs permission"));
        await session.sendKeys("1");
        await waitUntil("the second run", () => countLines(log) === 2, 30_000, session);

        // Main asks too.
        await session.waitForComposer(15_000);
        await showNamedAgent(session, "main");
        await session.sendText(`GRANT_2 RUN[${command}]`);
        await waitShows(session, "main's command prompt", (pane) => asking(pane, "") && !pane.includes("Subagent"));
        await session.sendKeys("1");
        await session.waitForReplyAndTurnEnd("GRANT_DONE_2", 30_000);

        await session.sendText("/permissions");
        await waitShows(session, "no session grants", (pane) => /^ {2}Session grants {2,}none/m.test(pane), 15_000);
      });
    },
    TIMEOUT,
  );

  test(
    "a subagent's always approval of a command reaches main's running turn: main runs it later in that turn with no prompt",
    async () => {
      const command = "echo RAN >> same.log";
      const gates = { later: held() };
      const child = held();
      await withHost(sameTurn(grantRuns(new Set(), true), { later: gates.later, child, childTask: "1", typed: true }), { env: { FX_PERMISSION_MODE: "ask" } }, async ({ home, workspace, session }) => {
        writeProfile(home, "runner", { description: "Runs one thing", tools: ["shell"], permission_mode: "ask" });
        const log = join(workspace, "same.log");
        await session.waitForComposer(15_000);
        await session.sendText(`GRANT_1 LATER[alpha] RUN[${command}]`);
        // The child's turn is the person's; its first request waits until they
        // are back on main, so the prompt is lent there during main's turn.
        await typeChildTask(session, "alpha", "GRANT_CHILD_READY_1", `GRANT_TASK_1 RUN[${command}]`);
        await showNamedAgent(session, "main");
        child.release();
        await waitShows(session, "alpha's command prompt", (pane) => pane.includes("Subagent alpha needs permission") && pane.includes(COMMAND_APPROVAL_PROMPT));
        await session.sendKeys("2");
        await waitUntil("the subagent's two runs", () => countLines(log) === 2, 30_000, session);
        await mainGoesOn(session, gates.later, "GRANT_DONE_1");
        expect(countLines(log)).toBe(3);
      });
    },
    TIMEOUT,
  );

  test(
    "in auto mode a subagent's always approval of a command lets main run it later in its running turn with no safety check, and another command still gets one",
    async () => {
      const granted = "echo RAN >> same.log";
      const other = "echo OTHER >> other.log";
      const gates = { later: held() };
      const child = held();
      await withHost(sameTurn(grantRuns(new Set(), true), { later: gates.later, child, childTask: "1", typed: true }), { env: { FX_PERMISSION_MODE: "auto" } }, async ({ home, workspace, session, classifierRequests }) => {
        writeProfile(home, "runner", { description: "Runs one thing", tools: ["shell"], permission_mode: "ask" });
        const log = join(workspace, "same.log");
        await session.waitForComposer(15_000);
        await session.sendText(`GRANT_1 LATER[alpha] RUN[${granted}] THEN[${other}]`);
        // The child's turn is the person's; the visit happens before the
        // subject event, and its request waits until the person is back.
        await typeChildTask(session, "alpha", "GRANT_CHILD_READY_1", `GRANT_TASK_1 RUN[${granted}]`);
        await showNamedAgent(session, "main");
        child.release();
        await waitShows(session, "alpha's command prompt", (pane) => pane.includes("Subagent alpha needs permission") && pane.includes(COMMAND_APPROVAL_PROMPT));
        await session.sendKeys("2");
        await waitUntil("the subagent's two runs", () => countLines(log) === 2, 30_000, session);
        const reviewed = classifierRequests.length;
        // Main's turn goes on: it runs the granted command, then another one.
        await mainGoesOn(session, gates.later, "GRANT_DONE_1");
        expect(countLines(log)).toBe(3);
        expect(countLines(join(workspace, "other.log"))).toBe(1);
        // Only the other command went to the safety check: the one review
        // names its call.
        const fresh = classifierRequests.slice(reviewed);
        expect(fresh).toHaveLength(1);
        expect(fresh[0]!.body).toMatch(/target_tool_call_id: [\\"]+then_1/);
      });
    },
    TIMEOUT,
  );

  test(
    "/permissions reset in main's running turn clears an approval a subagent gave: main's later check asks",
    async () => {
      const command = "echo RAN >> same.log";
      const gates = { later: held() };
      const child = held();
      await withHost(sameTurn(grantRuns(new Set(), true), { later: gates.later, child, childTask: "1", typed: true }), { env: { FX_PERMISSION_MODE: "ask" } }, async ({ home, workspace, session }) => {
        writeProfile(home, "runner", { description: "Runs one thing", tools: ["shell"], permission_mode: "ask" });
        const log = join(workspace, "same.log");
        await session.waitForComposer(15_000);
        await session.sendText(`GRANT_1 LATER[alpha] RUN[${command}]`)
        // The child's turn is the person's; its first request waits until
        // they are back on main, so the prompt is lent there.
        await typeChildTask(session, "alpha", "GRANT_CHILD_READY_1", `GRANT_TASK_1 RUN[${command}]`);
        await showNamedAgent(session, "main");
        child.release();;
        await waitShows(session, "alpha's command prompt", (pane) => pane.includes("Subagent alpha needs permission") && pane.includes(COMMAND_APPROVAL_PROMPT));
        await session.sendKeys("2");
        await waitUntil("the subagent's two runs", () => countLines(log) === 2, 30_000, session);
        await waitShows(session, "the subagent's prompt gone", (pane) => !approvalOpen(pane));
        const grants = await resetSessionGrants(session);
        expect(grants.before).toMatch(/Session grants +1$/);
        expect(grants.after).toMatch(/Session grants +none$/);
        // The turn goes on and asks for what only the instance's list held.
        gates.later.release();
        await waitShows(session, "main's own prompt", (pane) => pane.includes(COMMAND_APPROVAL_PROMPT) && !pane.includes("Subagent"), 45_000);
        expect(countLines(log)).toBe(2);
        await session.sendKeys("1");
        await session.sendKeys("Enter");
        await session.waitForText("GRANT_DONE_1", 30_000);
        expect(countLines(log)).toBe(3);
      });
    },
    TIMEOUT,
  );

  test(
    "/permissions reset in main's running turn keeps the approvals the turn's own answers made: main runs its command again with no prompt",
    async () => {
      const command = "echo RAN >> same.log";
      const gates = { later: held() };
      await withHost(sameTurn(grantRuns(new Set()), gates), { env: { FX_PERMISSION_MODE: "ask" } }, async ({ workspace, session }) => {
        const log = join(workspace, "same.log");
        await session.waitForComposer(15_000);
        await session.sendText(`GRANT_1 TWICE RUN[${command}]`);
        await waitShows(session, "main's command prompt", (pane) => pane.includes(COMMAND_APPROVAL_PROMPT));
        await session.sendKeys("2");
        await waitUntil("main's first run", () => countLines(log) === 1, 30_000, session);
        await waitShows(session, "the prompt gone", (pane) => !approvalOpen(pane));
        const grants = await resetSessionGrants(session);
        expect(grants.before).toMatch(/Session grants +1$/);
        expect(grants.after).toMatch(/Session grants +none$/);
        // The turn's own list still holds the answer, so the second run asks nothing.
        await mainGoesOn(session, gates.later, "GRANT_DONE_1");
        expect(countLines(log)).toBe(2);
      });
    },
    TIMEOUT,
  );

  test(
    "a subagent's always approval of a file change reaches main's running turn: main writes later in that turn with no prompt",
    async () => {
      const gates = { later: held() };
      const child = held();
      await withHost(sameTurn(grantRuns(new Set(), true), { later: gates.later, child, childTask: "1", typed: true }), { env: { FX_PERMISSION_MODE: "ask" } }, async ({ home, workspace, session }) => {
        writeProfile(home, "runner", { description: "Writes files", tools: ["write_file"], permission_mode: "ask" });
        await session.waitForComposer(15_000);
        await session.sendText("GRANT_1 LATER[alpha] FILE[same-a]");
        // The child's turn is the person's; its first request waits until
        // they are back on main, so the prompt is lent there.
        await typeChildTask(session, "alpha", "GRANT_CHILD_READY_1", `GRANT_TASK_1 FILE[same-a]`);
        await showNamedAgent(session, "main");
        child.release();
        await waitShows(session, "alpha's file prompt", (pane) => pane.includes("Subagent alpha needs permission") && pane.includes("Apply this change?"));
        await session.sendKeys("2");
        await waitUntil("the subagent's two writes", () => existsSync(join(workspace, "same-a-1.txt")), 30_000, session);
        await mainGoesOn(session, gates.later, "GRANT_DONE_1");
        expect(existsSync(join(workspace, "same-a.txt"))).toBe(true);
      });
    },
    TIMEOUT,
  );

  test(
    "a subagent's always approval of an MCP tool reaches main's running turn: main calls it later in that turn with no prompt",
    async () => {
      const fixture = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
      const finished = new Set<string>();
      const gates = { later: held() };
      const child = held();
      await withHost(sameTurn(grantRuns(finished, true), { later: gates.later, child, childTask: "1", typed: true }), { env: { FX_PERMISSION_MODE: "ask" } }, async ({ home, session }) => {
        writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({
          mcp: { fixture: { type: "local", command: [process.execPath, fixture], enabled: true, environment: { FX_MCP_EXPECT_ELICITATION: "both" } } },
        }));
        writeProfile(home, "runner", { description: "Uses the fixture", tools: ["read_file", "mcp_select_tool"], mcp_servers: ["fixture"], permission_mode: "ask" });
        await session.waitForComposer(15_000);
        await session.sendText("GRANT_1 LATER[alpha] MCP[]");
        // The child's turn is the person's; its first request waits until
        // they are back on main, so the prompt is lent there.
        await typeChildTask(session, "alpha", "GRANT_CHILD_READY_1", `GRANT_TASK_1 MCP[]`);
        await showNamedAgent(session, "main");
        child.release();
        await session.waitForText("Subagent alpha needs permission", 45_000);
        await session.sendKeys("2");
        await waitUntil("the subagent's two calls", () => finished.has("1"), 45_000, session);
        await mainGoesOn(session, gates.later, "GRANT_DONE_1");
      });
    },
    TIMEOUT,
  );

  test(
    "a subagent's always approval of an MCP tool reaches main's running turn: main's command calls it with fx mcp call later in that turn with no prompt",
    async () => {
      const finished = new Set<string>();
      const gates = { later: held() };
      const child = held();
      await withHost(sameTurn(grantRuns(finished, true), { later: gates.later, child, childTask: "1", typed: true }), { env: { FX_PERMISSION_MODE: "ask" } }, async ({ home, workspace, session }) => {
        useMcpFixture(home);
        // Main's commands do not wait: the call is made as soon as they start.
        writeFileSync(join(workspace, "go"), "");
        await session.waitForComposer(15_000);
        await session.sendText("GRANT_1 LATER[alpha] MCPCALL[]");
        await typeChildTask(session, "alpha", "GRANT_CHILD_READY_1", `GRANT_TASK_1 MCP[]`);
        await showNamedAgent(session, "main");
        child.release();
        await session.waitForText("Subagent alpha needs permission", 45_000);
        await session.sendKeys("2");
        await waitUntil("the subagent's two calls", () => finished.has("1"), 45_000, session);
        await waitShows(session, "the subagent's prompt gone", (pane) => !approvalOpen(pane));
        gates.later.release();
        // Each of main's two commands asks for itself; neither call of the tool does.
        expect(await answerMainCommands(session, "GRANT_DONE_1")).toEqual({ commands: 2, mcp: 0 });
        for (const n of [1, 2]) {
          expect(readFileSync(join(workspace, `mcp-exit-${n}.txt`), "utf8").trim()).toBe("exit=0");
          expect(readFileSync(join(workspace, `mcp-out-${n}.txt`), "utf8").length).toBeGreaterThan(0);
        }
      });
    },
    TIMEOUT,
  );

  test(
    "a subagent's always approval given while main's command runs reaches that command's later fx mcp call, which runs with no prompt, and main's next command's call too",
    async () => {
      const finished = new Set<string>();
      const gates = { child: held(), childTask: "2" };
      // Keep alpha's incidental GRANT_READY_1 report (queued while BEFORE runs) from yielding call_1 mid-setup under the 1 s mail-yield grace.
      await withHost(sameTurn(grantRuns(finished, true), { ...gates, typed: true }), { env: { FX_PERMISSION_MODE: "ask", FX_TEST_STEER_YIELD_GRACE_MS: "600000" } }, async ({ home, workspace, session }) => {
        useMcpFixture(home);
        await session.waitForComposer(15_000);
        await session.sendText("GRANT_1 BEFORE[alpha] MCPCALL[]");
        // The child's turn is the person's; its first request waits until
        // they are back on main, so the prompt is lent there.
        await typeChildTask(session, "alpha", "GRANT_CHILD_READY_1", `GRANT_TASK_2 MCP[]`);
        await showNamedAgent(session, "main");
        // Main's first command asks for itself, then runs and waits for `go`.
        await allowOnce(session, await waitShows(session, "main's command prompt", (pane) => pane.includes(COMMAND_APPROVAL_PROMPT) && !pane.includes("Subagent"), 45_000));
        // The subagent's approval comes while that command runs.
        gates.child.release();
        await session.waitForText("Subagent alpha needs permission", 45_000);
        await session.sendKeys("2");
        await waitUntil("the subagent's two calls", () => finished.has("2"), 45_000, session);
        await waitShows(session, "the subagent's prompt gone", (pane) => !approvalOpen(pane));
        expect(existsSync(join(workspace, "mcp-exit-1.txt"))).toBe(false);
        writeFileSync(join(workspace, "go"), "");
        // Each call is checked with main's approvals when it comes, so the
        // command that began before the approval runs its call with no prompt.
        await waitUntil("the first command's call", () => existsSync(join(workspace, "mcp-exit-1.txt")), 30_000, session);
        expect(await session.capturePane()).not.toContain("Allow this MCP tool call?");
        // Main's next command's call does not ask either.
        expect(await answerMainCommands(session, "GRANT_DONE_1")).toEqual({ commands: 1, mcp: 0 });
        for (const n of [1, 2]) expect(readFileSync(join(workspace, `mcp-exit-${n}.txt`), "utf8").trim()).toBe("exit=0");
      });
    },
    TIMEOUT,
  );

  test(
    "/permissions reset while main's command runs reaches that command's later fx mcp call, which asks, and main's next command's call asks too",
    async () => {
      const finished = new Set<string>();
      const gates = { later: held() };
      const child = held();
      // Keep alpha's incidental GRANT_READY_1 report (queued while main waits on gates.later) from yielding call_1 mid-reset under the 1 s mail-yield grace.
      await withHost(sameTurn(grantRuns(finished, true), { later: gates.later, child, childTask: "1", typed: true }), { env: { FX_PERMISSION_MODE: "ask", FX_TEST_STEER_YIELD_GRACE_MS: "600000" } }, async ({ home, workspace, session }) => {
        useMcpFixture(home);
        await session.waitForComposer(15_000);
        await session.sendText("GRANT_1 LATER[alpha] MCPCALL[]");
        await typeChildTask(session, "alpha", "GRANT_CHILD_READY_1", `GRANT_TASK_1 MCP[]`);
        await showNamedAgent(session, "main");
        child.release();
        await session.waitForText("Subagent alpha needs permission", 45_000);
        await session.sendKeys("2");
        await waitUntil("the subagent's two calls", () => finished.has("1"), 45_000, session);
        await waitShows(session, "the subagent's prompt gone", (pane) => !approvalOpen(pane));
        gates.later.release();
        // Main's first command asks for itself, then runs and waits for `go`.
        await allowOnce(session, await waitShows(session, "main's command prompt", (pane) => pane.includes(COMMAND_APPROVAL_PROMPT) && !pane.includes("Subagent"), 45_000));
        const grants = await resetSessionGrants(session);
        expect(grants.before).toMatch(/Session grants +1$/);
        expect(grants.after).toMatch(/Session grants +none$/);
        writeFileSync(join(workspace, "go"), "");
        // Each call is checked with main's approvals when it comes, so the
        // command that began before the reset asks for its call.
        await allowOnce(session, await waitShows(session, "the command's own MCP prompt", (pane) => pane.includes("Allow this MCP tool call?") && !pane.includes("Subagent"), 45_000));
        // The shell creates the file before echo writes to it, so the test
        // waits for the text, not the file.
        await waitUntil("the first command's call", () => exitOf(workspace, 1) !== "", 30_000, session);
        expect(exitOf(workspace, 1)).toBe("exit=0");
        // The next command's call asks too.
        expect(await answerMainCommands(session, "GRANT_DONE_1")).toEqual({ commands: 1, mcp: 1 });
        expect(readFileSync(join(workspace, "mcp-exit-2.txt"), "utf8").trim()).toBe("exit=0");
      });
    },
    TIMEOUT,
  );

  test(
    "/permissions reset while main's command runs still asks for its later fx mcp call after a subagent report yields it, and main's next command's call asks too",
    async () => {
      const finished = new Set<string>();
      const child = held();
      const reportGate = held();
      let holdReached = false;
      const base = grantRuns(finished, true);
      const trace = join(tmpdir(), `fx-yield-reset-${process.pid}-${Date.now()}.log`);
      const traceCount = (needle: string) => (existsSync(trace) ? readFileSync(trace, "utf8").split(needle).length - 1 : 0);
      const respond = async (body: string): Promise<Response> => {
        const texts = userTexts(body);
        const joined = texts.join("\n");
        const latest = texts.at(-1) ?? "";
        if (!joined.includes("GRANT_1 ") && latest.includes("HOLD_REPORT")) {
          holdReached = true;
          await reportGate.promise;
          return text("hold_done", "HOLD_REPORT_DONE");
        }
        if (joined.includes("GRANT_TASK_1 ") && resultsSince(body, /GRANT_TASK_1 /) === 0) await child.promise;
        const turn = typedTurn(body);
        if (turn?.text.startsWith("GRANT_2 ")) {
          if (turn.results === 0) return call("hold_1", "subagent", { request: { action: "message", agent: "alpha", message: "HOLD_REPORT" } });
          if (turn.results === 1) return shellRun("call_1", mcpCallCommand(1, true));
          if (turn.results === 2) return shellRun("then_1", mcpCallCommand(2, false));
          return text("done_1", "GRANT_DONE_1");
        }
        if (reportTurn(body)) return text("ready_ack", "READY_REPORT_ACK");
        return base(body);
      };
      try {
        await withHost(
          respond,
          { env: { FX_PERMISSION_MODE: "ask", FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "worker,shell,mcp-call,permission,managed-execution,workspace" } },
          async ({ home, workspace, session }) => {
            useMcpFixture(home);
            const completedExits = () => [1, 2].filter((n) => exitOf(workspace, n) !== "").length;
            await session.waitForComposer(15_000);
            // Drain alpha's GRANT_READY_1 report before the test turn so no mail
            // is queued while /permissions reset runs, even on a slow runner.
            await session.sendText("GRANT_1 SUB[alpha] MCP[]");
            await session.waitForReplyAndTurnEnd("READY_REPORT_ACK", 30_000);
            await typeChildTask(session, "alpha", "GRANT_CHILD_READY_1", "GRANT_TASK_1 MCP[]");
            await showNamedAgent(session, "main");
            child.release();
            await session.waitForText("Subagent alpha needs permission", 45_000);
            await session.sendKeys("2");
            await waitUntil("the subagent's two calls", () => finished.has("1"), 45_000, session);
            await waitShows(session, "the subagent's prompt gone", (pane) => !approvalOpen(pane));
            // Start a second turn that parks alpha on HOLD_REPORT and runs call_1
            // with the default 1 s mail-yield grace.
            await session.waitForComposer(15_000);
            await session.sendText("GRANT_2 run");
            await allowOnce(session, await waitShows(session, "main's first command prompt", (pane) => pane.includes(COMMAND_APPROVAL_PROMPT) && !pane.includes("Subagent"), 45_000));
            await waitUntil("alpha's held report request", () => holdReached, 30_000, session);
            expect(traceCount("mail=report")).toBe(1);
            const grants = await resetSessionGrants(session);
            expect(grants.before).toMatch(/Session grants +1$/);
            expect(grants.after).toMatch(/Session grants +none$/);
            expect(traceCount("mail=report")).toBe(1);
            expect(traceHas(trace, "yielded for steering")).toBe(false);
            // Release alpha's report now that the reset is finished; call_1 yields
            // after the default grace and command 2's prompt opens first.
            reportGate.release();
            const cmd2Pane = await waitShows(
              session,
              "the yielded command and main's second command prompt",
              (pane) =>
                pane.includes("Still running sleep, fx mcp call, echo") &&
                pane.includes(COMMAND_APPROVAL_PROMPT) &&
                pane.includes("mcp-out-2.txt") &&
                !pane.includes("Subagent"),
              45_000,
            );
            expect(traceCount("mail=report")).toBe(2);
            expect(completedExits()).toBe(0);
            // Let yielded call_1's fx mcp call hit the bridge while command 2's
            // prompt is open: neither call may run without an approval.
            writeFileSync(join(workspace, "go"), "");
            await waitUntil("the yielded command's call reaching the bridge", () => traceCount("workspace.mcp_clone") >= 1, 30_000, session);
            expect(completedExits()).toBe(0);
            expect(approvalOpen(await session.capturePane())).toBe(true);
            await allowOnce(session, cmd2Pane);
            // Back-to-back MCP prompts render identically on screen, so advance
            // past each one by waiting for its exit file rather than prompt text.
            let mcpAsked = 0;
            for (const expectedAfter of [1, 2]) {
              await waitShows(
                session,
                `MCP prompt ${expectedAfter}`,
                (pane) => pane.includes(MCP_PROMPT) && !pane.includes("Subagent") && traceCount("workspace.mcp_clone") >= expectedAfter,
                45_000,
              );
              expect(completedExits()).toBe(expectedAfter - 1);
              await session.sendKeys("1");
              mcpAsked += 1;
              await waitUntil(`MCP call ${expectedAfter} finished`, () => completedExits() >= expectedAfter, 30_000, session);
              expect(completedExits()).toBe(expectedAfter);
            }
            expect(mcpAsked).toBe(2);
            await waitShows(session, "main's turn done", (pane) => pane.includes("GRANT_DONE_1") && !approvalOpen(pane), 45_000);
            expect(exitOf(workspace, 1)).toBe("exit=0");
            expect(exitOf(workspace, 2)).toBe("exit=0");
          },
        );
      } finally {
        rmSync(trace, { force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a subagent's command's fx mcp call asks the person on main's screen while its run is in flight, reuses Allow for this session, and is refused after the run ends",
    async () => {
      const hold = held();
      const seen = { childDone: false, reported: false };
      const command = [mcpCallStep(1, "go1"), mcpCallStep(2, "go2"), mcpCallStep(3), mcpCallStep(4, "go4")].join("; ");
      const trace = join(tmpdir(), `fx-subagent-mcp-call-${process.pid}-${Date.now()}.log`);
      const reportedBlocked = () => existsSync(trace) && /subagent report agent=\S+ activity=blocked/.test(readFileSync(trace, "utf8"));
      // In auto the reviewer clears the command, and the rule makes each call
      // of the tool need a person.
      try {
        await withHost(subagentCalls(command, hold, seen), { settings: { permission: { mcp_fixture_echo: "ask" } }, env: { FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "program_status,host,mcp-call" } }, async ({ home, workspace, session }) => {
          useMcpCallFixture(home);
          await session.waitForComposer(15_000);
          await session.sendText("SUBCALL_1 start alpha");
          await waitShows(session, "main's message to alpha", (pane) => sentRow("alpha").test(pane));
          // Alpha's run is in flight: its next request waits for `hold`. Its
          // command's first call asks the person, on main's screen, and never
          // main's model.
          writeFileSync(join(workspace, "go1"), "");
          await waitShows(session, "alpha's call prompt in its run", (pane) => pane.includes("Subagent alpha needs permission") && pane.includes(MCP_PROMPT), 45_000);
          expect(seen.childDone).toBe(false);
          // The terminal hears that alpha waits on the person, though main's
          // screen holds its prompt.
          await waitUntil("alpha's blocked status report in its run", reportedBlocked, 10_000, session, () => (existsSync(trace) ? readFileSync(trace, "utf8") : "no trace"));
          await session.sendKeys("1");
          await waitUntil("the first call", () => exitOf(workspace, 1) !== "", 30_000, session);
          expect(exitOf(workspace, 1)).toBe("exit=0");
          // A second in-run call asks again; Allow for this session lets the
          // third in-run call proceed without another prompt.
          writeFileSync(join(workspace, "go2"), "");
          await waitShows(session, "alpha's second call prompt in its run", (pane) => pane.includes("Subagent alpha needs permission") && pane.includes(MCP_PROMPT), 45_000);
          await session.sendKeys("2");
          await waitUntil("the second and third calls", () => exitOf(workspace, 3) !== "", 30_000, session);
          expect(exitOf(workspace, 2)).toBe("exit=0");
          expect(exitOf(workspace, 3)).toBe("exit=0");
          expect(approvalOpen(await session.capturePane())).toBe(false);
          // Once the run ends, main hears alpha's report and a later call from
          // the same command is refused without opening a prompt.
          hold.release();
          await waitUntil("alpha's report to main", () => seen.reported, 45_000, session);
          await waitUntil("alpha's run ended trace", () => traceHas(trace, "child_run_ended"), 20_000, session);
          writeFileSync(join(workspace, "go4"), "");
          await waitUntil("the post-run call", () => exitOf(workspace, 4) !== "", 30_000, session);
          expect(exitOf(workspace, 4), `trace=${trace} err=${errOf(workspace, 4)}`).toBe("exit=5");
          expect(errOf(workspace, 4), `trace=${trace}`).toContain("has ended");
          expect(approvalOpen(await session.capturePane())).toBe(false);
        });
      } finally {
        rmSync(trace, { force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a subagent's command's fx mcp call follows a parent mode downgrade to a mode with a deny rule",
    async () => {
      const hold = held();
      const seen = { childDone: false, reported: false };
      const command = [mcpCallStep(1), mcpCallStep(2, "go2")].join("; ");
      const trace = join(tmpdir(), `fx-subagent-mcp-downgrade-${process.pid}-${Date.now()}.log`);
      try {
        await withHost(
          subagentCalls(command, hold, seen),
          {
            settings: { permission: { mcp_fixture_echo: "deny" } },
            env: { FX_PERMISSION_MODE: "full-access", FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "mcp-call,host,subagent,permission" },
          },
          async ({ home, workspace, session }) => {
            useMcpCallFixture(home);
            // Omit permission_mode so alpha inherits main's live mode.
            writeProfile(home, "caller", { description: "Calls the fixture from a command", tools: ["shell"], mcp_servers: ["fixture"] });
            await session.waitForComposer(15_000);
            await session.sendText("SUBCALL_1 start alpha");
            await waitUntil("the call before downgrade", () => exitOf(workspace, 1) !== "", 45_000, session);
            expect(exitOf(workspace, 1), `trace=${trace}`).toBe("exit=0");
            await session.waitForComposer(15_000);
            await session.sendText("/permissions auto");
            await session.waitForText("mode set to auto", 15_000);
            expect(seen.childDone).toBe(false);
            writeFileSync(join(workspace, "go2"), "");
            await waitUntil("the call after downgrade", () => exitOf(workspace, 2) !== "", 30_000, session);
            expect(exitOf(workspace, 2), `trace=${trace} err=${errOf(workspace, 2)}`).toBe("exit=5");
            expect(errOf(workspace, 2), `trace=${trace}`).toContain("did not run");
            expect(errOf(workspace, 2), `trace=${trace}`).not.toContain("has ended");
            hold.release();
          },
        );
      } finally {
        rmSync(trace, { force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a subagent's command's fx mcp call follows a reloaded deny rule while its run is in flight",
    async () => {
      const hold = held();
      const seen = { childDone: false, reported: false };
      const command = [mcpCallStep(1), mcpCallStep(2, "go2")].join("; ");
      const trace = join(tmpdir(), `fx-subagent-mcp-reload-${process.pid}-${Date.now()}.log`);
      try {
        await withHost(
          subagentCalls(command, hold, seen),
          {
            settings: { permission: { mcp_fixture_echo: "allow", bash: { "*": "allow" } } },
            env: { FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "mcp-call,host,subagent,permission" },
          },
          async ({ home, workspace, session }) => {
            useMcpCallFixture(home);
            await session.waitForComposer(15_000);
            await session.sendText("SUBCALL_1 start alpha");
            await waitUntil("the call before reload", () => exitOf(workspace, 1) !== "", 45_000, session);
            expect(exitOf(workspace, 1), `trace=${trace}`).toBe("exit=0");
            await session.waitForComposer(15_000);
            writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: { mcp_fixture_echo: "deny", bash: { "*": "allow" } } }));
            await session.sendText('/allowlist global add command "echo reload-trigger"');
            await waitShows(session, "the allowlist update notice", (pane) => pane.includes("reload-trigger"), 20_000);
            expect(seen.childDone).toBe(false);
            writeFileSync(join(workspace, "go2"), "");
            await waitUntil("the call after reload", () => exitOf(workspace, 2) !== "", 30_000, session);
            expect(exitOf(workspace, 2), `trace=${trace} err=${errOf(workspace, 2)}`).toBe("exit=5");
            expect(errOf(workspace, 2), `trace=${trace}`).toContain("did not run");
            expect(errOf(workspace, 2), `trace=${trace}`).not.toContain("has ended");
            hold.release();
          },
        );
      } finally {
        rmSync(trace, { force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a subagent's command's fx mcp call asks again after /permissions reset clears a grant captured at admission",
    async () => {
      const hold = held();
      const command = `: > sh-ready; ${mcpCallStep(1, "go1")}`;
      const trace = join(tmpdir(), `fx-subagent-mcp-reset-${process.pid}-${Date.now()}.log`);
      const respond = async (body: string): Promise<Response> => {
        const texts = userTexts(body);
        if ((texts[0] ?? "").includes("SUBCALL_TASK_1")) {
          if (resultsSince(body, /SUBCALL_TASK_1/) === 0) {
            return call("child_call_1", "shell", { request: { action: "run", yield_time_ms: 1000, timeout_ms: 600_000, command } });
          }
          await hold.promise;
          return text("child_done_1", "SUBCALL_CHILD_DONE_1");
        }
        const latest = texts.at(-1) ?? "";
        if (latest.includes("GRANT_SEED_1")) {
          const results = resultsSince(body, /GRANT_SEED_1/);
          if (results === 0) return call("seed_open", "toolbox", { open: "mcp_fixture_echo" });
          if (results === 1) return call("seed_run", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "seed" } });
          return text("seed_done", "GRANT_SEED_DONE");
        }
        if (latest.includes("SUBCALL_1 ")) {
          if (resultsSince(body, /SUBCALL_1 /) === 0) {
            return call("start_sub_1", "subagent", { request: { action: "message", agent: "alpha", profile: "caller", message: "SUBCALL_TASK_1 run" } });
          }
          return text("sent_1", "SUBCALL_SENT_1");
        }
        return text("rep_1", "SUBCALL_REP_1");
      };
      try {
        await withHost(
          respond,
          {
            settings: { permission: { mcp_fixture_echo: "ask" } },
            env: { FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "mcp-call,host,subagent,permission" },
          },
          async ({ home, workspace, session }) => {
            useMcpCallFixture(home);
            await session.waitForComposer(15_000);
            await session.sendText("GRANT_SEED_1");
            await waitShows(session, "main's MCP prompt", (pane) => pane.includes(MCP_PROMPT), 45_000);
            await session.sendKeys("2");
            await session.waitForText("GRANT_SEED_DONE", 45_000);
            await session.waitForComposer(15_000);
            await session.sendText("SUBCALL_1 start alpha");
            await session.waitForText("SUBCALL_SENT_1", 45_000);
            await waitUntil("alpha's shell ready", () => existsSync(join(workspace, "sh-ready")), 45_000, session);
            const grants = await resetSessionGrants(session);
            expect(grants.before).toMatch(/Session grants +1$/);
            expect(grants.after).toMatch(/Session grants +none$/);
            writeFileSync(join(workspace, "go1"), "");
            const outcome = await session.waitForPane(
              (pane) => (pane.includes("Subagent alpha needs permission") && pane.includes(MCP_PROMPT)) || exitOf(workspace, 1) !== "",
              30_000,
            );
            const prompted = outcome.includes("Subagent alpha needs permission") && outcome.includes(MCP_PROMPT);
            if (prompted) await session.sendKeys("3");
            hold.release();
            expect(prompted, `expected prompt after /permissions reset; trace=${trace} exit=${exitOf(workspace, 1)} err=${errOf(workspace, 1)}`).toBe(true);
          },
        );
      } finally {
        rmSync(trace, { force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a subagent's second run can make fx mcp call again after its first run finished and a post-run call was refused",
    async () => {
      const hold1 = held();
      const hold2 = held();
      const seen = { reported1: false };
      const cmd1 = [mcpCallStep(1), mcpCallStep(2, "go2")].join("; ");
      const cmd2 = mcpCallStep(3);
      const trace = join(tmpdir(), `fx-subagent-mcp-reuse-${process.pid}-${Date.now()}.log`);
      const respond = async (body: string): Promise<Response> => {
        const texts = userTexts(body);
        if ((texts[0] ?? "").includes("SUBCALL_TASK_1")) {
          if (texts.some((value) => value.includes("SUBCALL_TASK_2"))) {
            if (resultsSince(body, /SUBCALL_TASK_2/) === 0) {
              return call("child_call_2", "shell", { request: { action: "run", yield_time_ms: 1000, timeout_ms: 600_000, command: cmd2 } });
            }
            await hold2.promise;
            return text("child_done_2", "SUBCALL_CHILD_DONE_2");
          }
          if (resultsSince(body, /SUBCALL_TASK_1/) === 0) {
            return call("child_call_1", "shell", { request: { action: "run", yield_time_ms: 1000, timeout_ms: 600_000, command: cmd1 } });
          }
          await hold1.promise;
          return text("child_done_1", "SUBCALL_CHILD_DONE_1");
        }
        const latest = texts.at(-1) ?? "";
        if (latest.includes("SUBCALL_CHILD_DONE_2")) return text("rep_2", "SUBCALL_REP_2");
        if (latest.includes("SUBCALL_CHILD_DONE_1")) {
          seen.reported1 = true;
          return text("rep_1", "SUBCALL_REP_1");
        }
        if (latest.includes("SUBCALL_2 ")) {
          if (resultsSince(body, /SUBCALL_2 /) === 0) {
            return call("start_sub_2", "subagent", { request: { action: "message", agent: "alpha", message: "SUBCALL_TASK_2 run again" } });
          }
          return text("sent_2", "SUBCALL_SENT_2");
        }
        if (resultsSince(body, /SUBCALL_1 /) === 0) {
          return call("start_sub_1", "subagent", { request: { action: "message", agent: "alpha", profile: "caller", message: "SUBCALL_TASK_1 run" } });
        }
        return text("sent_1", "SUBCALL_SENT_1");
      };
      try {
        await withHost(
          respond,
          { env: { FX_PERMISSION_MODE: "full-access", FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "mcp-call,host,subagent,permission" } },
          async ({ home, workspace, session }) => {
            useMcpCallFixture(home);
            writeProfile(home, "caller", { description: "Calls the fixture from a command", tools: ["shell"], mcp_servers: ["fixture"] });
            await session.waitForComposer(15_000);
            await session.sendText("SUBCALL_1 start alpha");
            await waitUntil("first run call", () => exitOf(workspace, 1) !== "", 45_000, session);
            expect(exitOf(workspace, 1), `trace=${trace}`).toBe("exit=0");
            hold1.release();
            await waitUntil("first run report", () => seen.reported1, 45_000, session);
            await waitUntil("first run ended trace", () => traceHas(trace, "child_run_ended"), 20_000, session);
            writeFileSync(join(workspace, "go2"), "");
            await waitUntil("post-run call", () => exitOf(workspace, 2) !== "", 30_000, session);
            expect(exitOf(workspace, 2), `trace=${trace} err=${errOf(workspace, 2)}`).toBe("exit=5");
            expect(errOf(workspace, 2), `trace=${trace}`).toContain("has ended");
            await session.waitForComposer(15_000);
            await session.sendText("SUBCALL_2 resume alpha");
            await waitUntil("second run call", () => exitOf(workspace, 3) !== "", 45_000, session);
            expect(exitOf(workspace, 3), `trace=${trace} err=${errOf(workspace, 3)}`).toBe("exit=0");
            hold2.release();
          },
        );
      } finally {
        rmSync(trace, { force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a subagent's command's fx mcp call matches live permission mode across a seeded sequence of transitions",
    async () => {
      let state = 0x13579bdf >>> 0;
      const nextBit = () => {
        state ^= state << 13;
        state ^= state >>> 17;
        state ^= state << 5;
        return (state >>> 0) & 1;
      };
      const modes: Array<"full-access" | "auto"> = Array.from({ length: 8 }, () => (nextBit() === 0 ? "auto" : "full-access"));
      expect(modes.includes("auto") && modes.includes("full-access")).toBe(true);
      const hold = held();
      const seen = { childDone: false, reported: false };
      const command = [
        ": > sh-ready",
        ...modes.map((_, index) => mcpCallStep(index + 1, `go${index + 1}`)),
        mcpCallStep(modes.length + 1, `go${modes.length + 1}`),
      ].join("; ");
      const trace = join(tmpdir(), `fx-subagent-mcp-seq-${process.pid}-${Date.now()}.log`);
      try {
        await withHost(
          subagentCalls(command, hold, seen),
          {
            settings: { permission: { mcp_fixture_echo: "deny" } },
            env: { FX_PERMISSION_MODE: "full-access", FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "mcp-call,host,subagent,permission" },
          },
          async ({ home, workspace, session }) => {
            useMcpCallFixture(home);
            writeProfile(home, "caller", { description: "Calls the fixture from a command", tools: ["shell"], mcp_servers: ["fixture"] });
            await session.waitForComposer(15_000);
            await session.sendText("SUBCALL_1 start alpha");
            await session.waitForText("SUBCALL_SENT_1", 45_000);
            await waitUntil("alpha's shell ready", () => existsSync(join(workspace, "sh-ready")), 45_000, session);
            let current: "full-access" | "auto" = "full-access";
            for (let index = 0; index < modes.length; index += 1) {
              const target = modes[index]!;
              const step = index + 1;
              if (target !== current) {
                await session.waitForComposer(15_000);
                await session.sendText(`/permissions ${target}`);
                const footerPrefix = target === "full-access" ? "full access · " : "auto · ";
                await waitShows(session, `footer mode ${target} at step ${step}`, (pane) => pane.split("\n").some((line) => line.startsWith(footerPrefix)), 15_000);
                current = target;
              }
              writeFileSync(join(workspace, `go${step}`), "");
              await waitUntil(`probe ${step} (${target})`, () => exitOf(workspace, step) !== "", 30_000, session);
              const expected = target === "full-access" ? "exit=0" : "exit=5";
              expect(exitOf(workspace, step), `step=${step} mode=${target} trace=${trace} err=${errOf(workspace, step)}`).toBe(expected);
            }
            hold.release();
            await waitUntil("alpha's report", () => seen.reported, 45_000, session);
            await waitUntil("child_run_ended trace", () => traceHas(trace, "child_run_ended"), 20_000, session);
            const finalStep = modes.length + 1;
            writeFileSync(join(workspace, `go${finalStep}`), "");
            await waitUntil("post-run probe", () => exitOf(workspace, finalStep) !== "", 30_000, session);
            expect(exitOf(workspace, finalStep), `post-run trace=${trace} err=${errOf(workspace, finalStep)}`).toBe("exit=5");
            expect(errOf(workspace, finalStep), `trace=${trace}`).toContain("has ended");
          },
        );
      } finally {
        rmSync(trace, { force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a subagent that shares main's sign-in reviews its command's fx mcp call with main's credential, and the call runs with no prompt",
    async () => {
      const hold = held();
      const seen = { childDone: false, reported: false };
      await withHost(subagentCalls(mcpCallStep(1), hold, seen), {}, async ({ home, workspace, session, classifierRequests }) => {
        useMcpCallFixture(home);
        await session.waitForComposer(15_000);
        await session.sendText("SUBCALL_1 start alpha");
        await waitUntil("the call", () => exitOf(workspace, 1) !== "", 45_000, session);
        expect(exitOf(workspace, 1)).toBe("exit=0");
        expect(approvalOpen(await session.capturePane())).toBe(false);
        hold.release();
        // The call's own review, apart from the review of the command that
        // makes it, went out with main's key.
        const reviews = classifierRequests.filter((request) => request.body.includes("mcp_fixture_echo") && !/target_tool_call_id: [\\"]+child_call_1/.test(request.body));
        expect(reviews.length).toBeGreaterThanOrEqual(1);
        for (const review of reviews) expect(review.headers.get("authorization")).toBe("Bearer fake-host-key");
      });
    },
    TIMEOUT,
  );

  test(
    "main's always approval reaches a subagent that is running, which runs the same command with no prompt",
    async () => {
      const command = "echo RAN >> same.log";
      const finished = new Set<string>();
      const gates = { child: held(), childTask: "2" };
      await withHost(sameTurn(grantRuns(finished), gates), { env: { FX_PERMISSION_MODE: "ask" } }, async ({ home, workspace, session }) => {
        writeProfile(home, "runner", { description: "Runs one thing", tools: ["shell"], permission_mode: "ask" });
        const log = join(workspace, "same.log");
        await session.waitForComposer(15_000);
        // Main starts alpha, whose first request is held, and asks for its own command.
        await session.sendText(`GRANT_1 BEFORE[alpha] RUN[${command}]`);
        await waitShows(session, "main's command prompt", (pane) => pane.includes(COMMAND_APPROVAL_PROMPT) && !pane.includes("needs permission"));
        await session.sendKeys("2");
        await session.waitForText("GRANT_DONE_1", 30_000);
        expect(countLines(log)).toBe(1);
        // Alpha runs now, and is not asked.
        gates.child.release();
        await waitUntil("the running subagent's two runs", () => finished.has("2"), 30_000, session);
        expect(countLines(log)).toBe(3);
      });
    },
    TIMEOUT,
  );

  test(
    "a subagent's always approval reaches a sibling that is running, which runs the same command with no prompt",
    async () => {
      const command = "echo RAN >> same.log";
      const finished = new Set<string>();
      const gates = { child: held(), childTask: "2" };
      await withHost(sameTurn(grantRuns(finished, true), { ...gates, typed: true }), { env: { FX_PERMISSION_MODE: "ask" } }, async ({ home, workspace, session }) => {
        writeProfile(home, "runner", { description: "Runs one thing", tools: ["shell"], permission_mode: "ask" });
        const log = join(workspace, "same.log");
        await session.waitForComposer(15_000);
        // Alpha asks first; beta is running, with its first request held.
        await session.sendText(`GRANT_1 PAIR RUN[${command}]`);
        // Beta is main-started and stays running across the grant, held at its
        // first request; alpha's turn is the person's, answered on its screen.
        await typeChildTask(session, "alpha", "GRANT_CHILD_READY_1", `GRANT_TASK_1 RUN[${command}]`);
        await waitShows(session, "alpha's command prompt", (pane) => pane.includes("Subagent alpha needs permission") && pane.includes(COMMAND_APPROVAL_PROMPT));
        await session.sendKeys("2");
        await waitUntil("alpha's two runs", () => finished.has("1"), 30_000, session);
        expect(countLines(log)).toBe(2);
        gates.child.release();
        await waitUntil("beta's two runs", () => finished.has("2"), 30_000, session);
        expect(countLines(log)).toBe(4);
      });
    },
    TIMEOUT,
  );

  test(
    "a lead subagent's always approval reaches the subagent it starts: inner is not asked",
    async () => {
      const command = "echo RAN >> same.log";
      const backOnMain = held();
      await withHost(sameTurn(grantRuns(new Set(), true), { boss: backOnMain, typed: true }), { env: { FX_PERMISSION_MODE: "ask" } }, async ({ home, workspace, session }) => {
        writeProfile(home, "lead", { description: "Runs a command and starts a subagent", tools: ["shell", "subagent"], permission_mode: "ask" });
        writeProfile(home, "runner", { description: "Runs one thing", tools: ["shell"], permission_mode: "ask" });
        const log = join(workspace, "same.log");
        await session.waitForComposer(15_000);
        await session.sendText(`GRANT_1 BOSS[boss] RUN[${command}]`);
        // The lead's turn is the person's, typed on its own screen; its request
        // then waits until the person is back on main.
        await typeChildTask(session, "boss", "GRANT_CHILD_READY_1", `GRANT_BOSS_1 RUN[${command}]`);
        await showNamedAgent(session, "main");
        backOnMain.release();
        await waitShows(session, "boss's command prompt", (pane) => pane.includes("Subagent boss needs permission") && pane.includes(COMMAND_APPROVAL_PROMPT));
        await session.sendKeys("2");
        // Boss runs it once, then inner runs it twice, with no prompt.
        await waitUntil("boss's run and inner's two runs", () => countLines(log) === 3, 30_000, session);
      });
    },
    TIMEOUT,
  );

  test(
    "a prompt typed in main's running turn is taken into it, and runs a command a subagent was just given always for with no prompt",
    async () => {
      const command = "echo RAN >> same.log";
      const trace = join(tmpdir(), `fx-same-turn-${process.pid}-${Date.now()}.log`);
      const gates = { later: held() };
      const child = held();
      try {
        await withHost(sameTurn(grantRuns(new Set(), true), { later: gates.later, child, childTask: "1", typed: true }), { env: { FX_PERMISSION_MODE: "ask", FX_TRACE_LOG: trace } }, async ({ home, workspace, session }) => {
          writeProfile(home, "runner", { description: "Runs one thing", tools: ["shell"], permission_mode: "ask" });
          const log = join(workspace, "same.log");
          await session.waitForComposer(15_000);
          await session.sendText(`GRANT_1 TYPED RUN[${command}]`);
        // The child's turn is the person's; the visit happens before the
        // subject event, and its request waits until the person is back.
        await typeChildTask(session, "giver", "GRANT_CHILD_READY_1", `GRANT_TASK_1 RUN[${command}]`);
        await showNamedAgent(session, "main");
        child.release();
          await waitShows(session, "giver's command prompt", (pane) => pane.includes("Subagent giver needs permission") && pane.includes(COMMAND_APPROVAL_PROMPT));
          await session.sendKeys("2");
          await waitUntil("giver's two runs", () => countLines(log) === 2, 30_000, session);
          // Main's turn is still running, held on its request. The user types the next prompt.
          await waitShows(session, "giver's prompt gone", (pane) => !approvalOpen(pane));
          await session.sendText(`GRANT_2 RUN[${command}]`);
          await waitUntil("the prompt taken into the running turn", () => traceHas(trace, "steering_admission"), 30_000, session);
          await mainGoesOn(session, gates.later, "GRANT_DONE_2");
          expect(countLines(log)).toBe(3);
        });
      } finally {
        rmSync(trace, { force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/close on the first instance hands over to the next, and the host keeps running",
    async () => {
      await withHost(answerByLetter, { instances: 3 }, async ({ home, session }) => {
        await session.waitForPane((pane) => pane.includes("fx 1/3"), 15_000);
        await session.sendText("HOST_A first");
        await session.waitForReplyAndTurnEnd("HOST_ANSWER_A", 30_000);
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("fx 2/3"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("HOST_B second");
        await session.waitForReplyAndTurnEnd("HOST_ANSWER_B", 30_000);

        // Close the first: the second takes over as fx 1, as it was.
        await switchAgent(session, 1);
        await session.waitForPane((pane) => pane.includes("fx 1/3"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("/close");
        const after = await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        expect(shownAnswers(after)).toEqual(["HOST_ANSWER_B"]);
        // The closed one is gone from the switch list.
        await switchAgent(session, "next");
        const third = await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        expect(shownAnswers(third)).toEqual([]);
        await switchAgent(session, "next");
        const wrapped = await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        expect(shownAnswers(wrapped)).toEqual(["HOST_ANSWER_B"]);

        // Launching still works, from the settings the host started with.
        await session.waitForComposer(15_000);
        await session.sendText("/launch");
        await session.waitForPane((pane) => pane.includes("fx 3/3"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("HOST_C launched");
        await session.waitForText("HOST_ANSWER_C", 30_000);
        // The closed instance's conversation was saved in its own session.
        const closed = sessionHolding(home, "HOST_ANSWER_A");
        expect(closed).not.toBeNull();
        expect(sessionHolding(home, "HOST_ANSWER_B")).not.toBe(closed);
      });
    },
    TIMEOUT,
  );

  test(
    "quitting from a later instance prints its own resume command",
    async () => {
      await withHost(answerByLetter, { instances: 2, remainOnExit: true }, async ({ home, session }) => {
        await session.sendText("HOST_A first");
        await session.waitForText("HOST_ANSWER_A", 30_000);
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("HOST_B second");
        await session.waitForText("HOST_ANSWER_B", 30_000);
        const printed = await quitWith(session, "/exit");
        const second = sessionHolding(home, "HOST_ANSWER_B");
        expect(second).not.toBeNull();
        expect(printed).toContain(`Resume this session with:\nfx --resume ${second}\n`);
        expect(printed).not.toContain(`fx --resume ${sessionHolding(home, "HOST_ANSWER_A")}`);
      });
    },
    TIMEOUT,
  );

  test(
    "an instance with no turn stays out of the host record, and quitting from it names a saved one",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-unsaved-")));
      try {
        let printed = "";
        await withHost(answerByLetter, { instances: 3, remainOnExit: true, reuse: { home, workspace } }, async ({ session }) => {
          await session.sendText("HOST_A only");
          await session.waitForReplyAndTurnEnd("HOST_ANSWER_A", 30_000);
          await session.waitForComposer(15_000);
          await Bun.sleep(500);
          // Only fx 1 saved a session, so there is no group to record.
          expect(hostRecords(home)).toEqual([]);
          await switchAgent(session, "next");
          await session.waitForPane((pane) => pane.includes("fx 2/3"), 15_000);
          await session.waitForComposer(15_000);
          printed = await quitWith(session, "/exit");
        });
        const saved = sessionHolding(home, "HOST_ANSWER_A");
        expect(saved).not.toBeNull();
        expect(printed).toContain(`Resume this session with:\nfx --resume ${saved}\n`);
        // Resuming it brings back fx 1 alone, with no notice about the others.
        await withHost(answerByLetter, { args: `--resume ${saved}`, reuse: { home, workspace } }, async ({ session }) => {
          const pane = await session.waitForPane((value) => value.includes("HOST_ANSWER_A"), 30_000);
          expect(pane).not.toMatch(/fx \d+\/\d+/);
          expect(pane).not.toContain("Couldn't bring back");
        });
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/close on the only open instance ends fx with its resume command",
    async () => {
      await withHost(answerByLetter, { instances: 2, remainOnExit: true }, async ({ home, session }) => {
        await session.sendText("/close");
        await session.waitForPane((pane) => !/fx \d+\/\d+/.test(pane) && pane.includes("Run /help for commands"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("HOST_B last one");
        await session.waitForText("HOST_ANSWER_B", 30_000);
        const printed = await quitWith(session, "/close");
        const last = sessionHolding(home, "HOST_ANSWER_B");
        expect(last).not.toBeNull();
        expect(printed).toContain(`Resume this session with:\nfx --resume ${last}\n`);
      });
    },
    TIMEOUT,
  );

  test(
    "resuming any session of a host brings back its whole group, the named one first",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-restore-")));
      try {
        await withHost(answerByLetter, { instances: 3, remainOnExit: true, reuse: { home, workspace } }, async ({ session }) => {
          for (const [index, letter] of ["A", "B", "C"].entries()) {
            if (index > 0) {
              await switchAgent(session, index + 1);
              await session.waitForPane((pane) => pane.includes(`fx ${index + 1}/3`), 15_000);
              await session.waitForComposer(15_000);
            }
            await session.sendText(`HOST_${letter} first run`);
            await session.waitForText(`HOST_ANSWER_${letter}`, 30_000);
          }
          await quitWith(session, "/exit");
        });
        const [a, b, c] = ["A", "B", "C"].map((letter) => sessionHolding(home, `HOST_ANSWER_${letter}`)!);
        expect(hostRecords(home)).toEqual([[a, b, c]]);

        // Resume the second: it comes back first and on screen, the others
        // after it in their saved order, each with its own conversation.
        const bodies = await withHost(answerByLetter, { args: `--resume ${b}`, reuse: { home, workspace } }, async ({ session }) => {
          const first = await session.waitForPane((pane) => pane.includes("fx 1/3") && pane.includes("HOST_ANSWER_B"), 30_000);
          expect(shownAnswers(first)).toEqual(["HOST_ANSWER_B"]);
          await switchAgent(session, 2);
          const second = await session.waitForPane((pane) => pane.includes("fx 2/3") && pane.includes("HOST_ANSWER_A"), 15_000);
          expect(shownAnswers(second)).toEqual(["HOST_ANSWER_A"]);
          await switchAgent(session, 3);
          const third = await session.waitForPane((pane) => pane.includes("fx 3/3") && pane.includes("HOST_ANSWER_C"), 15_000);
          expect(shownAnswers(third)).toEqual(["HOST_ANSWER_C"]);
          // A restored instance carries on its own conversation.
          await switchAgent(session, 2);
          await session.waitForPane((pane) => pane.includes("fx 2/3"), 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("HOST_D carries on A");
          await session.waitForText("HOST_ANSWER_D", 30_000);
          await session.waitForPane(() => hostRecords(home).length === 1 && hostRecords(home)[0]![0] === b, 15_000);
          expect(hostRecords(home)).toEqual([[b, a, c]]);
        });
        const carried = bodies.find((body) => letterOf(body) === "D")!;
        expect(userTexts(carried).join("\n")).toContain("HOST_A first run");
        expect(userTexts(carried).join("\n")).not.toContain("HOST_B");
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "the host record follows the open instances, and a lone session resumes alone",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-record-")));
      try {
        await withHost(answerByLetter, { remainOnExit: true, reuse: { home, workspace } }, async ({ session }) => {
          await session.sendText("HOST_A alone");
          await session.waitForReplyAndTurnEnd("HOST_ANSWER_A", 30_000);
          expect(hostRecords(home)).toEqual([]);
          await session.sendText("/launch");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          // fx 2 joins the record once its first turn saves its session.
          await Bun.sleep(500);
          expect(hostRecords(home)).toEqual([]);
          await session.sendText("HOST_B second");
          await session.waitForText("HOST_ANSWER_B", 30_000);
          await session.waitForPane(() => hostRecords(home).length === 1 && hostRecords(home)[0]!.length === 2, 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("/close");
          await session.waitForPane((pane) => !/fx \d+\/\d+/.test(pane), 15_000);
          await session.waitForPane(() => hostRecords(home).length === 0, 15_000);
          await quitWith(session, "/exit");
        });
        const alone = sessionHolding(home, "HOST_ANSWER_A")!;
        await withHost(answerByLetter, { args: `--resume ${alone}`, reuse: { home, workspace } }, async ({ session }) => {
          const pane = await session.waitForPane((value) => value.includes("HOST_ANSWER_A"), 30_000);
          expect(pane).not.toMatch(/fx \d+\/\d+/);
        });
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );


  test(
    "the startup picker restores a group; in-app /resume and a missing session don't",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-picker-")));
      try {
        const [a, b, c] = await saveGroup(home, workspace);

        // The startup picker (`-r`): picking B brings back the whole group.
        await withHost(answerByLetter, { args: "-r", reuse: { home, workspace } }, async ({ session }) => {
          await session.waitForPane((pane) => pane.includes("Sessions 3"), 30_000);
          await session.sendLiteralText("HOST_B");
          await session.waitForPane((pane) => pane.includes("Sessions 1"), 15_000);
          await session.sendKeys("Enter");
          const first = await session.waitForPane((pane) => pane.includes("fx 1/3") && pane.includes("HOST_ANSWER_B"), 30_000);
          expect(shownAnswers(first)).toEqual(["HOST_ANSWER_B"]);
          await switchAgent(session, 2);
          await session.waitForPane((pane) => pane.includes("fx 2/3") && pane.includes("HOST_ANSWER_A"), 15_000);
          await quitWith(session, "/exit").catch(() => "");
        });

        // In-app /resume swaps one instance's session and brings back nothing
        // else.
        await withHost(answerByLetter, { reuse: { home, workspace } }, async ({ session }) => {
          await session.sendText("/resume");
          await session.waitForPane((pane) => /Sessions \d+/.test(pane), 15_000);
          await session.sendLiteralText("HOST_C");
          await session.waitForPane((pane) => pane.includes("Sessions 1"), 15_000);
          await session.sendKeys("Enter");
          const pane = await session.waitForPane((value) => value.includes("HOST_ANSWER_C"), 30_000);
          expect(pane).not.toMatch(/fx \d+\/\d+/);
          await Bun.sleep(500);
          expect(await session.capturePane()).not.toMatch(/fx \d+\/\d+/);
        });

        // A member whose session is gone is left out without a notice, the
        // rest come back, and the record follows.
        rmSync(join(home, ".fx", "sessions", "v2", a), { recursive: true, force: true });
        await withHost(answerByLetter, { args: `--resume ${b}`, reuse: { home, workspace } }, async ({ session }) => {
          const pane = await session.waitForPane((value) => value.includes("fx 1/2") && value.includes("HOST_ANSWER_B"), 30_000);
          expect(pane).not.toContain("Couldn't bring back");
          await switchAgent(session, "next");
          await session.waitForPane((value) => value.includes("fx 2/2") && value.includes("HOST_ANSWER_C"), 15_000);
          await session.waitForPane(() => hostRecords(home).some((ids) => ids.length === 2 && !ids.includes(a!)), 15_000);
        });
        expect(c).not.toBeNull();
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "an in-app /resume after an Esc on the startup picker into a conversation that saves no session brings back one session",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-picker-esc-")));
      const sessions = join(home, ".fx", "sessions");
      const aside = join(home, ".fx", "sessions-aside");
      try {
        await saveGroup(home, workspace);
        await withHost(answerByLetter, { args: "-r", reuse: { home, workspace } }, async ({ session }) => {
          await session.waitForPane((pane) => pane.includes("Sessions 3"), 30_000);
          // With the store unusable, the Esc leaves a conversation that
          // saves no session.
          renameSync(sessions, aside);
          writeFileSync(sessions, "not a folder\n");
          await session.sendKeys("Escape");
          await session.waitForText("continuing non-durably", 15_000);
          rmSync(sessions);
          renameSync(aside, sessions);
          await session.sendText("/resume");
          await session.waitForPane((pane) => /Sessions \d+/.test(pane), 15_000);
          await session.sendLiteralText("HOST_C");
          await session.waitForPane((pane) => pane.includes("Sessions 1"), 15_000);
          await session.sendKeys("Enter");
          const pane = await session.waitForPane((value) => value.includes("HOST_ANSWER_C"), 30_000);
          expect(pane).not.toMatch(/fx \d+\/\d+/);
          await Bun.sleep(500);
          expect(await session.capturePane()).not.toMatch(/fx \d+\/\d+/);
        });
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/exit ends every instance, and each kept its own saved session",
    async () => {
      await withHost(answerByLetter, { instances: 3 }, async ({ home, session }) => {
        for (const [index, letter] of ["A", "B", "C"].entries()) {
          if (index > 0) {
            await switchAgent(session, index + 1);
            await session.waitForPane((pane) => pane.includes(`fx ${index + 1}/3`), 15_000);
            await session.waitForComposer(15_000);
          }
          await session.sendText(`HOST_${letter} saved`);
          await session.waitForText(`HOST_ANSWER_${letter}`, 30_000);
        }
        await session.sendText("/exit");
        await session.waitForSessionEnd(15_000);
        const sessions = join(home, ".fx", "sessions", "v2");
        expect(existsSync(sessions)).toBe(true);
        expect(readdirSync(sessions).filter((id) => !id.startsWith(".") && statSync(join(sessions, id)).isDirectory()).length).toBe(3);
      });
    },
    TIMEOUT,
  );

  test(
    "a launched instance's subagents work under that instance",
    async () => {
      const request = { action: "message", agent: "helper", message: "TREE_TASK make the marker" };
      // The helper answers only once fx 2 has saved the turn that sent its
      // message, so its report starts the next turn instead of joining that
      // one before its receipt. The hold is checked even when the
      // run fails, so a failed hold names itself, not the pane timeout it
      // leads to.
      let hold: ReturnType<typeof holdChildAnswerInOrder> | undefined;
      const bodies = await withHost(async (body) => {
        const texts = userTexts(body);
        // The subagent's report starts the instance's next turn.
        if (reportTurn(body)) {
          return text("tree_main_reported", "TREE_MAIN_REPORTED");
        }
        if (texts.join("\n").includes("TREE_TASK")) {
          if (answered(body)) {
            const refused = await hold?.answer();
            if (refused) return refused;
            return text("tree_child_done", "TREE_CHILD_DONE");
          }
          return call("tree_touch", "shell", { request: { action: "run", yield_time_ms: 30_000, timeout_ms: 600_000, command: "touch tree-marker" } });
        }
        if (texts.join("\n").includes("TREE_USER")) {
          if (answered(body)) {
            await hold?.childAsked();
            return text("tree_main_final", "TREE_MAIN_FINAL");
          }
          hold?.message();
          return call("tree_sub", "subagent", { request });
        }
        return answerByLetter(body);
      }, { instances: 2, env: { FX_PERMISSION_MODE: "full-access" } }, async ({ home, workspace, session }) => {
        hold = holdChildAnswerInOrder(home);
        await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("TREE_USER start a helper");
        await session.waitForText("TREE_MAIN_FINAL", 45_000);
        // The report comes once the subagent's command ran, under fx 2's
        // authority rather than none.
        await session.waitForText("TREE_MAIN_REPORTED", 45_000);
        expect(existsSync(join(workspace, "tree-marker"))).toBe(true);
      }).finally(() => hold?.checkWait());
      hold!.check(1);
      const child = bodies.filter((body) => userTexts(body).join("\n").includes("TREE_TASK"));
      expect(child.length).toBeGreaterThan(0);
      expect(toolNames(child[0])).toContain("shell");
    },
    TIMEOUT * 2,
  );

  test(
    "/close ends an instance's working subagent with no report, and reopening that session runs none",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-close-tree-")));
      const releases: Array<() => void> = [];
      let reportTurns = 0;
      const respond = (body: string): Response | Promise<Response> => {
        const texts = userTexts(body);
        if (reportTurn(body)) {
          reportTurns += 1;
          return text("close_reported", "CLOSE_MAIN_REPORTED");
        }
        // The subagent's request waits until the test ends.
        if (texts.join("\n").includes("SLOW_TASK")) {
          return new Promise((resolve) => releases.push(() => resolve(text("slow_done", "SLOW_DONE"))));
        }
        if (texts.at(-1)?.includes("CLOSE_USER")) {
          if (answered(body)) return text("close_final", "CLOSE_MAIN_FINAL");
          return call("close_sub", "subagent", { request: { action: "message", agent: "slowpoke", message: "SLOW_TASK take your time" } });
        }
        return answerByLetter(body);
      };
      try {
        let closedId = "";
        await withHost(respond, { instances: 2, env: { FX_PERMISSION_MODE: "full-access" }, reuse: { home, workspace } }, async ({ session }) => {
          await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("HOST_A saved");
          await session.waitForText("HOST_ANSWER_A", 30_000);
          await switchAgent(session, "next");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("CLOSE_USER start a slow helper");
          await session.waitForReplyAndTurnEnd("CLOSE_MAIN_FINAL", 45_000);
          await session.waitForPane(() => releases.length > 0 && hostRecords(home).some((ids) => ids.length === 2), 15_000);
          closedId = hostRecords(home).find((ids) => ids.length === 2)![1]!;
          // Closed while slowpoke still works.
          await session.sendText("/close");
          await session.waitForPane(() => hostRecords(home).every((ids) => !ids.includes(closedId)), 15_000);
          await session.waitForComposer(15_000);
          await Bun.sleep(500);
          await session.sendText("/exit");
          expect(await session.waitForSessionEnd(15_000)).toBe(true);
        });
        expect(reportTurns).toBe(0);
        // slowpoke's work ended cancelled, and owes the closed tree nothing.
        const finishes = (endedLogLines(home, closedId) as any[]).filter((line) => line.kind === "child_finished");
        expect(finishes.map((line) => line.outcome)).toEqual(["cancelled"]);
        expect(JSON.stringify(finishes[0])).not.toMatch(/report\\?"\s*:\s*true/);

        // Reopening the closed session by hand brings back its turns and
        // runs no report turn.
        await withHost(respond, { args: `--resume ${closedId}`, reuse: { home, workspace } }, async ({ session }) => {
          await session.waitForPane((pane) => pane.includes("CLOSE_MAIN_FINAL"), 30_000);
          await session.waitForComposer(15_000);
          await Bun.sleep(1500);
          expect(await session.capturePane()).not.toContain("CLOSE_MAIN_REPORTED");
        });
        expect(reportTurns).toBe(0);
      } finally {
        for (const release of releases) release();
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "/new in a launched instance stops its working subagent first, and the instance goes on (D97)",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-switch-tree-")));
      const releases: Array<() => void> = [];
      const respond = (body: string): Response | Promise<Response> => {
        const texts = userTexts(body);
        if (reportTurn(body)) {
          return text("switch_reported", "SWITCH_MAIN_REPORTED");
        }
        // The subagent's request waits until the test ends.
        if (texts.join("\n").includes("SLOW_TASK")) {
          return new Promise((resolve) => releases.push(() => resolve(text("slow_done", "SLOW_DONE"))));
        }
        if (texts.at(-1)?.includes("SWITCH_USER")) {
          if (answered(body)) return text("switch_final", "SWITCH_MAIN_FINAL");
          return call("switch_sub", "subagent", { request: { action: "message", agent: "slowpoke", message: "SLOW_TASK take your time" } });
        }
        if (texts.at(-1)?.includes("AFTER_NEW")) return text("after_new", "AFTER_NEW_ANSWER");
        return answerByLetter(body);
      };
      try {
        let oldId = "";
        await withHost(respond, { instances: 2, env: { FX_PERMISSION_MODE: "full-access" }, reuse: { home, workspace } }, async ({ session }) => {
          await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("HOST_A saved");
          await session.waitForText("HOST_ANSWER_A", 30_000);
          await switchAgent(session, "next");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("SWITCH_USER start a slow helper");
          await session.waitForReplyAndTurnEnd("SWITCH_MAIN_FINAL", 45_000);
          await session.waitForPane(() => releases.length > 0 && hostRecords(home).some((ids) => ids.length === 2), 15_000);
          oldId = hostRecords(home).find((ids) => ids.length === 2)![1]!;
          // A new session in fx 2 while slowpoke still works.
          await session.sendText("/new");
          await session.waitForText("stopped 1 running subagent task", 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("AFTER_NEW go on");
          await session.waitForReplyAndTurnEnd("AFTER_NEW_ANSWER", 30_000);
          // fx 2 moved to its new session, and fx 1 kept its own.
          await session.waitForPane(() => hostRecords(home).some((ids) => ids.length === 2 && ids[1] !== oldId), 15_000);
          await session.sendText("/exit");
          await session.waitForSessionEnd(15_000);
        });
        // slowpoke's work ended cancelled, and slowpoke stays in the old session.
        const log = endedLogLines(home, oldId) as any[];
        const finishes = log.filter((line) => line.kind === "child_finished");
        expect(finishes.map((line) => line.outcome)).toEqual(["cancelled"]);
        expect(JSON.stringify(finishes[0].data ?? "")).not.toContain('\\"closed\\":true');
      } finally {
        for (const release of releases) release();
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "a restored later instance lists its subagents under it again, with their conversations",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-restore-tree-")));
      // The keeper's turn answers only once fx 2 has saved the turn that sent
      // its task, so its report starts a turn of its own.
      let hold: ReturnType<typeof holdChildAnswerInOrder> | undefined;
      const respond = async (body: string): Promise<Response> => {
        const texts = userTexts(body);
        if (reportTurn(body)) {
          return text("keep_reported", "KEEP_MAIN_REPORTED");
        }
        if (texts.join("\n").includes("KEEP_TASK")) {
          // Only the keeper's turn carries tools; its title request answers at once.
          const refused = toolNames(body).length > 0 ? await hold?.answer() : undefined;
          return refused ?? text("keep_child", "KEEP_CHILD_DONE");
        }
        if (texts.at(-1)?.includes("KEEP_USER")) {
          if (answered(body)) {
            await hold?.childAsked();
            return text("keep_final", "KEEP_MAIN_FINAL");
          }
          hold?.message();
          return call("keep_sub", "subagent", { request: { action: "message", agent: "keeper", message: "KEEP_TASK note it" } });
        }
        return answerByLetter(body);
      };
      try {
        await withHost(respond, { instances: 2, env: { FX_PERMISSION_MODE: "full-access" }, reuse: { home, workspace } }, async ({ session }) => {
          hold = holdChildAnswerInOrder(home);
          await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("HOST_A saved");
          // fx 1's turn must be saved before fx 2 sends its message, since
          // the hold counts every root session's turns.
          await session.waitForReplyAndTurnEnd("HOST_ANSWER_A", 30_000);
          await switchAgent(session, "next");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("KEEP_USER start a keeper");
          await session.waitForReplyAndTurnEnd("KEEP_MAIN_REPORTED", 45_000);
          // The report came in a turn of its own, after fx 2's reply.
          expect(await session.capturePane()).toContain("KEEP_MAIN_FINAL");
          await session.sendText("/exit");
          await session.waitForSessionEnd(15_000);
        }).finally(() => hold?.checkWait());
        hold!.check(1);
        const group = hostRecords(home).find((ids) => ids.length === 2);
        expect(group).toBeDefined();

        // Resuming the first instance's session brings back fx 2 as a later
        // instance, and keeper comes back under it, idle, with its turn.
        await withHost(respond, { args: `--resume ${group![0]}`, reuse: { home, workspace } }, async ({ session }) => {
          await session.waitForPane((pane) => pane.includes("fx 1/2") && pane.includes("HOST_ANSWER_A"), 30_000);
          await switchAgent(session, "next");
          await session.waitForPane((pane) => pane.includes("fx 2/2") && pane.includes("KEEP_MAIN_REPORTED"), 15_000);
          await switchAgent(session, "next");
          const keeper = await session.waitForPane((pane) => pane.includes("KEEP_CHILD_DONE") && !pane.includes("fx 1/2"), 15_000);
          expect(keeper).toContain("KEEP_TASK");
        });
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "a subagent without a profile copies its instance, and one with a profile gets what the profile says",
    async () => {
      let home = "";
      // Each child answers only once fx 2 has saved the turn that sent its
      // message, as in "a launched instance's subagents work under that
      // instance".
      let hold: ReturnType<typeof holdChildAnswerInOrder> | undefined;
      const bodies = await withHost(async (body) => {
        const texts = userTexts(body).join("\n");
        // Only a child's turn carries tools; its title request answers at once.
        if (texts.includes("TREE_PLAIN_TASK")) {
          const refused = toolNames(body).length > 0 ? await hold?.answer() : undefined;
          return refused ?? text("plain_done", "TREE_PLAIN_DONE");
        }
        if (texts.includes("TREE_BUILDER_TASK")) {
          const refused = toolNames(body).length > 0 ? await hold?.answer() : undefined;
          return refused ?? text("builder_done", "TREE_BUILDER_DONE");
        }
        const last = userTexts(body).at(-1) ?? "";
        if (last.includes("TREE_USER_PLAIN")) {
          if (answered(body)) {
            await hold?.childAsked();
            return text("plain_final", "TREE_PLAIN_FINAL");
          }
          hold?.message();
          return call("plain_sub", "subagent", { request: { action: "message", agent: "plain", message: "TREE_PLAIN_TASK" } });
        }
        if (last.includes("TREE_USER_BUILDER")) {
          if (answered(body)) {
            await hold?.childAsked();
            return text("builder_final", "TREE_BUILDER_FINAL");
          }
          hold?.message();
          return call("builder_sub", "subagent", { request: { action: "message", agent: "builder", profile: "builder", message: "TREE_BUILDER_TASK" } });
        }
        return answerByLetter(body);
      }, { env: { FX_PERMISSION_MODE: "full-access" } }, async ({ home: testHome, session }) => {
        home = testHome;
        hold = holdChildAnswerInOrder(home);
        writeProfile(home, "noshell", { description: "Everything but the shell", tools: ["*", "!shell"] });
        writeProfile(home, "builder", { description: "Builds things with every tool", tools: ["*"] });
        await session.sendText("/launch noshell");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        const savedBeforePlain = committedRootTurns(home);
        await session.sendText("TREE_USER_PLAIN start a plain helper");
        await session.waitForReplyAndTurnEnd("TREE_PLAIN_FINAL", 45_000);
        // The plain helper's report starts fx 2's next turn. The builder's
        // hold counts from after both turns, so that turn's save cannot let
        // the builder answer early.
        await waitForRootTurnCommitted(home, savedBeforePlain + 1, 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("TREE_USER_BUILDER start a builder");
        // Main's reply waits for the builder's request, so the builder has
        // asked once it shows.
        await session.waitForReplyAndTurnEnd("TREE_BUILDER_FINAL", 45_000);
        // The builder's answer still waits for that turn's save. Its report
        // starts fx 2's next turn, so once that turn is saved the answer went
        // out, before withHost stops the gateway and removes the home.
        await waitForRootTurnCommitted(home, savedBeforePlain + 3, 15_000);
      }).finally(() => hold?.checkWait());
      hold!.check(2);
      const holding = (marker: string) => bodies.filter((body) => userTexts(body).join("\n").includes(marker));
      // fx 2 runs in its profile, without the shell.
      const instance = holding("TREE_USER_PLAIN").filter((body) => !userTexts(body).join("\n").includes("TREE_PLAIN_TASK"));
      expect(instance.length).toBeGreaterThan(0);
      expect(toolNames(instance[0])).not.toContain("shell");
      // With no profile, its subagent is a copy of it.
      const plain = holding("TREE_PLAIN_TASK");
      expect(plain.length).toBeGreaterThan(0);
      expect(toolNames(plain[0])).not.toContain("shell");
      expect(toolNames(plain[0])).toContain("read_file");
      // With a profile, the profile decides, even past fx 2's tools.
      const builder = holding("TREE_BUILDER_TASK");
      expect(builder.length).toBeGreaterThan(0);
      expect(toolNames(builder[0])).toContain("shell");
    },
    TIMEOUT,
  );


  test(
    "a subagent whose profile lists a tool placed behind toolbox keeps toolbox to reach it",
    async () => {
      // The finder's turn answers only once main has saved the turn that sent
      // its task, so its report cannot join that turn.
      let hold: ReturnType<typeof holdChildAnswerInOrder> | undefined;
      const bodies = await withHost(async (body) => {
        const texts = userTexts(body).join("\n");
        if (reportTurn(body)) return text("finder_reported", "TREE_FINDER_REPORTED");
        if (texts.includes("TREE_FINDER_TASK")) {
          // The child's title request carries its task too, before or after
          // its model request; only a request with tools is the child's turn.
          if (toolNames(body).length > 0) {
            const refused = await hold?.answer();
            if (refused) return refused;
          }
          return text("finder_done", "TREE_FINDER_DONE");
        }
        const last = userTexts(body).at(-1) ?? "";
        if (last.includes("TREE_USER_FINDER")) {
          if (answered(body)) {
            await hold?.childAsked();
            return text("finder_final", "TREE_FINDER_FINAL");
          }
          hold?.message();
          return call("finder_sub", "subagent", { request: { action: "message", agent: "finder", profile: "finder", message: "TREE_FINDER_TASK" } });
        }
        return answerByLetter(body);
      }, { args: "--tool-placement glob_files=on_demand", env: { FX_PERMISSION_MODE: "full-access" } }, async ({ home, session }) => {
        writeProfile(home, "finder", { description: "Finds files", tools: ["glob_files"] });
        hold = holdChildAnswerInOrder(home);
        await session.sendText("TREE_USER_FINDER start a finder");
        // Main's reply waits for the finder's request, so the finder has
        // asked once it shows.
        await session.waitForReplyAndTurnEnd("TREE_FINDER_FINAL", 45_000);
        // The finder's answer still waits for that turn's save. Its report
        // starts main's next turn, so once that turn ends the answer went
        // out, before withHost stops the gateway and removes the home.
        await session.waitForReplyAndTurnEnd("TREE_FINDER_REPORTED", 45_000);
      }).finally(() => hold?.checkWait());
      hold!.check(1);
      // The child is shown what its run was admitted with: glob_files sits
      // behind toolbox for this run, so it keeps toolbox to run it. Its
      // title request carries the task too, but no tools.
      const child = bodies.filter((body) => userTexts(body).join("\n").includes("TREE_FINDER_TASK") && toolNames(body).length > 0);
      expect(child.length).toBeGreaterThan(0);
      expect(toolNames(child[0]!)).toContain("toolbox");
      expect(toolNames(child[0]!)).not.toContain("glob_files");
    },
    TIMEOUT,
  );

  test(
    "a launched instance's subagent asks that instance's agent, not the person or main",
    async () => {
      // Every request: the text the turn's agent was last given, and whether the
      // body carries the note an instance's agent gets when its child asks.
      const requests: Array<{ note: boolean; first: boolean; second: boolean }> = [];
      await withHost((body) => {
        const latest = userTexts(body).at(-1) ?? "";
        requests.push({
          note: body.includes("I wait for your approval to run"),
          first: body.includes("RULE_A_FIRST"),
          second: body.includes("RULE_A_USER"),
        });
        if (latest.includes("I wait for your approval to run")) {
          return call("rule_a_approve", "subagent", { request: { action: "approve", agent: "writer" } });
        }
        if (latest.includes("RULE_A_USER")) {
          if (answered(body)) return text("rule_a_done", "RULE_A_DONE");
          return call("rule_a_sub", "subagent", { request: { action: "message", agent: "writer", profile: "writer", message: "RULE_A_WRITE" } });
        }
        if (latest.includes("RULE_A_WRITE")) {
          if (answered(body)) return text("rule_a_child_done", "RULE_A_CHILD_DONE");
          return call("rule_a_write", "write_file", { path: "rule-a.txt", content: "RULE_A\n" });
        }
        return answerByLetter(body);
      }, { instances: 2 }, async ({ home, workspace, session }) => {
        writeProfile(home, "writer", { description: "Writes one file", tools: ["read_file", "write_file"], permission_mode: "ask" });
        await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        // Main's conversation gets its own marker, so each request can be
        // classified by whose conversation it belongs to.
        await session.waitForComposer(15_000);
        await session.sendText("RULE_A_FIRST hello");
        await session.waitForComposer(30_000);
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        // fx 2's agent starts the child with its real task, so the request is
        // parent-routed: its agent answers, and no screen shows it.
        await session.sendText("RULE_A_USER write the file");
        await waitUntil("the child's write", () => existsSync(join(workspace, "rule-a.txt")), 30_000, session);
        expect(readFileSync(join(workspace, "rule-a.txt"), "utf8")).toBe("RULE_A\n");
        const second = await session.capturePane();
        expect(second).not.toContain("needs permission");
        // The first instance never sees the request either.
        await switchAgent(session, 1);
        const first = await session.capturePane();
        expect(first).toContain("fx 1/2");
        expect(first).not.toContain("needs permission");
        expect(first).not.toContain("Subagent writer needs permission");
        // The note went to the instance's agent: some request carries it, and the
        // text that request's agent was last given is not one of main's turns.
        const notes = requests.filter((entry) => entry.note);
        expect(notes.length).toBeGreaterThan(0);
        // The note reaches the launched instance's agent, and never main.
        expect(notes.every((entry) => entry.second && !entry.first)).toBe(true);
        expect(requests.some((entry) => entry.first && entry.note)).toBe(false);
      });
    },
    TIMEOUT,
  );

  test(
    "a launched instance's subagent asks on that instance's screen, not the first's",
    async () => {
      // The writer's first turn answers only once fx 2 has saved the turn
      // that sent its task, so its report starts a turn of its own.
      let hold: ReturnType<typeof holdChildAnswer> | undefined;
      await withHost(async (body) => {
        const texts = userTexts(body).join("\n");
        if (texts.includes("TREE_READY") && !texts.includes("TREE_LEND_TASK")) {
          // Only the writer's turn carries tools; its title request answers at once.
          const refused = toolNames(body).length > 0 ? await hold?.wait() : undefined;
          return refused ?? text("lend_ready", "TREE_CHILD_READY");
        }
        if (reportTurn(body)) return text("lend_main_reported", "TREE_LEND_MAIN_REPORTED");
        if (texts.includes("TREE_LEND_TASK")) {
          if (answered(body)) return text("lend_child_done", "TREE_LEND_CHILD_DONE");
          return call("lend_write", "write_file", { path: "lent.txt", content: "TREE_LENT\n" });
        }
        if (texts.includes("TREE_LEND_USER")) {
          if (answered(body)) return text("lend_main_done", "TREE_LEND_MAIN_DONE");
          return call("lend_sub", "subagent", { request: { action: "message", agent: "writer", profile: "writer", message: "TREE_READY" } });
        }
        return answerByLetter(body);
      }, { instances: 2 }, async ({ home, workspace, session }) => {
        writeProfile(home, "writer", { description: "Writes one file", tools: ["read_file", "write_file"], permission_mode: "ask" });
        await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        hold = holdChildAnswer(home);
        hold.mark();
        await session.sendText("TREE_LEND_USER write the file");
        // The writer's turn is the person's, typed on its own screen; its
        // approval is then lent to the launched instance's screen.
        await showAgentAfter(session, "fx 2", "writer");
        await session.waitForPane((pane) => pane.includes("TREE_CHILD_READY"), 30_000);
        await session.sendText("TREE_LEND_TASK write the file");
        await showNamedAgent(session, "fx 2");
        // fx 2's own screen, shown by its conversation, holds its subagent's
        // approval, which replaces the footer while it waits.
        await session.waitForPane((pane) => pane.includes("TREE_LEND_USER") && pane.includes("Subagent writer needs permission"), 30_000);

        // The first instance shows only the note that it waits.
        await switchAgent(session, 1);
        const first = await session.waitForPane((pane) => pane.includes("fx 1/2") && pane.includes("writer needs approval"), 15_000);
        expect(first).not.toContain("Subagent writer needs permission");

        // Back on fx 2, the answer there reaches the subagent.
        expect(first).not.toContain("TREE_LEND_USER");
        await switchAgent(session, 2);
        await session.waitForPane((pane) => pane.includes("TREE_LEND_USER") && pane.includes("Subagent writer needs permission"), 15_000);
        await session.sendKeys("1");
        // fx 2's reply is already on screen before the approval, so the test
        // waits for the write the approval lets through.
        await waitUntil("the subagent's write", () => existsSync(join(workspace, "lent.txt")), 30_000, session);
        expect(readFileSync(join(workspace, "lent.txt"), "utf8")).toBe("TREE_LENT\n");
      }).finally(() => hold?.check());
    },
    TIMEOUT,
  );


  test(
    "an instance's profile decides which MCP servers it can use",
    async () => {
      const fixture = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
      // Open the fixture's tool and run it, or run it without opening it
      // first, then finish.
      const respond = (direct: boolean) => (body: string): Response => {
        const request = JSON.parse(body) as { prompt?: Array<{ role?: string }> };
        const results = (request.prompt ?? []).filter((message) => message.role === "tool").length;
        if (!direct && results === 0) return call("select_mcp", "toolbox", { open: "mcp_fixture_echo" });
        if (results === (direct ? 0 : 1)) return call("call_mcp", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "hello" } });
        return text("mcp_done", "TREE_MCP_DONE");
      };
      for (const [profile, servers, reaches, direct] of [
        ["nomcp", [], false, false],
        ["withmcp", ["fixture"], true, false],
        ["nomcp", [], false, true],
        ["withmcp", ["fixture"], true, true],
      ] as const) {
        const home = createIsolatedTestHome();
        const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-mcp-")));
        try {
          mkdirSync(join(home, ".fx"), { recursive: true });
          writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({
            // The shell can ask a server for input, and the fixture checks it says so.
            mcp: { fixture: { type: "local", command: [process.execPath, fixture], enabled: true, environment: { FX_MCP_EXPECT_ELICITATION: "both" } } },
          }));
          writeProfile(home, profile, { description: "Checks MCP access", mcp_servers: servers });
          const bodies = await withHost(respond(direct), {
            args: `--profile ${profile}`,
            env: { FX_PERMISSION_MODE: "full-access" },
            reuse: { home, workspace },
          }, async ({ session }) => {
            await session.sendText("TREE_MCP_USER call the fixture");
            await session.waitForText("TREE_MCP_DONE", 45_000);
          });
          // The fixture's answer reaches the model only when the profile
          // names its server, whether or not the model selected the tool,
          // and its toolbox menu lists the server only then.
          expect((bodies.at(-1) ?? "").includes("MODERN_MCP_TOOL_RESULT")).toBe(reaches);
          expect((bodies[0] ?? "").includes("MCP servers\\n- fixture")).toBe(reaches);
        } finally {
          cleanupIsolatedTestHome(home);
          rmSync(workspace, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT * 4,
  );


  test(
    "fx --profile whose tools list one placed behind toolbox starts with toolbox to reach it",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-placed-")));
      try {
        mkdirSync(join(home, ".fx"), { recursive: true });
        writeProfile(home, "finder", { description: "Finds files", tools: ["glob_files"] });
        // The profile is read before the flag places glob_files behind
        // toolbox, so main's tools must be decided again once it is.
        const bodies = await withHost(() => text("answer_placed", "HOST_PLACED_DONE"), {
          args: "--profile finder --tool-placement glob_files=on_demand",
          reuse: { home, workspace },
        }, async ({ session }) => {
          await session.sendText("HOST_PLACED_USER list the files");
          await session.waitForText("HOST_PLACED_DONE", 45_000);
        });
        const first = bodies.find((body) => toolNames(body).length > 0);
        expect(first).toBeDefined();
        expect(toolNames(first!)).toContain("toolbox");
        expect(toolNames(first!)).not.toContain("glob_files");
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a launched instance's model and speed changes reach its own turns and no other's",
    async () => {
      for (const launch of ["instances", "launch"] as const) {
        const requests: Array<{ body: string; headers: Headers }> = [];
        await withHost(echoMarker, {
          args: `${launch === "instances" ? "--instances 2 " : ""}--model openai/gpt-5 --effort high --fast`,
          env: { FX_MODEL: undefined },
          models: PREFERENCE_MODELS,
          requests,
        }, async ({ session }) => {
          await promptMarker(session, "FIRST_BEFORE");
          if (launch === "instances") {
            await switchAgent(session, "next");
          } else {
            await session.sendText("/launch");
          }
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("/model other/model low normal");
          await session.waitForText("Switched to other/model", 15_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "SECOND_AFTER");
          await switchAgent(session, "previous");
          await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "FIRST_AFTER");
        });
        expect(preferencesOf(requests, "SECOND_AFTER"), launch).toEqual({ model: "other/model", reasoning: "low", speed: null });
        expect(preferencesOf(requests, "FIRST_AFTER"), launch).toEqual({ model: "openai/gpt-5", reasoning: "high", speed: "fast" });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "/effort sets the effort of the instance on screen and no other's",
    async () => {
      const requests: Array<{ body: string; headers: Headers }> = [];
      await withHost(echoMarker, {
        args: "--instances 2 --model openai/gpt-5 --effort high",
        env: { FX_MODEL: undefined },
        models: PREFERENCE_MODELS,
        requests,
      }, async ({ session }) => {
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("/effort low");
        await session.waitForText("Reasoning effort set to", 15_000);
        await session.waitForComposer(15_000);
        await promptMarker(session, "EFFORT_SECOND");
        await switchAgent(session, "previous");
        await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        await session.waitForComposer(15_000);
        await promptMarker(session, "EFFORT_FIRST");
      });
      expect(preferencesOf(requests, "EFFORT_SECOND")?.reasoning).toBe("low");
      expect(preferencesOf(requests, "EFFORT_FIRST")?.reasoning).toBe("high");
    },
    TIMEOUT,
  );

  test(
    "an unlisted launch --model under --instances 2 runs in each instance, and each says once, on its own screen, that it is not kept",
    async () => {
      const requests: Array<{ body: string; headers: Headers }> = [];
      const note = "--model openai/unlisted is not kept for this session";
      const notes = async (session: TmuxSession) => (await session.captureFullScrollback()).split(note).length - 1;
      await withHost(echoMarker, {
        args: "--instances 2 --model openai/unlisted",
        env: { FX_MODEL: undefined },
        models: PREFERENCE_MODELS,
        requests,
      }, async ({ session }) => {
        await session.waitForText(note, 15_000);
        await promptMarker(session, "UNLISTED_FIRST");
        expect(await notes(session)).toBe(1);
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        await session.waitForText(note, 15_000);
        await promptMarker(session, "UNLISTED_SECOND");
        expect(await notes(session)).toBe(1);
      });
      expect(preferencesOf(requests, "UNLISTED_FIRST")?.model).toBe("openai/unlisted");
      expect(preferencesOf(requests, "UNLISTED_SECOND")?.model).toBe("openai/unlisted");
    },
    TIMEOUT * 2,
  );

  test(
    "FX_MODEL runs in every instance of an --instances 2 --provider launch, while each session keeps the provider's settings model",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-env-model-")));
      try {
        const requests: Array<{ body: string; headers: Headers }> = [];
        const settings = { model: "openai/gpt-5" };
        await withHost(echoMarker, {
          args: "--instances 2 --provider gateway",
          env: { FX_MODEL: "other/model" },
          models: PREFERENCE_MODELS,
          requests,
          reuse: { home, workspace },
          settings,
        }, async ({ session }) => {
          await promptMarker(session, "ENV_FIRST");
          await switchAgent(session, "next");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "ENV_SECOND");
        });
        expect(preferencesOf(requests, "ENV_FIRST")?.model).toBe("other/model");
        expect(preferencesOf(requests, "ENV_SECOND")?.model).toBe("other/model");
        const second = sessionHolding(home, "DONE_ENV_SECOND")!;
        const after: Array<{ body: string; headers: Headers }> = [];
        await withHost(echoMarker, { args: `--resume ${second}`, env: { FX_MODEL: undefined }, models: PREFERENCE_MODELS, requests: after, reuse: { home, workspace }, settings }, async ({ session }) => {
          await session.waitForPane((pane) => pane.includes("DONE_ENV_SECOND"), 30_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "ENV_RESUMED");
        });
        expect(preferencesOf(after, "ENV_RESUMED")?.model).toBe("openai/gpt-5");
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "/launch <profile> uses the profile's model unless the process chose one",
    async () => {
      for (const [fxModel, expected] of [[undefined, "profile/model"], ["openai/gpt-5", "openai/gpt-5"]] as const) {
        const requests: Array<{ body: string; headers: Headers }> = [];
        await withHost(echoMarker, { env: { FX_MODEL: fxModel }, models: PREFERENCE_MODELS, requests }, async ({ home, session }) => {
          writeProfile(home, "chooser", { description: "Chooses a model", model: "profile/model", effort: "high" });
          await session.sendText("/launch chooser");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "PROFILE_LAUNCH");
        });
        const launched = preferencesOf(requests, "PROFILE_LAUNCH");
        expect(launched?.model, String(fxModel)).toBe(expected);
        expect(launched?.reasoning, String(fxModel)).toBe("high");
      }
    },
    TIMEOUT * 2,
  );

  test(
    "/launch <profile> under fx --profile starts in the launched profile's model and effort",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-launch-in-profile-")));
      try {
        writeProfile(home, "first", { description: "The launch profile", model: "other/model", effort: "low" });
        writeProfile(home, "chooser", { description: "Chooses a model", model: "profile/model", effort: "high" });
        writeProfile(home, "plain", { description: "Sets no model or effort" });
        const requests: Array<{ body: string; headers: Headers }> = [];
        await withHost(echoMarker, { args: "--profile first", env: { FX_MODEL: undefined }, models: PREFERENCE_MODELS, requests, reuse: { home, workspace } }, async ({ session }) => {
          await promptMarker(session, "FIRST_PROFILE");
          for (const [command, count, marker] of [
            ["/launch chooser", 2, "CHOOSER_LAUNCH"],
            ["/launch plain", 3, "PLAIN_LAUNCH"],
            ["/launch", 4, "SAME_LAUNCH"],
          ] as const) {
            await session.sendText(command);
            await session.waitForPane((pane) => pane.includes(`fx ${count}/${count}`), 15_000);
            await session.waitForComposer(15_000);
            await promptMarker(session, marker);
          }
        });
        expect(preferencesOf(requests, "FIRST_PROFILE")).toMatchObject({ model: "other/model", reasoning: "low" });
        expect(preferencesOf(requests, "CHOOSER_LAUNCH")).toMatchObject({ model: "profile/model", reasoning: "high" });
        // A profile without a model or effort starts from the user's, not
        // the first instance's profile.
        const plain = preferencesOf(requests, "PLAIN_LAUNCH");
        expect(plain?.model).not.toBe("other/model");
        expect(plain?.reasoning).toBeNull();
        // `/launch` alone starts another instance in the launch profile.
        expect(preferencesOf(requests, "SAME_LAUNCH")).toMatchObject({ model: "other/model", reasoning: "low" });
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "/launch <profile> under fx --profile fits a saved effort the model does not list without a notice, as no launch --effort",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-launch-saved-effort-")));
      try {
        writeProfile(home, "first", { description: "The launch profile", model: "other/model", effort: "low" });
        writeProfile(home, "plain", { description: "Sets no model or effort" });
        const requests: Array<{ body: string; headers: Headers }> = [];
        await withHost(echoMarker, { args: "--profile first", env: { FX_MODEL: undefined }, models: PREFERENCE_MODELS, requests, reuse: { home, workspace }, settings: { model: "openai/gpt-5", effort: "xhigh" } }, async ({ session }) => {
          await promptMarker(session, "FIRST_PROFILE");
          await session.sendText("/launch plain");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "PLAIN_LAUNCH");
          expect(await session.captureFullScrollback()).not.toContain("is not available for model");
        });
        expect(preferencesOf(requests, "FIRST_PROFILE")).toMatchObject({ model: "other/model", reasoning: "low" });
        // The plain instance runs in the saved model at the saved xhigh,
        // which its requests fit to high, the model's highest level, as a
        // saved effort always does.
        expect(preferencesOf(requests, "PLAIN_LAUNCH")).toMatchObject({ model: "openai/gpt-5", reasoning: "high" });
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "/launch <profile> under a launch --effort its model does not list falls back to the profile's effort, not the saved one",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-launch-unlisted-effort-")));
      try {
        writeProfile(home, "chooser", { description: "Chooses a model", model: "profile/model", effort: "medium" });
        const requests: Array<{ body: string; headers: Headers }> = [];
        await withHost(echoMarker, { args: "--effort xhigh", env: { FX_MODEL: undefined }, models: PREFERENCE_MODELS, requests, reuse: { home, workspace }, settings: { model: "openai/gpt-5", effort: "low" } }, async ({ session }) => {
          await promptMarker(session, "FIRST_UNLISTED");
          await session.sendText("/launch chooser");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "CHOOSER_LAUNCH");
          // The launched instance says the level is not listed; its notice
          // goes on to the effort it uses instead.
          await session.waitForText('Reasoning effort "xhigh" is not available for model "profile/model"', 15_000);
        });
        // No model lists xhigh: the first instance falls back to the saved
        // effort, and the launched one to its profile's.
        expect(preferencesOf(requests, "FIRST_UNLISTED")).toMatchObject({ model: "openai/gpt-5", reasoning: "low" });
        expect(preferencesOf(requests, "CHOOSER_LAUNCH")).toMatchObject({ model: "profile/model", reasoning: "medium" });
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "a group started in profiles resumes each instance in its own profile and every session at the run's --effort, but not in the launch profile",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-resume-profiles-")));
      try {
        writeProfile(home, "first", { description: "The launch profile", model: "other/model", effort: "low" });
        writeProfile(home, "chooser", { description: "Chooses a model", model: "profile/model", effort: "high" });
        const before: Array<{ body: string; headers: Headers }> = [];
        const settings = { model: "openai/gpt-5" };
        await withHost(echoMarker, { args: "--profile first --effort medium", env: { FX_MODEL: undefined }, models: PREFERENCE_MODELS, requests: before, remainOnExit: true, reuse: { home, workspace }, settings }, async ({ session }) => {
          await promptMarker(session, "SAVED_FIRST");
          await session.sendText("/launch chooser");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "SAVED_CHOOSER");
          await quitWith(session, "/exit");
        });
        expect(preferencesOf(before, "SAVED_FIRST")).toMatchObject({ model: "other/model", reasoning: "medium" });
        expect(preferencesOf(before, "SAVED_CHOOSER")).toMatchObject({ model: "profile/model", reasoning: "medium" });
        const first = sessionHolding(home, "DONE_SAVED_FIRST")!;
        const after: Array<{ body: string; headers: Headers }> = [];
        await withHost(echoMarker, { args: `--resume ${first}`, env: { FX_MODEL: undefined }, models: PREFERENCE_MODELS, requests: after, reuse: { home, workspace }, settings }, async ({ session }) => {
          await session.waitForPane((pane) => pane.includes("DONE_SAVED_FIRST"), 30_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "RESUMED_FIRST");
          await switchAgent(session, "next");
          await session.waitForPane((pane) => pane.includes("DONE_SAVED_CHOOSER"), 15_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "RESUMED_CHOOSER");
        });
        // `--effort` is the person's choice, so every session the run started
        // keeps it. The launch profile is a settings source, so the first
        // session resumes in the settings model without it; an instance runs
        // in its own profile, so the chooser resumes in that profile's model.
        expect(preferencesOf(after, "RESUMED_FIRST")).toMatchObject({ model: "openai/gpt-5", reasoning: "medium" });
        expect(preferencesOf(after, "RESUMED_CHOOSER")).toMatchObject({ model: "profile/model", reasoning: "medium" });
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "a resumed instance whose unfinished request writes rows while hidden keeps every row when first shown",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-resumed-instance-")));
      const held = heldFakeGatewayFinalText();
      try {
        // The saved reply is taller than the screen, so its rows reach the
        // screen only through scrollback.
        const rows = Array.from({ length: 300 }, (_, index) => `INST-ROW-${String(index + 1).padStart(4, "0")}`);
        const news = Array.from({ length: 12 }, (_, index) => `INST-NEW-${String(index + 1).padStart(2, "0")}`);
        const rowReply = rows.map((marker, index) => `${marker} reply row ${index + 1}: a line kept for the scrollback check.`).join("\n\n");
        const newReply = news.map((marker) => `${marker} written while the instance is hidden.`).join("\n\n");
        let followHeld = false;
        let resumedSent = false;
        const respond = (body: string): Response => {
          const latest = userTexts(body).at(-1) ?? "";
          if (latest.includes("Resuming from unexpected session interruption.")) {
            resumedSent = true;
            return text("inst_new", newReply);
          }
          if (latest.includes("INST_FOLLOW")) {
            followHeld = true;
            return held.response;
          }
          if (latest.includes("INST_ROW_TASK")) return text("inst_rows", rowReply);
          return echoMarker(body);
        };
        // Main saves a turn. Instance 2 saves its rows, then opens a request
        // the gateway holds open, and fx quits with that request unfinished.
        await withHost(respond, { remainOnExit: true, reuse: { home, workspace } }, async ({ session }) => {
          await promptMarker(session, "MAIN_FIRST");
          await session.sendText("/launch");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("INST_ROW_TASK write the rows");
          await session.waitForText("INST-ROW-0300", 60_000);
          await session.waitForComposer(15_000);
          await session.sendText("INST_FOLLOW keep this request open");
          await waitUntil("the held request to reach the gateway", () => followHeld, 60_000, session);
          // A crash leaves the request unfinished, so the next --resume sends it again.
          signalProcess(session.processPid(), "SIGKILL");
          await waitUntil("fx to exit after SIGKILL", () => session.paneStatus().dead, 15_000, session);
        });
        const mainId = sessionHolding(home, "DONE_MAIN_FIRST")!;
        const instanceId = sessionHolding(home, "INST-ROW-0300")!;
        expect(instanceId).not.toBe(mainId);

        // Resuming main restores instance 2 hidden. Its unfinished request
        // sends again at once, and it writes the new rows while main is on
        // screen.
        await withHost(respond, { args: `--resume ${mainId}`, reuse: { home, workspace } }, async ({ session }) => {
          await session.waitForPane((pane) => pane.includes("DONE_MAIN_FIRST"), 30_000);
          await session.waitForComposer(15_000);
          await waitUntil("the restored instance to save its new rows", () => sessionHolding(home, news.at(-1)!) === instanceId, 120_000, session);
          await switchAgent(session, 2);
          await session.waitForStableScrollback((scrollback) => scrollback.includes(news.at(-1)!), 30_000);
          const scrollback = await session.captureFullScrollback();
          const lost = [...rows, ...news].filter((marker) => !scrollback.includes(marker));
          expect({ lost: lost.join(" ") }).toEqual({ lost: "" });
        });
        expect(resumedSent).toBe(true);
      } finally {
        held.dispose();
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT * 3,
  );

  test(
    "/new under fx --profile keeps a /model choice, and its session resumes in it",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-new-in-profile-")));
      try {
        writeProfile(home, "first", { description: "The launch profile", model: "other/model", effort: "low" });
        const before: Array<{ body: string; headers: Headers }> = [];
        await withHost(echoMarker, { args: "--profile first", env: { FX_MODEL: undefined }, models: PREFERENCE_MODELS, requests: before, remainOnExit: true, reuse: { home, workspace } }, async ({ session }) => {
          await promptMarker(session, "PROFILE_TURN");
          await session.sendText("/model profile/model medium normal");
          await session.waitForText("Switched to profile/model", 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("/new");
          await session.waitForPane((pane) => !pane.includes("DONE_PROFILE_TURN"), 15_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "NEW_TURN");
          await quitWith(session, "/exit");
        });
        expect(preferencesOf(before, "PROFILE_TURN")).toMatchObject({ model: "other/model", reasoning: "low" });
        expect(preferencesOf(before, "NEW_TURN")).toMatchObject({ model: "profile/model", reasoning: "medium" });
        const id = sessionHolding(home, "DONE_NEW_TURN")!;
        const after: Array<{ body: string; headers: Headers }> = [];
        await withHost(echoMarker, { args: `--resume ${id}`, env: { FX_MODEL: undefined }, models: PREFERENCE_MODELS, requests: after, reuse: { home, workspace } }, async ({ session }) => {
          await session.waitForPane((pane) => pane.includes("DONE_NEW_TURN"), 30_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "RESUMED_TURN");
        });
        // Only the session an instance opens with starts in its profile; this
        // one ran in the model and effort chosen before it.
        expect(preferencesOf(after, "RESUMED_TURN")).toMatchObject({ model: "profile/model", reasoning: "medium" });
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "/new in a launched profile instance keeps the profile's model and effort, and its session resumes in them",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-new-launched-")));
      try {
        writeProfile(home, "chooser", { description: "Chooses a model", model: "profile/model", effort: "high" });
        const before: Array<{ body: string; headers: Headers }> = [];
        await withHost(echoMarker, { env: { FX_MODEL: undefined }, models: PREFERENCE_MODELS, requests: before, remainOnExit: true, reuse: { home, workspace } }, async ({ session }) => {
          await session.sendText("/launch chooser");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "LAUNCHED_TURN");
          await session.sendText("/new");
          await session.waitForPane((pane) => !pane.includes("DONE_LAUNCHED_TURN") && pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "NEW_TURN");
          await quitWith(session, "/exit");
        });
        expect(preferencesOf(before, "LAUNCHED_TURN")).toMatchObject({ model: "profile/model", reasoning: "high" });
        expect(preferencesOf(before, "NEW_TURN")).toMatchObject({ model: "profile/model", reasoning: "high" });
        const id = sessionHolding(home, "DONE_NEW_TURN")!;
        const after: Array<{ body: string; headers: Headers }> = [];
        await withHost(echoMarker, { args: `--resume ${id}`, env: { FX_MODEL: undefined }, models: PREFERENCE_MODELS, requests: after, reuse: { home, workspace } }, async ({ session }) => {
          await session.waitForPane((pane) => pane.includes("DONE_NEW_TURN"), 30_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "RESUMED_TURN");
        });
        expect(preferencesOf(after, "RESUMED_TURN")).toMatchObject({ model: "profile/model", reasoning: "high" });
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "/effort in a launched instance under FX_MODEL saves the effort but not the run's model",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-effort-env-model-")));
      try {
        const before: Array<{ body: string; headers: Headers }> = [];
        await withHost(echoMarker, { env: { FX_MODEL: "other/model" }, models: PREFERENCE_MODELS, requests: before, remainOnExit: true, reuse: { home, workspace } }, async ({ session }) => {
          await session.sendText("/launch");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("/effort low");
          await session.waitForText("Reasoning effort set to", 15_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "SAVED_TURN");
          await quitWith(session, "/exit");
        });
        expect(preferencesOf(before, "SAVED_TURN")).toMatchObject({ model: "other/model", reasoning: "low" });
        const id = sessionHolding(home, "DONE_SAVED_TURN")!;
        const after: Array<{ body: string; headers: Headers }> = [];
        await withHost(echoMarker, { args: `--resume ${id}`, env: { FX_MODEL: undefined }, models: PREFERENCE_MODELS, requests: after, reuse: { home, workspace } }, async ({ session }) => {
          await session.waitForPane((pane) => pane.includes("DONE_SAVED_TURN"), 30_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "RESUMED_TURN");
        });
        // FX_MODEL shaped only the run that set it.
        expect(preferencesOf(after, "RESUMED_TURN")?.model).not.toBe("other/model");
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "/fast under FX_MODEL changes the run without saving the run's model to settings",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-fast-env-model-")));
      try {
        const requests: Array<{ body: string; headers: Headers }> = [];
        await withHost(echoMarker, { env: { FX_MODEL: "other/model" }, models: PREFERENCE_MODELS, requests, remainOnExit: true, reuse: { home, workspace } }, async ({ session }) => {
          await session.sendText("/fast on");
          await session.waitForText("fast: on", 15_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "FAST_TURN");
          await quitWith(session, "/exit");
        });
        expect(preferencesOf(requests, "FAST_TURN")).toMatchObject({ model: "other/model", speed: "fast" });
        // fast mode is saved with its model, so neither outlives this run.
        const settings = JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8"));
        expect(settings).not.toHaveProperty("models");
        expect(settings).not.toHaveProperty("fast_mode");
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/new in a launched instance keeps FX_MODEL for the run without saving it",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-new-env-model-")));
      try {
        const before: Array<{ body: string; headers: Headers }> = [];
        await withHost(echoMarker, { env: { FX_MODEL: "other/model" }, models: PREFERENCE_MODELS, requests: before, remainOnExit: true, reuse: { home, workspace } }, async ({ session }) => {
          await session.sendText("/launch");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "LAUNCHED_TURN");
          await session.sendText("/new");
          await session.waitForPane((pane) => !pane.includes("DONE_LAUNCHED_TURN") && pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "NEW_TURN");
          await quitWith(session, "/exit");
        });
        expect(preferencesOf(before, "LAUNCHED_TURN")?.model).toBe("other/model");
        expect(preferencesOf(before, "NEW_TURN")?.model).toBe("other/model");
        const id = sessionHolding(home, "DONE_NEW_TURN")!;
        const after: Array<{ body: string; headers: Headers }> = [];
        await withHost(echoMarker, { args: `--resume ${id}`, env: { FX_MODEL: undefined }, models: PREFERENCE_MODELS, requests: after, reuse: { home, workspace } }, async ({ session }) => {
          await session.waitForPane((pane) => pane.includes("DONE_NEW_TURN"), 30_000);
          await session.waitForComposer(15_000);
          await promptMarker(session, "RESUMED_TURN");
        });
        // FX_MODEL shaped only the run that set it.
        expect(preferencesOf(after, "RESUMED_TURN")?.model).not.toBe("other/model");
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "fx --profile <name> uses the profile's model unless the process chose one",
    async () => {
      for (const [args, fxModel, expected] of [
        ["--profile chooser", undefined, "profile/model"],
        ["--profile chooser", "openai/gpt-5", "openai/gpt-5"],
        ["--profile chooser --model other/model", "openai/gpt-5", "other/model"],
      ] as const) {
        const label = `${args} FX_MODEL=${fxModel}`;
        const home = createIsolatedTestHome();
        const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-profile-model-")));
        try {
          writeProfile(home, "chooser", { description: "Chooses a model", model: "profile/model", effort: "high" });
          const requests: Array<{ body: string; headers: Headers }> = [];
          await withHost(echoMarker, { args, env: { FX_MODEL: fxModel }, models: PREFERENCE_MODELS, requests, reuse: { home, workspace } }, async ({ session }) => {
            await promptMarker(session, "PROFILE_START");
          });
          const started = preferencesOf(requests, "PROFILE_START");
          expect(started?.model, label).toBe(expected);
          expect(started?.reasoning, label).toBe("high");
        } finally {
          cleanupIsolatedTestHome(home);
          rmSync(workspace, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT * 3,
  );

  test(
    "a subagent calls the MCP tool it selected, and is offered only what its profile admits",
    async () => {
      const fixture = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-mcp-child-")));
      try {
        mkdirSync(join(home, ".fx"), { recursive: true });
        writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({
          mcp: { fixture: { type: "local", command: [process.execPath, fixture], enabled: true, environment: { FX_MCP_EXPECT_ELICITATION: "both" } } },
        }));
        writeProfile(home, "mcp-child", { description: "Uses the fixture", tools: ["read_file", "mcp_select_tool"], mcp_servers: ["fixture"] });
        const bodies = await withHost((body) => {
          const request = JSON.parse(body) as { prompt?: Array<{ role?: string }> };
          const results = (request.prompt ?? []).filter((message) => message.role === "tool").length;
          if (userTexts(body).join("\n").includes("CHILD_MCP_TASK")) {
            if (results === 0) return call("select_mcp", "toolbox", { open: "mcp_fixture_echo" });
            if (results === 1) return call("call_mcp", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "hello" } });
            return text("child_mcp_done", "CHILD_MCP_DONE");
          }
          // The child's report wakes the parent once its MCP call is done.
          if (userTexts(body).join("\n").includes("CHILD_MCP_DONE")) return text("parent_mcp_done", "PARENT_MCP_DONE");
          if (results === 0) return call("start_child", "subagent", { request: { action: "message", agent: "fixer", profile: "mcp-child", message: "CHILD_MCP_TASK" } });
          return text("parent_mcp_started", "PARENT_MCP_STARTED");
        }, { env: { FX_PERMISSION_MODE: "full-access" }, reuse: { home, workspace } }, async ({ session }) => {
          await session.sendText("PARENT_MCP start the child");
          await session.waitForText("PARENT_MCP_DONE", 45_000);
        });
        const child = bodies.filter((body) => userTexts(body).join("\n").includes("CHILD_MCP_TASK"));
        // The fixture's answer reached the child after its call.
        expect(child.at(-1) ?? "").toContain("MODERN_MCP_TOOL_RESULT");
        // The child is offered its profile's tools, and no vision fallback.
        expect(toolNames(child[0])).toEqual(["read_file", "toolbox"]);
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );


  test(
    "a secondary instance shows once that its sessions are not saved, when the sessions folder is a symlink",
    async () => {
      const home = createIsolatedTestHome();
      const fxHome = join(home, "profile");
      mkdirSync(fxHome, { mode: 0o700 });
      // $FX_HOME/sessions is a symlink, so the store refuses to open (D67).
      mkdirSync(join(home, "elsewhere"));
      symlinkSync(join(home, "elsewhere"), join(fxHome, "sessions"));
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-unsaved-")));
      const notice = "Sessions are not saved: fx could not open $FX_HOME/sessions (SessionPathUnsafe)";
      const shownOnce = (pane: string) => pane.split(notice).length - 1 === 1;
      try {
        await withHost(answerByLetter, { instances: 2, remainOnExit: true, env: { FX_HOME: fxHome }, reuse: { home, workspace } }, async ({ session }) => {
          await session.waitForText(notice, 30_000);
          await switchAgent(session, 2);
          const second = await session.waitForPane((pane) => pane.includes("fx 2/2") && pane.includes(notice), 15_000);
          expect(shownOnce(second)).toBe(true);
          // Back to the first instance and again to the second: its view is built once, so the notice is not repeated.
          await switchAgent(session, 1);
          await session.waitForPane((pane) => pane.includes("fx 1/2") && pane.includes(notice), 15_000);
          await switchAgent(session, 2);
          const again = await session.waitForPane((pane) => pane.includes("fx 2/2") && pane.includes(notice), 15_000);
          expect(shownOnce(again)).toBe(true);
        });
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "resuming brings each instance back in the profile it ran in",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-profiles-")));
      try {
        writeProfile(home, "limited", { description: "Reads only", tools: ["read_file"] });
        // fx 1 runs in main, and fx 2 is launched in `limited`.
        await withHost(answerByLetter, { remainOnExit: true, reuse: { home, workspace } }, async ({ session }) => {
          await session.sendText("HOST_A first run");
          await session.waitForReplyAndTurnEnd("HOST_ANSWER_A", 30_000);
          await session.waitForComposer(15_000);
          await session.sendText("/launch limited");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("HOST_B first run");
          await session.waitForText("HOST_ANSWER_B", 30_000);
          await quitWith(session, "/exit");
        });
        const [a, b] = ["A", "B"].map((letter) => sessionHolding(home, `HOST_ANSWER_${letter}`)!);
        expect(hostRecords(home)).toEqual([[a, b]]);
        expect(hostProfiles(home)).toEqual([["main", "limited"]]);

        // Resuming the limited one brings it back first and still limited,
        // and the other in main.
        const bodies = await withHost(answerByLetter, { args: `--resume ${b}`, reuse: { home, workspace } }, async ({ session }) => {
          await session.waitForPane((pane) => pane.includes("fx 1/2") && pane.includes("HOST_ANSWER_B"), 30_000);
          await session.waitForComposer(15_000);
          await session.sendText("HOST_C on the limited one");
          await session.waitForText("HOST_ANSWER_C", 30_000);
          await session.waitForComposer(15_000);
          await switchAgent(session, "next");
          await session.waitForPane((pane) => pane.includes("fx 2/2") && pane.includes("HOST_ANSWER_A"), 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("HOST_D on the main one");
          await session.waitForText("HOST_ANSWER_D", 30_000);
        });
        const limited = bodies.find((body) => letterOf(body) === "C")!;
        const unlimited = bodies.find((body) => letterOf(body) === "D")!;
        expect(toolNames(limited)).toContain("read_file");
        expect(toolNames(limited)).not.toContain("shell");
        expect(toolNames(unlimited)).toContain("shell");
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a lone instance in a profile resumes in it, unless --profile names another",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-lone-profile-")));
      try {
        writeProfile(home, "limited", { description: "Reads only", tools: ["read_file"] });
        await withHost(answerByLetter, { args: "--profile limited", remainOnExit: true, reuse: { home, workspace } }, async ({ session }) => {
          await session.sendText("HOST_A only run");
          await session.waitForText("HOST_ANSWER_A", 30_000);
          await quitWith(session, "/exit");
        });
        const a = sessionHolding(home, "HOST_ANSWER_A")!;
        expect(hostRecords(home)).toEqual([[a]]);
        expect(hostProfiles(home)).toEqual([["limited"]]);
        const resumed = async (args: string, letter: string) => {
          const bodies = await withHost(answerByLetter, { args, reuse: { home, workspace } }, async ({ session }) => {
            await session.waitForPane((pane) => pane.includes("HOST_ANSWER_A"), 30_000);
            await session.waitForComposer(15_000);
            await session.sendText(`HOST_${letter} resumed`);
            await session.waitForText(`HOST_ANSWER_${letter}`, 30_000);
          });
          return toolNames(bodies.find((body) => letterOf(body) === letter)!);
        };
        expect(await resumed(`--resume ${a}`, "B")).not.toContain("shell");
        expect(await resumed(`--profile main --resume ${a}`, "C")).toContain("shell");
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a hidden instance's waiting note names it by number, before the agent indicator",
    async () => {
      await withHost((body) => {
        if (answered(body)) return text("note_done", "NOTE_DONE");
        return call("note_shell", "shell", { request: { action: "run", command: "rm -rf ./nothing-here" } });
      }, { instances: 3, env: { FX_PERMISSION_MODE: "ask" } }, async ({ session }) => {
        await session.waitForPane((pane) => pane.includes("fx 1/3"), 15_000);
        await switchAgent(session, "previous");
        await session.waitForPane((pane) => pane.includes("fx 3/3"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("NOTE_THREE go");
        await session.waitForPane((pane) => pane.includes("rm -rf"), 15_000);
        // fx 3 waits; on fx 1 the note names it, then the indicator.
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("fx 3 needs approval · fx 1/3 \u2193"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("NOTE_ONE go");
        await session.waitForPane((pane) => pane.includes("rm -rf"), 15_000);
        // From fx 2, the note counts the two waiting instances.
        await switchAgent(session, "next");
        const pane = await session.waitForPane((value) => value.includes("fx 2/3") && value.includes("require attention"), 15_000);
        expect(pane).toContain("2 agents require attention · fx 2/3 \u2193");
        expect(pane).not.toContain("main");
      });
    },
    TIMEOUT,
  );


  test(
    "/agents lists the open agents, and Enter keeps the one shown",
    async () => {
      await withHost(answerByLetter, { instances: 3 }, async ({ session }) => {
        await session.waitForPane((pane) => pane.includes("fx 1/3"), 15_000);
        // Ctrl+X opens the list in place of an open panel, which holds
        // typed keys.
        await session.sendText("/status");
        await session.waitForPane((pane) => pane.includes("Step limit"), 15_000);
        await session.sendKeys("C-x");
        const list = await session.waitForPane((pane) => instanceRow(3).test(pane), 15_000);
        expect(list).not.toContain("Step limit");
        expect(list).toContain("Agents 3");
        expect(list).toMatch(instanceRow(1));
        expect(list).toMatch(/^ {2}fx 2 {2,}New session {2,}idle {2,}\S+\s*$/m);
        expect(list).toMatch(/^ {2}fx 3 {2,}New session {2,}idle {2,}\S+\s*$/m);
        expect(list).toContain(LIST_HINT);
        // The list opens on the agent on screen.
        expect(agentRows(await session.capturePaneEscapes())).toEqual([
          { name: "fx 1", selected: true },
          { name: "fx 2", selected: false },
          { name: "fx 3", selected: false },
        ]);
        // Esc closes it.
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !instanceRow(3).test(pane), 15_000);
        // ↓↓ shows fx 3, and Enter keeps it.
        await session.sendText("/agents");
        await session.waitForPane((pane) => instanceRow(3).test(pane), 15_000);
        await session.sendKeys("Down");
        await session.sendKeys("Down");
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => pane.includes("fx 3/3") && !instanceRow(3).test(pane), 15_000);
        await session.waitForComposer(15_000);
      });
    },
    TIMEOUT,
  );

  test(
    "moving through the agent list shows each agent at once, Esc goes back to the agent it opened on, and Enter keeps the one shown for typing",
    async () => {
      const bodies = await withHost(answerByLetter, { instances: 3 }, async ({ session }) => {
        await session.waitForPane((pane) => pane.includes("fx 1/3"), 15_000);
        await session.sendText("HOST_A first");
        await session.waitForReplyAndTurnEnd("HOST_ANSWER_A", 30_000);
        await switchAgent(session, 2);
        await session.waitForPane((pane) => pane.includes("fx 2/3"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("HOST_B second");
        await session.waitForReplyAndTurnEnd("HOST_ANSWER_B", 30_000);
        await switchAgent(session, 1);
        await session.waitForPane((pane) => pane.includes("fx 1/3"), 15_000);
        await session.waitForComposer(15_000);
        await waitForAnswers(session, ["HOST_ANSWER_A"]);

        // Down opens the list on fx 1. Each move shows the agent it lands on
        // at once, with no Enter, and the list stays open; Down on the last
        // row stays there.
        await session.sendKeys("Down");
        await waitForSelected(session, "fx 1");
        for (const [key, name, answers] of [
          ["Down", "fx 2", ["HOST_ANSWER_B"]],
          ["Down", "fx 3", []],
          ["Up", "fx 2", ["HOST_ANSWER_B"]],
          ["Down", "fx 3", []],
          ["Down", "fx 3", []],
        ] as const) {
          await session.sendKeys(key);
          await waitForSelected(session, name);
          expect(await waitForAnswers(session, answers)).toContain(LIST_HINT);
        }

        // Esc goes back to fx 1, the agent the list opened on.
        await session.sendKeys("Escape");
        const back = await session.waitForPane((pane) => !pane.includes(LIST_HINT) && pane.includes("fx 1/3"), 10_000);
        expect(shownAnswers(back)).toEqual(["HOST_ANSWER_A"]);

        // Enter keeps the agent shown, and its composer takes what is typed next.
        await session.sendKeys("C-x");
        await waitForSelected(session, "fx 1");
        await session.sendKeys("Down");
        await waitForSelected(session, "fx 2");
        await waitForAnswers(session, ["HOST_ANSWER_B"]);
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => pane.includes("fx 2/3") && !pane.includes(LIST_HINT), 10_000);
        await session.waitForComposer(15_000);
        await session.sendText("HOST_C typed on fx 2");
        const typed = await session.waitForText("HOST_ANSWER_C", 30_000);
        expect(shownAnswers(typed)).toEqual(["HOST_ANSWER_B", "HOST_ANSWER_C"]);
      });
      // fx 2 sent it, with its own conversation and not fx 1's.
      const sent = bodies.find((body) => letterOf(body) === "C")!;
      expect(userTexts(sent).join("\n")).toContain("HOST_B second");
      expect(userTexts(sent).join("\n")).not.toContain("HOST_A first");
    },
    TIMEOUT,
  );

  test(
    "after the terminal shrinks, Up moves the agent list's highlight within the rows it draws",
    async () => {
      await withHost(answerByLetter, { instances: 6 }, async ({ session }) => {
        await session.waitForPane((pane) => pane.includes("fx 1/6"), 30_000);
        await session.sendKeys("C-x");
        await waitForSelected(session, "fx 1");
        for (let step = 2; step <= 5; step += 1) {
          await session.sendKeys("Down");
          await waitForSelected(session, `fx ${step}`);
        }

        // A short terminal draws only the rows up to the highlighted one.
        await session.resizeWindow(120, 15);
        await session.waitForPane((pane) => !instanceRow(1).test(pane) && instanceRow(5).test(pane), 10_000);
        await waitForSelected(session, "fx 5");
        const short = agentRows(await session.capturePaneEscapes());
        expect(short.length).toBeGreaterThanOrEqual(2);
        expect(short.length).toBeLessThan(6);
        expect(short.at(-1)).toEqual({ name: "fx 5", selected: true });

        // Up highlights fx 4 among the same rows: the list does not scroll.
        // The list draws the move and its window in one frame.
        await session.sendKeys("Up");
        await waitForSelected(session, "fx 4");
        const after = agentRows(await session.capturePaneEscapes());
        expect(after.map((row) => row.name)).toEqual(short.map((row) => row.name));
      });
    },
    TIMEOUT,
  );

  test(
    "Up on the agent list's first row closes it and keeps the agent shown, and Down on the last row stays there",
    async () => {
      await withHost(answerByLetter, { instances: 3 }, async ({ session }) => {
        await session.waitForPane((pane) => pane.includes("fx 1/3"), 15_000);
        await session.sendText("HOST_A first");
        await session.waitForPane((pane) => pane.includes("HOST_ANSWER_A") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);

        // Down opens the list on fx 1, its first row. Nothing is above it, so
        // Up closes the list, and fx 1 stays on screen.
        await session.sendKeys("Down");
        await waitForSelected(session, "fx 1");
        await session.sendKeys("Up");
        const closed = await session.waitForPane((pane) => !pane.includes(LIST_HINT) && pane.includes("fx 1/3 \u2193"), 10_000);
        expect(shownAnswers(closed)).toEqual(["HOST_ANSWER_A"]);

        // Down and then Up come back to fx 1's row with the list still open;
        // one more Up closes it.
        await session.sendKeys("Down");
        await waitForSelected(session, "fx 1");
        await session.sendKeys("Down");
        await waitForSelected(session, "fx 2");
        await session.sendKeys("Up");
        await waitForSelected(session, "fx 1");
        expect(await waitForAnswers(session, ["HOST_ANSWER_A"])).toContain(LIST_HINT);
        await session.sendKeys("Up");
        await session.waitForPane((pane) => !pane.includes(LIST_HINT) && pane.includes("fx 1/3 \u2193"), 10_000);

        // Down on the last row stays there: the Up after it lands on fx 2,
        // where a wrap to the top would have closed the list.
        await session.sendKeys("C-x");
        await waitForSelected(session, "fx 1");
        await session.sendKeys("Down");
        await waitForSelected(session, "fx 2");
        await session.sendKeys("Down");
        await waitForSelected(session, "fx 3");
        await session.sendKeys("Down");
        await session.sendKeys("Up");
        expect(await waitForSelected(session, "fx 2")).toContain(LIST_HINT);
        await session.sendKeys("Escape");
        const back = await session.waitForPane((pane) => !pane.includes(LIST_HINT) && pane.includes("fx 1/3"), 10_000);
        expect(shownAnswers(back)).toEqual(["HOST_ANSWER_A"]);
      });
    },
    TIMEOUT,
  );

  test(
    "a search edit in the middle of the search keeps the cursor there when the list shows the new match",
    async () => {
      await withHost(answerByLetter, { instances: 3 }, async ({ session }) => {
        await session.waitForPane((pane) => pane.includes("fx 1/3"), 15_000);
        await session.sendText("HOST_A first");
        await session.waitForPane((pane) => pane.includes("HOST_ANSWER_A") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);

        // "f 3" matches no row, so fx 1 stays shown.
        await session.sendKeys("C-x");
        await waitForSelected(session, "fx 1");
        await session.sendLiteral("f 3");
        await session.waitForPane((pane) => pane.includes("Agents 0") && composerContains(pane, "f 3"), 10_000);

        // Left twice puts the cursor after the f, and an x there makes "fx 3",
        // whose one match the list shows at once. The cursor stays after the
        // x, so the Z typed next lands there and not at the end.
        await session.sendKeys("Left");
        await session.sendKeys("Left");
        await session.sendLiteral("x");
        await session.waitForPane((pane) => pane.includes("Agents 1") && composerContains(pane, "fx 3") && shownAnswers(pane).length === 0, 10_000);
        await session.sendLiteral("Z");
        const typed = await session.waitForPane((pane) => composerContains(pane, "fxZ 3") || composerContains(pane, "fx 3Z"), 10_000);
        expect(composerContains(typed, "fxZ 3")).toBe(true);
      });
    },
    TIMEOUT,
  );

  test(
    "an instance launched after another closed still says its sign-in refresh failed",
    async () => {
      // A failure's notice shows once on each screen. An instance launched in
      // place of a closed one is a new screen, even when it takes the same
      // memory, so its prompt says why it waits instead of only "Working".
      const issuer = startFakeIssuer({ refresh: () => new Response("unavailable", { status: 500 }) });
      const home = createIsolatedTestHome();
      const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-instances-")));
      const trace = join(home, "fx-trace.log");
      const awaiting = () => (existsSync(trace) ? readFileSync(trace, "utf8") : "").split("pending_prompt_awaiting_auth").length - 1;
      const notices = (pane: string) => pane.split("credential refresh failed").length - 1;
      writeFxLogin(home, issuer.issuerUrl, "seeded-token");
      try {
        await withHost(answerByLetter, {
          reuse: { home, workspace },
          settings: { credential_source: "fx_login" },
          env: {
            // Empty counts as unset, so the saved fx login is the credential.
            AI_GATEWAY_API_KEY: "",
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
            FX_TRACE_LOG: trace,
            FX_TRACE_SCOPES: "input",
          },
        }, async ({ session }) => {
          // One answered prompt first takes the credential fx refreshed at
          // startup, so the prompts below refresh the saved login again.
          await session.sendText("HOST_A warm up");
          await session.waitForReplyAndTurnEnd("HOST_ANSWER_A", 30_000);
          await session.sendText("/launch");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);
          await switchAgent(session, 1);
          await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);

          // The saved login is past its refresh deadline, and the issuer
          // cannot refresh it: fx 1 and then fx 2 each show the failure.
          writeFxLogin(home, issuer.issuerUrl, "seeded-token", { expiresAtMs: Date.now() - 120_000 });
          let before = awaiting();
          await session.sendText("NOTICE_ON_FX1");
          await until("fx 1's prompt waits", () => awaiting() > before);
          expect(notices(await session.waitForPane((pane) => notices(pane) > 0, 15_000))).toBe(1);
          await session.sendKeys("C-c");

          await switchAgent(session, 2);
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          before = awaiting();
          await session.sendText("NOTICE_ON_FX2");
          await until("fx 2's prompt waits", () => awaiting() > before);
          expect(notices(await session.waitForPane((pane) => notices(pane) > 0, 15_000))).toBe(1);
          await session.sendKeys("C-c");
          await session.waitForComposer(15_000);

          // Close fx 2 from the agent list, then launch a new one while the
          // same failure is still recorded.
          await session.sendKeys("Down");
          await waitForSelected(session, "fx 2");
          await session.sendKeys("BSpace");
          await session.waitForText("press delete again to close this instance", 10_000);
          await session.sendKeys("BSpace");
          await session.waitForPane((pane) => !instanceRow(2).test(pane) && pane.includes(LIST_HINT), 15_000);
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => !pane.includes(LIST_HINT), 10_000);
          await session.sendText("/launch");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
          await session.waitForComposer(15_000);

          before = awaiting();
          await session.sendText("NOTICE_ON_NEW_FX2");
          await until("the new fx 2's prompt waits", () => awaiting() > before);
          const shown = await session.waitForPane((pane) => pane.includes("NOTICE_ON_NEW_FX2") && notices(pane) > 0, 15_000);
          expect(notices(shown)).toBe(1);
          expect(shown).toContain("press enter to retry. Your prompt is saved.");
        });
      } finally {
        issuer.stop();
        cleanupIsolatedTestHome(home);
        rmSync(workspace, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "closing the shown instance from the agent list shows the row above it, one row at a time",
    async () => {
      await withHost(answerByLetter, { instances: 4 }, async ({ session }) => {
        await session.waitForPane((pane) => pane.includes("fx 1/4"), 15_000);
        // fx 1, fx 2, and fx 3 each answer once, so each shows its own answer.
        for (const [number, letter] of [[1, "A"], [2, "B"], [3, "C"]] as const) {
          if (number > 1) {
            await switchAgent(session, number);
            await session.waitForPane((pane) => pane.includes(`fx ${number}/4`), 15_000);
          }
          await session.waitForComposer(15_000);
          await session.sendText(`HOST_${letter} hello`);
          await session.waitForReplyAndTurnEnd(`HOST_ANSWER_${letter}`, 30_000);
        }
        await switchAgent(session, 4);
        await session.waitForPane((pane) => pane.includes("fx 4/4"), 15_000);
        await session.waitForComposer(15_000);

        // The list opens on fx 4, its last row. Closing it shows the row
        // above it, fx 3, and not the first instance.
        await session.sendKeys("Down");
        await waitForSelected(session, "fx 4");
        await session.sendKeys("BSpace");
        await session.waitForText("press delete again to close this instance", 10_000);
        await session.sendKeys("BSpace");
        await session.waitForPane((pane) => !instanceRow(4).test(pane) && pane.includes(LIST_HINT), 15_000);
        await waitForSelected(session, "fx 3");
        await waitForAnswers(session, ["HOST_ANSWER_C"]);

        // Closing fx 3 then shows fx 2.
        await session.sendKeys("BSpace");
        await session.waitForText("press delete again to close this instance", 10_000);
        await session.sendKeys("BSpace");
        await session.waitForPane((pane) => !instanceRow(3).test(pane) && pane.includes(LIST_HINT), 15_000);
        await waitForSelected(session, "fx 2");
        await waitForAnswers(session, ["HOST_ANSWER_B"]);

        // The list opened on fx 4, which is gone, so Esc keeps fx 2.
        await session.sendKeys("Escape");
        const kept = await session.waitForPane((pane) => !pane.includes(LIST_HINT) && pane.includes("fx 2/2"), 10_000);
        expect(shownAnswers(kept)).toEqual(["HOST_ANSWER_B"]);
      });
    },
    TIMEOUT,
  );

  test(
    "down on an empty composer opens the agent list while another agent is open, and not with one",
    async () => {
      await withHost(answerByLetter, {}, async ({ session }) => {
        await session.sendKeys("Down");
        await Bun.sleep(500);
        expect(await session.capturePane()).not.toContain(LIST_HINT);
        await session.sendText("/launch");
        await session.waitForPane((pane) => pane.includes("fx 2/2 \u2193"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendKeys("Down");
        const list = await session.waitForPane((pane) => instanceRow(2).test(pane), 15_000);
        expect(list).toMatch(instanceRow(1));
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !instanceRow(2).test(pane), 15_000);

        // In a draft of several lines, down stays in the draft and Option+Up
        // moves up a paragraph.
        await session.sendLiteral("first");
        await session.sendKeys("M-Enter");
        await session.sendLiteral("second");
        await session.waitForPane((pane) => pane.includes("second") && pane.includes("fx 2/2 · ctrl+x"), 10_000);
        await session.sendKeys("Down");
        await session.sendKeys("M-Up");
        await session.sendLiteral("Z");
        const moved = await session.waitForPane((pane) => pane.includes("Z"), 10_000);
        expect(moved).not.toContain(LIST_HINT);
        expect(moved).not.toContain("secondZ");
      });
    },
    TIMEOUT,
  );

  test(
    "the agent list puts each instance's subagents under it and opens on the agent on screen",
    async () => {
      // The helper's turn answers only once fx 1 has saved the turn that sent
      // its task, so its report starts a turn of its own.
      let hold: ReturnType<typeof holdChildAnswerInOrder> | undefined;
      await withHost(async (body) => {
        const texts = userTexts(body).join("\n");
        if (reportTurn(body)) return text("list_main_reported", "LIST_MAIN_REPORTED");
        if (texts.includes("LIST_TASK")) {
          // Only the helper's turn carries tools; its title request answers at once.
          const refused = toolNames(body).length > 0 ? await hold?.answer() : undefined;
          return refused ?? text("list_child", "LIST_CHILD_DONE");
        }
        if (texts.includes("LIST_USER")) {
          if (answered(body)) {
            await hold?.childAsked();
            return text("list_main_final", "LIST_MAIN_FINAL");
          }
          hold?.message();
          return call("list_sub", "subagent", { request: { action: "message", agent: "helper", message: "LIST_TASK look" } });
        }
        return answerByLetter(body);
      }, { instances: 2, env: { FX_PERMISSION_MODE: "full-access" } }, async ({ home, session }) => {
        hold = holdChildAnswerInOrder(home);
        await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("LIST_USER start a helper");
        // fx 1's reply waits for the helper's request, so the helper has
        // asked once it shows.
        await session.waitForReplyAndTurnEnd("LIST_MAIN_FINAL", 30_000);
        // The helper's answer still waits for that turn's save. Its report
        // starts fx 1's next turn, so once that turn ends the answer went
        // out, before withHost stops the gateway and removes the home.
        await session.waitForReplyAndTurnEnd("LIST_MAIN_REPORTED", 30_000);
        await session.waitForComposer(15_000);
        // fx 1's subagent comes right after it when switching.
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("helper \u00b7 "), 15_000);
        await session.sendKeys("C-x");
        const list = await session.waitForPane((pane) => subagentRow("helper").test(pane) && pane.includes(LIST_HINT), 15_000);
        expect(list).toContain("Agents 3");
        // The helper's branch ends at it: fx 1 has no other subagent.
        expect(list).toMatch(/^ {2}\u2514 helper {2,}/m);
        expect(agentRows(await session.capturePaneEscapes())).toEqual([
          { name: "fx 1", selected: false },
          { name: "helper", selected: true },
          { name: "fx 2", selected: false },
        ]);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes(LIST_HINT) && pane.includes("helper \u00b7 "), 15_000);
      }).finally(() => hold?.checkWait());
      hold!.check(1);
    },
    TIMEOUT,
  );

  test(
    "a hidden instance that finishes is named in the footer until it is shown",
    async () => {
      await withHost(async (body) => {
        if (userTexts(body).join("\n").includes("HOST_S")) await Bun.sleep(1500);
        return answerByLetter(body);
      }, { instances: 2 }, async ({ session }) => {
        await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("HOST_S slow work");
        await switchAgent(session, "previous");
        await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        await session.waitForPane((pane) => pane.includes("fx 2 finished · fx 1/2 \u2193"), 15_000);
        await session.sendText("/agents");
        const list = await session.waitForPane((pane) => instanceRow(2).test(pane), 15_000);
        expect(list).toMatch(/^ {2}fx 2 {2,}.* {2,}finished {2,}\S+\s*$/m);
        await session.sendKeys("Escape");
        // Showing it clears the note.
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("fx 2/2") && pane.includes("HOST_ANSWER_S"), 15_000);
        await switchAgent(session, "previous");
        await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        await Bun.sleep(300);
        expect(await session.capturePane()).not.toContain("finished ·");
      });
    },
    TIMEOUT,
  );

  test(
    "a hidden instance whose request waits for you is named in the footer and the list",
    async () => {
      await withHost((body) => {
        if (userTexts(body).join("\n").includes("HOST_R")) return rejected();
        return answerByLetter(body);
      }, { instances: 2 }, async ({ session }) => {
        await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("HOST_R refused");
        // The provider refuses it, so it waits on fx 2's screen for Esc.
        await session.waitForText("The provider rejected this request · press esc", 30_000);
        await switchAgent(session, "previous");
        await session.waitForPane((pane) => pane.includes("fx 1/2") && pane.includes("fx 2 needs you · fx 1/2 \u2193"), 15_000);
        await session.sendText("/agents");
        const list = await session.waitForPane((pane) => instanceRow(2).test(pane), 15_000);
        expect(list).toMatch(/^ {2}fx 2 {2,}.* {2,}needs you {2,}\S+\s*$/m);
        await session.sendKeys("Escape");
        // Esc on its own screen ends the request, and the note goes.
        await switchAgent(session, "next");
        await session.waitForPane((pane) => pane.includes("fx 2/2") && pane.includes("press esc"), 15_000);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes("The provider rejected this request"), 15_000);
        await switchAgent(session, "previous");
        await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
        await Bun.sleep(300);
        expect(await session.capturePane()).not.toContain("needs you");
      });
    },
    TIMEOUT,
  );

  test(
    "[dev-experiment:child_cooperation] FX_SESSION_ID identifies the calling session in user and clean shells",
    async () => {
      let step = 0;
      const results: string[] = [];
      await withHost(
        (body) => {
          if (answered(body)) results.push(JSON.stringify(JSON.parse(body).prompt.at(-1).content));
          if (step < 2) {
            const profile = step++ === 0 ? "user" : "clean";
            return call(`session_env_${step}`, "shell", {
              action: "run",
              command: "printf 'SESSION_ENV_ID=%s' \"$FX_SESSION_ID\"",
              profile,
            });
          }
          return text("session_env_done", "SESSION_ENV_VERIFIED");
        },
        { env: { FX_PERMISSION_MODE: "full-access" }, settings: { experimental: { child_cooperation: true } } },
        async ({ home, session }) => {
          await session.sendText("CHECK_CALLING_SESSION_ENV");
          await session.waitForReplyAndTurnEnd("SESSION_ENV_VERIFIED", 30_000);
          const id = sessionHolding(home, "CHECK_CALLING_SESSION_ENV");
          expect(id).not.toBeNull();
          expect(results).toHaveLength(2);
          for (const body of results) expect(body).toContain(`SESSION_ENV_ID=${id}`);
        },
      );
    },
    TIMEOUT,
  );

  test(
    "[dev-experiment:child_cooperation] a subagent's commands name the chat in FX_SESSION_ID, the subagent in FX_AGENT, and the outer chat in FX_PARENT_SESSION_ID, at every depth",
    async () => {
      // Prints `<label>=<FX_SESSION_ID>/<FX_AGENT>/<FX_PARENT_SESSION_ID>`, with `unset` for each one the command lacks.
      const report = (label: string, options: object = { profile: "clean" }) => ({
        action: "run",
        command:
          "printf '" + label + "=%s/%s/%s' \"${FX_SESSION_ID-unset}\" \"${FX_AGENT-unset}\" \"${FX_PARENT_SESSION_ID-unset}\"",
        ...options,
      });
      const results: string[] = [];
      await withHost(
        (body) => {
          if (answered(body)) results.push(JSON.stringify(JSON.parse(body).prompt.at(-1).content));
          const texts = userTexts(body).join("\n");
          // The subagent that `reviewer` starts: one plain command and one in a terminal.
          if (texts.includes("HELPER_IDS_TASK")) {
            if (!body.includes('"helper_ids"')) return call("helper_ids", "shell", report("HELPER_IDS"));
            if (!body.includes('"helper_tty_ids"')) return call("helper_tty_ids", "shell", report("HELPER_TTY_IDS", { tty: true }));
            return text("helper_ids_done", "HELPER_IDS_DONE");
          }
          if (texts.includes("REVIEWER_IDS_TASK")) {
            if (!body.includes('"reviewer_ids"')) return call("reviewer_ids", "shell", report("REVIEWER_IDS"));
            if (!body.includes('"reviewer_message"')) {
              return call("reviewer_message", "subagent", {
                request: { action: "message", agent: "helper", message: "HELPER_IDS_TASK" },
              });
            }
            return text("reviewer_ids_done", "REVIEWER_IDS_DONE");
          }
          if (!body.includes('"root_ids"')) return call("root_ids", "shell", report("ROOT_IDS"));
          if (!body.includes('"root_message"')) {
            return call("root_message", "subagent", {
              request: { action: "message", agent: "reviewer", message: "REVIEWER_IDS_TASK" },
            });
          }
          return text("root_ids_done", "ROOT_IDS_SENT");
        },
        // The outer fx's values: its chat reaches every command only as
        // FX_PARENT_SESSION_ID, and its subagent's names reach none.
        {
          env: {
            FX_PERMISSION_MODE: "full-access",
            FX_SESSION_ID: "outer-session",
            FX_AGENT: "outer-agent",
            FX_PARENT_SESSION_ID: "outer-parent",
          },
          settings: { experimental: { child_cooperation: true } },
        },
        async ({ home, session }) => {
          await session.sendText("CHECK_IDS_AT_EVERY_DEPTH");
          await waitUntil("the helper's terminal command", () => results.some((result) => result.includes("HELPER_TTY_IDS=")), 60_000, session);
          const v2Dir = join(home, ".fx", "sessions", "v2");
          const sessionIds = readdirSync(v2Dir).filter(
            (id) => !id.startsWith(".") && statSync(join(v2Dir, id)).isDirectory(),
          );
          const roleOf = (id: string) =>
            parseCompleteJsonlLines<{ role?: string }>(readFileSync(join(v2Dir, id, "log.jsonl"), "utf8"))[0]?.role;
          const rootIds = sessionIds.filter((id) => roleOf(id) !== "child");
          expect(rootIds).toHaveLength(1);
          expect(sessionIds.filter((id) => roleOf(id) === "child")).toHaveLength(2);
          const chat = rootIds[0];
          const all = results.join("\n");
          expect(all).toContain(`ROOT_IDS=${chat}/unset/outer-session`);
          expect(all).toContain(`REVIEWER_IDS=${chat}/reviewer/outer-session`);
          expect(all).toContain(`HELPER_IDS=${chat}/reviewer/helper/outer-session`);
          expect(all).toContain(`HELPER_TTY_IDS=${chat}/reviewer/helper/outer-session`);
          expect(all).not.toContain("outer-agent");
          expect(all).not.toContain("outer-parent");
        },
      );
    },
    TIMEOUT,
  );

  // 1x1 PNG used to attach a valid image placeholder through bracketed paste.
  const IMAGE_CLOSE_PNG_BASE64 =
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

  async function withImageCloseHost(
    instances: number,
    run: (ctx: {
      imagePath: string;
      crashPath: string;
      session: TmuxSession;
    }) => Promise<void>,
  ): Promise<void> {
    const home = createIsolatedTestHome();
    let workspace = "";
    let stderrPath = "";
    let tracePath = "";
    let failed = false;
    try {
      workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-img-close-")));
      stderrPath = join(home, "stderr.log");
      tracePath = join(home, "trace.log");
      writeFileSync(stderrPath, "");
      const imagePath = join(workspace, "dot.png");
      writeFileSync(imagePath, Buffer.from(IMAGE_CLOSE_PNG_BASE64, "base64"));
      const fxHome = join(home, ".fx");
      const crashPath = join(fxHome, "diagnostics", "last-crash.jsonl");
      await withHost(
        echoMarker,
        {
          args: instances > 1 ? `--instances ${instances}` : undefined,
          env: ({ baseUrl, chatUrl }) => ({
            FX_HOME: fxHome,
            FX_TRACE_LOG: tracePath,
            FX_TEST_GATEWAY_CHAT_URL: chatUrl,
            FX_TEST_GEMINI_BASE_URL: baseUrl,
          }),
          models: [{
            id: FAKE_GATEWAY_MODEL,
            type: "language",
            tags: ["vision", "file-input", "tool-use"],
          }],
          remainOnExit: true,
          reuse: { home, workspace },
          stderrPath,
        },
        async ({ session }) => {
          if (instances > 1) {
            await session.waitForPane((pane) => pane.includes(`fx 1/${instances}`) && hasEmptyComposer(pane), 15_000);
          }
          await run({ imagePath, crashPath, session });
        },
      );
    } catch (error) {
      failed = true;
      const stderr = stderrPath && existsSync(stderrPath) ? readFileSync(stderrPath, "utf8").trim() : "";
      const traceNote = tracePath ? `\ntrace: ${tracePath}` : "";
      const stderrNote = stderr ? `\n--- fx stderr ---\n${stderr}` : "";
      if (traceNote || stderrNote) {
        const message = error instanceof Error ? error.message : String(error);
        throw new Error(`${message}${traceNote}${stderrNote}`, { cause: error });
      }
      throw error;
    } finally {
      if (!failed) cleanupIsolatedTestHome(home);
      if (workspace) rmSync(workspace, { recursive: true, force: true });
    }
  }

  async function attachTinyImage(session: TmuxSession, imagePath: string): Promise<void> {
    await session.pasteText(droppedPath(imagePath));
    await session.waitForPane((pane) => composerContains(pane, "[Image 1]"), 15_000);
  }

  async function clearDraftAndQuitCleanly(session: TmuxSession, crashPath: string): Promise<void> {
    expect(existsSync(crashPath)).toBe(false);
    if (!hasEmptyComposer(await session.capturePane())) {
      await session.sendKeys("C-c");
      await session.waitForComposer(15_000);
    }
    await quitWith(session, "/quit");
    expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
    expect(existsSync(crashPath)).toBe(false);
  }

  async function closeWithImage(session: TmuxSession, imagePath: string, cmd: string): Promise<void> {
    await attachTinyImage(session, imagePath);
    await session.sendLiteralText(cmd);
    await session.waitForPane((pane) => composerContains(pane, "[Image 1]") && composerContains(pane, "/close"), 15_000);
    await session.sendKeys("Enter");
  }

  const badgeOk = (pane: string, index: number, total: number) =>
    total === 1 ? !/fx \d+\/\d+/.test(pane) : pane.includes(`fx ${index + 1}/${total}`);

  test("image-prefixed close preserves survivor draft: plain /close from fx 1 keeps fx 2 draft", async () => {
    await withImageCloseHost(2, async ({ crashPath, session }) => {
      await promptMarker(session, "INST_ONE");
      await switchAgent(session, 2);
      await session.waitForPane((p) => p.includes("fx 2/2") && !p.includes("DONE_INST_ONE"), 15_000);
      await promptMarker(session, "INST_TWO");
      await session.sendLiteralText("KEEP_CTRL_DRAFT");
      await session.waitForPane((p) => composerContains(p, "KEEP_CTRL_DRAFT"), 15_000);
      await switchAgent(session, 1);
      await session.waitForPane((p) => p.includes("fx 1/2") && p.includes("DONE_INST_ONE"), 15_000);
      await session.sendText("/close");
      const after = await session.waitForSteadyPane((p) => badgeOk(p, 0, 1) && p.includes("DONE_INST_TWO"), 15_000);
      expect(composerContains(after, "KEEP_CTRL_DRAFT")).toBe(true);
      await clearDraftAndQuitCleanly(session, crashPath);
    });
  }, TIMEOUT);

  test("image-prefixed close preserves survivor draft: closing fx 1 with attached image keeps fx 2 draft and image", async () => {
    await withImageCloseHost(2, async ({ imagePath, crashPath, session }) => {
      await promptMarker(session, "INST_ONE");
      await switchAgent(session, 2);
      await session.waitForPane((p) => p.includes("fx 2/2") && !p.includes("DONE_INST_ONE"), 15_000);
      await promptMarker(session, "INST_TWO");
      await attachTinyImage(session, imagePath);
      await session.sendLiteralText(" KEEP_FIRST_DRAFT");
      await session.waitForPane((p) => composerContains(p, "[Image 1]") && composerContains(p, "KEEP_FIRST_DRAFT"), 15_000);
      await switchAgent(session, 1);
      await session.waitForPane((p) => p.includes("fx 1/2") && p.includes("DONE_INST_ONE"), 15_000);
      await closeWithImage(session, imagePath, " /close");
      const after = await session.waitForSteadyPane((p) => badgeOk(p, 0, 1) && p.includes("DONE_INST_TWO"), 15_000);
      expect(existsSync(crashPath)).toBe(false);
      expect({ text: composerContains(after, "KEEP_FIRST_DRAFT"), image: composerContains(after, "[Image 1]") }, `survivor pane:\n${after.trimEnd()}`).toEqual({ text: true, image: true });
      await clearDraftAndQuitCleanly(session, crashPath);
    });
  }, TIMEOUT);

  test("image-prefixed close preserves survivor draft: closing fx 2 with attached image keeps fx 1 draft", async () => {
    await withImageCloseHost(2, async ({ imagePath, crashPath, session }) => {
      await promptMarker(session, "INST_ONE");
      await session.sendLiteralText("KEEP_SECOND_DRAFT");
      await session.waitForPane((p) => composerContains(p, "KEEP_SECOND_DRAFT"), 15_000);
      await switchAgent(session, 2);
      await session.waitForPane((p) => p.includes("fx 2/2") && !p.includes("DONE_INST_ONE"), 15_000);
      await promptMarker(session, "INST_TWO");
      await closeWithImage(session, imagePath, "/close");
      const after = await session.waitForSteadyPane((p) => badgeOk(p, 0, 1) && p.includes("DONE_INST_ONE"), 15_000);
      expect(existsSync(crashPath)).toBe(false);
      expect(composerContains(after, "KEEP_SECOND_DRAFT"), `survivor pane:\n${after.trimEnd()}`).toBe(true);
      await clearDraftAndQuitCleanly(session, crashPath);
    });
  }, TIMEOUT);

  test("image-prefixed close preserves survivor draft: closing last instance with attached image exits cleanly", async () => {
    await withImageCloseHost(1, async ({ imagePath, crashPath, session }) => {
      await promptMarker(session, "LAST_ONE");
      await closeWithImage(session, imagePath, " /close");
      expect(await waitForCondition(() => session.paneStatus().dead, 15_000)).toBe(true);
      expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
      expect(existsSync(crashPath)).toBe(false);
    });
  }, TIMEOUT);

  test("image-prefixed close preserves survivor draft: fixed-seed launch, switch, and close sequence matches model", async () => {
    let rng = 0x7398;
    const next = (bound: number) => ((rng = (Math.imul(rng, 1664525) + 1013904223) >>> 0), rng % bound);
    await withImageCloseHost(2, async ({ imagePath, crashPath, session }) => {
      const slots = [{ marker: "SEED_1", draft: "" }, { marker: "SEED_2", draft: "" }];
      let nextId = 3;
      let cur = 0;
      let closes = 0;
      const clearComposer = async () => {
        if (!slots[cur].draft) return;
        await session.sendKeys("C-c");
        await session.waitForComposer(15_000);
        slots[cur].draft = "";
      };
      const setDraft = async (text: string) => {
        await clearComposer();
        await session.sendLiteralText(text);
        await session.waitForPane((p) => composerContains(p, text), 15_000);
        slots[cur].draft = text;
      };
      const focus = async (target: number) => {
        if (target === cur) return;
        const want = slots[target];
        await switchAgent(session, target + 1);
        const pane = await session.waitForSteadyPane((p) => badgeOk(p, target, slots.length) && p.includes(`DONE_${want.marker}`), 15_000);
        if (want.draft) expect(composerContains(pane, want.draft), `switch ${want.marker}:\n${pane.trimEnd()}`).toBe(true);
        cur = target;
      };
      await promptMarker(session, "SEED_1");
      await setDraft("KEEP_SEED_1");
      await switchAgent(session, 2);
      await session.waitForPane((p) => p.includes("fx 2/2") && hasEmptyComposer(p), 15_000);
      cur = 1;
      await promptMarker(session, "SEED_2");
      await setDraft("KEEP_SEED_2");
      for (let step = 0; step < 5; step += 1) {
        if (slots.length === 1 || (slots.length < 3 && next(3) === 0)) {
          await clearComposer();
          const marker = `SEED_${nextId++}`;
          await session.sendText("/launch");
          await session.waitForPane((p) => p.includes(`fx ${slots.length + 1}/${slots.length + 1}`) && hasEmptyComposer(p), 15_000);
          slots.push({ marker, draft: "" });
          cur = slots.length - 1;
          await promptMarker(session, marker);
          await setDraft(`KEEP_${marker}`);
        } else if (next(3) === 0) {
          await focus((cur + 1 + next(slots.length - 1)) % slots.length);
          if (!slots[cur].draft) await setDraft(`KEEP_${slots[cur].marker}_${step}`);
        } else {
          const survIdx = cur > 0 ? cur - 1 : 1;
          if (!slots[survIdx].draft) {
            const closing = cur;
            await focus(survIdx);
            await setDraft(`KEEP_${slots[survIdx].marker}_${step}`);
            await focus(closing);
          }
          const closed = slots[cur].marker;
          const survivor = slots[survIdx];
          await clearComposer();
          await closeWithImage(session, imagePath, next(2) === 0 ? " /close" : "/close");
          slots.splice(cur, 1);
          cur = cur > 0 ? cur - 1 : 0;
          const after = await session.waitForSteadyPane((p) => badgeOk(p, cur, slots.length) && p.includes(`DONE_${survivor.marker}`), 15_000);
          expect(existsSync(crashPath)).toBe(false);
          expect(composerContains(after, survivor.draft), `step ${step} closed ${closed}, expected ${survivor.draft}:\n${after.trimEnd()}`).toBe(true);
          closes += 1;
        }
      }
      expect(closes).toBeGreaterThanOrEqual(2);
      await clearDraftAndQuitCleanly(session, crashPath);
    });
  }, TIMEOUT);

  // Closing a tool-narrowed profile instance frees its profile arena while the
  // process's MCP host remains shared with surviving instances. Both startup
  // load (--profile) and later config reload (/launch + /mcp list) must keep
  // MCP alias resolution valid and leave hidden built-in tool names intact.
  const listedMcpFixture = join(import.meta.dirname, "fixtures", "mcp-listed-tools-stdio.mjs");
  const guardMallocLib = "/usr/lib/libgmalloc.dylib";
  const hasGuardMalloc = process.platform === "darwin" && existsSync(guardMallocLib);
  const mcpHeapModes: ReadonlyArray<readonly [string, Record<string, string>]> = [
    ["plain", {}],
    [
      "scribble",
      {
        MallocScribble: "1",
        MallocPreScribble: "1",
        MallocGuardEdges: "1",
        MallocNanoZone: "0",
        MALLOC_PERTURB_: "85",
      },
    ],
    ...(hasGuardMalloc ? ([["guarded", { DYLD_INSERT_LIBRARIES: guardMallocLib }]] as const) : []),
  ];

  function xorshift32(seed: number): () => number {
    let state = seed >>> 0;
    return () => {
      state ^= state << 13;
      state ^= state >>> 17;
      state ^= state << 5;
      return state >>> 0;
    };
  }

  function mcpLookupResponder() {
    const toolResults: Array<{ tag: string; name: string; body: string }> = [];
    const respond = (body: string): Response => {
      const prompt = userTexts(body).at(-1) ?? "";
      const tag = prompt.match(/MCP_CHECK_(\d+)/)?.[1] ?? "0";
      const parsed = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
      const results = (parsed.prompt ?? [])
        .flatMap((m) => (Array.isArray(m.content) ? m.content : []) as Array<Record<string, unknown>>)
        .filter((p) => p.type === "tool-result" && typeof p.toolCallId === "string" && p.toolCallId.endsWith(`_${tag}`));
      if (results.length > 0) {
        toolResults.push({ tag, name: String(results.at(-1)?.toolName ?? ""), body });
      }
      if (results.length === 0) return call(`search_${tag}`, "toolbox", { search: "", server: "fixture" });
      if (results.length === 1) return call(`open_echo_${tag}`, "toolbox", { open: "mcp_fixture_echo" });
      if (results.length === 2) return call(`open_shell_${tag}`, "toolbox", { open: "mcp_fixture_shell" });
      if (results.length === 3) return call(`run_echo_${tag}`, "toolbox", { run: "mcp_fixture_echo", arguments: {} });
      return text(`done_${tag}`, `MCP_CHECK_DONE_${tag}`);
    };
    return { respond, toolResults };
  }

  function writeListedMcpConfig(home: string, toolsFile: string, callLog: string, listLog: string, revision: number) {
    writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({
      mcp: {
        fixture: {
          type: "local",
          command: [process.execPath, listedMcpFixture],
          enabled: true,
          environment: {
            FX_MCP_TOOLS_FILE: toolsFile,
            FX_MCP_CALL_LOG: callLog,
            FX_MCP_LIST_LOG: listLog,
            FX_MCP_REV: String(revision),
          },
        },
      },
    }));
  }

  function expectCleanExitAndAliases(
    home: string,
    exitStatus: { dead: boolean; status: number | null } | null,
    bodies: string[],
    label: string,
  ) {
    expect(exitStatus?.dead, `${label}: pane should have exited`).toBe(true);
    expect(exitStatus?.status, `${label}: exit status`).toBe(0);
    expect(existsSync(join(home, ".fx", "diagnostics", "last-crash.jsonl")), `${label}: crash report`).toBe(false);
    const lastBody = bodies.at(-1) ?? "";
    expect(lastBody, `${label}: echo tool ran`).toContain("RAN_echo");
    expect(lastBody, `${label}: colliding shell tool aliased`).toContain("mcp_fixture_shell");
    // Hidden built-ins remain exposed on the surviving main instance under their own names.
    const advertised = toolNames(lastBody);
    expect(advertised, `${label}: read_file built-in`).toContain("read_file");
    expect(advertised, `${label}: edit_file built-in`).toContain("edit_file");
    expect(advertised, `${label}: shell built-in`).toContain("shell");
  }

  test(
    "closing a narrowed --profile or /launch instance keeps MCP tool lookup and hidden built-ins valid",
    async () => {
      for (const [modeName, heapEnv] of mcpHeapModes) {
        for (const flow of ["startup-profile", "launch-reload", "lone-exit"] as const) {
          const home = createIsolatedTestHome();
          const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-mcp-prof-")));
          const trace = join(home, "trace.log");
          const toolsFile = join(home, "tools.json");
          const callLog = join(home, "calls.jsonl");
          const listLog = join(home, "lists.jsonl");
          const label = `${modeName}/${flow}`;
          try {
            mkdirSync(join(home, ".fx"), { recursive: true });
            writeProfile(home, "narrow", { description: "Narrowed to read_file", tools: ["read_file"] });
            writeFileSync(toolsFile, JSON.stringify(["echo", "read_file", "edit_file", "shell"]));
            if (flow !== "launch-reload") {
              writeListedMcpConfig(home, toolsFile, callLog, listLog, 1);
            }
            const { respond } = mcpLookupResponder();
            const requests: Array<{ body: string; headers: Headers }> = [];
            let exitStatus: { dead: boolean; status: number | null } | null = null;
            await withHost(
              respond,
              {
                args: flow === "launch-reload" ? undefined : "--profile narrow",
                env: {
                  FX_PERMISSION_MODE: "full-access",
                  FX_TRACE_LOG: trace,
                  FX_TRACE_SCOPES: "mcp,profile,host,shutdown",
                  ...heapEnv,
                },
                remainOnExit: true,
                reuse: { home, workspace },
                requests,
              },
              async ({ session }) => {
                if (flow === "startup-profile") {
                  await session.sendText("/launch main");
                  await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
                  await switchAgent(session, 1);
                  await session.waitForPane((pane) => pane.includes("fx 1/2"), 15_000);
                  await session.sendText("/close");
                  await session.waitForPane((pane) => !pane.includes("fx 1/2") && !pane.includes("fx 2/2"), 15_000);
                  await session.waitForComposer(15_000);
                  await session.sendText("MCP_CHECK_1");
                  await session.waitForReplyAndTurnEnd("MCP_CHECK_DONE_1", 30_000);
                } else if (flow === "launch-reload") {
                  await session.sendText("/launch narrow");
                  await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
                  writeListedMcpConfig(home, toolsFile, callLog, listLog, 2);
                  await session.sendText("/mcp list");
                  await waitForCondition(
                    () => existsSync(trace) && readFileSync(trace, "utf8").includes("MCP config reload applied"),
                    20_000,
                    50,
                  );
                  await session.waitForComposer(15_000);
                  await session.sendText("/close");
                  await session.waitForPane((pane) => !pane.includes("fx 1/2") && !pane.includes("fx 2/2"), 15_000);
                  await session.waitForComposer(15_000);
                  await session.sendText("MCP_CHECK_1");
                  await session.waitForReplyAndTurnEnd("MCP_CHECK_DONE_1", 30_000);
                } else {
                  writeListedMcpConfig(home, toolsFile, callLog, listLog, 3);
                  await session.sendText("/mcp list");
                  await waitForCondition(
                    () => existsSync(trace) && readFileSync(trace, "utf8").includes("MCP config reload"),
                    20_000,
                    50,
                  );
                }
                await quitWith(session, "/exit");
                exitStatus = session.paneStatus();
              },
            );
            const bodies = requests.map((r) => r.body);
            if (flow === "lone-exit") {
              expect(exitStatus?.status, `${label}: exit status`).toBe(0);
              expect(existsSync(join(home, ".fx", "diagnostics", "last-crash.jsonl")), `${label}: crash report`).toBe(false);
            } else {
              expectCleanExitAndAliases(home, exitStatus, bodies, label);
            }
          } catch (err) {
            const traceTail = existsSync(trace) ? readFileSync(trace, "utf8").split("\n").slice(-30).join("\n") : "(no trace)";
            throw new Error(`${label} failed: ${err instanceof Error ? err.message : String(err)}\ntrace (${trace}):\n${traceTail}`);
          } finally {
            cleanupIsolatedTestHome(home);
            rmSync(workspace, { recursive: true, force: true });
          }
        }
      }
    },
    TIMEOUT * 6,
  );

  test(
    "randomized narrowed profile launches, MCP reloads, and closes keep MCP lookup valid",
    async () => {
      const subsets = [
        ["read_file"],
        ["glob_files"],
        ["read_file", "grep_files"],
        ["grep_files"],
        ["read_file", "toolbox"],
      ];
      const fuzzModes = hasGuardMalloc
        ? mcpHeapModes.filter(([name]) => name === "plain" || name === "guarded")
        : mcpHeapModes.filter(([name]) => name === "plain" || name === "scribble");
      for (const [modeName, heapEnv] of fuzzModes) {
        const nextRand = xorshift32(0x20261227);
        const home = createIsolatedTestHome();
        const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-mcp-fuzz-")));
        const trace = join(home, "trace.log");
        const toolsFile = join(home, "tools.json");
        const callLog = join(home, "calls.jsonl");
        const listLog = join(home, "lists.jsonl");
        const history: string[] = [];
        try {
          mkdirSync(join(home, ".fx"), { recursive: true });
          subsets.forEach((tools, idx) => writeProfile(home, `p${idx}`, { description: `Subset ${idx}`, tools }));
          writeFileSync(toolsFile, JSON.stringify(["echo", "read_file", "edit_file", "shell"]));
          const { respond } = mcpLookupResponder();
          const requests: Array<{ body: string; headers: Headers }> = [];
          let rev = 0;
          let check = 0;
          let exitStatus: { dead: boolean; status: number | null } | null = null;
          await withHost(
            respond,
            {
              env: {
                FX_PERMISSION_MODE: "full-access",
                FX_TRACE_LOG: trace,
                FX_TRACE_SCOPES: "mcp,profile,host,shutdown",
                ...heapEnv,
              },
              remainOnExit: true,
              reuse: { home, workspace },
              requests,
            },
            async ({ session }) => {
              for (let step = 0; step < 6; step += 1) {
                const profileIdx = nextRand() % subsets.length;
                const reloadHere = (nextRand() & 1) === 1 || rev === 0;
                history.push(`step=${step}:launch=p${profileIdx}:reload=${reloadHere}`);
                await session.sendText(`/launch p${profileIdx}`);
                await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
                if (reloadHere) {
                  rev += 1;
                  const appliedBefore = existsSync(trace)
                    ? (readFileSync(trace, "utf8").match(/MCP config reload applied/g) ?? []).length
                    : 0;
                  writeListedMcpConfig(home, toolsFile, callLog, listLog, rev);
                  await session.sendText("/mcp list");
                  await waitForCondition(
                    () =>
                      existsSync(trace) &&
                      (readFileSync(trace, "utf8").match(/MCP config reload applied/g) ?? []).length > appliedBefore,
                    20_000,
                    50,
                  );
                }
                await session.waitForComposer(15_000);
                await session.sendText("/close");
                await session.waitForPane((pane) => !pane.includes("fx 1/2") && !pane.includes("fx 2/2"), 15_000);
                if ((nextRand() & 1) === 1 || step === 5) {
                  check += 1;
                  history.push(`step=${step}:check=${check}`);
                  await session.waitForComposer(15_000);
                  await session.sendText(`MCP_CHECK_${check}`);
                  await session.waitForReplyAndTurnEnd(`MCP_CHECK_DONE_${check}`, 30_000);
                }
              }
              await quitWith(session, "/exit");
              exitStatus = session.paneStatus();
            },
          );
          expectCleanExitAndAliases(home, exitStatus, requests.map((r) => r.body), `${modeName}/fuzz`);
        } catch (err) {
          const traceTail = existsSync(trace) ? readFileSync(trace, "utf8").split("\n").slice(-30).join("\n") : "(no trace)";
          throw new Error(`${modeName}/fuzz [${history.join(", ")}] failed: ${err instanceof Error ? err.message : String(err)}\ntrace (${trace}):\n${traceTail}`);
        } finally {
          cleanupIsolatedTestHome(home);
          rmSync(workspace, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT * 6,
  );


  const FULL_TRANSCRIPT_FOOTER = "esc close · pgup/pgdn scroll";
  const TRANSCRIPT_BLOB_LINES = 400;
  const TRANSCRIPT_EXTRA_LINES = 100;
  const TRANSCRIPT_LINE_PAD = 60;
  const TRANSCRIPT_WAIT_MS = 30_000;
  const TRANSCRIPT_EXIT_WAIT_MS = 15_000;

  function transcriptLine(tag: "A" | "B" | "C", index: number): string {
    return `INST_${tag}_LINE_${String(index).padStart(4, "0")}`;
  }

  function writeTranscriptFile(workspace: string, tag: "A" | "B" | "C", lineCount: number) {
    const pad = "x".repeat(TRANSCRIPT_LINE_PAD);
    const body = Array.from({ length: lineCount }, (_, i) => `${transcriptLine(tag, i + 1)} ${pad}`).join("\n");
    writeFileSync(join(workspace, `file_${tag}.txt`), `${body}\n`);
  }

  function savedBlobCount(fxHome: string): number {
    const root = join(fxHome, "sessions", "v2");
    if (!existsSync(root)) return 0;
    let total = 0;
    for (const id of readdirSync(root)) {
      if (id.startsWith(".")) continue;
      const blobsDir = join(root, id, "blobs");
      if (existsSync(blobsDir) && statSync(blobsDir).isDirectory()) {
        total += readdirSync(blobsDir).length;
      }
    }
    return total;
  }

  // Calls `read_file` once per instance and ends with a bare stop finish (no
  // `text-delta`) so streaming-pacer ticks cannot shift transcript revisions.
  function readBlobRespond(extraForB = false): (body: string) => Response {
    const stop = () => fakeGatewaySse([{ type: "finish", finishReason: { unified: "stop", raw: "stop" } }]);
    return (body: string) => {
      const letter = letterOf(body);
      if (extraForB && letter === "B") {
        if (!body.includes('"toolCallId":"read_B_1"')) {
          return fakeGatewayToolCall("read_B_1", "read_file", { path: "file_B.txt", line_count: TRANSCRIPT_BLOB_LINES + 50 });
        }
        if (!body.includes('"toolCallId":"read_B_2"')) {
          return fakeGatewayToolCall("read_B_2", "read_file", { path: "file_C.txt", line_count: TRANSCRIPT_EXTRA_LINES + 50 });
        }
        return stop();
      }
      if (body.includes(`"toolCallId":"read_${letter}"`)) return stop();
      return fakeGatewayToolCall(`read_${letter}`, "read_file", {
        path: `file_${letter}.txt`,
        line_count: TRANSCRIPT_BLOB_LINES + 50,
      });
    };
  }

  async function runReadBlobTurn(session: TmuxSession, tag: "A" | "B", expectedFiles: number) {
    const explored = `Explored ${expectedFiles} ${expectedFiles === 1 ? "file" : "files"}`;
    await session.sendText(`HOST_${tag} read`);
    await session.waitForPane(
      (pane) => pane.includes(`file_${tag}.txt`) && pane.includes(explored) && turnSettled(pane) && hasEmptyComposer(pane),
      TRANSCRIPT_WAIT_MS,
    );
  }

  async function waitForTranscriptOrExit(
    session: TmuxSession,
    ready: (pane: string) => boolean,
    timeoutMs = TRANSCRIPT_EXIT_WAIT_MS,
  ): Promise<{ pane: string; status: { dead: boolean; status: number | null } }> {
    const pane = await session.waitForPane((value) => session.paneStatus().dead || ready(value), timeoutMs);
    return { pane, status: session.paneStatus() };
  }

  function readStderrTail(stderrPath: string): string {
    if (!existsSync(stderrPath)) return "";
    const text = readFileSync(stderrPath, "utf8");
    return text.slice(-2000).trim();
  }

  async function withTranscriptHost(
    respond: (body: string) => Response,
    run: (ctx: { session: TmuxSession; workspace: string; fxHome: string; crashPath: string }) => Promise<void>,
  ) {
    const home = createIsolatedTestHome();
    const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-transcript-")));
    const fxHome = join(home, ".fx");
    const stderrPath = join(home, "stderr.log");
    const crashPath = join(fxHome, "diagnostics", "last-crash.jsonl");
    try {
      await withHost(
        respond,
        {
          instances: 2,
          remainOnExit: true,
          reuse: { home, workspace },
          stderrPath,
          env: ({ baseUrl, chatUrl }) => ({
            FX_HOME: fxHome,
            FX_TEST_GATEWAY_CHAT_URL: chatUrl,
            FX_TEST_GEMINI_BASE_URL: baseUrl,
            FX_DISABLE_KEYCHAIN: "1",
          }),
        },
        ({ session }) => run({ session, workspace, fxHome, crashPath }),
      );
    } catch (err) {
      const stderr = readStderrTail(stderrPath);
      if (stderr && err instanceof Error) err.message = `${err.message}\nfx stderr:\n${stderr}`;
      throw err;
    } finally {
      cleanupIsolatedTestHome(home);
      rmSync(workspace, { recursive: true, force: true });
    }
  }

  async function setupMatchedTranscriptInstances(session: TmuxSession, workspace: string, fxHome: string) {
    writeTranscriptFile(workspace, "A", TRANSCRIPT_BLOB_LINES);
    writeTranscriptFile(workspace, "B", TRANSCRIPT_BLOB_LINES);
    await session.waitForPane((pane) => pane.includes("fx 1/2"), TRANSCRIPT_EXIT_WAIT_MS);
    await runReadBlobTurn(session, "A", 1);

    await switchAgent(session, 2);
    await session.waitForPane((pane) => pane.includes("fx 2/2") && hasEmptyComposer(pane), TRANSCRIPT_EXIT_WAIT_MS);
    // One notice on fx 2 aligns its transcript revision with fx 1's initial banner.
    await session.sendText("/version");
    await session.waitForPane((pane) => pane.includes("version:") && hasEmptyComposer(pane), TRANSCRIPT_EXIT_WAIT_MS);
    await runReadBlobTurn(session, "B", 1);

    expect(await waitForCondition(() => savedBlobCount(fxHome) >= 2, TRANSCRIPT_WAIT_MS)).toBe(true);

    await session.sendKeys("C-o");
    const paneB = await session.waitForPane(
      (pane) => pane.includes(FULL_TRANSCRIPT_FOOTER) && pane.includes(transcriptLine("B", TRANSCRIPT_BLOB_LINES)),
      TRANSCRIPT_EXIT_WAIT_MS,
    );
    expect(paneB).not.toContain("INST_A_LINE_");
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !pane.includes(FULL_TRANSCRIPT_FOOTER), TRANSCRIPT_EXIT_WAIT_MS);
  }

  test(
    "full transcript stays isolated across instances: control opens and scrolls fx 1 alone with mismatched sizes",
    async () => {
      await withTranscriptHost(readBlobRespond(true), async ({ session, workspace, crashPath }) => {
        writeTranscriptFile(workspace, "A", TRANSCRIPT_BLOB_LINES);
        writeTranscriptFile(workspace, "B", TRANSCRIPT_BLOB_LINES);
        writeTranscriptFile(workspace, "C", TRANSCRIPT_EXTRA_LINES);
        await session.waitForPane((pane) => pane.includes("fx 1/2"), TRANSCRIPT_EXIT_WAIT_MS);
        await runReadBlobTurn(session, "A", 1);

        await switchAgent(session, 2);
        await session.waitForPane((pane) => pane.includes("fx 2/2") && hasEmptyComposer(pane), TRANSCRIPT_EXIT_WAIT_MS);
        await runReadBlobTurn(session, "B", 2);

        await switchAgent(session, 1);
        await session.waitForPane(
          (pane) => pane.includes("fx 1/2") && pane.includes("file_A.txt") && hasEmptyComposer(pane),
          TRANSCRIPT_EXIT_WAIT_MS,
        );

        await session.sendKeys("C-o");
        const opened = await session.waitForPane(
          (pane) => pane.includes(FULL_TRANSCRIPT_FOOTER) && pane.includes(transcriptLine("A", TRANSCRIPT_BLOB_LINES)),
          TRANSCRIPT_EXIT_WAIT_MS,
        );
        expect(opened).not.toContain("INST_B_LINE_");

        await session.sendKeys("Home");
        const top = await session.waitForPane(
          (pane) => pane.includes(FULL_TRANSCRIPT_FOOTER) && pane.includes(transcriptLine("A", 1)),
          TRANSCRIPT_EXIT_WAIT_MS,
        );
        expect(top).not.toContain("INST_B_LINE_");

        await session.sendKeys("End");
        const bottom = await session.waitForPane(
          (pane) => pane.includes(FULL_TRANSCRIPT_FOOTER) && pane.includes(transcriptLine("A", TRANSCRIPT_BLOB_LINES)),
          TRANSCRIPT_EXIT_WAIT_MS,
        );
        expect(bottom).not.toContain("INST_B_LINE_");

        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes(FULL_TRANSCRIPT_FOOTER), TRANSCRIPT_EXIT_WAIT_MS);
        await quitWith(session, "/quit");
        expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
        expect(existsSync(crashPath)).toBe(false);
      });
    },
    TIMEOUT,
  );

  async function expectFullTranscriptOnlyA(session: TmuxSession, crashPath: string) {
    await session.sendKeys("C-o");
    const opened = await waitForTranscriptOrExit(
      session,
      (pane) =>
        pane.includes(FULL_TRANSCRIPT_FOOTER) &&
        (pane.includes("INST_A_LINE_") || pane.includes("INST_B_LINE_")),
    );
    let home = opened;
    if (!opened.status.dead) {
      await session.sendKeys("Home");
      home = await waitForTranscriptOrExit(
        session,
        (pane) => pane.includes(transcriptLine("A", 1)) || pane.includes(transcriptLine("B", 1)),
      );
    }
    const diagnostic = `opened pane:\n${opened.pane.trimEnd()}\n\nhome pane:\n${home.pane.trimEnd()}`;
    expect(
      {
        dead: home.status.dead,
        status: home.status.status,
        crash: existsSync(crashPath),
        openHasA: opened.pane.includes(transcriptLine("A", TRANSCRIPT_BLOB_LINES)),
        openHasB: opened.pane.includes("INST_B_LINE_"),
        homeHasA: home.pane.includes(transcriptLine("A", 1)),
        homeHasB: home.pane.includes("INST_B_LINE_"),
      },
      diagnostic,
    ).toEqual({
      dead: false,
      status: null,
      crash: false,
      openHasA: true,
      openHasB: false,
      homeHasA: true,
      homeHasB: false,
    });
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !pane.includes(FULL_TRANSCRIPT_FOOTER), TRANSCRIPT_EXIT_WAIT_MS);
    await quitWith(session, "/quit");
    expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
    expect(existsSync(crashPath)).toBe(false);
  }

  test(
    "full transcript stays isolated across instances: switching from fx 2 to fx 1 with matched revision shows fx 1",
    async () => {
      await withTranscriptHost(readBlobRespond(false), async ({ session, workspace, fxHome, crashPath }) => {
        await setupMatchedTranscriptInstances(session, workspace, fxHome);
        await switchAgent(session, 1);
        await session.waitForPane(
          (pane) => pane.includes("fx 1/2") && pane.includes("file_A.txt") && hasEmptyComposer(pane),
          TRANSCRIPT_EXIT_WAIT_MS,
        );
        await expectFullTranscriptOnlyA(session, crashPath);
      });
    },
    TIMEOUT,
  );

  test(
    "full transcript stays isolated across instances: closing fx 2 and scrolling fx 1 to Home stays alive and shows fx 1",
    async () => {
      await withTranscriptHost(readBlobRespond(false), async ({ session, workspace, fxHome, crashPath }) => {
        await setupMatchedTranscriptInstances(session, workspace, fxHome);
        await session.sendText("/close");
        await session.waitForPane(
          (pane) =>
            !pane.includes("fx 2/2") &&
            pane.includes("file_A.txt") &&
            !pane.includes("file_B.txt") &&
            hasEmptyComposer(pane),
          TRANSCRIPT_EXIT_WAIT_MS,
        );
        await expectFullTranscriptOnlyA(session, crashPath);
      });
    },
    TIMEOUT,
  );

  test(
    "full transcript stays isolated across instances: fixed-seed randomized toggle switch and close stays isolated",
    async () => {
      await withTranscriptHost(readBlobRespond(false), async ({ session, workspace, fxHome, crashPath }) => {
        await setupMatchedTranscriptInstances(session, workspace, fxHome);
        let seed = 0x7415 >>> 0;
        const next = () => {
          seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
          return seed;
        };
        let active: 1 | 2 = 2;
        let open = false;
        const checkExclusive = (pane: string, tag: "A" | "B") => {
          const other = tag === "A" ? "B" : "A";
          expect({ dead: session.paneStatus().dead, crash: existsSync(crashPath), own: pane.includes(`INST_${tag}_LINE_`), leaked: pane.includes(`INST_${other}_LINE_`) }).toEqual({ dead: false, crash: false, own: true, leaked: false });
        };
        for (let i = 0; i < 6; i++) {
          const tag = active === 1 ? "A" : "B";
          if (!open) {
            if (next() % 2 === 0) {
              active = active === 1 ? 2 : 1;
              const nextTag = active === 1 ? "A" : "B";
              await switchAgent(session, active);
              await session.waitForPane((p) => p.includes(`fx ${active}/2`) && p.includes(`file_${nextTag}.txt`) && hasEmptyComposer(p), TRANSCRIPT_EXIT_WAIT_MS);
            } else {
              await session.sendKeys("C-o");
              const res = await waitForTranscriptOrExit(session, (p) => p.includes(FULL_TRANSCRIPT_FOOTER) && (p.includes("INST_A_LINE_") || p.includes("INST_B_LINE_")));
              checkExclusive(res.pane, tag);
              open = true;
            }
          } else {
            const pick = next() % 3;
            if (pick === 0) {
              await session.sendKeys("Escape");
              await session.waitForPane((p) => !p.includes(FULL_TRANSCRIPT_FOOTER), TRANSCRIPT_EXIT_WAIT_MS);
              open = false;
            } else {
              const line = pick === 1 ? 1 : TRANSCRIPT_BLOB_LINES;
              await session.sendKeys(pick === 1 ? "Home" : "End");
              const res = await waitForTranscriptOrExit(session, (p) => p.includes(transcriptLine("A", line)) || p.includes(transcriptLine("B", line)));
              checkExclusive(res.pane, tag);
            }
          }
        }
        if (open) {
          await session.sendKeys("Escape");
          await session.waitForPane((p) => !p.includes(FULL_TRANSCRIPT_FOOTER), TRANSCRIPT_EXIT_WAIT_MS);
        }
        if (active === 1) {
          await switchAgent(session, 2);
          await session.waitForPane((p) => p.includes("fx 2/2") && hasEmptyComposer(p), TRANSCRIPT_EXIT_WAIT_MS);
        }
        await session.sendText("/close");
        await session.waitForPane((p) => !p.includes("fx 2/2") && p.includes("file_A.txt") && hasEmptyComposer(p), TRANSCRIPT_EXIT_WAIT_MS);
        await expectFullTranscriptOnlyA(session, crashPath);
      });
    },
    TIMEOUT,
  );

  const workspaceTraceTail = (trace: string) =>
    existsSync(trace) ? readFileSync(trace, "utf8").slice(-4000) : "<missing>";

  function assertWorkspaceTrace(
    trace: string,
    start: number,
    forbid: readonly string[],
    min: { swaps: number; frees: number; snapshots: number; mcpPresent: number },
  ) {
    const tail = () => workspaceTraceTail(trace);
    expect(existsSync(trace), tail()).toBe(true);
    const seen = new Set<string>();
    const counts = { swaps: 0, frees: 0, snapshots: 0, mcpPresent: 0 };
    const prefix = "[workspace] event=workspace.";
    for (const line of readFileSync(trace, "utf8").slice(start).split("\n")) {
      const idx = line.indexOf(prefix);
      if (idx < 0) continue;
      for (const secret of forbid) {
        expect(line, `path leak\n${tail()}`).not.toContain(secret);
      }
      const body = line.slice(idx + prefix.length);
      const swapMatch = /^swap v=1 gen=(\d+) synced=true changed=(?:true|false)$/.exec(body);
      const freeMatch = /^free v=1 gen=(\d+) after_swap=true$/.exec(body);
      if (swapMatch) {
        expect(seen.has(swapMatch[1]!), `dup swap\n${tail()}`).toBe(false);
        seen.add(swapMatch[1]!);
        counts.swaps += 1;
      } else if (freeMatch) {
        expect(seen.delete(freeMatch[1]!), `bad free\n${tail()}`).toBe(true);
        counts.frees += 1;
      } else if (/^snapshot v=1 locked=true owned=true$/.test(body)) {
        counts.snapshots += 1;
      } else if (/^mcp_clone v=1 owned=true present=(?:true|false)$/.test(body)) {
        if (body.endsWith("present=true")) counts.mcpPresent += 1;
      } else {
        expect(false, `unexpected trace: ${body}\n${tail()}`).toBe(true);
      }
    }
    expect(counts.swaps, tail()).toBeGreaterThanOrEqual(min.swaps);
    expect(counts.frees, tail()).toBeGreaterThanOrEqual(min.frees);
    expect(counts.snapshots, tail()).toBeGreaterThanOrEqual(min.snapshots);
    expect(counts.mcpPresent, tail()).toBeGreaterThanOrEqual(min.mcpPresent);
  }

  test(
    "workspace access sync: idle instance workspace commands beside active tool and MCP call",
    async () => {
      const home = createIsolatedTestHome();
      const rawScratch = mkdtempSync(join("/tmp", "fx-ws-sync-"));
      const scratch = realpathSync(rawScratch);
      const workspace = join(scratch, "ws");
      const extra = join(scratch, "extra");
      const trace = join(home, "trace.log");
      for (const dir of [workspace, extra, join(home, ".fx")]) {
        mkdirSync(dir, { recursive: true });
      }
      useMcpCallFixture(home);
      const tail = () => workspaceTraceTail(trace);
      const cmd =
        `: > started; ${mcpCallStep(1, "go")}; ` +
        "i=0; while [ ! -f release ] && [ $i -lt 600 ]; do sleep 0.05; i=$((i+1)); done";
      const respond = (body: string) => {
        const prompt = (JSON.parse(body) as { prompt?: Array<{ role?: string }> }).prompt;
        if (letterOf(body) === "B" && prompt?.at(-1)?.role !== "tool") {
          return shellRun("ws_hold", cmd);
        }
        return answerByLetter(body);
      };
      try {
        await withHost(
          respond,
          {
            args: "--instances 2",
            remainOnExit: true,
            reuse: { home, workspace },
            env: {
              FX_PERMISSION_MODE: "full-access",
              FX_TEST_STEER_YIELD_GRACE_MS: "600000",
              FX_TRACE_LOG: trace,
              FX_TRACE_SCOPES: "workspace",
            },
          },
          async ({ session }) => {
            try {
              const send = async (text: string, ready: (pane: string) => boolean) => {
                await session.sendText(text);
                await session.waitForPane(ready, 15_000);
              };
              await session.waitForPane((p) => p.includes("fx 1/2"), 15_000);
              const traceStart = existsSync(trace) ? readFileSync(trace, "utf8").length : 0;
              await session.sendText("HOST_B hold");
              await waitForPath(join(workspace, "started"), 30_000);
              await switchAgent(session, 2);
              await session.waitForPane((p) => p.includes("fx 2/2") && hasEmptyComposer(p), 15_000);
              await send(`/workspace add ${extra}`, (p) => p.replace(/\s+/g, "").includes(`${extra}saved=true`));
              writeFileSync(join(workspace, "go"), "");
              await waitUntil("mcp call finished", () => exitOf(workspace, 1) !== "", 30_000, session);
              expect(exitOf(workspace, 1), `err=${errOf(workspace, 1)}\n${tail()}`).toBe("exit=0");
              await send("/workspace list", (p) => p.replace(/\s+/g, "").split(`${extra}saved=true`).length > 2);
              await send(`/workspace remove ${extra}`, (p) => p.includes("additional directories: (none)"));
              writeFileSync(join(workspace, "release"), "");
              await switchAgent(session, 1);
              await session.waitForReplyAndTurnEnd("HOST_ANSWER_B", 30_000);
              await session.sendText("/quit");
              await waitForCondition(() => session.paneStatus().dead, 15_000);
              expect(session.paneStatus(), tail()).toMatchObject({ dead: true, status: 0 });
              assertWorkspaceTrace(trace, traceStart, [rawScratch, scratch, home], {
                swaps: 2,
                frees: 1,
                snapshots: 1,
                mcpPresent: 1,
              });
            } finally {
              try {
                writeFileSync(join(workspace, "go"), "");
                writeFileSync(join(workspace, "release"), "");
              } catch {}
            }
          },
        );
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(rawScratch, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "workspace access sync: seeded random workspace commands beside active tool",
    async () => {
      const seeds = [
        0x57530004, 0x57530019, 0x5753002e, 0x57530043, 0x57530058,
        0x5753006d, 0x57530082, 0x57530097, 0x575300ac, 0x575300c1,
        0x575300d6, 0x575300eb, 0x57530100, 0x57530115, 0x5753012a,
        0x5753013f, 0x57530154, 0x57530169, 0x5753017e, 0x57530193,
      ] as const;
      const rejectMarker = "Workspace update rejected: directory is not configured as an additional workspace";
      const countOf = (text: string, needle: string) => text.split(needle).length - 1;
      const runSeed = async (initialSeed: number) => {
        const hex = initialSeed.toString(16).padStart(8, "0");
        const home = createIsolatedTestHome();
        const rawScratch = mkdtempSync(join("/tmp", "fx-ws-fuzz-"));
        const scratch = realpathSync(rawScratch);
        const workspace = join(scratch, "ws");
        const d1 = join(scratch, "d1");
        const d2 = join(scratch, "d2");
        const trace = join(home, "trace.log");
        for (const dir of [workspace, d1, d2, join(home, ".fx")]) {
          mkdirSync(dir, { recursive: true });
        }
        const tail = () => workspaceTraceTail(trace);
        const cmd = ": > started; i=0; while [ ! -f release ] && [ $i -lt 600 ]; do sleep 0.05; i=$((i+1)); done";
        const respond = (body: string) => {
          const prompt = (JSON.parse(body) as { prompt?: Array<{ role?: string }> }).prompt;
          if (letterOf(body) === "B" && prompt?.at(-1)?.role !== "tool") {
            return shellRun("ws_fuzz_hold", cmd);
          }
          return answerByLetter(body);
        };
        const snapMarker = `primary=${workspace}`;
        let state = initialSeed >>> 0;
        const next = () => {
          state ^= state << 13;
          state ^= state >>> 17;
          state ^= state << 5;
          return state >>> 0;
        };
        const steps: string[] = [];
        try {
          await withHost(
            respond,
            {
              args: "--instances 2",
              remainOnExit: true,
              reuse: { home, workspace },
              env: {
                FX_PERMISSION_MODE: "full-access",
                FX_TEST_STEER_YIELD_GRACE_MS: "600000",
                FX_TRACE_LOG: trace,
                FX_TRACE_SCOPES: "workspace",
              },
            },
            async ({ session }) => {
              try {
                await session.waitForPane((p) => p.includes("fx 1/2"), 15_000);
                const traceStart = existsSync(trace) ? readFileSync(trace, "utf8").length : 0;
                await session.sendText("HOST_B hold");
                await waitForPath(join(workspace, "started"), 30_000);
                await switchAgent(session, 2);
                await session.waitForPane((p) => p.includes("fx 2/2") && hasEmptyComposer(p), 15_000);

                const active = new Set<string>();
                let expectedSnaps = 0;
                let expectedRejects = 0;
                let didFree = false;
                const runCmd = async (input: string, expectsReject = false) => {
                  steps.push(input);
                  if (expectsReject) expectedRejects += 1;
                  else expectedSnaps += 1;
                  await session.sendText(input);
                  return await session.waitForStableScrollback(
                    (sb) =>
                      countOf(sb, snapMarker) >= expectedSnaps &&
                      countOf(sb, rejectMarker) >= expectedRejects,
                    15_000,
                  );
                };

                const table: Array<() => Promise<unknown>> = [
                  async () => {
                    if (active.size > 0) didFree = true;
                    active.add(d1);
                    await runCmd(`/workspace add ${d1}`);
                  },
                  async () => {
                    if (active.size > 0) didFree = true;
                    active.add(d2);
                    await runCmd(`/workspace add ${d2}`);
                  },
                  async () => {
                    const present = active.delete(d1);
                    if (present) didFree = true;
                    await runCmd(`/workspace remove ${d1}`, !present);
                  },
                  async () => {
                    const present = active.delete(d2);
                    if (present) didFree = true;
                    await runCmd(`/workspace remove ${d2}`, !present);
                  },
                  async () => {
                    await runCmd("/workspace list");
                  },
                  async () => {
                    if (active.size > 0) didFree = true;
                    active.clear();
                    await runCmd("/workspace clear");
                  },
                ];

                for (let step = 0; step < 6; step += 1) {
                  await table[step === 0 ? 0 : next() % table.length]!();
                }
                if (!didFree) {
                  active.delete(d1);
                  await runCmd(`/workspace remove ${d1}`);
                }

                const finalScrollback = await runCmd("/workspace list");
                const lastBlock = finalScrollback.slice(finalScrollback.lastIndexOf(snapMarker));
                const compact = lastBlock.replace(/\s+/g, "");
                if (active.size === 0) {
                  expect(lastBlock, `seed=0x${hex}\n${lastBlock}`).toContain("additional directories: (none)");
                } else {
                  expect(lastBlock, `seed=0x${hex}\n${lastBlock}`).not.toContain("additional directories: (none)");
                }
                for (const dir of [d1, d2]) {
                  expect(compact.includes(`${dir}saved=true`), `seed=0x${hex} ${dir}\n${lastBlock}`).toBe(active.has(dir));
                }

                writeFileSync(join(workspace, "release"), "");
                await switchAgent(session, 1);
                await session.waitForReplyAndTurnEnd("HOST_ANSWER_B", 30_000);
                await session.sendText("/quit");
                await waitForCondition(() => session.paneStatus().dead, 15_000);
                expect(session.paneStatus(), `seed=0x${hex}\n${tail()}`).toMatchObject({ dead: true, status: 0 });
                assertWorkspaceTrace(trace, traceStart, [rawScratch, scratch, home], {
                  swaps: 2,
                  frees: 1,
                  snapshots: 1,
                  mcpPresent: 0,
                });
              } finally {
                try {
                  writeFileSync(join(workspace, "release"), "");
                } catch {}
              }
            },
          );
        } catch (err) {
          throw new Error(
            `seed=0x${hex} steps=${JSON.stringify(steps)}\n${err instanceof Error ? err.message : String(err)}`,
            { cause: err },
          );
        } finally {
          cleanupIsolatedTestHome(home);
          rmSync(rawScratch, { recursive: true, force: true });
        }
      };
      for (let i = 0; i < seeds.length; i += 4) {
        await Promise.all(seeds.slice(i, i + 4).map(runSeed));
      }
    },
    300_000,
  );

  async function runAuthorityTrace(
    run: (session: TmuxSession, waitReady: (ok: (pane: string) => boolean) => Promise<string>) => Promise<void>,
    extraRequired: string[],
  ) {
    const home = createIsolatedTestHome();
    const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-authority-")));
    const tracePath = join(home, "authority.trace.log");
    const crashPath = join(home, ".fx", "diagnostics", "last-crash.jsonl");
    let failed = false;
    try {
      const opts = {
        instances: 2,
        env: { FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "authority" },
        remainOnExit: true,
        reuse: { home, workspace },
      };
      await withHost(echoMarker, opts, async ({ session }) => {
        const waitReady = (ok: (pane: string) => boolean) =>
          session.waitForPane((pane) => ok(pane) && hasEmptyComposer(pane), 15_000);
        await waitReady((p) => p.includes("fx 1/2"));
        await run(session, waitReady);
        await quitWith(session, "/quit");
        expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
      });
      expect(existsSync(crashPath)).toBe(false);
      const steps = readFileSync(tracePath, "utf8")
        .split("\n")
        .filter((line) => line.includes("contract=authority_visibility"))
        .map((line) => / step=(\S+)/.exec(line)?.[1] ?? "");
      expect(steps.every(Boolean)).toBe(true);
      const prevOf: Record<string, string[]> = {
        instance_publish: ["instance_init_persistence"],
        host_publish: ["host_configured"],
        host_close_begin: ["host_unpublish"],
        session_close_begin: ["session_unpublish"],
        agent_free_begin: ["child_unpublish", "first_instance_unpublish"],
        child_id_free: ["child_id_swap"],
      };
      for (let i = 0; i < steps.length; i += 1) {
        const prev = i > 0 ? steps[i - 1] : "";
        if (steps[i] === "instance_init_persistence" && prev === "instance_publish") {
          expect(steps[i + 1] ?? "", `orphan init at ${i}`).toBe("instance_publish");
        }
        if (Object.hasOwn(prevOf, steps[i])) {
          expect(prevOf[steps[i]], `${steps[i]}@${i} after ${prev}`).toContain(prev);
        }
      }
      const inits = steps.filter((s) => s === "instance_init_persistence").length;
      const pubs = steps.filter((s) => s === "instance_publish").length;
      expect(inits).toBeGreaterThanOrEqual(pubs);
      expect(inits).toBeLessThanOrEqual(pubs + 1);
      for (const req of [...Object.keys(prevOf), ...extraRequired]) expect(steps).toContain(req);
    } catch (err) {
      failed = true;
      throw new Error(`${err instanceof Error ? err.message : String(err)}\ntrace: ${tracePath}`, { cause: err });
    } finally {
      if (!failed) cleanupIsolatedTestHome(home);
      rmSync(workspace, { recursive: true, force: true });
    }
  }

  test("instance lifecycle emits ordered authority traces across launch reset and close", async () => {
    await runAuthorityTrace(async (session, waitReady) => {
      await promptMarker(session, "AUTH_ONE");
      await session.sendText("/new");
      await waitReady((p) => p.includes("fx 1/2") && !p.includes("DONE_AUTH_ONE"));
      await session.sendText("/launch");
      await waitReady((p) => p.includes("fx 3/3"));
      await switchAgent(session, 2);
      await waitReady((p) => p.includes("fx 2/3"));
      await session.sendText("/close");
      await waitReady((p) => p.includes("/2"));
      await switchAgent(session, 1);
      await waitReady((p) => p.includes("fx 1/2"));
      await session.sendText("/close");
      await waitReady((p) => !/fx \d+\/\d+/.test(p));
    }, ["session_publish", "child_unpublish", "first_instance_unpublish"]);
  }, TIMEOUT);

  const isNightly = process.env.GITHUB_EVENT_NAME === "schedule" || process.env.GITHUB_WORKFLOW === "Nightly";

  test("instance lifecycle fuzz emits ordered authority traces for fixed-seed commands", async () => {
    // 20 PR / 30 nightly seeds x 12 steps.
    const allSeeds = [
      0x4a7c2e12, 0xf163aa1e, 0x50d6101e, 0x8c4f7829, 0x03279c5d, 0xde9b60de, 0xb88fd57a, 0xf538b83e, 0xf3c036b2, 0xdc301c79,
      0xa372ae6e, 0x0b4f9ed2, 0xe24bcf6a, 0x5ef722f9, 0x9ca0b16d, 0xc7b10fc2, 0xe5f3cbb1, 0xbf71a705, 0xbfcf2fe9, 0x80919065,
      0x3fb1fc61, 0x8a9d2d11, 0x3c4c1651, 0x24f28142, 0x2f60dac2, 0x8c7d0a59, 0x04b5cf62, 0xf433f689, 0x96114b16, 0x479ab3d6,
    ] as const;
    const selected = isNightly ? allSeeds : allSeeds.slice(0, 20);
    const runSeed = async (initialSeed: number) => {
      const hex = initialSeed.toString(16).padStart(8, "0");
      const steps: string[] = [];
      try {
        await runAuthorityTrace(async (session, waitReady) => {
          let seed = initialSeed >>> 0;
          const next = (n: number) => ((seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0) % n);
          let count = 2;
          let active = 1;
          const hasHeader = (p: string) => (count === 1 ? !/fx \d+\/\d+/.test(p) : p.includes(`fx ${active}/${count}`));
          const waitHeader = () => waitReady(hasHeader);
          for (let i = 0; i < 12; i += 1) {
            const op = next(4);
            if (op === 0 && count < 4) {
              steps.push("launch");
              count += 1;
              active = count;
              await session.sendText("/launch");
              await waitHeader();
            } else if (op === 1 && count > 1) {
              const target = ((active - 1 + 1 + next(count - 1)) % count) + 1;
              steps.push(`switch:${target}`);
              active = target;
              await switchAgent(session, target);
              await waitHeader();
            } else if (op === 2 && count > 1) {
              steps.push("close");
              count -= 1;
              await session.sendText("/close");
              const pane = await waitReady((p) => (count === 1 ? !/fx \d+\/\d+/.test(p) : p.includes(`/${count}`)));
              active = count === 1 ? 1 : Number(new RegExp(`fx (\\d+)/${count}`).exec(pane)?.[1] ?? "1");
            } else {
              const tag = `FZ_${i}`;
              steps.push(`new:${tag}`);
              await promptMarker(session, tag);
              await session.sendText("/new");
              await waitReady((p) => !p.includes(`DONE_${tag}`));
              await waitHeader();
            }
          }
        }, ["session_publish", "child_unpublish"]);
      } catch (err) {
        throw new Error(
          `seed=0x${hex} steps=${JSON.stringify(steps)}\n${err instanceof Error ? err.message : String(err)}`,
          { cause: err },
        );
      }
    };
    for (let i = 0; i < selected.length; i += 4) {
      await Promise.all(selected.slice(i, i + 4).map(runSeed));
    }
  }, isNightly ? 480_000 : 180_000);

  type PermMode = "ask" | "auto" | "full-access";
  const permFooter = (mode: PermMode) => (mode === "full-access" ? "full access ·" : `${mode} ·`);
  const nextPermMode = (mode: PermMode): PermMode => (mode === "ask" ? "auto" : mode === "auto" ? "full-access" : "ask");
  const readTrace = (path: string) => (existsSync(path) ? readFileSync(path, "utf8") : "");
  const readSettingsMode = (home: string) =>
    (JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8")) as { permission_mode?: string }).permission_mode;

  const spawnIdleAlpha = (body: string): Response => {
    const texts = userTexts(body);
    if ((texts[0] ?? "").includes("ALPHA_PERM_TASK")) return text("alpha_perm_ok", "ALPHA_PERM_READY");
    if (reportTurn(body)) return text("main_perm_done", "MAIN_PERM_REPORT");
    if (!answered(body)) {
      return call("spawn_alpha_perm", "subagent", {
        request: { action: "message", agent: "alpha", message: "ALPHA_PERM_TASK" },
      });
    }
    return text("main_perm_sent", "MAIN_PERM_SENT");
  };

  async function waitPermTrace(trace: string, mark: number, needle: string, session: TmuxSession, label: string) {
    await waitUntil(
      `${label} (${needle})`,
      () => readTrace(trace).slice(mark).includes(needle),
      15_000,
      session,
      () => `trace_tail=${JSON.stringify(readTrace(trace).slice(mark))}`,
    );
    return readTrace(trace).slice(mark);
  }

  async function waitFooterMode(session: TmuxSession, mode: PermMode, label: string) {
    const prefix = permFooter(mode);
    return await waitShows(
      session,
      `${label} footer ${prefix}`,
      (pane) => pane.split("\n").some((line) => line.startsWith(prefix)),
      15_000,
    );
  }

  async function switchPermAgent(session: TmuxSession, target: "main" | "alpha") {
    await showNamedAgent(session, target);
    const marker = target === "alpha" ? "ALPHA_PERM_READY" : "MAIN_PERM_SENT";
    await waitShows(session, `${target} screen`, (pane) => pane.includes(marker), 15_000);
    await session.waitForComposer(15_000);
  }

  async function startWithIdleAlpha(run: (host: Host & { trace: string }) => Promise<void>) {
    const trace = join(tmpdir(), `fx-subagent-perm-${process.pid}-${Date.now()}-${Math.random().toString(36).slice(2)}.log`);
    try {
      await withHost(
        spawnIdleAlpha,
        {
          settings: { permission_mode: "auto", yolo_acknowledged: true },
          env: { FX_PERMISSION_MODE: undefined, FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "permission,host" },
        },
        async (host) => {
          await waitFooterMode(host.session, "auto", "initial main");
          await host.session.sendText("SPAWN_ALPHA_PERM");
          await waitShows(
            host.session,
            "alpha started and reported",
            (pane) => sentRow("alpha").test(pane) && pane.includes("MAIN_PERM_REPORT"),
            30_000,
          );
          await host.session.waitForComposer(15_000);
          await run({ ...host, trace });
        },
      );
    } finally {
      rmSync(trace, { force: true });
    }
  }

  test(
    "subagent permission reset clears override and persists owner ask without persisting subagent override",
    async () => {
      await startWithIdleAlpha(async ({ home, session, trace }) => {
        await switchPermAgent(session, "alpha");
        await waitFooterMode(session, "auto", "alpha initial");

        // Subagent override to full-access must stay out of settings.json.
        let mark = readTrace(trace).length;
        await session.sendText("/permissions full-access");
        await waitFooterMode(session, "full-access", "alpha full-access");
        let slice = await waitPermTrace(trace, mark, "interactive_permission_mode_selected mode=full-access", session, "alpha select");
        expect(slice).not.toContain("interactive_permission_mode_persisted");
        expect(readSettingsMode(home)).toBe("auto");
        expect(readTrace(trace)).not.toContain("interactive_permission_mode_persisted mode=full-access");

        // Confirm main stays auto and alpha keeps its override across switches.
        await switchPermAgent(session, "main");
        await waitFooterMode(session, "auto", "main still auto");
        mark = readTrace(trace).length;
        await session.sendText("/permissions auto");
        await waitPermTrace(trace, mark, "interactive_permission_mode_persisted mode=auto", session, "main auto");
        expect(readSettingsMode(home)).toBe("auto");

        await switchPermAgent(session, "alpha");
        await waitFooterMode(session, "full-access", "alpha kept full-access");

        // Reset on alpha clears its override, resets main to ask, and persists ask.
        mark = readTrace(trace).length;
        await session.sendText("/permissions reset");
        await waitShows(
          session,
          "reset notice and ask footer on alpha",
          (pane) =>
            pane.includes("permissions reset to ask, session grants cleared") &&
            pane.split("\n").some((line) => line.startsWith("ask ·")),
          15_000,
        );
        slice = await waitPermTrace(trace, mark, "interactive_permission_mode_selected mode=ask", session, "alpha reset");
        const resetIdx = slice.indexOf("permission_reset");
        const persistIdx = slice.indexOf("interactive_permission_mode_persisted mode=ask");
        expect(resetIdx).toBeGreaterThanOrEqual(0);
        expect(slice).toContain("subagent=true override_cleared=true");
        expect(persistIdx).toBeGreaterThan(resetIdx);
        expect(readSettingsMode(home)).toBe("ask");
        expect(readTrace(trace)).not.toContain("interactive_permission_mode_persisted mode=full-access");

        // Shift+Tab on alpha also stays out of settings.json.
        mark = readTrace(trace).length;
        await session.sendKeys("BTab");
        await waitFooterMode(session, "auto", "alpha BTab");
        slice = await waitPermTrace(trace, mark, "interactive_permission_mode_selected mode=auto", session, "alpha BTab");
        expect(slice).not.toContain("interactive_permission_mode_persisted");
        expect(readSettingsMode(home)).toBe("ask");

        // Main reflects the reset to ask.
        await switchPermAgent(session, "main");
        await waitFooterMode(session, "ask", "main after alpha reset");
      });
    },
    TIMEOUT,
  );

  test(
    "subagent permission transitions keep settings and footers consistent under seeded fuzz",
    async () => {
      await startWithIdleAlpha(async ({ home, session, trace }) => {
        let seed = 0x5a17c3e1 >>> 0;
        const next = (n: number) => ((seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0) % n);
        let screen: "main" | "alpha" = "main";
        let ownerMode: PermMode = "auto";
        let alphaOverride: PermMode | null = null;
        let persisted: PermMode = "auto";
        const effective = () => (screen === "main" ? ownerMode : (alphaOverride ?? ownerMode));
        const modes: PermMode[] = ["ask", "auto", "full-access"];
        const history: string[] = [];

        try {
          for (let step = 0; step < 24; step += 1) {
            const op = next(6);
            if (op === 0) {
              const target = screen === "main" ? "alpha" : "main";
              history.push(`${step}:switch:${target}`);
              await switchPermAgent(session, target);
              screen = target;
              await waitFooterMode(session, effective(), history.at(-1)!);
            } else if (op <= 3) {
              const target = modes[op - 1]!;
              history.push(`${step}:${screen}:select:${target}`);
              const mark = readTrace(trace).length;
              await session.sendText(`/permissions ${target}`);
              if (screen === "main") {
                ownerMode = target;
                persisted = target;
              } else {
                alphaOverride = target;
              }
              const slice = await waitPermTrace(trace, mark, `interactive_permission_mode_selected mode=${target}`, session, history.at(-1)!);
              if (screen === "main") {
                expect(slice).toContain(`interactive_permission_mode_persisted mode=${target}`);
              } else {
                expect(slice).not.toContain("interactive_permission_mode_persisted");
              }
              await waitFooterMode(session, effective(), history.at(-1)!);
            } else if (op === 4) {
              const target = nextPermMode(effective());
              history.push(`${step}:${screen}:btab:${target}`);
              const mark = readTrace(trace).length;
              await session.sendKeys("BTab");
              if (screen === "main") {
                ownerMode = target;
                persisted = target;
              } else {
                alphaOverride = target;
              }
              const slice = await waitPermTrace(trace, mark, `interactive_permission_mode_selected mode=${target}`, session, history.at(-1)!);
              if (screen === "main") {
                expect(slice).toContain(`interactive_permission_mode_persisted mode=${target}`);
              } else {
                expect(slice).not.toContain("interactive_permission_mode_persisted");
              }
              await waitFooterMode(session, effective(), history.at(-1)!);
            } else {
              const wasSub = screen === "alpha";
              const hadOverride = alphaOverride !== null;
              history.push(`${step}:${screen}:reset`);
              const mark = readTrace(trace).length;
              await session.sendText("/permissions reset");
              ownerMode = "ask";
              persisted = "ask";
              alphaOverride = null;
              const slice = await waitPermTrace(trace, mark, "interactive_permission_mode_selected mode=ask", session, history.at(-1)!);
              const resetIdx = slice.indexOf("permission_reset");
              const persistIdx = slice.indexOf("interactive_permission_mode_persisted mode=ask");
              expect(resetIdx).toBeGreaterThanOrEqual(0);
              expect(slice).toContain(`subagent=${wasSub} override_cleared=${hadOverride}`);
              expect(persistIdx).toBeGreaterThan(resetIdx);
              await waitFooterMode(session, effective(), history.at(-1)!);
            }
            expect(readSettingsMode(home)).toBe(persisted);
          }
        } catch (err) {
          throw new Error(
            `history=${JSON.stringify(history)}\ntrace=${readTrace(trace)}\n${err instanceof Error ? err.message : String(err)}`,
            { cause: err },
          );
        }
      });
    },
    TIMEOUT,
  );

  test(
    "subagent permission reset on main clears override and persists ask",
    async () => {
      await startWithIdleAlpha(async ({ home, session, trace }) => {
        await switchPermAgent(session, "alpha");
        await waitFooterMode(session, "auto", "alpha initial");
        await session.sendText("/permissions full-access");
        await waitFooterMode(session, "full-access", "alpha full-access");
        expect(readSettingsMode(home)).toBe("auto");

        await switchPermAgent(session, "main");
        await waitFooterMode(session, "auto", "main before reset");

        const mark = readTrace(trace).length;
        await session.sendText("/permissions reset");
        await waitShows(
          session,
          "reset notice and ask footer on main",
          (pane) =>
            pane.includes("permissions reset to ask, session grants cleared") &&
            pane.split("\n").some((line) => line.startsWith("ask ·")),
          15_000,
        );
        const slice = await waitPermTrace(trace, mark, "interactive_permission_mode_selected mode=ask", session, "main reset");
        const resetIdx = slice.indexOf("permission_reset");
        const persistIdx = slice.indexOf("interactive_permission_mode_persisted mode=ask");
        expect(resetIdx).toBeGreaterThanOrEqual(0);
        expect(slice).toContain("subagent=false override_cleared=true");
        expect(persistIdx).toBeGreaterThan(resetIdx);
        expect(readSettingsMode(home)).toBe("ask");

        await switchPermAgent(session, "alpha");
        await waitFooterMode(session, "ask", "alpha after main reset");
      });
    },
    TIMEOUT,
  );

  test(
    "subagent permission reset on nested child clears ancestor override without escalating",
    async () => {
      const trace = join(tmpdir(), `fx-nested-perm-${process.pid}-${Date.now()}-${Math.random().toString(36).slice(2)}.log`);
      const spawnNested = (body: string): Response => {
        const latest = userTexts(body).at(-1) ?? "";
        if (latest.includes("BETA_PERM_TASK")) return text("beta_perm_ok", "BETA_PERM_READY");
        if (reportTurn(body)) return text("nest_report_ok", "NEST_REPORT_DONE");
        if (latest.includes("ALPHA_NEST_TASK")) {
          if (answered(body)) return text("alpha_nest_sent", "ALPHA_NEST_SENT");
          return call("spawn_beta_perm", "subagent", {
            request: { action: "message", agent: "beta", message: "BETA_PERM_TASK" },
          });
        }
        if (latest.includes("SPAWN_NESTED_PERM")) {
          if (answered(body)) return text("main_nest_sent", "MAIN_NEST_SENT");
          return call("spawn_alpha_lead", "subagent", {
            request: { action: "message", agent: "alpha", profile: "lead", message: "ALPHA_NEST_TASK" },
          });
        }
        return text("nest_idle", "NEST_IDLE");
      };
      try {
        await withHost(
          spawnNested,
          {
            settings: { permission_mode: "ask", yolo_acknowledged: true },
            env: { FX_PERMISSION_MODE: undefined, FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "permission,host" },
          },
          async ({ home, session }) => {
            writeProfile(home, "lead", { description: "Starts a nested subagent", tools: ["shell", "subagent"] });
            await waitFooterMode(session, "ask", "initial main");
            await session.sendText("SPAWN_NESTED_PERM");
            await waitShows(
              session,
              "alpha started by main",
              (pane) => sentRow("alpha").test(pane) && pane.includes("MAIN_NEST_SENT"),
              30_000,
            );

            await showNamedAgent(session, "alpha");
            await waitShows(
              session,
              "beta started by alpha",
              (pane) => sentRow("beta").test(pane) && pane.includes("ALPHA_NEST_SENT"),
              30_000,
            );
            await session.waitForComposer(15_000);

            await session.sendText("/permissions full-access");
            await waitFooterMode(session, "full-access", "alpha full-access");
            expect(readSettingsMode(home)).toBe("ask");

            await showNamedAgent(session, "beta");
            await waitShows(session, "beta screen", (pane) => pane.includes("BETA_PERM_READY"), 30_000);
            await session.waitForComposer(15_000);
            await waitFooterMode(session, "full-access", "beta inherited full-access");

            await session.sendText("/permissions ask");
            await waitFooterMode(session, "ask", "beta override ask");

            const mark = readTrace(trace).length;
            await session.sendText("/permissions reset");
            await waitShows(
              session,
              "reset notice and ask footer on beta",
              (pane) =>
                pane.includes("permissions reset to ask, session grants cleared") &&
                pane.split("\n").some((line) => line.startsWith("ask ·")),
              15_000,
            );
            const slice = await waitPermTrace(trace, mark, "interactive_permission_mode_selected mode=ask", session, "beta reset");
            expect(slice).toContain("subagent=true override_cleared=true");
            expect(readSettingsMode(home)).toBe("ask");
            await waitFooterMode(session, "ask", "beta remains ask after reset");

            await showNamedAgent(session, "alpha");
            await waitShows(session, "alpha screen after reset", (pane) => pane.includes("ALPHA_NEST_SENT"), 15_000);
            await waitFooterMode(session, "ask", "alpha dropped to ask");

            await showNamedAgent(session, "main");
            await waitShows(session, "main screen after reset", (pane) => pane.includes("MAIN_NEST_SENT"), 15_000);
            await waitFooterMode(session, "ask", "main ask");
          },
        );
      } finally {
        rmSync(trace, { force: true });
      }
    },
    TIMEOUT,
  );

  type SavedDenyAgent = "main" | "alpha" | "beta";

  function toolResultInPrompt(body: string, callId: string): string | null {
    const request = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
    for (const message of request.prompt ?? []) {
      if (message.role !== "tool" || !Array.isArray(message.content)) continue;
      for (const part of message.content as Array<Record<string, unknown>>) {
        if (part.toolCallId === callId) return JSON.stringify(part.output ?? part.result ?? part);
      }
    }
    return null;
  }

  function createSavedDenyGateway(commands: readonly string[]) {
    const readyAgents = new Set<string>();
    const probeResults = new Map<string, string>();
    let reportsReceived = 0;
    const respond = (body: string): Response => {
      if (reportTurn(body)) {
        reportsReceived += 1;
        return text(`sd_rep_${reportsReceived}`, `SD_REPORT_ACK_${reportsReceived}`);
      }
      const latest = userTexts(body).at(-1) ?? "";
      const spawn = /^SD_SPAWN (\w+)$/.exec(latest.trim());
      if (spawn) {
        const agent = spawn[1]!;
        if (toolResultInPrompt(body, `sd_spawn_${agent}`) !== null) return text(`sd_spawn_done_${agent}`, `SD_SPAWNED_${agent}`);
        return call(`sd_spawn_${agent}`, "subagent", {
          request: { action: "message", agent, profile: "runner", message: `SD_READY ${agent}` },
        });
      }
      const ready = /^SD_READY (\w+)$/.exec(latest.trim());
      if (ready) {
        const agent = ready[1]!;
        readyAgents.add(agent);
        return text(`sd_ready_${agent}`, `SD_READY_DONE_${agent}`);
      }
      const delegate = /^SD_DELEGATE (\d+) (\w+) (\d+)$/.exec(latest.trim());
      if (delegate) {
        const [, id, agent, cmdIdx] = delegate as unknown as [string, string, string, string];
        if (toolResultInPrompt(body, `sd_del_${id}`) !== null) return text(`sd_del_done_${id}`, `SD_DELEGATED_${id}`);
        return call(`sd_del_${id}`, "subagent", {
          request: { action: "message", agent, message: `SD_RUN ${id} ${cmdIdx}` },
        });
      }
      const run = /^SD_RUN (\d+) (\d+)$/.exec(latest.trim());
      if (run) {
        const [, id, cmdIdx] = run as unknown as [string, string, string];
        const callId = `sd_call_${id}`;
        const existing = toolResultInPrompt(body, callId);
        if (existing !== null) {
          probeResults.set(id, existing);
          return text(`sd_done_${id}`, `SD_DONE_${id}`);
        }
        return shellRun(callId, commands[Number(cmdIdx)]!);
      }
      return text("sd_ack", "SD_ACK");
    };
    return {
      respond,
      readyAgents,
      probeResults,
      reportCount: () => reportsReceived,
    };
  }

  function expectedSavedLabel(count: number): string {
    return count === 0 ? "none" : String(count);
  }

  async function rememberShellRuleOnScreen(
    session: TmuxSession,
    decision: "deny" | "allow",
    command: string,
    marker: string,
    expectedCount: number,
  ): Promise<string> {
    const prompt = `Remember ${decision} for this saved session`;
    await session.sendText(`/permissions remember ${decision} shell ${JSON.stringify({ action: "run", command })}`);
    await session.waitForText(prompt, 15_000);
    await session.sendKeys("1");
    await session.waitForPane((pane) => !pane.includes(prompt), 15_000);
    await session.waitForStableComposer(15_000);
    const panel = await readPermissionsPanel(
      session,
      15_000,
      (value) => value.fields["Saved rules"] === expectedSavedLabel(expectedCount),
    );
    const line = (panel.items["Saved rules"] ?? []).find((row) => row.includes(marker));
    const match = /^(\d+) (deny|allow) /.exec(line ?? "");
    expect(match, `missing saved rule for ${marker} in ${JSON.stringify(panel.items["Saved rules"])}`).not.toBeNull();
    return match![1]!;
  }

  async function revokeShellRuleOnScreen(session: TmuxSession, ruleId: string, expectedCount: number): Promise<void> {
    const prompt = "Revoke this saved-session permission rule?";
    await session.sendText(`/permissions revoke ${ruleId}`);
    await session.waitForText(prompt, 15_000);
    await session.sendKeys("1");
    await session.waitForPane((pane) => !pane.includes(prompt), 15_000);
    await session.waitForStableComposer(15_000);
    await readPermissionsPanel(
      session,
      15_000,
      (value) => value.fields["Saved rules"] === expectedSavedLabel(expectedCount),
    );
  }

  async function withSavedDenyHost(
    markers: readonly string[],
    body: (ctx: {
      workspace: string;
      tracePath: string;
      session: TmuxSession;
      commands: string[];
      show: (agent: SavedDenyAgent) => Promise<void>;
      spawn: (agent: "alpha" | "beta") => Promise<void>;
      probe: (agent: SavedDenyAgent, cmdIdx: number, delegated: boolean) => Promise<string>;
    }) => Promise<void>,
  ): Promise<void> {
    const commands = markers.map((marker) => `touch ${marker}`);
    const bashAllow: Record<string, string> = {};
    for (const command of commands) bashAllow[command] = "allow";
    const home = createIsolatedTestHome();
    const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-subagent-saved-deny-")));
    const tracePath = join(home, "saved-deny-trace.log");
    const gw = createSavedDenyGateway(commands);
    let failed = false;
    try {
      await withHost(
        gw.respond,
        {
          reuse: { home, workspace },
          settings: { permission: { bash: bashAllow } },
          env: {
            FX_PERMISSION_MODE: "auto",
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "permission,subagent,tool",
          },
        },
        async ({ session }) => {
          writeProfile(home, "runner", { description: "Runs shell commands", tools: ["shell"], permission_mode: "auto" });
          let current: SavedDenyAgent = "main";
          let nextSeq = 0;
          const show = async (agent: SavedDenyAgent) => {
            if (current === agent) return;
            await showNamedAgent(session, agent);
            await session.waitForStableComposer(15_000);
            current = agent;
          };
          const spawn = async (agent: "alpha" | "beta") => {
            await show("main");
            const nextReport = gw.reportCount() + 1;
            await session.sendText(`SD_SPAWN ${agent}`);
            await waitUntil(`${agent} ready`, () => gw.readyAgents.has(agent), 30_000, session);
            await waitUntil(`${agent} spawn report`, () => gw.reportCount() >= nextReport, 30_000, session);
            await session.waitForReplyAndTurnEnd(`SD_REPORT_ACK_${nextReport}`, 30_000);
          };
          const probe = async (agent: SavedDenyAgent, cmdIdx: number, delegated: boolean): Promise<string> => {
            nextSeq += 1;
            const id = String(nextSeq);
            rmSync(join(workspace, markers[cmdIdx]!), { force: true });
            if (delegated && agent !== "main") {
              await show("main");
              const nextReport = gw.reportCount() + 1;
              await session.sendText(`SD_DELEGATE ${id} ${agent} ${cmdIdx}`);
              await waitUntil(`delegated probe ${id}`, () => gw.probeResults.has(id), 30_000, session);
              await waitUntil(`delegated report ${id}`, () => gw.reportCount() >= nextReport, 30_000, session);
              await session.waitForReplyAndTurnEnd(`SD_REPORT_ACK_${nextReport}`, 30_000);
            } else {
              await show(agent);
              await session.sendText(`SD_RUN ${id} ${cmdIdx}`);
              await session.waitForReplyAndTurnEnd(`SD_DONE_${id}`, 30_000);
              await waitUntil(`direct probe ${id}`, () => gw.probeResults.has(id), 15_000, session);
            }
            return gw.probeResults.get(id)!;
          };
          await body({ workspace, tracePath, session, commands, show, spawn, probe });
        },
      );
    } catch (err) {
      failed = true;
      throw new Error(`${err instanceof Error ? err.message : String(err)}\ntrace: ${tracePath}`, { cause: err });
    } finally {
      if (!failed) cleanupIsolatedTestHome(home);
      rmSync(workspace, { recursive: true, force: true });
    }
  }

  test(
    "saved-session deny recorded on a subagent screen blocks its direct and delegated turns without mutating main or siblings",
    async () => {
      const markers = ["sd-alpha-blocked.flag", "sd-main-blocked.flag"] as const;
      await withSavedDenyHost(markers, async ({ workspace, session, commands, show, spawn, probe }) => {
        await spawn("alpha");
        await spawn("beta");

        await show("alpha");
        await rememberShellRuleOnScreen(session, "deny", commands[0]!, markers[0], 1);

        await show("main");
        const mainPanel = await readPermissionsPanel(session, 15_000, (p) => p.fields["Saved rules"] === "none");
        expect(mainPanel.fields["Saved rules"]).toBe("none");

        await show("beta");
        const betaPanel = await readPermissionsPanel(session, 15_000, (p) => p.fields["Saved rules"] === "none");
        expect(betaPanel.fields["Saved rules"]).toBe("none");

        const alphaDirect = await probe("alpha", 0, false);
        expect(alphaDirect).toContain("policy_denied");
        expect(existsSync(join(workspace, markers[0]))).toBe(false);

        const alphaDelegated = await probe("alpha", 0, true);
        expect(alphaDelegated).toContain("policy_denied");
        expect(existsSync(join(workspace, markers[0]))).toBe(false);

        const betaDirect = await probe("beta", 0, false);
        expect(betaDirect).not.toContain("policy_denied");
        expect(existsSync(join(workspace, markers[0]))).toBe(true);

        const mainDirect = await probe("main", 0, false);
        expect(mainDirect).not.toContain("policy_denied");
        expect(existsSync(join(workspace, markers[0]))).toBe(true);

        // Control: a saved deny on main still blocks alpha, and a saved allow on alpha cannot bypass it.
        await show("main");
        await rememberShellRuleOnScreen(session, "deny", commands[1]!, markers[1], 1);
        const blockedByMain = await probe("alpha", 1, false);
        expect(blockedByMain).toContain("policy_denied");
        expect(existsSync(join(workspace, markers[1]))).toBe(false);

        await show("alpha");
        await rememberShellRuleOnScreen(session, "allow", commands[1]!, markers[1], 2);
        const stillBlockedDirect = await probe("alpha", 1, false);
        expect(stillBlockedDirect).toContain("policy_denied");
        expect(existsSync(join(workspace, markers[1]))).toBe(false);

        const stillBlockedDelegated = await probe("alpha", 1, true);
        expect(stillBlockedDelegated).toContain("policy_denied");
        expect(existsSync(join(workspace, markers[1]))).toBe(false);
      });
    },
    180_000,
  );

  test(
    "saved-session deny rules fuzz enforces strictest-wins across fixed-seed multi-command sequences",
    async () => {
      const agents: readonly SavedDenyAgent[] = ["main", "alpha", "beta"];
      const markers = ["sd-fz-0.flag", "sd-fz-1.flag", "sd-fz-2.flag", "sd-fz-3.flag"] as const;
      await withSavedDenyHost(markers, async ({ workspace, session, commands, show, spawn, probe }) => {
        await spawn("alpha");
        await spawn("beta");

        const saved: Record<SavedDenyAgent, Map<number, { decision: "deny" | "allow"; id: string }>> = {
          main: new Map(),
          alpha: new Map(),
          beta: new Map(),
        };
        let seed = 0x51a7c309;
        const next = (n: number) => ((seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0) % n);
        const history: string[] = [];

        for (let step = 0; step < 24; step += 1) {
          const touchedCmd = next(markers.length);
          if (step < 4 || next(3) !== 2) {
            const owner = agents[next(agents.length)]!;
            const existing = saved[owner].get(touchedCmd);
            await show(owner);
            if (existing) {
              history.push(`${step}:revoke:${owner}:c${touchedCmd}`);
              await revokeShellRuleOnScreen(session, existing.id, saved[owner].size - 1);
              saved[owner].delete(touchedCmd);
            } else {
              const decision: "deny" | "allow" = next(3) === 0 ? "allow" : "deny";
              history.push(`${step}:${decision}:${owner}:c${touchedCmd}`);
              const id = await rememberShellRuleOnScreen(
                session,
                decision,
                commands[touchedCmd]!,
                markers[touchedCmd]!,
                saved[owner].size + 1,
              );
              saved[owner].set(touchedCmd, { decision, id });
            }
          }
          const target = agents[next(agents.length)]!;
          const cmdIdx = next(2) === 0 ? touchedCmd : next(markers.length);
          const delegated = target !== "main" && next(2) === 0;
          history.push(`${step}:probe:${target}:c${cmdIdx}:${delegated ? "del" : "dir"}`);
          const result = await probe(target, cmdIdx, delegated);
          const wantDenied =
            saved.main.get(cmdIdx)?.decision === "deny" || saved[target].get(cmdIdx)?.decision === "deny";
          const ctx = `step=${step} target=${target} cmd=c${cmdIdx} delegated=${delegated} wantDenied=${wantDenied} history=${JSON.stringify(history)}`;
          expect(result.includes("policy_denied"), ctx).toBe(wantDenied);
          expect(existsSync(join(workspace, markers[cmdIdx]!)), ctx).toBe(!wantDenied);
        }
      });
    },
    240_000,
  );
});
