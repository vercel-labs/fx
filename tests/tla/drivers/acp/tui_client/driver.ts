// Runtime driver for tests/tla/acp/AcpTuiClient.tla SameMessages: runs one
// scripted story through the real `fx acp` with a client that lists every
// sh.fx extension that changes only what it is shown, and through the real
// TUI in tmux with FX_TEST_TUI_MESSAGES set, which writes the messages the
// TUI's turns build (src/core/app/tui_messages.zig). Both runs
// use the same folder, the same settings and the same fake Gateway replies.
// The driver takes out only ids and times, and prints each difference
// between the two lists of turn messages with its hook point.
//
//   bun tests/tla/drivers/acp/tui_client/driver.ts                 # after zig build; both models
//   bun tests/tla/drivers/acp/tui_client/driver.ts --model rules   # SameMessages
//   bun tests/tla/drivers/acp/tui_client/driver.ts --model today   # AcpTuiClientToday
//
// --model rules accepts the run only if the lists are the same, in the same
// order. --model today accepts it only if they differ by X150 alone, as the
// TUI did before S14c-2(a): it never reached a file edit's deferred
// completion, so it lacked that card's completed update, and its turn's end
// closed the card as failed. The run of the code now must be ACCEPTED by the
// rules and REJECTED by today (EXPECT); with no --model both are checked. A
// build from before S14c-2(a) is X150's, which the rules reject, and a build
// from before the shadow writes no messages, which both models reject; each
// fails. FX_BIN or FX_WORKTREE
// picks the build under test. No model calls: every reply comes from a fake
// Gateway.
//
// The story covers these hook points: the loop's events (text, progress,
// model calls, a tool's card, a streamed row with the label the provider gave
// it), a call's start and completion (a shell call,
// a shell command whose output holds an escape sequence and a byte that is
// not UTF-8 and that exits 2, a shell request with an invalid field, a
// call that a deny rule refuses, a read whose arguments stream in first, so
// its provisional row shows before the call starts, an MCP call, a web fetch that fails, a
// subagent call that starts lander, whose work never ends by itself, then a status call that
// concerns every subagent, whose card names lander as its display target, then a call that
// stops lander, so it owes no report (each subagent call's outcome says what its result
// says), two stop calls in one step for subagents that do not exist, which run together
// and fail, so each shows its result before its end (its preview says what the result
// says), a read of a file that a shell call in the same step makes in a folder whose
// instructions fx has not read yet, which fx does not run (its outcome says why), and a
// file edit with its committed diff and deferred
// completion, a new empty file, whose change says it is new, and an edit of a file
// outside the project through a folder link whose real name is not UTF-8), command
// output, MCP progress, web fetch progress, a compaction and the turn's end.
// The story runs in ask mode, with rules that allow each call but the
// refused one, so no call asks a person. Not covered: web search progress,
// which needs fx's own search runtime and a Gateway search; a web fetch that
// succeeds, since web_fetch refuses every address that is not public
// (`isPublicAddress` in src/tools/web/http_fetch.zig) and the fake Gateway
// is local; and a subagent's report, which the TUI cannot show on the call
// that sent the work, since its hand-off keeps no call id
// (app_agents_runtime.zig `ReportPost`).
//
// Messages that fx acp's session code sends around a turn (state, commands,
// title, context use) are no turn hook point's: the driver lists them and
// leaves them out of the comparison.
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { binary, shellQuote, targetHelpers, testEnvironment } from "../../lib/context";
import { Client } from "../turn_events/harness";

const LISTED = [
  "sh.fx/promptDelivery",
  "sh.fx/toolCall",
  "sh.fx/permissionMode",
  "sh.fx/modelResponseRecovery",
  "sh.fx/turnProgress",
  "sh.fx/modelCalls",
  "sh.fx/usage",
  "sh.fx/commandResult",
  "sh.fx/sessionClients",
  "sh.fx/sessionState",
  "sh.fx/listChanges",
  "sh.fx/contextNotice",
  "sh.fx/fxText",
  "sh.fx/rawText",
  "sh.fx/toolPresentation",
];
const CAPABILITIES = { session: { compaction: {}, notices: {} }, _meta: Object.fromEntries(LISTED.map((name) => [name, {}])) };

const SHELL_ID = "tui_client_shell_1";
const EDIT_ID = "tui_client_edit_1";
const NEW_FILE_ID = "tui_client_new_file_1";
const NEW_FILE = "empty.txt";
const OUTSIDE_ID = "tui_client_outside_1";
const MCP_OPEN_ID = "tui_client_mcp_open_1";
const MCP_RUN_ID = "tui_client_mcp_run_1";
const FETCH_ID = "tui_client_fetch_1";
const EXIT_ID = "tui_client_exit_1";
const INVALID_ID = "tui_client_invalid_1";
// A shell call in an old input shape, which fails the loop's validation before it runs: fx acp
// sends its failed update with the validation error at once (X188).
const OLD_SHAPE_ID = "tui_client_old_shape_1";
const MALFORMED_ID = "tui_client_malformed_1";
const DENIED_ID = "tui_client_denied_1";
const STREAM_ID = "tui_client_stream_1";
const SUBAGENT_ID = "tui_client_subagent_1";
const LANDER_ID = "tui_client_lander_1";
const STOP_ID = "tui_client_stop_1";
const MAKE_ID = "tui_client_make_1";
const READ_MADE_ID = "tui_client_read_made_1";
const GHOST_IDS = ["tui_client_ghost_1", "tui_client_ghost_2"];
// A folder with instructions of its own, and the file a shell call makes in it.
const SCOPED_DIR = "scoped";
const MADE = `${SCOPED_DIR}/made.txt`;
// The MCP fixture's echo tool, in its mode that sends one progress message before its result.
const MCP_FIXTURE = join(import.meta.dir, "..", "..", "..", "..", "e2e", "fixtures", "mcp-modern-stdio.mjs");
const MCP_TOOL = "mcp_fixture_echo";
// No name under .invalid resolves, so the fetch sends its progress and then fails, with no network.
const FETCH_URL = "https://tui-client.invalid/docs";
const MAIN_TS = "export const answer = 41;\n";
// The marker ends the reply: its first lines scroll off the pane.
const LARGE_END = "TUI_CLIENT_LARGE_END";
const LARGE = "historical reference line, not new completed work.\n".repeat(2_400) + LARGE_END;
const PROMPTS = ["Write the long reply.", "Read the note, fix the answer, then finish."];
const FINAL = "TUI_CLIENT_DONE";

/// The story's replies, in order: the long reply, then (after the turn
/// compacts first) a shell call, an MCP call, a fetch, calls that fail or
/// that fx does not run, the subagent calls, the edits, and the last reply.
/// The status call waits for `landerWorking`, so both hosts list and stop a
/// lander that is in its turn, not one whose message still waits.
async function replies(landerWorking: Promise<void>) {
  const helpers = await targetHelpers();
  const usage = { inputTokens: { total: 900, noCache: 900, cacheRead: 0, cacheWrite: 0 }, outputTokens: { total: 12, text: 12, reasoning: 0 } };
  const text = (delta: string, withUsage: boolean) => helpers.fakeGatewaySse([
    { type: "text-delta", id: "answer_1", delta },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" }, ...(withUsage ? { usage } : {}) },
  ]);
  return [
    // No usage, so fx sizes the conversation by its own estimate and compacts before the next turn.
    text(LARGE, false),
    helpers.fakeGatewayToolCall(SHELL_ID, "shell", { request: { action: "run", command: "cat note.txt", yield_time_ms: 30_000 } }),
    helpers.fakeGatewayToolCall(MCP_OPEN_ID, "toolbox", { open: MCP_TOOL }),
    helpers.fakeGatewayToolCall(MCP_RUN_ID, "toolbox", { run: MCP_TOOL, arguments: { text: "hi" } }),
    helpers.fakeGatewayToolCall(FETCH_ID, "web_fetch", { url: FETCH_URL }),
    // Prints a colored word and a byte that is not UTF-8, so its output carries raw bytes, then exits 2.
    helpers.fakeGatewayToolCall(EXIT_ID, "shell", { action: "run", command: "sh out.sh", yield_time_ms: 30_000 }),
    // A zero time limit is an invalid field, so the shell refuses the request before it runs.
    helpers.fakeGatewayToolCall(INVALID_ID, "shell", { action: "run", command: "true", timeout_ms: 0 }),
    helpers.fakeGatewayToolCall(OLD_SHAPE_ID, "shell", { command: "cat note.txt", description: "Read the note" }),
    // A read whose arguments are not JSON, which fx blocks before it runs: its card says so.
    helpers.fakeGatewaySse([
      { type: "tool-call", toolCallId: MALFORMED_ID, toolName: "read_file", input: "{\"path\":" },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]),
    // The settings' deny rule refuses every glob.
    helpers.fakeGatewayToolCall(DENIED_ID, "glob_files", { pattern: "*.md" }),
    // Starts lander, whose work never ends by itself, so the status call after it names it.
    helpers.fakeGatewayToolCall(LANDER_ID, "subagent", { action: "message", agent: "lander", message: "Land block B." }),
    // A status call that concerns every subagent: its card names lander, and its outcome says ok.
    async () => {
      await landerWorking;
      return helpers.fakeGatewayToolCall(SUBAGENT_ID, "subagent", { action: "status" });
    },
    // Stops lander's work, which then owes no report: a report is no turn hook point's (see above).
    helpers.fakeGatewayToolCall(STOP_ID, "subagent", { action: "stop", agent: "lander" }),
    // One step: two stop calls for subagents that do not exist, which run together and fail.
    // fx groups subagent calls by the subagent their `request` names.
    helpers.fakeGatewaySse([
      ...GHOST_IDS.map((id, index) => ({ type: "tool-call", toolCallId: id, toolName: "subagent", input: { request: { action: "stop", agent: `ghost${index + 1}` } } })),
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]),
    // One step: a shell call makes a file in the scoped folder, then a read of it, which fx does
    // not run, since the folder's instructions apply to it and fx has not read them yet.
    helpers.fakeGatewaySse([
      { type: "tool-call", toolCallId: MAKE_ID, toolName: "shell", input: { action: "run", command: "sh mk.sh", yield_time_ms: 30_000 } },
      { type: "tool-call", toolCallId: READ_MADE_ID, toolName: "read_file", input: { path: MADE } },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]),
    // A read whose arguments stream in first, so its row shows before the call starts.
    helpers.fakeGatewaySse([
      { type: "tool-input-start", id: STREAM_ID, toolName: "read_file" },
      { type: "tool-input-delta", id: STREAM_ID, delta: JSON.stringify({ path: "note.txt" }) },
      { type: "tool-call", toolCallId: STREAM_ID, toolName: "read_file", input: { path: "note.txt" } },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]),
    helpers.fakeGatewayToolCall(EDIT_ID, "edit_file", { path: "main.ts", old_string: "41", new_string: "42" }),
    // A new empty file: its change says the file is new, which fx's terminal words as "empty file".
    helpers.fakeGatewayToolCall(NEW_FILE_ID, "write_file", { path: NEW_FILE, content: "" }),
    // A file outside the project through a folder link whose real name holds 0xFF: the
    // resolved paths are sent as text, with their bytes in base64 (X180).
    helpers.fakeGatewayToolCall(OUTSIDE_ID, "edit_file", { path: folder.outsideFile, old_string: "old", new_string: "new" }),
    text(`Fixed the answer. ${FINAL}`, true),
  ];
}

class Folder {
  readonly root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-acp-tui-client-")));
  readonly home = join(this.root, "home");
  readonly workspace = join(this.root, "workspace");
  /// A folder outside the project whose real name holds the byte 0xFF, and the path to a file
  /// in it through a link named `away`, which is valid UTF-8.
  readonly outsideReal = Buffer.concat([Buffer.from(join(this.root, "outside", "d")), Buffer.from([0xff]), Buffer.from("r")]);
  readonly outsideFile = join(this.root, "outside", "away", "x.txt");

  /// The same home and workspace for each run: settings, a note, and the file the edit changes.
  reset() {
    rmSync(this.home, { recursive: true, force: true });
    rmSync(this.workspace, { recursive: true, force: true });
    mkdirSync(join(this.home, ".fx"), { recursive: true });
    mkdirSync(this.workspace, { recursive: true });
    rmSync(join(this.root, "outside"), { recursive: true, force: true });
    mkdirSync(this.outsideReal, { recursive: true });
    writeFileSync(Buffer.concat([this.outsideReal, Buffer.from("/x.txt")]), "old\n");
    symlinkSync(this.outsideReal, join(this.root, "outside", "away"));
    // Ask mode with rules: every call is allowed but a glob, which a rule denies, so no call asks a person.
    const permission = { "*": "allow", web_fetch: { "domain:tui-client.invalid": "allow" }, glob: "deny" };
    writeFileSync(join(this.home, ".fx", "settings.json"), `${JSON.stringify({ session_titles: false, permission_mode: "ask", permission, sandbox: "none" })}\n`, { mode: 0o600 });
    writeFileSync(join(this.home, ".fx", "mcp.json"), `${JSON.stringify({
      mcp: { fixture: { type: "local", command: [process.execPath, MCP_FIXTURE], environment: { FX_MCP_MODE: "progress" } } },
    })}\n`);
    writeFileSync(join(this.workspace, "note.txt"), "TUI_CLIENT_NOTE\n");
    writeFileSync(join(this.workspace, "main.ts"), MAIN_TS);
    writeFileSync(join(this.workspace, "out.sh"), "printf '\\033[31mred\\033[0m \\377\\n'\nexit 2\n");
    mkdirSync(join(this.workspace, SCOPED_DIR));
    writeFileSync(join(this.workspace, SCOPED_DIR, "AGENTS.md"), "Files here are scoped notes.\n");
    // Makes the file the read then asks for; run as a script, as out.sh is, so no rule asks first.
    writeFileSync(join(this.workspace, "mk.sh"), `printf made > ${MADE}\n`);
  }

  dispose() {
    rmSync(this.root, { recursive: true, force: true });
  }
}

async function environment(folder: Folder, gateway: any, extra: Record<string, string> = {}) {
  const helpers = await targetHelpers();
  return testEnvironment({
    NO_COLOR: "1",
    HOME: folder.home,
    AI_GATEWAY_API_KEY: "acp-tui-client-fake-key",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_AUTO_COMPACT_PERCENT: "20",
    FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_SOUND: "0",
    ...extra,
  });
}

async function startGateway() {
  const helpers = await targetHelpers();
  let working = () => {};
  const queue = await replies(new Promise<void>((resolve) => (working = resolve)));
  return helpers.startDynamicFakeGateway(async (body: string) => {
    // Lander works until main stops it: its requests get no answer.
    if (body.includes("You are the subagent")) {
      working();
      return new Promise<Response>(() => {});
    }
    const next = queue.shift();
    if (!next) return new Response("unexpected request", { status: 500 });
    return typeof next === "function" ? await next(body) : next;
  }, {
    models: [{ id: helpers.FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 128_000 }],
  });
}

/// The turn messages fx acp sends its client for the story, in order.
async function acpMessages(folder: Folder): Promise<any[]> {
  folder.reset();
  const gateway = await startGateway();
  try {
    const client = new Client(Bun.spawn([binary, "acp"], { cwd: folder.workspace, env: await environment(folder, gateway), stdin: "pipe", stdout: "pipe", stderr: "pipe" }));
    const init = await client.request("initialize", { protocolVersion: 1, clientCapabilities: CAPABILITIES });
    if (init.answer.error) throw new Error(`initialize failed: ${JSON.stringify(init.answer.error)}`);
    // The TUI starts the profile's MCP servers; fx acp does when the session asks.
    const created = await client.request("session/new", { cwd: folder.workspace, mcpServers: [], _meta: { "sh.fx/profileMcpServers": true } });
    if (created.answer.error) throw new Error(`session/new failed: ${JSON.stringify(created.answer.error)}`);
    const sessionId = created.answer.result.sessionId;
    const start = client.inbox.length;
    for (const text of PROMPTS) {
      const { answer } = await client.request("session/prompt", { sessionId, prompt: [{ type: "text", text }] }, 120_000);
      if (answer.error) throw new Error(`session/prompt failed: ${JSON.stringify(answer.error)}`);
    }
    const messages = client.inbox.slice(start).filter((message) => "method" in message && !("id" in message));
    const { stderr } = await client.close();
    if (stderr.trim()) console.log(`fx acp stderr:\n${stderr}`);
    return messages.map((message) => ({ method: message.method, params: message.params }));
  } finally {
    gateway.stop();
  }
}

/// The turn messages the TUI's shadow writes for the same story, in order.
/// The loop's warning when a host could not report all of a file edit,
/// which the TUI would show if the shadow's deferred completion failed.
const UNREPORTED_EDIT = "could not report all of it";

async function tuiMessages(folder: Folder): Promise<{ messages: any[]; screen: string }> {
  folder.reset();
  const helpers = await targetHelpers();
  const gateway = await startGateway();
  const path = join(folder.root, "tui-messages.jsonl");
  rmSync(path, { force: true });
  let screen = "";
  const session = await helpers.TmuxSession.create({
    cmd: shellQuote(binary),
    cwd: folder.workspace,
    env: await environment(folder, gateway, { FX_TEST_TUI_MESSAGES: path }),
    width: 120,
    height: 50,
  });
  try {
    await session.waitForComposer();
    await session.sendText(PROMPTS[0]);
    await session.waitForReplyAndTurnEnd(LARGE_END, 120_000);
    await session.sendText(PROMPTS[1]);
    await session.waitForReplyAndTurnEnd(FINAL, 120_000);
    screen = await session.captureFullScrollback();
  } finally {
    await session.kill();
    gateway.stop();
  }
  if (!existsSync(path)) return { messages: [], screen };
  return { messages: readFileSync(path, "utf8").split("\n").filter((line) => line.trim()).map((line) => JSON.parse(line)), screen };
}

const TIME_KEY = /(^|_)(at|ms|time|timestamp|duration|elapsed|started|ended|seconds)$|At$|Ms$|Time$|Seconds$|Duration$/i;
const ID_KEY = /(^|_)id$|Id$/;

/// A message with its ids and times taken out: each id becomes the order in
/// which the list first names it, and each time becomes 0.
function normalizer() {
  const ids = new Map<string, string>();
  const idOf = (value: string) => {
    if (!ids.has(value)) ids.set(value, `id${ids.size + 1}`);
    return ids.get(value)!;
  };
  const walk = (value: any, key = ""): any => {
    if (Array.isArray(value)) return value.map((item) => walk(item, key));
    if (value && typeof value === "object") return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, walk(v, k)]));
    if (typeof value === "string" && ID_KEY.test(key)) return idOf(value);
    // A command's replay file names a random id for its run before its output's hash.
    if (typeof value === "string" && key === "outputFile") return value.replace(/^fx-command-replay-([0-9a-f]+)-/, (_, run) => `fx-command-replay-${idOf(run)}-`);
    if (typeof value === "number" && TIME_KEY.test(key)) return 0;
    if (typeof value === "string" && TIME_KEY.test(key)) return "0";
    return value;
  };
  return walk;
}

/// The two stop calls of one step run together, so each host sends their updates in the order
/// the calls happen to end. Each list gets them in the order of GHOST_IDS: in the places the two
/// calls' messages took, all of the first call's messages and then all of the second's, each in
/// its own order. Every other message keeps its place.
function parallelCallsInOrder(list: any[]): any[] {
  const callOf = (message: any) => {
    const id = message.params?.update?.toolCallId;
    return typeof id === "string" ? GHOST_IDS.indexOf(id) : -1;
  };
  const places = list.flatMap((message, index) => (callOf(message) >= 0 ? [index] : []));
  const ordered = places
    .map((index, order) => ({ message: list[index], order }))
    .sort((a, b) => callOf(a.message) - callOf(b.message) || a.order - b.order);
  const out = [...list];
  places.forEach((index, n) => {
    out[index] = ordered[n].message;
  });
  return out;
}

/// Messages that fx acp's session code sends around a turn (the session's
/// state, its commands, its title, its context use), not one of the turn's
/// hook points. The TUI's shadow builds none of them; the driver lists them
/// apart and compares the rest.
function fromSessionCode(message: any): boolean {
  if (message.method === "_sh.fx/session/state_update") return true;
  const kind = message.params?.update?.sessionUpdate;
  return kind === "available_commands_update" || kind === "session_info_update" || kind === "usage_update";
}

/// The two lists' differences, in order, from their longest common run.
function differences(acp: string[], tui: string[]): { side: "fx acp" | "TUI"; index: number }[] {
  const rows = acp.length + 1;
  const cols = tui.length + 1;
  const common = Array.from({ length: rows }, () => new Array<number>(cols).fill(0));
  for (let i = acp.length - 1; i >= 0; i -= 1) {
    for (let j = tui.length - 1; j >= 0; j -= 1) {
      common[i][j] = acp[i] === tui[j] ? common[i + 1][j + 1] + 1 : Math.max(common[i + 1][j], common[i][j + 1]);
    }
  }
  const out: { side: "fx acp" | "TUI"; index: number }[] = [];
  let i = 0;
  let j = 0;
  while (i < acp.length || j < tui.length) {
    if (i < acp.length && j < tui.length && acp[i] === tui[j]) {
      i += 1;
      j += 1;
    } else if (j >= tui.length || (i < acp.length && common[i + 1][j] >= common[i][j + 1])) {
      out.push({ side: "fx acp", index: i });
      i += 1;
    } else {
      out.push({ side: "TUI", index: j });
      j += 1;
    }
  }
  return out;
}

function brief(message: any): string {
  const text = JSON.stringify(message);
  return text.length > 400 ? `${text.slice(0, 400)}...` : text;
}

/// The hook point a message comes from, for the report.
function hookOf(message: any): string {
  const update = message.params?.update;
  if (message.method !== "session/update") return `${message.method} (the loop's event)`;
  switch (update?.sessionUpdate) {
    case "tool_call": return "tool_call (a call's card: the loop's lifecycle event or the call's start)";
    case "tool_call_update": return "tool_call_update (a call's start, output, completion or the turn's end)";
    case "compaction_update": return "compaction_update (the compaction hooks)";
    default: return `${update?.sessionUpdate} (the loop's event)`;
  }
}

type Verdict = "ACCEPTED" | "REJECTED";
type Model = "rules" | "today";

/// The verdict each model must give the run of the code now: the TUI reaches
/// a file edit's deferred completion (S14c-2(a)), so only the rules accept it.
const EXPECT: Record<Model, Verdict> = { rules: "ACCEPTED", today: "REJECTED" };

type Difference = { side: "fx acp" | "TUI"; index: number };

/// Whether the differences are X150 and nothing else, as AcpTuiClientToday has
/// it: fx acp sent an edit card's completed update, which the TUI never built,
/// and the TUI's turn end closed that card as failed instead, as its last
/// message (the story's edit is in its last turn). Any other difference, or
/// none, is not today's code.
function isX150(acp: any[], tui: any[], found: Difference[]): boolean {
  if (found.length !== 2) return false;
  const sent = found.find((difference) => difference.side === "fx acp");
  const built = found.find((difference) => difference.side === "TUI");
  if (!sent || !built) return false;
  const completed = acp[sent.index].params?.update;
  const closed = tui[built.index].params?.update;
  if (completed?.sessionUpdate !== "tool_call_update" || completed.status !== "completed") return false;
  const card = acp.slice(0, sent.index).find((message) => message.params?.update?.sessionUpdate === "tool_call" && message.params.update.toolCallId === completed.toolCallId);
  if (card?.params.update.kind !== "edit") return false;
  if (built.index !== tui.length - 1) return false;
  return JSON.stringify(closed) === JSON.stringify({
    sessionUpdate: "tool_call_update",
    toolCallId: completed.toolCallId,
    status: "failed",
    content: [{ type: "content", content: { type: "text", text: "Tool completion was not reported" } }],
  });
}

const modelArg = process.argv.includes("--model") ? process.argv[process.argv.indexOf("--model") + 1] : undefined;
if (modelArg !== undefined && modelArg !== "rules" && modelArg !== "today") throw new Error(`--model must be rules or today, not ${modelArg}`);
const models: Model[] = modelArg ? [modelArg] : ["rules", "today"];

const folder = new Folder();
let failed = false;
try {
  if (!existsSync(binary)) throw new Error(`no fx binary at ${binary}; run zig build first`);
  const sent = await acpMessages(folder);
  const session = sent.filter(fromSessionCode);
  const acpWalk = normalizer();
  const tuiWalk = normalizer();
  const acp = parallelCallsInOrder(sent.filter((message) => !fromSessionCode(message))).map((message) => acpWalk(message));
  const built = await tuiMessages(folder);
  const tui = parallelCallsInOrder(built.messages).map((message) => tuiWalk(message));
  // Both lists name the two stop calls by their own ids, which the order above needs.
  for (const [side, list] of [["fx acp", sent], ["the TUI", built.messages]] as const) {
    for (const id of GHOST_IDS) {
      if (!list.some((message) => message.params?.update?.toolCallId === id)) {
        failed = true;
        console.log(`${side}: no message names the stop call ${id}`);
      }
    }
  }
  // The subagent calls' outcomes say what their results say, and the status call's card names
  // lander as its display target, on both sides, so the lists compare them.
  for (const [side, list] of [["fx acp", acp], ["the TUI", tui]] as const) {
    const said = list.map((message) => message.params?.update?._meta?.["sh.fx/toolCall"]?.outcome?.subagent).filter((value) => value !== undefined);
    // Lander's start, the status call and the stop say ok; the two stop calls for subagents
    // that do not exist do not.
    if (said.length !== 5 || said.slice(0, 3).some((value) => value.ok !== true) || said.slice(3).some((value) => value.ok !== false)) {
      failed = true;
      console.log(`${side}: the subagent calls' outcomes say ${JSON.stringify(said)}, not three with ok and then two without`);
    } else console.log(`${side}: the subagent calls' outcomes say ${JSON.stringify(said)}`);
    const status = list.find((message) => message.params?.update?.sessionUpdate === "tool_call" && message.params.update.rawInput?.action === "status");
    const target = status?.params.update._meta?.["sh.fx/toolCall"]?.displayTarget;
    if (target !== "lander") {
      failed = true;
      console.log(`${side}: the status call's card names ${JSON.stringify(target)} as its display target, not "lander"`);
    } else console.log(`${side}: the status call's card names "lander" as its display target`);
    // The read fx did not run: its outcome says it did not run, and why, on both sides.
    const madeCard = list.find((message) => message.params?.update?.sessionUpdate === "tool_call" && message.params.update.rawInput?.path === MADE);
    const madeEnd = list.find((message) => message.params?.update?.sessionUpdate === "tool_call_update" && message.params.update.toolCallId === madeCard?.params.update.toolCallId && message.params.update._meta?.["sh.fx/toolCall"]?.outcome);
    const why = madeEnd?.params.update._meta["sh.fx/toolCall"].outcome;
    if (why?.kind !== "denied" || why.reason !== "notExecuted" || why.cause !== "scopedInstructionsPending") {
      failed = true;
      console.log(`${side}: the read fx did not run ends with ${JSON.stringify(why)}, not denied, notExecuted, scopedInstructionsPending`);
    } else console.log(`${side}: the read fx did not run ends with ${JSON.stringify(why)}`);
    // The two stop calls that ran together show what their results say before their ends.
    const previews = list.map((message) => message.params?.update?._meta?.["sh.fx/toolCall"]?.preview).filter((value) => value !== undefined);
    if (previews.length !== 2 || previews.some((value) => value.kind !== "failed" || value.subagent?.ok !== false)) {
      failed = true;
      console.log(`${side}: the previews say ${JSON.stringify(previews)}, not two failed results`);
    } else console.log(`${side}: the previews say ${JSON.stringify(previews)}`);
    // The read whose arguments are not JSON: its card says they were not, on both sides.
    const integrity = list.map((message) => message.params?.update?._meta?.["sh.fx/toolCall"]?.argumentIntegrity).filter((value) => value !== undefined);
    if (JSON.stringify(integrity) !== JSON.stringify(["malformedJson"])) {
      failed = true;
      console.log(`${side}: the cards say their arguments' integrity is ${JSON.stringify(integrity)}, not one malformedJson`);
    } else console.log(`${side}: the cards say their arguments' integrity is ${JSON.stringify(integrity)}`);
    // The file changes: only the new empty file's says it was created, on both sides.
    const changes = list.map((message) => message.params?.update?._meta?.["sh.fx/toolCall"]?.diff).filter((value) => value !== undefined);
    const created = changes.filter((change) => change.created === true).map((change) => change.displayPath);
    if (changes.length !== 3 || JSON.stringify(created) !== JSON.stringify([NEW_FILE])) {
      failed = true;
      console.log(`${side}: of ${changes.length} file changes, ${JSON.stringify(created)} say they made a new file, not only ${NEW_FILE}`);
    } else console.log(`${side}: of ${changes.length} file changes, ${JSON.stringify(created)} says it made a new file`);
    // The edit outside the project: its file change and outcome carry the real path's bytes in
    // base64, and no text holds U+FFFD, the mark of bytes that were not UTF-8 (X180).
    const realFile = Buffer.concat([folder.outsideReal, Buffer.from("/x.txt")]).toString("base64");
    const copies = list.flatMap((message) => {
      const meta = message.params?.update?._meta?.["sh.fx/toolCall"];
      return [meta?.diff?.pathBase64, meta?.diff?.displayPathBase64, meta?.pathBase64].filter((value) => value !== undefined);
    });
    const lossy = list.filter((message) => JSON.stringify(message).includes("\uFFFD"));
    if (JSON.stringify(copies) !== JSON.stringify([realFile, realFile, realFile]) || lossy.length > 0) {
      failed = true;
      console.log(`${side}: the outside edit's copies are ${JSON.stringify(copies)}, not three of the real path, and ${lossy.length} messages hold U+FFFD`);
    } else console.log(`${side}: the outside edit's path, display path and outcome path carry the real path's bytes, and no message holds U+FFFD`);
    // The streamed read's row names the label the provider gave it when its arguments ended.
    const labels = list.map((message) => message.params?.update?._meta?.["sh.fx/toolCall"]?.providerLabel).filter((value) => value !== undefined);
    if (!labels.includes("note.txt")) {
      failed = true;
      console.log(`${side}: the streamed rows name the provider labels ${JSON.stringify(labels)}, not "note.txt"`);
    } else console.log(`${side}: the streamed rows name the provider labels ${JSON.stringify(labels)}`);
  }
  // The shadow changes nothing the TUI shows: no warning for an edit it could not report.
  if (built.screen.includes(UNREPORTED_EDIT)) {
    failed = true;
    console.log(`the TUI's screen says "${UNREPORTED_EDIT}": the shadow changed what the TUI shows`);
  }
  // DrawnOnce: the TUI draws each reply once, from its messages, never also from its engine.
  for (const marker of [LARGE_END, FINAL]) {
    const drawn = built.screen.split(marker).length - 1;
    if (drawn !== 1) {
      failed = true;
      console.log(`the TUI's screen shows ${marker} ${drawn} times: DrawnOnce needs once`);
    }
  }
  console.log(`fx acp sent ${acp.length} turn messages and ${session.length} from its session code; the TUI built ${tui.length}`);
  for (const message of session) console.log(`  session code, not compared: ${brief(message.params?.update ?? message.params)}`);
  const found = differences(acp.map((m) => JSON.stringify(m)), tui.map((m) => JSON.stringify(m)));
  if (tui.length === 0) console.log("the TUI built no messages: a TUI before the shadow (AcpTuiClientBefore)");
  else for (const { side, index } of found) {
    const message = side === "fx acp" ? acp[index] : tui[index];
    console.log(`only ${side === "fx acp" ? "fx acp sent" : "the TUI built"} message ${index + 1}, from ${hookOf(message)}`);
    console.log(`  ${brief(message)}`);
  }
  const verdicts: Record<Model, Verdict> = {
    // SameMessages: the same turn messages in the same order.
    rules: found.length === 0 ? "ACCEPTED" : "REJECTED",
    // AcpTuiClientToday: the same messages but for X150's one card.
    today: tui.length > 0 && isX150(acp, tui, found) ? "ACCEPTED" : "REJECTED",
  };
  for (const model of models) {
    const ok = verdicts[model] === EXPECT[model];
    if (!ok) failed = true;
    console.log(`--model ${model}: ${verdicts[model]}${ok ? " as expected" : ` UNEXPECTED, expected ${EXPECT[model]}`}`);
  }
  // The control: the same run with one more TUI message changed must be
  // rejected by today too, so its check takes X150's one card and no other.
  if (tui.length > 1) {
    const tampered = tui.map((message, index) => index === 0 ? { ...message, method: `${message.method}/tampered` } : message);
    const control = isX150(acp, tampered, differences(acp.map((m) => JSON.stringify(m)), tampered.map((m) => JSON.stringify(m))));
    if (control) failed = true;
    console.log(`control (one more TUI message changed) --model today: ${control ? "ACCEPTED UNEXPECTED, expected REJECTED" : "REJECTED as expected"}`);
  }
  const out = join(tmpdir(), `fx-tla-acp-tui-client-${Date.now()}`);
  mkdirSync(out, { recursive: true });
  writeFileSync(join(out, "acp.json"), JSON.stringify(acp, null, 1));
  writeFileSync(join(out, "tui.json"), JSON.stringify(tui, null, 1));
  console.log(`report: ${out}`);
} finally {
  folder.dispose();
}
process.exit(failed ? 1 : 0);
