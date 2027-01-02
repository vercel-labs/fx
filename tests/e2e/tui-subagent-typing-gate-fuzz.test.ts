import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { type AddressInfo, createServer, type Server } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN } from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayPermissionDecision,
  fakeGatewaySse,
  shellQuote,
  startDynamicFakeGateway,
  tmuxAvailable,
  TmuxSession,
} from "./tmux-helpers";

const stripAnsi = (s: string) => s.replace(/\x1b\[[0-9;?]*[ -/]*[@-~]/g, "");

process.env.FX_E2E_DISABLE_DOTENV = "1";

const SECRET = "SYNTH_TYPING_FUZZ_SECRET_442910";
const SEEDS = Array.from({ length: 24 }, (_, i) => (0x7832_0001 + i) >>> 0);
const TIMEOUT_MS = 180_000;

type Fault = "bare_402" | "quota_402" | "missing_404" | "rejected_400" | "too_long" | "content_filter";
const FAULTS: Fault[] = ["bare_402", "quota_402", "missing_404", "rejected_400", "too_long", "content_filter"];
const DRAFTS = [
  "keep 12 draft",
  "note 2 check 1",
  "wip 1a2",
  "hello 1 world 2",
  "plan 2 first",
  "edit 1 line 2",
];

function mulberry32(seed: number) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function deferred() {
  let resolve!: () => void;
  const promise = new Promise<void>((r) => {
    resolve = r;
  });
  return { promise, resolve };
}

function startWatchProxy(): Promise<{ url: string; hits: string[]; close: () => void }> {
  return new Promise((resolve, reject) => {
    const hits: string[] = [];
    const srv: Server = createServer((sock) => {
      sock.once("data", (d) => hits.push(d.toString("utf8", 0, 80)));
      sock.destroy();
    });
    srv.on("error", reject);
    srv.listen(0, "127.0.0.1", () => {
      const { port } = srv.address() as AddressInfo;
      resolve({ url: `http://127.0.0.1:${port}`, hits, close: () => srv.close() });
    });
  });
}

function partText(content: unknown): string {
  if (typeof content === "string") return content;
  return Array.isArray(content) ? content.map((p: any) => (typeof p === "string" ? p : p?.text ?? "")).join("") : "";
}

function subagentName(body: string): string | null {
  try {
    const parsed = JSON.parse(body);
    const msgs = Array.isArray(parsed?.prompt) ? parsed.prompt : Array.isArray(parsed?.messages) ? parsed.messages : [];
    for (const m of msgs) {
      if (m.role !== "system") continue;
      const hit = /You are the subagent "([^"]+)"/.exec(partText(m.content));
      if (hit) return hit[1]!;
    }
  } catch {}
  return null;
}

function faultResponse(fault: Fault, seed: number): Response {
  const err = (status: number, body: object) =>
    new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });
  const tainted = `seed=${seed} Bearer ${SECRET} \x1b[31m`;
  switch (fault) {
    case "bare_402": return err(402, { error: { message: `Payment required ${tainted}` } });
    case "quota_402": return err(402, { error: { message: `Out of credits ${tainted}`, code: "insufficient_quota" } });
    case "missing_404": return err(404, { error: { message: `model_not_found ${tainted}`, code: "model_not_found" } });
    case "rejected_400": return err(400, { error: { message: `Invalid param ${tainted}` } });
    case "too_long": return err(400, { error: { message: `context_length_exceeded ${tainted}`, code: "context_length_exceeded" } });
    case "content_filter": return fakeGatewaySse([{ type: "finish", finishReason: { unified: "content-filter", raw: "content_filter" } }]);
  }
}

function expectedTitle(fault: Fault): string {
  switch (fault) {
    case "bare_402":
    case "quota_402": return "Out of credits. What should fx do?";
    case "missing_404": return `Model '${FAKE_GATEWAY_MODEL}' not found. What should fx do?`;
    case "rejected_400": return "The provider rejected this request. What should fx do?";
    case "too_long": return "Still too long after compacting. What should fx do?";
    case "content_filter": return "Blocked by the content filter. What should fx do?";
  }
}

function sseText(id: string, delta: string): Response {
  return fakeGatewaySse([
    { type: "text-delta", id, delta },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  ]);
}

function heldSse(id: string, firstDelta: string, endDelta: string, release: Promise<void>): Response {
  const enc = new TextEncoder();
  const stream = new ReadableStream<Uint8Array>({
    async start(controller) {
      controller.enqueue(enc.encode(`data: ${JSON.stringify({ type: "text-delta", id, delta: firstDelta })}\n\n`));
      await release;
      controller.enqueue(enc.encode(`data: ${JSON.stringify({ type: "text-delta", id, delta: endDelta })}\n\n`));
      controller.enqueue(enc.encode(`data: ${JSON.stringify({ type: "finish", finishReason: { unified: "stop", raw: "stop" } })}\n\n`));
      controller.enqueue(enc.encode("data: [DONE]\n\n"));
      controller.close();
    },
  });
  return new Response(stream, { status: 200, headers: { "content-type": "text/event-stream" } });
}

function fxEnv(home: string, fxHome: string, gw: { baseUrl: string; chatUrl: string }, proxyUrl: string, tracePath: string, permMode: string) {
  return {
    HOME: home,
    FX_HOME: fxHome,
    AI_GATEWAY_API_KEY: "synthetic-key",
    FX_GATEWAY_BASE_URL: gw.baseUrl,
    FX_GATEWAY_CHAT_URL: gw.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gw.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gw.baseUrl}/coding-agent/v1/models`,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_PERMISSION_MODE: permMode,
    FX_SOUND: "0",
    FX_AUTO_UPGRADE: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_HERDR: "0",
    FX_TRACE_LOG: tracePath,
    FX_TRACE_SCOPES: "host,input",
    HTTP_PROXY: proxyUrl,
    HTTPS_PROXY: proxyUrl,
    NO_PROXY: "127.0.0.1,localhost",
  };
}

type Step = { tool: "write" | "edit" | "shell"; key: string; done: boolean };

function userTexts(body: string): string {
  const prompt = JSON.parse(body).prompt as Array<{ role: string; content: unknown }>;
  return prompt.filter((message) => message.role === "user").map((message) => partText(message.content)).join("\n");
}

function toolResults(body: string): string[] {
  const prompt = JSON.parse(body).prompt as Array<{ role: string; content: unknown }>;
  return prompt.filter((message) => message.role === "tool").map((message) => JSON.stringify(message.content));
}

type Host = {
  session: TmuxSession;
  ws: string;
  /// What each subagent's model has read so far, one for each tool call.
  results: Record<string, string[]>;
  /// How many of its steps each subagent may take after its first.
  next: Record<string, number>;
  statuses: string[];
  reviews: () => number;
  /// Whether the second instance's model has asked its question.
  otherAsked: () => boolean;
  /// How many times a screen got a subagent's question.
  lent: () => number;
  /// When fx wrote each trace line that matches, in ms on its own clock.
  tracedAt: (line: RegExp) => number[];
  /// How many questions fx has opened.
  asked: () => number;
  onDone: (name: string, act: (body: string) => Response | null) => void;
};

/// Main starts subagents in `ask` mode and ends its turn without an answer, so
/// each of their questions is lent to main's screen.
async function withAskingSubagents(
  work: Record<string, Step[]>,
  run: (host: Host) => Promise<void>,
  // `hold` holds a subagent's model before a step, and `review` every safety
  // review. With `launched`, the subagents belong to a second instance.
  // `otherAsks` holds a question of a second instance that stays off screen.
  { hold = {}, review, mode = "ask", launched = false, otherAsks, onMain }: { onMain?: (body: string) => void; hold?: Record<string, Promise<void>>; review?: Promise<void>; mode?: string; launched?: boolean; otherAsks?: Promise<void> } = {},
) {
  const proxy = await startWatchProxy();
  const home = createIsolatedTestHome();
  const fxHome = join(home, ".fx");
  const ws = mkdtempSync(join(tmpdir(), "fx-lent-"));
  const stderrPath = join(home, "stderr.log");
  const tracePath = join(home, "trace.log");
  const names = Object.keys(work);
  mkdirSync(join(fxHome, "agents", "asker"), { recursive: true });
  writeFileSync(stderrPath, "");
  writeFileSync(join(fxHome, "settings.json"), JSON.stringify({ sandbox: "none" }));
  writeFileSync(join(fxHome, "agents", "asker", "profile.json"), JSON.stringify({
    description: "Asks before each change",
    tools: ["shell", "write_file", "edit_file", "read_file"],
    permission_mode: "ask",
  }));
  for (const name of names) writeFileSync(join(ws, `${name}-edit.txt`), "0\n");
  const results: Record<string, string[]> = {};
  const next: Record<string, number> = {};
  const statuses: string[] = [];
  const acts: Record<string, (body: string) => Response | null> = {};
  let stopped = false;
  let secondAsked = false;
  const gw = startDynamicFakeGateway(async (body) => {
    const child = subagentName(body);
    if (child) {
      const seen = toolResults(body);
      results[child] = seen;
      const steps = work[child]!;
      // An edit needs a read of its file first, which asks nothing.
      if (seen.length === 0) return toolCall(`${child}_read`, "read_file", { path: `${child}-edit.txt` });
      const n = seen.length - 1;
      await hold[`${child}${n}`];
      while (n > (next[child] ?? 0) && !stopped) await Bun.sleep(10);
      const step = steps[n];
      if (!step) return sseText(`${child}_done`, `${child.toUpperCase()}_DONE`);
      const edits = steps.slice(0, n).filter((each) => each.tool === "edit" && each.done).length;
      const id = `${child}_${n}`;
      if (step.tool === "write") return toolCall(id, "write_file", { path: `${child}-${n}.txt`, content: `${n}\n` });
      if (step.tool === "edit") return toolCall(id, "edit_file", { path: `${child}-edit.txt`, old_string: `${edits}\n`, new_string: `${edits + 1}\n` });
      // The same command each time: only the answered question tells them apart.
      return toolCall(id, "shell", { action: "run", command: `echo RAN >> ${child}-shell.txt` });
    }
    if (body.includes("SECOND_ASKS")) {
      await otherAsks;
      secondAsked = true;
      return toolResults(body).length > 0
        ? sseText("second_done", "SECOND_DONE")
        : toolCall("second_asks", "ask_user_question", { questions: [{ question: "Which size?", options: [{ label: "Small" }, { label: "Large" }] }] });
    }
    onMain?.(body);
    for (const [name, act] of Object.entries(acts)) {
      if (!body.includes(`${name.toUpperCase()}_DONE`)) continue;
      const reply = act(body);
      if (reply) return reply;
    }
    if (body.includes("LENT_STATUS")) {
      const status = toolResults(body).find((result) => result.includes('"lent_status"'));
      if (!status) return toolCall("lent_status", "subagent", { request: { action: "status" } });
      statuses.push(status);
      return sseText("status_done", "LENT_STATUS_DONE");
    }
    if (!body.includes('"lent_start_')) {
      return fakeGatewaySse([
        ...names.map((name) => ({ type: "tool-call", toolCallId: `lent_start_${name}`, toolName: "subagent", input: { request: { action: "message", agent: name, message: `WORK_${name}`, profile: "asker" } } })),
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]);
    }
    return sseText(`main_${Math.random()}`, "MAIN_LEAVES_IT");
  }, {
    models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }],
    classifierResponses: review ? [async () => { await review; return fakeGatewayPermissionDecision("clear"); }] : [],
  });
  let session: TmuxSession | null = null;
  try {
    session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN), cwd: ws, stderrPath, width: 110, height: 40,
      env: { ...fxEnv(home, fxHome, gw, proxy.url, tracePath, mode), FX_TRACE_SCOPES: "host,input,permission,frame_schedule" },
    });
    await session.waitForComposer(20_000);
    if (launched) {
      await session.sendText("/launch");
      await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
      await session.waitForComposer(15_000);
    }
    if (otherAsks) {
      await session.sendText("/launch");
      await session.waitForPane((pane) => pane.includes("fx 2/2"), 15_000);
      await session.waitForComposer(15_000);
      await session.sendText("SECOND_ASKS");
      await showAgent(session, "fx 1");
      await session.waitForComposer(15_000);
    }
    await session.sendText("START_LENT");
    await run({
      session, ws, results, next, statuses,
      reviews: () => gw.classifierRequests.length,
      otherAsked: () => secondAsked,
      lent: () => (existsSync(tracePath) ? readFileSync(tracePath, "utf8").split("event=approval_lent").length - 1 : 0),
      tracedAt: (line) => readFileSync(tracePath, "utf8").split("\n").filter((each) => line.test(each)).map((each) => Number.parseInt(each, 10)),
      asked: () => (existsSync(tracePath) ? readFileSync(tracePath, "utf8").split("event=approval_requested").length - 1 : 0),
      onDone: (name, act) => { acts[name] = act; },
    });
    for (const [name, steps] of Object.entries(work)) {
      const said = results[name]!.filter((result) => result.includes("user_denied")).length;
      // Past the last answer, an "allow for this session" answered the rest.
      const answered = Math.min(next[name] ?? 0, results[name]!.length - 1);
      expect(said, `${name} reads a no only where the person gave one`).toBe(steps.slice(0, answered).filter((step) => !step.done).length);
    }
    expect(proxy.hits).toEqual([]);
  } catch (error) {
    if (existsSync(tracePath)) {
      const lines = readFileSync(tracePath, "utf8").split("\n").filter((line) => /approval/.test(line));
      console.log(`approval trace:\n${lines.slice(-25).join("\n")}`);
    }
    throw error;
  } finally {
    if (session) await session.kill().catch(() => {});
    stopped = true;
    gw.stop();
    proxy.close();
    rmSync(ws, { recursive: true, force: true });
    cleanupIsolatedTestHome(home);
  }
}

function toolCall(id: string, toolName: string, input: object): Response {
  return fakeGatewaySse([
    { type: "tool-call", toolCallId: id, toolName, input },
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]);
}

const askingName = (pane: string) => /Subagent (\w+) needs permission/.exec(stripAnsi(pane))?.[1] ?? null;

/// Waits until one of `names` asks its next question, and returns its name. A
/// question refused without asking fails here at once, with what the subagent read.
async function nextQuestion({ session, results }: Host, at: Record<string, number>): Promise<string> {
  const deadline = Date.now() + 25_000;
  for (;;) {
    for (const [asker, step] of Object.entries(at)) {
      const unasked = results[asker]?.[step + 1];
      if (unasked) throw new Error(`${asker}'s step ${step} ended before the person answered it: ${unasked.slice(0, 500)}`);
    }
    const pane = await session.capturePane();
    const name = askingName(pane);
    if (name && at[name] !== undefined && stripAnsi(pane).includes("choose now") && (results[name] ?? []).length === at[name]! + 1) return name;
    if (Date.now() > deadline) throw new Error(`no question from ${Object.keys(at)} at ${JSON.stringify(at)}:\n${pane}`);
    await Bun.sleep(25);
  }
}

/// Answers `name`'s question `step` with `key`. fx ignores a yes that comes
/// before the question is drawn whole, so the key goes again, as a person's
/// would. The subagent goes on once its question has left the screen, so the
/// old one is never taken for the next.
async function answer(host: Host, name: string, step: number, key: string) {
  const { session, results, next } = host;
  await nextQuestion(host, { [name]: step });
  const deadline = Date.now() + 25_000;
  for (let pressed = 0; ; await Bun.sleep(25)) {
    const open = askingName(await session.capturePane()) === name;
    if ((results[name] ?? []).length > step + 1) {
      if (open) continue;
      next[name] = step + 1;
      return;
    }
    if (Date.now() > deadline) throw new Error(`${key} did not answer ${name}'s question ${step}:\n${await session.capturePane()}`);
    if (!open || Date.now() - pressed < 600) continue;
    await session.sendKeys(key);
    pressed = Date.now();
  }
}

// Every tool twice or more, and every way to answer: once, a second question of
// the same tool in the same task had the same identity as the first
// (`approval_registry.stableApprovalId`).
const EVERY_ANSWER: Step[] = [
  { tool: "write", key: "1", done: true },
  { tool: "write", key: "Enter", done: true },
  { tool: "write", key: "3", done: false },
  { tool: "write", key: "1", done: true },
  { tool: "edit", key: "1", done: true },
  { tool: "edit", key: "3", done: false },
  { tool: "edit", key: "Enter", done: true },
  { tool: "shell", key: "1", done: true },
  { tool: "shell", key: "3", done: false },
  { tool: "shell", key: "Enter", done: true },
  { tool: "shell", key: "2", done: true },
  { tool: "write", key: "2", done: true },
];

function expectWorkDone(ws: string, name: string, steps: Step[]) {
  steps.forEach((step, n) => {
    if (step.tool === "write") expect(existsSync(join(ws, `${name}-${n}.txt`)), `${name}'s write ${n}`).toBe(step.done);
  });
  const edits = steps.filter((step) => step.tool === "edit" && step.done).length;
  expect(readFileSync(join(ws, `${name}-edit.txt`), "utf8")).toBe(`${edits}\n`);
  const runs = steps.filter((step) => step.tool === "shell" && step.done).length;
  const log = join(ws, `${name}-shell.txt`);
  expect(existsSync(log) ? readFileSync(log, "utf8") : "").toBe("RAN\n".repeat(runs));
}

/// The agent list's rows in order; the selected one is bold.
function agentRows(paneEscapes: string): Array<{ name: string; selected: boolean }> {
  return paneEscapes.split("\n").flatMap((line) => {
    const row = /^ {2}(?:(fx \d+|main)|(?:[\u2502 ] )?[\u251c\u2514] (\S+)) {2,}\S/.exec(stripAnsi(line));
    return row ? [{ name: (row[1] ?? row[2])!, selected: line.includes("\x1b[1m") }] : [];
  });
}

/// Opens the agent list and shows `name`.
async function showAgent(session: TmuxSession, name: string) {
  await session.sendKeys("C-x");
  await session.waitForText("enter switch", 10_000);
  await session.waitForPane((pane) => agentRows(pane).some((row) => row.name === name), 20_000);
  const rows = agentRows(await session.capturePaneEscapes());
  const from = rows.findIndex((row) => row.selected);
  const to = rows.findIndex((row) => row.name === name);
  for (let step = 0; step < Math.abs(to - from); step += 1) await session.sendKeys(to > from ? "Down" : "Up");
  await session.sendKeys("Enter");
  await session.waitForPane((pane) => !pane.includes("enter switch"), 10_000);
}

const KEY_BYTES: Record<string, string> = { "1": "31", "2": "32", "3": "33", Enter: "0d", Escape: "1b" };

/// The trace has the wall clock's times, and fx counts on a steady one.
const wallDrift = () => Date.now() - performance.now();
const REST_MS = 300;

type Keys = { first: string; second: string; gap: number; sameAgent?: boolean };

/// Answers one question with `first`, and presses `second` about `gap` ms
/// later, once the next question is on screen. Says what the second key did and
/// then answers what is left, so a question that stayed open still takes a yes.
/// fx counts the 300 ms from key to key as it reads them, and a busy machine
/// can read one late, so the times come from fx's trace. "left open" needs fx's
/// own word that it dropped the key for this rule. A key that counted within the
/// 300 ms is "answered" at once. Only a run that says neither is done again: the
/// first key did not count, fx read the second one later, or the clock jumped.
async function quickKeys({ first, second, gap, sameAgent = false }: Keys): Promise<"answered" | "left open"> {
  const write: Step = { tool: "write", key: "1", done: true };
  const isNo = (key: string) => key === "3" || key === "Escape";
  for (let attempt = 0; attempt < 12; attempt += 1) {
    let did: "answered" | "left open" | null = null;
    const no = { ...write, done: false };
    // The order the two ask in is open, so the steps follow the keys below.
    const work: Record<string, Step[]> = sameAgent ? { alpha: [write, write] } : { alpha: [write], beta: [write] };
    await withAskingSubagents(work, async (host) => {
      const { session, ws, results, next, asked, tracedAt } = host;
      for (const name of Object.keys(work)) next[name] = 9;
      const waiting = sameAgent ? 1 : 2;
      await session.waitForPane((pane) => asked() >= waiting && askingName(pane) !== null && stripAnsi(pane).includes("choose now"), 25_000);
      const top = askingName(await session.capturePane())!;
      const other = sameAgent ? "alpha" : top === "alpha" ? "beta" : "alpha";
      const step = sameAgent ? 1 : 0;
      const file = join(ws, `${other}-${step}.txt`);
      work[top]![0] = isNo(first) ? no : write;
      work[other]![step] = isNo(second) ? no : write;
      // The helper sends at once and then rests, which these keys must not.
      const drift = wallDrift();
      const began = performance.now();
      const pressed = [session.sendHexBytes([KEY_BYTES[first]!])];
      // fx drops a yes while it still draws the question; such a run tells
      // nothing about the second key, and is done again.
      const moved = await session.waitForPane((pane) => askingName(pane) === other && (!sameAgent || stripAnsi(pane).includes("alpha-1.txt")), 5_000).then(() => true, () => false);
      if (!moved) return void await Promise.all(pressed);
      await Bun.sleep(Math.max(0, gap - (performance.now() - began)));
      pressed.push(session.sendHexBytes([KEY_BYTES[second]!]));
      await Promise.all(pressed);
      await Bun.sleep(700);
      const answered = (results[other] ?? []).length > step + 1 || askingName(await session.capturePane()) !== other;
      const [from, to] = tracedAt(/approval response submitted|cancel approval operation/);
      const reason = sameAgent ? "trailing_enter_after_digit" : "another_agent_just_answered";
      const dropped = tracedAt(new RegExp(`approval_answer_blocked .*reason=${reason}`)).length > 0;
      if (Math.abs(wallDrift() - drift) < 3) {
        if (!answered && dropped) did = "left open";
        else if (answered && to! - from! <= REST_MS) did = "answered";
      }
      if (!answered) {
        expect(existsSync(file)).toBe(false);
        work[other]![step] = write;
        await answer(host, other, step, "1");
        expect(existsSync(file)).toBe(true);
      } else if (second !== "Escape") {
        expect(existsSync(file)).toBe(!isNo(second));
      }
    });
    if (did) return did;
  }
  throw new Error("in no run did fx read the two keys within the time");
}

describe.skipIf(!tmuxAvailable())("outside fuzz: subagent typing gate and unanswered parent approval (24 fixed seeds)", () => {
  test("24 seeded runs hold wait behind draft as '<name> asks', keep digits in draft, open on Ctrl+X, restore exact draft on Esc", async () => {
    const proxy = await startWatchProxy();
    try {
      for (let group = 0; group < 4; group++) {
        const batch = SEEDS.slice(group * 6, (group + 1) * 6);
        const home = createIsolatedTestHome();
        const fxHome = join(home, ".fx");
        const ws = mkdtempSync(join(tmpdir(), `fx-tgate-fuzz-${group}-`));
        const stderrPath = join(home, "stderr.log");
        const tracePath = join(home, "trace.log");
        mkdirSync(fxHome, { recursive: true });
        writeFileSync(stderrPath, "");
        writeFileSync(join(fxHome, "settings.json"), JSON.stringify({ sandbox: "none" }));

        let curSeed = 0;
        let curFault: Fault = "rejected_400";
        let curAgent = "w0";
        let curCallId = "c0";
        let curStreaming = false;
        let curFollowUpSent = false;
        let childGate = deferred();
        let mainGate = deferred();

        const gw = startDynamicFakeGateway((body) => {
          const child = subagentName(body);
          if (child === curAgent) {
            const fault = curFault;
            const seed = curSeed;
            return childGate.promise.then(() => faultResponse(fault, seed));
          }
          if (child !== null) return sseText("cd", "CHILD_OK");
          const hasCallResult = body.includes(`"toolCallId":"${curCallId}"`) || body.includes(`"tool_call_id":"${curCallId}"`);
          if (hasCallResult && !curFollowUpSent) {
            curFollowUpSent = true;
            const hex = curSeed.toString(16);
            if (curStreaming) {
              return heldSse(`ms_${hex}`, `MAIN_STRM_${hex} `, `MAIN_DONE_${hex}`, mainGate.promise);
            }
            return sseText(`md_${hex}`, `MAIN_DONE_${hex}`);
          }
          if (body.includes(`TG_TURN_${curSeed.toString(16)}`) && !hasCallResult) {
            return fakeGatewaySse([
              { type: "tool-call", toolCallId: curCallId, toolName: "subagent", input: { request: { action: "message", agent: curAgent, message: `TASK_${curSeed}` } } },
              { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
            ]);
          }
          return sseText("oth", "OK");
        }, {
          classifierDecision: "clear",
          models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }],
        });

        let session: TmuxSession | null = null;
        try {
          session = await TmuxSession.create({
            cmd: shellQuote(FX_BIN),
            cwd: ws,
            stderrPath,
            width: 110,
            height: 22,
            env: fxEnv(home, fxHome, gw, proxy.url, tracePath, "auto"),
          });
          await session.waitForComposer(20_000);

          for (let i = 0; i < batch.length; i++) {
            curSeed = batch[i]!;
            const hex = curSeed.toString(16);
            const rng = mulberry32(curSeed);
            curFault = FAULTS[Math.floor(rng() * FAULTS.length)]!;
            curAgent = `w${group}${i}`;
            curCallId = `tg_${hex}`;
            curStreaming = rng() > 0.5;
            curFollowUpSent = false;
            childGate = deferred();
            mainGate = deferred();

            const draft = `${DRAFTS[Math.floor(rng() * DRAFTS.length)]!} s${i}`;
            const extra = rng() > 0.5 ? "1" : "2";
            const fullDraft = `${draft}${extra}`;
            const want = expectedTitle(curFault);

            await session.sendText(`TG_TURN_${hex}`);
            await session.waitForPane((p) => {
              const plain = stripAnsi(p);
              return plain.includes(curStreaming ? `MAIN_STRM_${hex}` : `MAIN_DONE_${hex}`);
            }, 20_000);

            await session.sendLiteral(draft);
            await session.waitForPane((p) => stripAnsi(p).includes(draft), 15_000);

            childGate.resolve();
            const heldPane = await session.waitForPane((p) => {
              const plain = stripAnsi(p);
              return plain.includes(`${curAgent} asks`) && plain.includes("ctrl+x");
            }, 25_000);
            const heldPlain = stripAnsi(heldPane);
            expect(heldPlain, `seed=${hex} must hold card while typing`).not.toContain(want);
            expect(heldPlain, `seed=${hex} draft intact while held`).toContain(draft);

            // Typing a digit while held must land in the draft, never answer the card.
            await session.sendLiteral(extra);
            const afterDigit = await session.waitForPane((p) => stripAnsi(p).includes(fullDraft), 15_000);
            const afterDigitPlain = stripAnsi(afterDigit);
            expect(afterDigitPlain).not.toContain(want);
            expect(afterDigitPlain).toContain(`${curAgent} asks`);

            const reveal = group === 0 && i === 0 ? "delete" : group === 0 && i === 1 ? "send" : "ctrl_x";
            if (reveal === "delete") {
              for (let k = 0; k < fullDraft.length; k += 1) await session.sendKeys("BSpace");
            } else if (reveal === "send") {
              await session.sendKeys("Enter");
            } else {
              // One-key reach: Ctrl+X pulls up the held card directly onto main.
              await session.sendKeys("C-x");
            }
            const cardPane = await session.waitForPane((p) => stripAnsi(p).includes(want), 15_000);
            const cardPlain = stripAnsi(cardPane);
            expect(cardPlain).not.toContain(SECRET);
            expect(cardPlain).not.toContain("\x1b");
            expect(cardPlain).not.toMatch(/\d\)\s+Other/);

            // Escape cancels the subagent's wait; Ctrl+X restores the exact draft untouched.
            await session.sendKeys("Escape");
            const restoredPane = await session.waitForPane((p) => {
              const plain = stripAnsi(p);
              return !plain.includes(want) && (reveal !== "ctrl_x" || plain.includes(fullDraft));
            }, 15_000);
            if (reveal === "ctrl_x") expect(stripAnsi(restoredPane)).toContain(fullDraft);

            if (curStreaming) {
              mainGate.resolve();
              await session.waitForPane((p) => stripAnsi(p).includes(`MAIN_DONE_${hex}`), 20_000);
            }

            if (reveal === "ctrl_x") {
              // Clear draft (C-u also disarms EnterGuard) and wait for clean composer.
              await session.sendKeys("C-e");
              await session.sendKeys("C-u");
              await session.waitForPane((p) => !stripAnsi(p).includes(fullDraft), 15_000);
            } else {
              await session.waitForComposer(15_000);
            }
          }

          expect(readFileSync(stderrPath, "utf8")).not.toContain(SECRET);
          expect(readFileSync(tracePath, "utf8")).not.toContain(SECRET);
        } finally {
          childGate.resolve();
          mainGate.resolve();
          if (session) await session.kill().catch(() => {});
          gw.stop();
          rmSync(ws, { recursive: true, force: true });
          cleanupIsolatedTestHome(home);
        }
      }
      expect(proxy.hits).toEqual([]);
    } finally {
      proxy.close();
    }
  }, TIMEOUT_MS);

  test("unanswered parentRoutedApproval lends approval prompt to main once main finishes without answering", async () => {
    const proxy = await startWatchProxy();
    const home = createIsolatedTestHome();
    const fxHome = join(home, ".fx");
    const ws = mkdtempSync(join(tmpdir(), "fx-tgate-perm-"));
    const stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    mkdirSync(join(fxHome, "agents", "permw"), { recursive: true });
    writeFileSync(stderrPath, "");
    writeFileSync(join(fxHome, "settings.json"), JSON.stringify({ sandbox: "none" }));
    writeFileSync(join(fxHome, "agents", "permw", "profile.json"), JSON.stringify({
      description: "Runs one shell command",
      tools: ["shell"],
      permission_mode: "ask",
    }));

    const marker = join(ws, "perm-ran.txt");
    let childCalls = 0;
    let mainIgnored = false;
    const gw = startDynamicFakeGateway((body) => {
      const child = subagentName(body);
      if (child === "permw") {
        childCalls += 1;
        if (childCalls === 1) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "perm_shell_1", toolName: "shell", input: { command: `printf ok > ${shellQuote(marker)}` } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        return sseText("perm_c_done", "PERM_CHILD_DONE");
      }
      if (!body.includes('"perm_start"')) {
        return fakeGatewaySse([
          { type: "tool-call", toolCallId: "perm_start", toolName: "subagent", input: { request: { action: "message", agent: "permw", message: "RUN_PERM", profile: "permw" } } },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }
      if (body.includes("I wait for your approval to run") && !mainIgnored) {
        mainIgnored = true;
        return sseText("perm_m_ign", "MAIN_IGNORED_PERM");
      }
      return sseText("perm_m_ok", "MAIN_PERM_OK");
    }, {
      classifierDecision: "clear",
      models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }],
    });

    let session: TmuxSession | null = null;
    try {
      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: ws,
        stderrPath,
        width: 110,
        height: 22,
        env: fxEnv(home, fxHome, gw, proxy.url, tracePath, "auto"),
      });
      await session.waitForComposer(20_000);
      await session.sendText("START_UNANSWERED_PERM");
      await session.waitForPane((p) => stripAnsi(p).includes("MAIN_IGNORED_PERM"), 25_000);
      const pane = await session.waitForPane((p) => {
        const plain = stripAnsi(p);
        return plain.includes("perm-ran.txt") && /Allow once|Run this command|Yes/i.test(plain);
      }, 25_000);
      expect(stripAnsi(pane)).toContain("permw");
      expect(existsSync(marker)).toBe(false);
      await session.sendKeys("1");
      await session.waitForPane(() => existsSync(marker), 20_000);
      expect(readFileSync(marker, "utf8")).toBe("ok");
      expect(proxy.hits).toEqual([]);
    } finally {
      if (session) await session.kill().catch(() => {});
      gw.stop();
      proxy.close();
      rmSync(ws, { recursive: true, force: true });
      cleanupIsolatedTestHome(home);
    }
  }, 90_000);

  test("a subagent asks again after each answer given on main's screen", async () => {
    await withAskingSubagents({ asker: EVERY_ANSWER }, async (host) => {
      const { session, ws, statuses } = host;
      for (const [n, step] of EVERY_ANSWER.entries()) await answer(host, "asker", n, step.key);
      await session.waitForPane((pane) => stripAnsi(pane).includes("MAIN_LEAVES_IT") && !askingName(pane), 25_000);
      expectWorkDone(ws, "asker", EVERY_ANSWER);
      await session.waitForComposer(20_000);
      await session.sendText("LENT_STATUS");
      await session.waitForPane(() => statuses.length > 0, 25_000);
      expect(statuses[0]).toContain("asker");
      expect(statuses[0]).not.toMatch(/approval|permission/);
    });
  }, TIMEOUT_MS);

  test("a subagent asks again after each answer given on its own screen", async () => {
    await withAskingSubagents({ asker: EVERY_ANSWER }, async (host) => {
      const { session, ws } = host;
      await session.waitForPane((pane) => askingName(pane) === "asker", 25_000);
      await showAgent(session, "asker");
      for (const [n, step] of EVERY_ANSWER.entries()) await answer(host, "asker", n, step.key);
      await session.waitForPane((pane) => stripAnsi(pane).includes("ASKER_DONE"), 25_000);
      expectWorkDone(ws, "asker", EVERY_ANSWER);
    });
  }, TIMEOUT_MS);

  test("two subagents that ask at once each get their own answers on main's screen", async () => {
    const steps: Step[] = [
      { tool: "write", key: "1", done: true },
      { tool: "write", key: "3", done: false },
      { tool: "write", key: "Enter", done: true },
      { tool: "shell", key: "1", done: true },
      { tool: "shell", key: "1", done: true },
    ];
    await withAskingSubagents({ alpha: steps, beta: steps }, async (host) => {
      const { ws } = host;
      const at: Record<string, number> = { alpha: 0, beta: 0 };
      for (let answered = 0; answered < steps.length * 2; answered += 1) {
        const name = await nextQuestion(host, at);
        await answer(host, name, at[name]!, steps[at[name]!]!.key);
        at[name] = at[name]! + 1;
      }
      for (const name of ["alpha", "beta"]) expectWorkDone(ws, name, steps);
    });
  }, TIMEOUT_MS);

  test("a subagent closed while main's screen shows its question leaves the next one to ask", async () => {
    const other = deferred();
    const write: Step = { tool: "write", key: "1", done: true };
    await withAskingSubagents({ alpha: [write, write, write], beta: [write, write] }, async (host) => {
      const { session, ws, onDone } = host;
      // Beta finishes first, so its report starts the turn in which main
      // closes alpha while alpha's second question is on screen.
      await answer(host, "alpha", 0, "1");
      await nextQuestion(host, { alpha: 1 });
      let closed = false;
      onDone("beta", (body) => {
        if (closed) return null;
        closed = true;
        return toolCall("close_alpha", "subagent", { request: { action: "close", agent: "alpha" } });
      });
      await showAgent(session, "beta");
      other.resolve();
      await answer(host, "beta", 0, "1");
      await answer(host, "beta", 1, "1");
      await showAgent(session, "main");
      await session.waitForPane((pane) => closed && !askingName(pane) && stripAnsi(pane).includes("MAIN_LEAVES_IT"), 25_000);
      expect(existsSync(join(ws, "alpha-1.txt"))).toBe(false);
      expect(existsSync(join(ws, "beta-1.txt"))).toBe(true);
    }, { hold: { beta0: other.promise } });
  }, TIMEOUT_MS);

  test("a second instance's subagent asks again after an answer on that instance's screen", async () => {
    const steps = EVERY_ANSWER.slice(0, 4);
    await withAskingSubagents({ asker: steps }, async (host) => {
      const { ws } = host;
      for (const [n, step] of steps.entries()) await answer(host, "asker", n, step.key);
      expectWorkDone(ws, "asker", steps);
    }, { launched: true });
  }, TIMEOUT_MS);

  for (const launched of [false, true]) {
    test(`main's approve reaches the question that waits, not the one the person answered${launched ? ", in a second instance" : ""}`, async () => {
      const other = deferred();
      const write: Step = { tool: "write", key: "1", done: true };
      await withAskingSubagents({ alpha: [write, write], beta: [] }, async (host) => {
        const { session, ws, results, onDone } = host;
        try {
          await answer(host, "alpha", 0, "1");
          await nextQuestion(host, { alpha: 1 });
          let told = "";
          onDone("beta", (body) => {
            const result = toolResults(body).find((each) => each.includes('"approve_alpha"'));
            if (!result) return toolCall("approve_alpha", "subagent", { request: { action: "approve", agent: "alpha" } });
            told = result;
            return null;
          });
          other.resolve();
          await session.waitForPane(() => told !== "", 25_000);
          expect(told).toContain("Allowed alpha's request");
          await session.waitForPane(() => (results.alpha ?? []).length === 3, 25_000);
          expectWorkDone(ws, "alpha", [write, write]);
        } finally {
          other.resolve();
        }
      }, { hold: { beta0: other.promise }, mode: "auto", launched });
    }, TIMEOUT_MS);
  }

  for (const key of ["1", "3"]) {
    test(`main's approve of a question the person answered first with ${key} never allows the next one`, async () => {
      const review = deferred(), other = deferred();
      // A command, since main's own check of it needs the reviewer.
      const steps: Step[] = [{ tool: "shell", key, done: key === "1" }, { tool: "shell", key: "3", done: false }];
      await withAskingSubagents({ alpha: steps, beta: [] }, async (host) => {
        const { session, ws, reviews, asked, onDone } = host;
        try {
          await nextQuestion(host, { alpha: 0 });
          // Beta's report starts the turn in which main approves alpha's
          // question; main's safety review of it hangs.
          let approved = false;
          let told = "";
          onDone("beta", (body) => {
            told = toolResults(body).find((result) => result.includes('"approve_alpha"')) ?? told;
            if (approved) return null;
            approved = true;
            return toolCall("approve_alpha", "subagent", { request: { action: "approve", agent: "alpha" } });
          });
          other.resolve();
          await session.waitForPane(() => reviews() > 0, 25_000);
          await answer(host, "alpha", 0, key);
          // The second question waits before main's check of the first ends.
          await session.waitForPane(() => asked() === 2, 10_000);
          review.resolve();
          await session.waitForPane(() => told !== "", 25_000);
          expect(told).toContain("no longer waiting");
          await answer(host, "alpha", 1, "3");
          expectWorkDone(ws, "alpha", steps);
        } finally {
          other.resolve();
          review.resolve();
        }
      }, { hold: { beta0: other.promise }, review: review.promise, mode: "auto" });
    }, TIMEOUT_MS);
  }

  // One fx for each seed: one or two subagents, and for each a random order of
  // tools and answers. "2" allows the rest of its kind, so it comes last.
  test("random orders of questions and answers on main's screen never end a question by themselves (20 seeds)", async () => {
    const run = async (seed: number) => {
      const random = mulberry32(seed);
      const pick = <T>(from: readonly T[]) => from[Math.floor(random() * from.length)]!;
      const work: Record<string, Step[]> = {};
      for (const name of random() < 0.5 ? ["alpha"] : ["alpha", "beta"]) {
        work[name] = Array.from({ length: 3 + Math.floor(random() * 3) }, () => {
          const key = pick(["1", "3", "Enter"]);
          return { tool: pick(["write", "edit", "shell"] as const), key, done: key !== "3" };
        });
        if (random() < 0.4) work[name]!.push({ tool: pick(["write", "shell"] as const), key: "2", done: true });
      }
      try {
        await withAskingSubagents(work, async (host) => {
          const { ws } = host;
          const at: Record<string, number> = Object.fromEntries(Object.keys(work).map((name) => [name, 0]));
          for (let left = Object.values(work).flat().length; left > 0; left -= 1) {
            const name = await nextQuestion(host, at);
            const allowsRest = work[name]![at[name]!]!.key === "2";
            await answer(host, name, at[name]!, work[name]![at[name]!]!.key);
            at[name] = at[name]! + 1;
            // The other one's questions of that kind need no answer any more.
            if (allowsRest) return;
          }
          for (const [name, steps] of Object.entries(work)) expectWorkDone(ws, name, steps);
        });
      } catch (error) {
        throw new Error(`seed ${seed.toString(16)} ${JSON.stringify(work)}: ${error}`);
      }
    };
    const seeds = Array.from({ length: 20 }, (_, n) => 0x4c45_0001 + n);
    for (let n = 0; n < seeds.length; n += 5) await Promise.all(seeds.slice(n, n + 5).map(run));
  }, TIMEOUT_MS);

  test("main's own question takes the screen from a subagent's, and keys go to the one that shows", async () => {
    const other = deferred();
    const write: Step = { tool: "write", key: "1", done: true };
    await withAskingSubagents({ alpha: [write], beta: [] }, async (host) => {
      const { session, ws, onDone } = host;
      try {
        await nextQuestion(host, { alpha: 0 });
        // Beta's report starts the turn in which main asks the person.
        let picked = "";
        onDone("beta", (body) => {
          picked = toolResults(body).find((result) => result.includes('"main_asks"')) ?? "";
          if (picked) return null;
          return toolCall("main_asks", "ask_user_question", { questions: [{ question: "Which color?", options: [{ label: "Green" }, { label: "Blue" }] }] });
        });
        other.resolve();
        const pane = await session.waitForPane((value) => value.includes("Which color?"), 15_000);
        expect(askingName(pane)).toBe(null);
        await session.sendKeys("2");
        await session.waitForPane(() => picked !== "", 15_000);
        expect(picked).toContain("Blue");
        expect(existsSync(join(ws, "alpha-0.txt"))).toBe(false);
        // Alpha's question comes back and is answered on its own.
        await answer(host, "alpha", 0, "1");
        expectWorkDone(ws, "alpha", [write]);
      } finally {
        other.resolve();
      }
    }, { hold: { beta0: other.promise } });
  }, TIMEOUT_MS);

  test("a second instance's question off screen leaves a subagent's question where it is", async () => {
    const other = deferred();
    const write: Step = { tool: "write", key: "1", done: true };
    await withAskingSubagents({ alpha: [write] }, async (host) => {
      const { session, ws, lent, otherAsked } = host;
      try {
        await nextQuestion(host, { alpha: 0 });
        expect(lent()).toBe(1);
        other.resolve();
        await session.waitForPane(() => otherAsked(), 15_000);
        // Long enough for fx to open it and draw again.
        await Bun.sleep(1_000);
        expect(askingName(await session.capturePane())).toBe("alpha");
        expect(lent()).toBe(1);
        await answer(host, "alpha", 0, "1");
        expectWorkDone(ws, "alpha", [write]);
        await showAgent(session, "fx 2");
        await session.waitForPane((pane) => pane.includes("Which size?"), 10_000);
      } finally {
        other.resolve();
      }
    }, { otherAsks: other.promise });
  }, TIMEOUT_MS);

  test("main's own permission question that takes a subagent's place waits a moment for a yes, too", async () => {
    const write: Step = { tool: "write", key: "1", done: true };
    // Whether the run says something about the early key (see `quickKeys`).
    const run = async () => {
      const other = deferred();
      let inTime = false;
      await withAskingSubagents({ alpha: [write], beta: [] }, async (host) => {
        const { session, ws, onDone, tracedAt } = host;
        const file = join(ws, "main.txt");
        try {
          await nextQuestion(host, { alpha: 0 });
          onDone("beta", (body) => body.includes('"main_writes"') ? null : toolCall("main_writes", "write_file", { path: "main.txt", content: "main\n" }));
          other.resolve();
          await session.waitForPane((pane) => pane.includes("main.txt") && pane.includes("Apply this change") && askingName(pane) === null, 15_000);
          // Nobody answered alpha's question, so no key started the time. It
          // started before the first frame with main's question.
          const drift = wallDrift();
          await session.sendHexBytes([KEY_BYTES["1"]!]);
          await Bun.sleep(500);
          const asked = tracedAt(/event=permission_requested .*call_id=main_writes/)[0]!;
          const shown = tracedAt(/attempt_end outcome=committed reasons=\S*modal/).find((at) => at >= asked)!;
          const yes = tracedAt(/approval response submitted/)[0];
          const dropped = tracedAt(/approval_answer_blocked .*reason=another_agent_just_answered/).length > 0;
          if (Math.abs(wallDrift() - drift) < 3) {
            if (yes !== undefined && yes - shown <= REST_MS) throw new Error(`main's question took a yes ${yes - shown} ms after it showed`);
            inTime = yes === undefined && dropped;
          }
          if (inTime) expect(existsSync(file)).toBe(false);
          if (yes === undefined) await session.sendKeys("1");
          await session.waitForPane(() => existsSync(file), 15_000);
          await answer(host, "alpha", 0, "1");
          expectWorkDone(ws, "alpha", [write]);
        } finally {
          other.resolve();
        }
      }, { hold: { beta0: other.promise } });
      return inTime;
    };
    for (let attempt = 0; attempt < 12; attempt += 1) if (await run()) return;
    throw new Error("in no run did fx read the early key within the time");
  }, TIMEOUT_MS);

  for (const first of ["3", "1", "Enter", "Escape"]) {
    for (const second of ["Enter", "1", "2"]) {
      test(`${second} right after ${first} leaves another subagent's question open`, async () => {
        for (const gap of [5, 50, 120, 190, 250]) {
          expect(await quickKeys({ first, second, gap }), `${gap} ms`).toBe("left open");
        }
      }, TIMEOUT_MS);
    }
  }

  test("a no right after an answer counts at once for another subagent's question", async () => {
    for (const second of ["3", "Escape"]) expect(await quickKeys({ first: "1", second, gap: 5 }), second).toBe("answered");
  }, TIMEOUT_MS);

  test("the same subagent's next question takes a digit at once, as before", async () => {
    expect(await quickKeys({ first: "1", second: "1", gap: 5, sameAgent: true })).toBe("answered");
    expect(await quickKeys({ first: "1", second: "Enter", gap: 5, sameAgent: true })).toBe("left open");
  }, TIMEOUT_MS);

  test("random quick keys answer only the question they were pressed for (20 seeds)", async () => {
    const run = async (seed: number) => {
      const random = mulberry32(seed);
      const pick = <T>(from: readonly T[]) => from[Math.floor(random() * from.length)]!;
      const keys: Keys = { first: pick(["1", "3", "Enter"]), second: pick(["1", "2", "3", "Enter"]), gap: Math.floor(random() * 250), sameAgent: random() < 0.3 };
      const yes = keys.second !== "3";
      // For the same subagent, only an Enter after a digit waits.
      const waits = yes && (!keys.sameAgent || (keys.second === "Enter" && keys.first !== "Enter"));
      expect(await quickKeys(keys), `seed ${seed.toString(16)} ${JSON.stringify(keys)}`).toBe(waits ? "left open" : "answered");
    };
    const seeds = Array.from({ length: 20 }, (_, n) => 0x0300_0001 + n);
    for (let n = 0; n < seeds.length; n += 4) await Promise.all(seeds.slice(n, n + 4).map(run));
  }, TIMEOUT_MS);

  /// Holds alpha's question behind the draft `typo`, and hands over once the
  /// footer says so.
  async function heldBehindDraft(run: (host: Host, said: () => string) => Promise<void>, mode = "ask") {
    const gate = deferred();
    const write: Step = { tool: "write", key: "1", done: true };
    let typed = "";
    await withAskingSubagents({ alpha: [write] }, async (host) => {
      try {
        await host.session.waitForPane((pane) => stripAnsi(pane).includes("MAIN_LEAVES_IT"), 15_000);
        await host.session.waitForComposer(15_000);
        await host.session.sendLiteral("typo");
        await host.session.waitForPane((pane) => stripAnsi(pane).includes("typo"), 10_000);
        gate.resolve();
        await host.session.waitForPane(() => host.asked() > 0, 15_000);
        await Bun.sleep(300);
        expect(askingName(await host.session.capturePane())).toBe(null);
        await run(host, () => typed);
      } finally {
        gate.resolve();
      }
    }, { hold: { alpha0: gate.promise }, mode, onMain: (body) => { typed = userTexts(body); } });
  }

  const wrote = (ws: string) => existsSync(join(ws, "alpha-0.txt"));
  const CLEARS: Record<string, string[]> = { "Ctrl+U": ["15"], "Ctrl+W": ["17"], Backspace: ["7f", "7f", "7f", "7f"], "Ctrl+C": ["03"] };

  for (const [name, bytes] of Object.entries(CLEARS)) {
    test(`a message typed right after ${name} cleared the draft is sent, and answers no question`, async () => {
      await heldBehindDraft(async (host, said) => {
        const { session, ws } = host;
        await session.sendHexBytes(bytes);
        for (const letter of "fix v2 1") await session.sendLiteral(letter);
        await session.sendHexBytes(["0d"]);
        await session.waitForPane(() => said().includes("fix v2 1"), 15_000);
        expect(wrote(ws)).toBe(false);
        // The question was not lost: it comes by itself and takes a yes.
        await answer(host, "alpha", 0, "1");
        expect(wrote(ws)).toBe(true);
      });
    }, TIMEOUT_MS);
  }

  test("a question comes by itself after the draft is cleared, and takes a yes at once", async () => {
    await heldBehindDraft(async ({ session, ws }) => {
      await session.sendHexBytes(["15"]);
      const cleared = Date.now();
      await session.waitForPane((pane) => askingName(pane) === "alpha" && stripAnsi(pane).includes("choose now"), 5_000);
      expect(Date.now() - cleared).toBeGreaterThan(900);
      await session.sendKeys("1");
      await session.waitForPane(() => wrote(ws), 5_000);
    });
  }, TIMEOUT_MS);

  test("two questions held behind a draft both come, across a resize and a look at another agent", async () => {
    const gate = deferred();
    const write: Step = { tool: "write", key: "1", done: true };
    await withAskingSubagents({ alpha: [write], beta: [write] }, async (host) => {
      const { session, ws } = host;
      await session.waitForPane((pane) => stripAnsi(pane).includes("MAIN_LEAVES_IT"), 15_000);
      await session.sendLiteral("typo");
      await session.waitForPane((pane) => stripAnsi(pane).includes("typo"), 10_000);
      gate.resolve();
      await session.waitForPane(() => host.asked() > 1, 15_000);
      await session.sendHexBytes(["15"]);
      await session.resizeWindow(90, 30);
      await session.resizeWindow(120, 40);
      const first = (await session.waitForPane((pane) => askingName(pane) !== null, 5_000), askingName(await session.capturePane()))!;
      // The agent list over the question, and back.
      await session.sendHexBytes(["18"]);
      await session.waitForPane((pane) => askingName(pane) === null, 5_000);
      await session.sendHexBytes(["1b"]);
      await answer(host, first, 0, "1");
      const second = first === "alpha" ? "beta" : "alpha";
      await answer(host, second, 0, "1");
      await session.waitForPane(() => existsSync(join(ws, "alpha-0.txt")) && existsSync(join(ws, "beta-0.txt")), 10_000);
    }, { hold: { alpha0: gate.promise, beta0: gate.promise } });
  }, TIMEOUT_MS);

  test("letters typed over a question hold back a yes until the keyboard rests", async () => {
    // A sentence takes longer than any single rest, with digits in it. Letters
    // past ASCII take another way in.
    const sentence = "please fix 2 bugs and 1 more";
    for (const [yes, text] of [["0d", sentence], ["31", sentence], ["32", "äöü"]] as const) {
      await heldBehindDraft(async (host) => {
        const { session, ws } = host;
        await session.sendHexBytes(["15"]);
        await session.waitForPane((pane) => askingName(pane) === "alpha" && stripAnsi(pane).includes("choose now"), 5_000);
        for (const letter of text) await session.sendLiteral(letter);
        await session.sendHexBytes([yes]);
        await Bun.sleep(400);
        expect(wrote(ws), yes).toBe(false);
        expect(askingName(await session.capturePane())).toBe("alpha");
        await Bun.sleep(1_100);
        await session.sendKeys("1");
        await session.waitForPane(() => wrote(ws), 5_000);
      });
    }
  }, TIMEOUT_MS);

  test("a no over typed letters, and Ctrl+X during the rest, work at once", async () => {
    await heldBehindDraft(async ({ session, ws, results }) => {
      await session.sendHexBytes(["15"]);
      const cleared = Date.now();
      await session.sendHexBytes(["18"]);
      await session.waitForPane((pane) => askingName(pane) === "alpha", 800);
      expect(Date.now() - cleared).toBeLessThan(1_000);
      await session.sendLiteral("no");
      await session.sendHexBytes(["1b"]);
      await session.waitForPane((pane) => askingName(pane) === null, 3_000);
      expect(wrote(ws)).toBe(false);
      expect(results.alpha?.length).toBe(1);
    });
    // On purpose over a kept draft: a yes counts at once, and the draft stays.
    await heldBehindDraft(async ({ session, ws }) => {
      await session.sendHexBytes(["18"]);
      await session.waitForPane((pane) => askingName(pane) === "alpha" && stripAnsi(pane).includes("choose now"), 3_000);
      await session.sendKeys("1");
      await session.waitForPane((pane) => wrote(ws) && stripAnsi(pane).includes("typo"), 5_000);
    });
  }, TIMEOUT_MS);

  // One fx for each seed: a random way to end the draft, a random pause, and a
  // message of letters and digits at a random speed with a yes at its end. No
  // 3 in it: that is No, which works at once.
  test("random messages typed after a draft never answer a held question (20 seeds)", async () => {
    const run = async (seed: number) => {
      const random = mulberry32(seed);
      const ends = [...Object.values(CLEARS), ["0d"]];
      const end = ends[Math.floor(random() * ends.length)]!;
      const pause = Math.floor(random() * 2_500);
      const text = Array.from({ length: 4 + Math.floor(random() * 12) }, (_, n) => "abxy1212 "[Math.floor(random() * (n ? 9 : 4))]!).join("");
      const gaps = Array.from(text, () => Math.floor(random() * 500));
      const yes = ["0d", "31", "32"][Math.floor(random() * 3)]!;
      const mode = random() < 0.5 ? "ask" : "auto";
      const about = `seed ${seed.toString(16)} ${JSON.stringify({ end, pause, text, yes, mode })}`;
      await heldBehindDraft(async (host) => {
        const { session, ws } = host;
        await session.sendHexBytes(end);
        await Bun.sleep(pause);
        for (const [n, letter] of Array.from(text).entries()) {
          await session.sendLiteral(letter);
          await Bun.sleep(gaps[n]!);
        }
        await session.sendHexBytes([yes]);
        await Bun.sleep(300);
        expect(wrote(ws), about).toBe(false);
        // A yes that went to the draft leaves one behind; end it, then the
        // question comes by itself and takes an answer.
        if (askingName(await session.capturePane()) === null) await session.sendHexBytes(["15"]);
        await Bun.sleep(1_100);
        await answer(host, "alpha", 0, "1");
        expect(wrote(ws), about).toBe(true);
      }, mode);
    };
    const seeds = Array.from({ length: 20 }, (_, n) => 0x1000_0001 + n);
    for (let n = 0; n < seeds.length; n += 4) await Promise.all(seeds.slice(n, n + 4).map(run));
  }, TIMEOUT_MS * 2);
});
