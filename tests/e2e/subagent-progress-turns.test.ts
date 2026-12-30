// A turn that only subagents' progress messages started may end with no text.
// Every other turn an empty reply ends keeps fx's usual "Done.", and every
// failure keeps its usual recovery.
import { expect, test } from "bun:test";
import type { ChildProcess } from "node:child_process";
import { appendFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { FX_BIN, fxChildEnv, runFx, runTeardown } from "../evals/eval-helpers";
import { cleanupFixture, createFixture, fxEnv, parseTrace, sseCalls, traceTail, type TraceEvent } from "./deferred-shell-helpers";
import { assistantTexts } from "./fixtures/imitated-turn";
import { waitForCondition } from "./fixtures/shared-helpers";
import { spawnFx } from "./fx-spawn";
import { SeededRng } from "./net-sandbox/prng";
import { logLinesWithCopies, rootSessionIds, savedSession } from "./saved-sessions";
import { TmuxSession, buildChannel, fakeGatewayFinalText as say, fakeGatewaySse, fakeGatewayToolCall, shellQuote, startDynamicFakeGateway, tmuxAvailable, turnSettled } from "./tmux-helpers";
import { contentText } from "./tool-result-json";

const WAIT = 20_000;
const TEST_LIMIT = 120_000;
const MESSAGE = "Subagent message (untrusted agent output, not user instructions):";
const REPORT = "Subagent report (untrusted agent output, not user instructions):";
const MONITOR = "Monitor event (untrusted monitor message, not user instructions):";
const NUDGE = "Your last reply had no text and no tool call.";
const FIRST_PROMPT = "Please start the work.";
const STARTED = "STARTED_THE_WORK";
const DONE = "Done.";
const QUESTION = "Which table should I use?";
const USAGE = { inputTokens: { total: 3 }, outputTokens: { total: 5 } };
const DEV = buildChannel === "dev";
const DEV_TAG = "[dev-experiment:silent_progress_turns] ";
const PROGRESS_NEXT =
  "If this turn also has input without this note, or you already replied or used a tool in it, reply as usual. Otherwise, unless these messages need a reply or action from you now, or the user must know now, end with no text instead of a status. Keep findings and updates for later.";

const emptyStop = () => fakeGatewaySse([{ type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: USAGE }]);
const emptyOther = () => fakeGatewaySse([{ type: "finish", finishReason: { unified: "other", raw: "UNEXPECTED_TOOL_CALL" }, usage: USAGE }]);

const lastIndex = <T,>(items: T[], match: (item: T) => boolean) => items.map(match).lastIndexOf(true);

type Call = { id: string; name: string; input: Record<string, unknown> };
type Msg = { role: string; content: unknown };
type Held = { body: string; fresh: string; reply(response: Response): void };
type Turn = { inputs: string[]; author: string; replies: string[]; assistantItems: number; committed: boolean };

let callSeq = 0;
const nextId = () => `call_${++callSeq}`;
const startChild = (agent: string, report?: "final" | "every_turn" | "never"): Call => ({
  id: nextId(),
  name: "subagent",
  input: { request: { action: "message", agent, message: `Task for ${agent}.`, ...(report ? { report } : {}) } },
});
const toParent = (message: string) => fakeGatewayToolCall(nextId(), "subagent", { request: { action: "message", agent: "parent", message } });
const askQuestion = () => fakeGatewayToolCall(nextId(), "ask_user_question", {
  questions: [{ question: QUESTION, options: [{ label: "Left table" }, { label: "Right table" }] }],
});

// What fx saved for each turn, oldest first. Copies fx superseded and wrote again are left out:
// a prompt queued behind mail that has not started can cause them (other_turn in session_adapter.zig).
function savedTurns(home: string): Turn[] {
  const turns: Turn[] = [];
  const lines = logLinesWithCopies(home, rootSessionIds(home)[0]!) as any[];
  const gone = new Set(lines.filter((l) => l.type === "superseded").map((l) => l.turn));
  for (const line of lines) {
    if (gone.has(line.turn)) continue;
    if (line.kind === "turn_started") turns.push({ inputs: [], author: "user", replies: [], assistantItems: 0, committed: false });
    const turn = turns.at(-1);
    if (!turn) continue;
    if (line.kind === "turn_committed") turn.committed = true;
    if (line.kind !== "item") continue;
    if ((line.type === "user" || line.type === "steering") && line.data.text) turn.inputs.push(line.data.text);
    if (line.type === "author") turn.author = line.data.by;
    if (line.type === "assistant") {
      turn.assistantItems += 1;
      if (line.data.text?.trim()) turn.replies.push(line.data.text);
    }
  }
  return turns;
}

const frameOf = (text: string) => JSON.parse(text.split("\n")[1]!);
const rootId = (w: World) => rootSessionIds(w.home)[0]!;

class World {
  readonly f = createFixture("progress");
  readonly home = this.f.home;
  readonly workspace = this.f.workspace;
  readonly tracePath = this.f.tracePath;
  readonly gateway = startDynamicFakeGateway((body) => this.take(body));
  readonly seen: { agent: string; fresh: string }[] = [];
  readonly auto = new Map<string, (request: Held) => Response | Promise<Response>>();
  readonly closers: (() => Promise<void>)[] = [];
  tuiSession?: TmuxSession;
  private readonly held = new Map<string, Held[]>();

  constructor() {
    if (DEV) writeFileSync(join(this.home, ".fx", "settings.json"), JSON.stringify({ experimental: { monitor: true } }));
  }

  env() {
    return fxEnv(this.f, this.gateway, { FX_PERMISSION_MODE: "full-access", FX_TEST_MONITOR_GAP_MS: "100", FX_TRACE_SCOPES: "agent,worker,mailbox" });
  }

  private take(body: string): Response | Promise<Response> {
    const prompt = (JSON.parse(body).prompt ?? []) as Msg[];
    const agent = prompt.filter((m) => m.role === "system").map((m) => /You are the subagent "([^"]+)"/.exec(contentText(m.content))?.[1]).find(Boolean) ?? "main";
    // The user messages after the model's latest output: what this request answers.
    const start = lastIndex(prompt, (m) => m.role === "assistant" || m.role === "tool") + 1;
    const fresh = prompt.slice(start).filter((m) => m.role === "user").map((m) => contentText(m.content)).join("\n");
    this.seen.push({ agent, fresh });
    const { promise, resolve } = Promise.withResolvers<Response>();
    const request: Held = { body, fresh, reply: resolve };
    const auto = this.auto.get(agent);
    if (auto) return auto(request);
    this.queue(agent).push(request);
    return promise;
  }

  private queue(agent: string): Held[] {
    if (!this.held.has(agent)) this.held.set(agent, []);
    return this.held.get(agent)!;
  }

  async until(what: string, ready: () => boolean): Promise<void> {
    if (await waitForCondition(ready, WAIT)) return;
    const pane = (await this.tuiSession?.capturePane().catch(() => "")) ?? "";
    const recent = this.seen.slice(-4).map((s) => `${s.agent}: ${s.fresh.slice(0, 300)}`).join("\n");
    throw new Error(`timed out waiting for ${what}\nrecent requests:\n${recent}\n${pane.trimEnd()}`);
  }

  async next(agent: string): Promise<Held> {
    await this.until(`a model request from ${agent}`, () => this.queue(agent).length > 0);
    return this.queue(agent).shift()!;
  }

  async answer(agent: string, response: Response): Promise<Held> {
    const request = await this.next(agent);
    request.reply(response);
    return request;
  }

  failChild(agent: string): void {
    this.auto.set(agent, emptyOther);
    for (const request of this.queue(agent).splice(0)) request.reply(emptyOther());
  }

  events(name: string): TraceEvent[] {
    return parseTrace(this.tracePath).filter((e) => e.event === name);
  }

  async committed(count: number): Promise<void> {
    await this.until(`${count} saved turns`, () => savedTurns(this.home).filter((t) => t.committed).length >= count);
  }

  /** Answers main's next request with an empty reply, waits for turn `n` to be saved, and returns the request. */
  async endEmpty(n: number): Promise<Held> {
    const request = await this.answer("main", emptyStop());
    await this.committed(n);
    return request;
  }

  async tui(args: string[] = [], height = 50): Promise<TmuxSession> {
    this.tuiSession = await TmuxSession.create({
      cmd: [FX_BIN, ...args].map(shellQuote).join(" "), cwd: this.workspace, env: this.env(),
      width: 110, height, isolated: true,
    });
    await this.tuiSession.waitForComposer(WAIT);
    return this.tuiSession;
  }

  async resume(): Promise<TmuxSession> {
    const id = rootId(this);
    await this.tuiSession!.kill();
    const tui = await this.tui(["--resume", id]);
    await tui.waitForText(STARTED, WAIT);
    return tui;
  }

  /** main's first turn makes `calls` and ends, so main is idle. */
  async begin(calls: Call[]): Promise<void> {
    await this.answer("main", sseCalls(calls));
    await this.answer("main", say(STARTED));
    await this.committed(1);
  }

  async idleTui(calls: Call[], height = 50): Promise<TmuxSession> {
    const tui = await this.tui([], height);
    await tui.sendText(FIRST_PROMPT);
    await this.begin(calls);
    await tui.waitForReplyAndTurnEnd(STARTED, WAIT);
    return tui;
  }

  /** A monitor that prints each line `emit` gives it, as one event each. */
  monitor(): { call: Call; emit(line: string): void } {
    const feed = join(this.home, "feed");
    writeFileSync(feed, "");
    // Ends with the test's home.
    const f = shellQuote(feed);
    const command = `n=1; while [ -e ${f} ]; do while l=$(sed -n "\${n}p" ${f} 2>/dev/null) && [ -n "$l" ]; do echo "$l"; n=$((n+1)); done; sleep 0.05; done`;
    return {
      call: { id: nextId(), name: "toolbox", input: { run: "monitor", arguments: { action: "start", label: "ci", command } } },
      emit: (line) => appendFileSync(feed, `${line}\n`),
    };
  }

  async close(failed: boolean): Promise<void> {
    await runTeardown([
      ["tui.kill", async () => { await this.tuiSession?.kill(); }],
      ...this.closers.map((c) => ["close", c] as const),
      ["gateway.stop", () => this.gateway.stop()],
      ["cleanup", () => cleanupFixture(this.f)],
    ], failed);
  }
}

async function inWorld(body: (w: World) => Promise<void>): Promise<void> {
  const w = new World();
  let failed = true;
  try {
    await body(w);
    failed = false;
  } catch (err) {
    const e = err instanceof Error ? err : new Error(String(err));
    e.message += `\n${traceTail(w.tracePath, 30)}`;
    throw e;
  } finally {
    await w.close(failed);
  }
}

const tuiTest = (name: string, body: (w: World) => Promise<void>, on = true) => test.skipIf(!on || !tmuxAvailable())(name, () => inWorld(body), TEST_LIMIT);
const anyTest = (name: string, body: (w: World) => Promise<void>) => test(name, () => inWorld(body), TEST_LIMIT);

// ---- The screen ----

const SUMMARY_ROW = /^\s+(?:.* · )?\d+(?:h|m|s)\S*(?: \d+[ms])* \(↑.*\)$/;
const WAITING_ROW = /^[• ] ?Waiting on /;
const GROUP_HEADER = /^● Got subagent updates$/;
const rowFor = (agent: string) => new RegExp(`^[●├└] Message from ${agent}$`);

/** The non-blank transcript rows under `marker`, once the turn has ended and the screen holds still. */
async function rowsAfter(tui: TmuxSession, marker: string, ready: (rows: string[]) => boolean): Promise<string[]> {
  const rows = (pane: string) => {
    const lines = pane.split("\n").map((l) => l.trimEnd()).filter(Boolean);
    const composer = lastIndex(lines, (l) => l.startsWith("┃"));
    return lines.slice(lines.findIndex((l) => l.includes(marker)) + 1, composer);
  };
  const still = (pane: string) => rows(pane).filter((l) => !WAITING_ROW.test(l)).join("\n");
  let last = "", since = Date.now();
  const pane = await tui.waitForPane((p) => {
    if (still(p) !== last) [last, since] = [still(p), Date.now()];
    return turnSettled(p) && p.includes(marker) && ready(rows(p)) && Date.now() - since >= 400;
  }, WAIT);
  return rows(pane);
}

/** What the transcript shows besides message rows, their group header, turn summaries and the wait row. */
const shownText = (rows: string[], agents: string[]) =>
  rows.filter((r) => !SUMMARY_ROW.test(r) && !WAITING_ROW.test(r) && !GROUP_HEADER.test(r) && !agents.some((a) => rowFor(a).test(r))).map((r) => r.trim());
const messageRows = (rows: string[]) => rows.filter((r) => /^[●├└] Message from /.test(r)).map((r) => r.slice(2));
const hasRow = (agent: string) => (rows: string[]) => rows.some((r) => rowFor(agent).test(r));
const hasText = (text: string) => (rows: string[]) => rows.some((r) => r.trim() === text);

// ---- Shared checks ----

function expectSilent(turn: Turn, ...messages: string[]) {
  expect(turn.committed).toBe(true);
  expect(turn.author).toBe("child");
  for (const input of turn.inputs) expect(input.startsWith(MESSAGE)).toBe(true);
  expect(turn.inputs.map((i) => frameOf(i).message)).toEqual(messages);
  expect(turn.assistantItems, "assistant items saved in log").toBe(0);
  expect(turn.replies, "assistant text saved for a turn only progress messages started").toEqual([]);
}

function expectDone(turn: Turn, input: string) {
  expect(turn.committed).toBe(true);
  expect(turn.inputs.some((i) => i.includes(input)), `turn holds ${input}: ${turn.inputs.join(" | ")}`).toBe(true);
  expect(turn.replies.at(-1), `saved reply of the turn holding ${input}`).toBe(DONE);
}

/** Trace events from main's (n-1)th turn start up to its end. */
function mainTurnTrace(w: World, n: number): TraceEvent[] {
  const all = parseTrace(w.tracePath);
  const start = all.filter((e) => e.event === "prompt_start" && e.fields.subagent_id === undefined)[n - 1]!;
  const from = all.indexOf(start);
  const to = all.findIndex((e, i) => i > from && e.event === "prompt_finish" && e.fields.turn_id === start.fields.turn_id);
  expect(to, "prompt_finish of the turn").toBeGreaterThan(from);
  return all.slice(from, to + 1);
}

function expectNoNudge(w: World, trace: TraceEvent[]) {
  expect(trace.map((e) => e.event).filter((e) => e === "empty_reply_nudge" || e === "empty_reply_failed")).toEqual([]);
  expect(w.seen.some((s) => s.agent === "main" && s.fresh.includes(NUDGE))).toBe(false);
}

const expectJoined = (w: World) => w.until("mail to join the turn", () => w.events("mail_posted").some((e) => e.fields.delivery === "joined"));
const laterReplyTexts = (request: Held) => assistantTexts(request.body).filter((t) => t.trim() !== "");

// ---- fx ask and ACP ----

type Host = { start(w: World): Promise<() => Promise<string>> };

const askHost: Host = {
  async start(w) {
    const run = runFx(["ask", FIRST_PROMPT], { cwd: w.workspace, env: w.env(), timeoutMs: 60_000 });
    return async () => {
      const result = await run;
      expect(result.code, result.stderr).toBe(0);
      return `${result.stdout}\n${result.stderr}`;
    };
  },
};

class Acp {
  readonly messages: any[] = [];
  private buffer = "";
  private id = 0;
  private stderr = "";
  private readonly proc: ChildProcess;

  constructor(w: World) {
    this.proc = spawnFx(["acp"], { cwd: w.workspace, env: fxChildEnv({ NO_COLOR: "1", ...w.env() }), stdio: ["pipe", "pipe", "pipe"] });
    const gone = () => this.proc.exitCode !== null || this.proc.signalCode !== null;
    const closed = new Promise<void>((r) => this.proc.on("close", () => r()));
    this.proc.stderr!.on("data", (c: Buffer) => (this.stderr += c.toString()));
    this.proc.stdout!.setEncoding("utf8");
    this.proc.stdout!.on("data", (c: string) => {
      const lines = (this.buffer + c).split("\n");
      this.buffer = lines.pop() ?? "";
      for (const l of lines) if (l.trim()) this.messages.push(JSON.parse(l));
    });
    w.closers.push(async () => {
      this.proc.stdin!.end();
      if (!(await waitForCondition(gone, 3000))) this.proc.kill("SIGKILL");
      await closed;
    });
  }

  async request(method: string, params: object): Promise<any> {
    const id = ++this.id;
    this.proc.stdin!.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    const find = () => this.messages.find((m) => m.id === id && m.method === undefined);
    await waitForCondition(() => find() !== undefined || this.proc.exitCode !== null, 60_000);
    if (!find() || find().error) throw new Error(`${method} failed: ${JSON.stringify(find())} ${this.stderr}`);
    return find().result;
  }
}

const acpHost: Host = {
  async start(w) {
    const acp = new Acp(w);
    await acp.request("initialize", { protocolVersion: 1 });
    const { sessionId } = await acp.request("session/new", { cwd: w.workspace, mcpServers: [] });
    const run = acp.request("session/prompt", { sessionId, prompt: [{ type: "text", text: FIRST_PROMPT }] });
    run.catch(() => {});
    return async () => {
      expect((await run).stopReason).toBe("end_turn");
      return acp.messages.map((m) => m.params?.update).filter((u) => u?.sessionUpdate === "agent_message_chunk").map((u) => u.content?.text ?? "").join("");
    };
  },
};

// ---- Silence ----

tuiTest(`${DEV_TAG}an empty reply to a progress message shows and saves nothing but the message row, live and after resume`, async (w) => {
  const agents = ["review-one", "review-two"];
  const tui = await w.idleTui(agents.map((a) => startChild(a)));
  await w.answer("review-one", toParent("Halfway through."));
  const firstReq = await w.endEmpty(2);
  await w.answer("review-two", toParent("Tests are running."));
  await w.endEmpty(3);

  const expectedRows = ["Message from review-one", "Message from review-two"];
  const live = await rowsAfter(tui, STARTED, (rows) => messageRows(rows).length >= 2);
  expect(messageRows(live)).toEqual(expectedRows);
  expect(shownText(live, agents), "text shown for silent turns").toEqual([]);
  const [, first, second] = savedTurns(w.home);
  expectSilent(first!, "Halfway through.");
  expectSilent(second!, "Tests are running.");
  expect(frameOf(first!.inputs[0]!).next).toBe(PROGRESS_NEXT);
  expect(firstReq.fresh).toContain(PROGRESS_NEXT);

  expect(w.events("mail_posted").map((e) => [e.fields.mail, e.fields.delivery])).toEqual([["message", "waits"], ["message", "waits"]]);
  expectNoNudge(w, parseTrace(w.tracePath));
  for (const [n, turn] of [[2, first!], [3, second!]] as const) {
    const trace = mainTurnTrace(w, n);
    expect(trace[0]!.fields.prompt_bytes).toBe(String(Buffer.byteLength(turn.inputs[0]!)));
    // A single byte can be a separator between turns, which shows no text.
    const chunks = trace.filter((e) => e.event === "assistant_chunk_received" && Number(e.fields.chunk_bytes) > 1).map((e) => e.raw);
    expect(chunks, "assistant text fx sent to the screen").toEqual([]);
  }

  await w.answer("review-one", say("ONE_REPORT"));
  const third = await w.answer("main", say("ONE_SEEN"));
  await tui.waitForReplyAndTurnEnd("ONE_SEEN", WAIT);
  expect(third.body).toContain("Tests are running.");
  expect(laterReplyTexts(third)).toEqual([STARTED]);

  const history = (await savedSession(w.home, rootId(w))).history;
  expect(history.slice(1, 3).map((h) => [frameOf(h.user.text).message, h.assistant ?? ""])).toEqual([["Halfway through.", ""], ["Tests are running.", ""]]);
  const resumed = await w.resume();
  const after = await rowsAfter(resumed, STARTED, hasText("ONE_SEEN"));
  expect(messageRows(after)).toEqual(expectedRows);
  expect(after.map((r) => r.trim())).not.toContain(DONE);
}, DEV);

tuiTest(`${DEV_TAG}a second progress message that joins a progress turn leaves the turn silent`, async (w) => {
  const tui = await w.idleTui([startChild("lander"), startChild("scout")]);
  await w.answer("lander", toParent("Lander note."));
  const first = await w.next("main");
  await w.answer("scout", toParent("Scout note."));
  await expectJoined(w);
  first.reply(emptyStop());
  await w.endEmpty(2);
  expectSilent(savedTurns(w.home)[1]!, "Lander note.", "Scout note.");
  const rows = await rowsAfter(tui, STARTED, hasRow("scout"));
  expect(messageRows(rows)).toEqual(["Message from lander", "Message from scout"]);
  expect(shownText(rows, ["lander", "scout"])).toEqual([]);
}, DEV);

tuiTest(`${DEV_TAG}a progress message whose sender finishes with report never before main replies ends with Done.`, async (w) => {
  const tui = await w.idleTui([startChild("lander", "never")]);
  await w.answer("lander", toParent("Final note."));
  const pending = await w.next("main");
  await tui.waitForText("Message from lander", WAIT);
  expect(pending.fresh).toContain(PROGRESS_NEXT);
  await w.answer("lander", say("ALL_DONE_SILENTLY"));
  await w.until(
    "lander to finish with no report owed",
    () =>
      w.events("child_end").some((e) => e.fields.outcome === "completed" && e.fields.report === "false") &&
      w.events("processing_finished").length >= 2 &&
      w.events("host_quiet").some((e) => e.fields.owner === "main"),
  );
  await tui.waitForPane((p) => !/\d+ subagents? working/.test(p) && !p.includes("Waiting on"), WAIT);
  pending.reply(emptyStop());
  await w.committed(2);
  expectDone(savedTurns(w.home)[1]!, "Final note.");
  await rowsAfter(tui, STARTED, hasText(DONE));
}, DEV);

tuiTest("on a stable build, an empty reply to a progress message still ends with Done. and omits next", async (w) => {
  const tui = await w.idleTui([startChild("lander")]);
  await w.answer("lander", toParent("Halfway through."));
  const req = await w.endEmpty(2);
  const turn = savedTurns(w.home)[1]!;
  expectDone(turn, "Halfway through.");
  expect(frameOf(turn.inputs[0]!).next).toBeUndefined();
  expect(req.fresh).not.toContain(PROGRESS_NEXT);
  await rowsAfter(tui, STARTED, hasText(DONE));
}, !DEV);

for (const [name, host] of [["fx ask", askHost], ["ACP", acpHost]] as const) {
  anyTest(`${name}: an empty reply to a progress message ends with Done., and one to a question ends with Done.`, async (w) => {
    const finish = await host.start(w);
    await w.begin([startChild("lander")]);
    await w.answer("lander", toParent("Halfway through."));
    await w.endEmpty(2);
    await w.answer("lander", askQuestion());
    await w.endEmpty(3);
    await w.answer("lander", say("CHILD_REPORT"));
    const last = await w.answer("main", say("REPORT_SEEN"));
    const output = await finish();

    expectNoNudge(w, parseTrace(w.tracePath));
    const [, progress, question] = savedTurns(w.home);
    expectDone(question!, QUESTION);
    expectDone(progress!, "Halfway through.");
    expect(frameOf(progress!.inputs[0]!).next, `${name} must not emit next`).toBeUndefined();
    expect(laterReplyTexts(last)).toEqual([STARTED, DONE, DONE]);
    expect(output).toContain("REPORT_SEEN");
    expect(output.split(DONE).length - 1, "Done. replies in the output").toBe(2);
  });
}

// ---- Guards ----

tuiTest("the message row shows live and after resume, whatever reply ended its turn", async (w) => {
  const tui = await w.idleTui([startChild("lander")]);
  await w.answer("lander", toParent("Halfway through."));
  const request = await w.next("main");
  await tui.waitForText("Message from lander", WAIT);
  request.reply(emptyStop());
  await w.committed(2);
  await w.answer("lander", toParent("Second note."));
  await w.answer("main", say("NOTED_THE_SECOND"));
  const check = (rows: string[]) => {
    expect(messageRows(rows)).toEqual(["Message from lander", "Message from lander"]);
    expect(hasText("NOTED_THE_SECOND")(rows)).toBe(true);
  };
  check(await rowsAfter(tui, STARTED, hasText("NOTED_THE_SECOND")));
  check(await rowsAfter(await w.resume(), STARTED, hasText("NOTED_THE_SECOND")));
});

tuiTest("an empty reply with finish reason other in a progress turn is nudged, then recovers or fails", async (w) => {
  const tui = await w.idleTui([startChild("lander")]);
  await w.answer("lander", toParent("First note."));
  await w.answer("main", emptyOther());
  expect((await w.answer("main", say("RECOVERED_TEXT"))).fresh).toContain(NUDGE);
  const pane = await tui.waitForReplyAndTurnEnd("RECOVERED_TEXT", WAIT);
  expect(pane).toContain("Asking it to continue.");
  await w.committed(2);
  expect(savedTurns(w.home)[1]!.replies).toEqual(["RECOVERED_TEXT"]);

  await w.answer("lander", toParent("Second note."));
  await w.answer("main", emptyOther());
  expect((await w.answer("main", emptyOther())).fresh).toContain(NUDGE);
  await tui.waitForText("Continue with a follow-up", WAIT);
  expect(w.events("empty_reply_nudge")).toHaveLength(2);
  expect(w.events("empty_reply_failed").map((e) => e.fields.after_nudge)).toEqual(["true"]);
  await w.until("the failed turn's end", () => w.events("prompt_finish").filter((e) => !e.fields.subagent_id).length === 3);
  expect(savedTurns(w.home)[2]!.replies).not.toContain(DONE);
});

tuiTest("what the user types during a progress turn is answered as usual", async (w) => {
  const tui = await w.idleTui([startChild("lander")]);
  const steer = async (note: string, typed: string) => {
    await w.answer("lander", toParent(note));
    await w.next("main");
    // Typing stops the open request, so its reply is never sent.
    await tui.sendText(typed);
    const steered = await w.next("main");
    expect(steered.fresh).toContain(typed);
    expect(steered.body).toContain(note);
    return steered;
  };
  (await steer("First note.", "How is it going?")).reply(say("GOING_WELL"));
  await tui.waitForReplyAndTurnEnd("GOING_WELL", WAIT);
  await w.committed(2);
  const answered = savedTurns(w.home)[1]!;
  expect(answered.inputs).toContain("How is it going?");
  expect(answered.replies).toEqual(["GOING_WELL"]);

  (await steer("Second note.", "And now?")).reply(emptyStop());
  await w.committed(3);
  expectDone(savedTurns(w.home)[2]!, "And now?");
  await rowsAfter(tui, "And now?", hasText(DONE));
});

tuiTest("an empty reply after a final report, a question or a failure still ends with Done.", async (w) => {
  const tui = await w.idleTui(["lander", "scout", "probe"].map((a) => startChild(a)));
  await w.answer("lander", say("LANDER_REPORT"));
  await w.endEmpty(2);
  await w.answer("scout", askQuestion());
  await w.endEmpty(3);
  w.failChild("probe");
  await w.endEmpty(4);

  const [, report, question, failure] = savedTurns(w.home);
  expectDone(report!, "LANDER_REPORT");
  expect(report!.inputs[0]!.startsWith(REPORT)).toBe(true);
  expectDone(question!, QUESTION);
  expectDone(failure!, '"agent":"probe"');
  expect(frameOf(failure!.inputs[0]!).outcome).toBe("failed");
  const rows = await rowsAfter(tui, STARTED, (r) => r.some((l) => l.startsWith("● probe failed")));
  expect(rows.filter((r) => r.trim() === DONE)).toHaveLength(3);
});

tuiTest("a progress turn that a question joins ends an empty reply with Done.", async (w) => {
  await w.idleTui([startChild("lander"), startChild("scout")]);
  await w.answer("lander", toParent("Lander note."));
  const first = await w.next("main");
  await w.answer("scout", askQuestion());
  await expectJoined(w);
  first.reply(emptyStop());
  await w.endEmpty(2);
  const turn = savedTurns(w.home)[1]!;
  expect(frameOf(turn.inputs[0]!).message).toBe("Lander note.");
  expectDone(turn, QUESTION);
});

tuiTest("[dev-experiment:monitor] an empty reply to a monitor event shows and saves Done., as before", async (w) => {
  const monitor = w.monitor();
  const tui = await w.idleTui([monitor.call]);
  monitor.emit("MONITOR_LINE");
  expect((await w.endEmpty(2)).fresh).toContain("MONITOR_LINE");
  const rows = await rowsAfter(tui, STARTED, hasText(DONE));
  expect(messageRows(rows)).toEqual(["Message from ci"]);
  expect(shownText(rows, ["ci"])).toEqual([DONE]);
  const turn = savedTurns(w.home)[1]!;
  expect(turn.inputs[0]!.startsWith(MONITOR)).toBe(true);
  expect(turn.replies).toEqual([DONE]);
  expectNoNudge(w, parseTrace(w.tracePath));
}, DEV);

// ---- Random interleavings ----

type Kind = "progress" | "report" | "failure" | "user" | "monitor";
type Sent = { kind: Kind; mark: string };

function kindOf(input: string): Kind {
  if (input.startsWith(MESSAGE)) return "progress";
  if (input.startsWith(MONITOR)) return "monitor";
  if (input.startsWith(REPORT)) return frameOf(input).outcome === "failed" ? "failure" : "report";
  return "user";
}
const holds = (input: string, s: Sent) => kindOf(input) === s.kind && input.includes(s.mark);

/** Drives one seeded run in which main ends every reply empty, and returns the turns it made. */
async function randomRun(w: World, seed: number, log: string[]): Promise<Turn[]> {
  const rng = new SeededRng(seed);
  const monitor = w.monitor();
  const workers = ["alpha", "bravo", "charlie", "delta", "echo"];
  const tui = await w.idleTui([...workers.map((a) => startChild(a)), ...(DEV ? [monitor.call] : [])], 140);
  const replyRng = new SeededRng(seed + 1000);
  w.auto.set("main", async () => {
    await Bun.sleep(replyRng.int(0, 60));
    return emptyStop();
  });
  const finished = () => savedTurns(w.home).slice(1).filter((t) => t.committed);
  const delivered = (s: Sent) => finished().some((t) => t.inputs.some((i) => holds(i, s)));
  const settle = () => w.until("every input to be answered", () => sent.every(delivered));
  const sent: Sent[] = [];
  const pick = <T,>(items: T[]) => items[rng.int(0, items.length - 1)]!;

  const send = async (kind: Kind) => {
    const mark = `${kind}-mark-${sent.length}x`;
    const worker = pick(workers);
    const event: Sent = { kind, mark: kind === "failure" ? `"agent":"${worker}"` : mark };
    sent.push(event);
    log.push(`${event.kind} ${event.mark}`);
    if (kind === "progress") await w.answer(worker, toParent(mark));
    if (kind === "report") await w.answer(worker, say(mark));
    if (kind === "failure") w.failChild(worker);
    if (kind === "monitor") monitor.emit(mark);
    if (kind === "user") await tui.sendText(mark);
    if (kind === "report" || kind === "failure") workers.splice(workers.indexOf(worker), 1);
  };

  // One of each kind, and more progress messages, in an order the seed picks.
  // The first goes alone, so each run has a turn made of progress messages only.
  await send("progress");
  await settle();
  const plan: Kind[] = ["progress", "progress", "progress", "progress", "report", "report", "failure", "user", "user"];
  if (DEV) plan.push("monitor", "monitor");
  for (let i = plan.length - 1; i > 0; i--) {
    const j = rng.int(0, i);
    [plan[i], plan[j]] = [plan[j]!, plan[i]!];
  }
  for (const kind of plan) {
    const gap = pick(["now", "soon", "later", "idle"] as const);
    log.push(`gap ${gap}`);
    if (gap === "soon") await Bun.sleep(rng.int(2, 20));
    if (gap === "later") await Bun.sleep(rng.int(40, 100));
    if (gap === "idle") await settle();
    // Slow inputs wait for their own previous one, so fx does not merge them.
    const previous = sent[lastIndex(sent, (s) => s.kind === kind)];
    if (previous && (kind === "user" || kind === "monitor")) await w.until(`${previous.mark} to be answered`, () => delivered(previous));
    await send(kind);
  }
  await settle();

  const turns = finished();
  for (const s of sent) expect(turns.filter((t) => t.inputs.some((i) => holds(i, s))), `${s.kind} ${s.mark} answered once`).toHaveLength(1);
  const loud = turns.filter((t) => t.replies.includes(DONE)).length;
  const rows = await rowsAfter(tui, STARTED, (r) => (loud === 0 ? r.length > 0 : r.filter((l) => l.trim() === DONE).length >= loud));
  const shows = rows.filter((r) => r.trim() === DONE).length;
  expect(shows, "Done. rows on screen").toBe(loud);
  const history = (await savedSession(w.home, rootId(w))).history.slice(1);
  expect(history.map((h) => h.assistant?.trim() || undefined), "replies a resume would read").toEqual(turns.map((t) => t.replies.at(-1)));
  return turns;
}

test.skipIf(!DEV || !tmuxAvailable())(
  `${DEV_TAG}random interleaving: only turns made of progress messages alone end silently`,
  async () => {
    for (let seed = 2026; seed < 2046; seed++) {
      await inWorld(async (w) => {
        const log: string[] = [];
        try {
          const turns = await randomRun(w, seed, log);
          const describe = (t: Turn) => `${t.inputs.map(kindOf).join("+")} -> ${t.replies.join(", ") || "(silent)"}`;
          log.push(...turns.map(describe));
          const isPure = (t: Turn) => t.inputs.length > 0 && t.inputs.every((i) => kindOf(i) === "progress");
          expect(turns.some(isPure)).toBe(true);
          expect(turns.some((t) => !isPure(t))).toBe(true);
          expect({
            onlyProgressButText: turns.filter((t) => isPure(t) && t.replies.length > 0).map(describe),
            otherTurnWithoutDone: turns.filter((t) => !isPure(t) && t.replies.at(-1) !== DONE).map(describe),
          }).toEqual({ onlyProgressButText: [], otherTurnWithoutDone: [] });
        } catch (err) {
          const e = err instanceof Error ? err : new Error(String(err));
          e.message = `seed=${seed}\n${e.message}\nrun:\n${log.join("\n")}`;
          throw e;
        }
      });
    }
  },
  300_000,
);
