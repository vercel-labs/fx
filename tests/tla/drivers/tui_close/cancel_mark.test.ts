// Drives the built interactive app through Resume.tla's cancel rules: the
// transcript says "Cancelled" only once the cancel's durable mark is synced,
// and a turn it said "Cancelled" for is never continued by a later start,
// whatever ended fx (D108).
//
// TLC checks the model first: resume.cfg keeps ShownCancelKept, and
// resume-mutation-shows-cancelled-at-esc.cfg, fx before this change, which
// said "Cancelled" at Esc, breaks it. The real runs hold the prompt's request
// at the fake gateway, press Esc twice, and hold the turn's own cancel end
// (`FX_TEST_CANCEL_END_HELD`), so fx sits between the cancel and the turn's
// end:
//
// - with the marker held back (`FX_TEST_CANCEL_MARK_DEFERRED`), the
//   transcript says "Cancelling…" and not "Cancelled"; a SIGTERM close then
//   writes the mark, and the next launch sends nothing;
// - with the marker free, "Cancelled" shows once the mark is synced
//   (`FX_TEST_CANCEL_MARK_SYNCED`), `kill -9` ends fx, and the next launch
//   ends the turn as cancelled and sends nothing.
//
// /quit is not a cancel: one more run streams part of the reply, types
// /quit, and checks that the log has no mark. It also checks design c's exit
// (tests/tla/tui_close/TuiClose.tla): fx ends within the exit's budget after
// `event=exit_begun` (ExitWithinBudget), and the turn is committed or marked
// closed, never left open (SessionResumable).
//
// A process counts as ended once it is a zombie: the parent that adopts it
// may never read its status.
//
//   bun test ./tests/tla/drivers/tui_close/cancel_mark.test.ts
//
// Needs tmux, Java with tla2tools.jar, and a built fx (FX_BIN or
// zig-out/bin/fx).
import { expect, test } from "bun:test";
import { execFileSync, spawn } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { processRuns } from "../../../e2e/tmux-helpers";
import { TLA_ROOT, runTlc } from "../lib/tlc";
import { artifacts, binary, shellQuote, targetHelpers, targetModule, testEnvironment } from "../lib/context";

const TIMEOUT = 30_000;
const CANCELLING = "Cancelling\u2026";

function canRun(): boolean {
  try {
    execFileSync("tmux", ["-V"], { stdio: "ignore" });
    return true;
  } catch {
    return false;
  }
}

function within<T>(event: Promise<T>, label: string, ms = TIMEOUT): Promise<T> {
  return Promise.race([
    event,
    new Promise<T>((_, reject) => setTimeout(() => reject(new Error(`timed out waiting for ${label}`)), ms)),
  ]);
}

// Resolves true once `ready()` is true, or false after `ms`. fx writes the
// files this waits for and gives no other sign, so it looks again every 10 ms.
function waitFor(ready: () => boolean, ms = TIMEOUT): Promise<boolean> {
  const deadline = Date.now() + ms;
  return new Promise((resolve) => {
    const look = () => (ready() ? resolve(true) : Date.now() > deadline ? resolve(false) : setTimeout(look, 10));
    look();
  });
}

// Whether a process still runs. A zombie has ended: its parent has not read
// its status yet, which a parent that adopts orphans may never do.
function alive(pid: number): boolean {
  try {
    process.kill(pid, 0);
  } catch {
    return false;
  }
  if (existsSync("/proc")) {
    try {
      return !/^State:\s+Z/m.test(readFileSync(`/proc/${pid}/status`, "utf8"));
    } catch {
      return false;
    }
  }
  // No /proc, as on macOS: ask ps, with a deadline. A ps that does not
  // answer says nothing about the process, so it throws.
  return processRuns(pid);
}

// Resolves with the time `pid` was first seen ended.
function processGone(pid: number): Promise<number> {
  return within(
    waitFor(() => !alive(pid)).then(() => Date.now()),
    "fx to exit",
  );
}

// closer.zig exit_budget_ms, and the time the scheduler may add.
const BUDGET_MS = 2000;
const MARGIN_MS = 500;

// The newest turn of a log: "committed" once its end is written, "marked"
// once a close marked it and no end came, "cancelled" for a cancel's mark
// with no end, else "open", or "none".
function lastTurn(log: string): string {
  let turn = "none";
  for (const line of log.split("\n")) {
    if (!line.trim()) continue;
    let entry: any;
    try {
      entry = JSON.parse(line);
    } catch {
      continue;
    }
    if (entry.kind === "turn_started") turn = "open";
    else if (entry.kind === "item" && entry.type === "turn_closing" && turn === "open") turn = "marked";
    else if (entry.kind === "turn_cancelling") turn = "cancelled";
    else if (entry.kind === "turn_committed" || entry.kind === "turn_interrupted") turn = "committed";
  }
  return turn;
}

type Run = {
  root: string;
  home: string;
  workspace: string;
  env: Record<string, string | undefined>;
  prompt: string;
  requests: () => number;
  held: Promise<void>;
  endHeld: string;
  marked: string;
  stop: () => void;
};

// With `firstPart`, the prompt's first request streams that part of the reply
// and then holds; without it, the request holds before any reply.
async function startRun(name: string, deferMark: boolean, firstPart?: string): Promise<Run> {
  const helpers = await targetHelpers();
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-tla-tui-cancel-${name}-`)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }));
  const prompt = `Task cancelled on the screen at ${name}.`;
  let count = 0;
  let heldNow = () => {};
  const held = new Promise<void>((resolve) => (heldNow = resolve));
  const gateway = helpers.startDynamicFakeGateway(async (body: string) => {
    if (!body.includes(prompt)) return helpers.fakeGatewayFinalText("UNRELATED");
    count += 1;
    if (count === 1) {
      heldNow();
      if (firstPart === undefined) return new Promise<Response>(() => {});
      const reply = helpers.heldFakeGatewayFinalText();
      reply.send(firstPart);
      return reply.response;
    }
    return helpers.fakeGatewayFinalText("CANCELLED_TURN_CONTINUED");
  });
  const endHeld = join(root, "cancel-end-held");
  const marked = join(root, "cancel-mark-synced");
  const env: Record<string, string | undefined> = {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-tui-cancel-mark-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    NO_COLOR: "1",
    // Never created: the turn holds before its own cancel end until fx ends.
    FX_TEST_CANCEL_END_HELD: endHeld,
    FX_TEST_CANCEL_END_RELEASE: join(root, "cancel-end-release"),
    FX_TEST_CANCEL_MARK_SYNCED: marked,
    FX_TEST_CANCEL_MARK_DEFERRED: deferMark ? "1" : undefined,
  };
  return { root, home, workspace, env, prompt, requests: () => count, held, endHeld, marked, stop: () => gateway.stop() };
}

async function startScreen(run: Run) {
  const helpers = await targetHelpers();
  const session = await helpers.TmuxSession.create({
    cmd: shellQuote(binary),
    cwd: run.workspace,
    env: run.env,
    stderrPath: join(run.root, "stderr.log"),
    width: 100,
    height: 32,
  });
  await session.waitForComposer(TIMEOUT);
  await session.sendText(run.prompt);
  await within(run.held, "the prompt's held request");
  await session.sendInterruptEscapePair();
  await within(waitFor(() => existsSync(run.endHeld)).then(() => undefined), "the turn to hold before its cancel end");
  return session;
}

async function logOf(run: Run): Promise<string> {
  const saved = await targetModule("saved-sessions.ts");
  return readFileSync(join(saved.sessionDir(run.home, saved.onlySessionId(run.home)), "log.jsonl"), "utf8");
}

async function kinds(run: Run): Promise<string[]> {
  const saved = await targetModule("saved-sessions.ts");
  return (saved.parseEndedJsonlLines(await logOf(run)) as any[]).map((entry) => entry.kind);
}

// The next launch opens the session and asks it to continue its stopped
// turn, as an editor does after a restart. A cancelled turn has nothing to
// continue, so no request goes out again.
async function nextLaunchSendsNothing(run: Run) {
  const saved = await targetModule("saved-sessions.ts");
  const id = saved.onlySessionId(run.home);
  const proc = spawn(binary, ["acp"], { cwd: run.workspace, env: testEnvironment(run.env), stdio: ["pipe", "pipe", "pipe"] });
  const answers = new Map<number, any>();
  const waiters = new Map<number, (msg: any) => void>();
  let buf = "";
  proc.stdout!.on("data", (chunk: Buffer) => {
    buf += chunk.toString("utf8");
    const lines = buf.split("\n");
    buf = lines.pop() ?? "";
    for (const line of lines) {
      if (!line.trim()) continue;
      const msg = JSON.parse(line);
      if (msg.id === undefined || msg.method !== undefined) continue;
      answers.set(msg.id, msg);
      waiters.get(msg.id)?.(msg);
    }
  });
  const send = (msg: object) => proc.stdin!.write(`${JSON.stringify(msg)}\n`);
  const response = (id: number) =>
    answers.has(id) ? Promise.resolve(answers.get(id)) : new Promise<any>((resolve) => waiters.set(id, resolve));
  const exited = new Promise<void>((resolve) => proc.on("exit", () => resolve()));
  try {
    send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1 } });
    await within(response(1), "initialize");
    send({ jsonrpc: "2.0", id: 2, method: "session/load", params: { sessionId: id, cwd: run.workspace, mcpServers: [] } });
    expect((await within(response(2), "session/load")).error).toBeUndefined();
    send({ jsonrpc: "2.0", id: 3, method: "session/prompt", params: { sessionId: id, prompt: [], _meta: { fx: { continueRecovery: true } } } });
    const answer = await within(response(3), "the next launch's answer");
    expect({ rule: "ShownCancelKept", requests: run.requests(), error: answer.error?.message ?? null }).toEqual({
      rule: "ShownCancelKept",
      requests: 1,
      error: "No interrupted turn to resume",
    });
  } finally {
    proc.stdin!.end();
    await within(exited, "the next fx acp to end");
  }
}

function keep(run: Run, name: string, log: string) {
  mkdirSync(join(artifacts, "tui-cancel-mark"), { recursive: true });
  writeFileSync(join(artifacts, "tui-cancel-mark", `${name}.log.jsonl`), log);
}

test("the model's shown-cancel verdicts", async () => {
  const dir = join(artifacts, "tui-cancel-mark-tlc");
  const run = (name: string, cfg: string) =>
    runTlc(join(dir, name), "Resume", cfg, ["Resume.tla", cfg], join(TLA_ROOT, "recovery"));
  const design = await run("design", "resume.cfg");
  expect({ exitCode: design.exitCode, violated: design.violated }).toEqual({ exitCode: 0, violated: null });
  expect((await run("at-esc", "resume-mutation-shows-cancelled-at-esc.cfg")).violated).toBe("ShownCancelKept");
  expect((await run("when-done", "resume-mutation-shows-cancelled-when-done.cfg")).violated).toBe("ShownCancelKept");
  expect((await run("when-end-unsaved", "resume-mutation-shows-cancelled-when-end-unsaved.cfg")).violated).toBe("ShownCancelKept");
}, TIMEOUT * 4);

test.skipIf(!canRun())("Esc says Cancelling… until the mark is saved, and a close then writes the mark, which no later start continues", async () => {
  const run = await startRun("deferred", true);
  let session: any = null;
  try {
    session = await startScreen(run);
    // The marker leaves the mark to the close, so the turn has no mark yet.
    await session.waitForText(CANCELLING, TIMEOUT);
    expect(await kinds(run)).not.toContain("turn_cancelling");
    // ShownCancelKept: nothing is saved yet, so the screen never says
    // "Cancelled". A mark that is never written gives no sign to wait for,
    // so the run looks at the screen for one second, many frames, and
    // "Cancelled" must not show in any of them.
    let pane = "";
    const lookUntil = Date.now() + 1_000;
    let cancelledShown = false;
    while (Date.now() < lookUntil && !cancelledShown) {
      pane = await session.capturePane();
      cancelledShown = pane.includes("Cancelled");
    }
    expect({ step: "EscAsk", cancelling: pane.includes(CANCELLING), cancelled: cancelledShown }).toEqual({
      step: "EscAsk",
      cancelling: true,
      cancelled: false,
    });
    const pid = session.processPid();
    process.kill(pid, "SIGTERM");
    await processGone(pid);
    await session.kill();
    session = null;
    const log = await logOf(run);
    keep(run, "deferred-close", log);
    expect({ rule: "CloseKeepsCancel", marked: (await kinds(run)).includes("turn_cancelling"), closing: log.includes('"type":"turn_closing"') }).toEqual({
      rule: "CloseKeepsCancel",
      marked: true,
      closing: false,
    });
    await nextLaunchSendsNothing(run);
    expect(readFileSync(join(run.root, "stderr.log"), "utf8")).toBe("");
  } finally {
    if (session) await session.kill();
    run.stop();
    rmSync(run.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

// /new closes the cancelled turn's session, whose close or end keeps the
// cancel; its "Cancelling…" line goes with its transcript, and the new
// session's screen never says "Cancelled" for it (ShownCancelKept).
test.skipIf(!canRun())("a /new after Esc never says Cancelled on the new session's screen, and the closed session keeps the cancel", async () => {
  const run = await startRun("new-session", true);
  let session: any = null;
  try {
    session = await startScreen(run);
    await session.waitForText(CANCELLING, TIMEOUT);
    const saved = await targetModule("saved-sessions.ts");
    const closedId = saved.onlySessionId(run.home);
    // The switch waits for the turn to stop; the release lets its held end go on.
    await session.sendText("/new");
    writeFileSync(join(run.root, "cancel-end-release"), "");
    // The new session's screen no longer has the closed one's line.
    let pane: string = await session.waitForPane((shown: string) => !shown.includes(CANCELLING), TIMEOUT);
    // Nothing on the new screen says "Cancelled", which gives no sign to
    // wait for, so the run looks at the screen for one second, many frames.
    let cancelledShown = false;
    const lookUntil = Date.now() + 1_000;
    while (Date.now() < lookUntil && !cancelledShown) {
      pane = await session.capturePane();
      cancelledShown = pane.includes("Cancelled");
    }
    expect({ step: "NewSession", cancelled: cancelledShown, pane: cancelledShown ? pane : "" }).toEqual({
      step: "NewSession",
      cancelled: false,
      pane: "",
    });
    const log = readFileSync(join(saved.sessionDir(run.home, closedId), "log.jsonl"), "utf8");
    keep(run, "new-session", log);
    const ends = (saved.parseEndedJsonlLines(log) as any[])
      .map((entry) => entry.kind)
      .filter((kind) => kind === "turn_cancelling" || kind === "turn_interrupted");
    expect({ rule: "CancelNeverResumes", kept: ends.length > 0 }).toEqual({ rule: "CancelNeverResumes", kept: true });
    expect(readFileSync(join(run.root, "stderr.log"), "utf8")).toBe("");
  } finally {
    if (session) await session.kill();
    run.stop();
    rmSync(run.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

// With the marker held back, only the turn's own end keeps the cancel:
// "Cancelled" shows once the loop saved it, never before (ShownCancelKept).
test.skipIf(!canRun())("with no mark, Esc says Cancelled once the turn's end is saved", async () => {
  const run = await startRun("end-saved", true);
  let session: any = null;
  try {
    session = await startScreen(run);
    await session.waitForText(CANCELLING, TIMEOUT);
    expect((await session.capturePane()).includes("Cancelled")).toBe(false);
    writeFileSync(join(run.root, "cancel-end-release"), "");
    await session.waitForText("Cancelled", TIMEOUT);
    const ends = (await kinds(run)).filter((kind) => kind === "turn_cancelling" || kind === "turn_interrupted");
    expect({ step: "EscEnd", ends }).toEqual({ step: "EscEnd", ends: ["turn_interrupted"] });
    expect(readFileSync(join(run.root, "stderr.log"), "utf8")).toBe("");
  } finally {
    if (session) await session.kill();
    run.stop();
    rmSync(run.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

// /quit is not the person's cancel of the turn, so it writes no mark
// (`tests/tla/session_manager/system-design.md` D108, "Not a cancel").
test.skipIf(!canRun())("/quit while a turn runs writes no cancel mark", async () => {
  // The app runs no input while its prompt is still pending, /quit included,
  // so the reply has begun when the person quits.
  const firstWords = "The quit turn's reply began.";
  const run = await startRun("quit", false, `${firstWords}\n\n`);
  // The quit's shutdown stops the turn's stream, and the turn's end must
  // not wait on the hold the cancel runs use.
  delete run.env.FX_TEST_CANCEL_END_HELD;
  delete run.env.FX_TEST_CANCEL_END_RELEASE;
  const trace = join(run.root, "trace.log");
  run.env.FX_TRACE_LOG = trace;
  // A ThreadSanitizer build sleeps atexit_sleep_ms (1000 by default) in its
  // _exit, which is not fx's exit; other builds ignore the name.
  run.env.TSAN_OPTIONS = `${process.env.TSAN_OPTIONS ?? ""} atexit_sleep_ms=0`.trim();
  let session: any = null;
  try {
    const helpers = await targetHelpers();
    session = await helpers.TmuxSession.create({
      cmd: shellQuote(binary),
      cwd: run.workspace,
      env: run.env,
      stderrPath: join(run.root, "stderr.log"),
      width: 100,
      height: 32,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText(run.prompt);
    await within(run.held, "the prompt's held request");
    await session.waitForText(firstWords, TIMEOUT);
    const pid = session.processPid();
    await session.sendText("/quit");
    const endedAt = await processGone(pid).catch(async (err: Error) => {
      throw new Error(`${err.message}\nLast pane:\n${await session.capturePane()}`);
    });
    await session.kill();
    session = null;
    const log = await logOf(run);
    keep(run, "quit", log);
    expect({ step: "ExitUser", marked: (await kinds(run)).includes("turn_cancelling") }).toEqual({ step: "ExitUser", marked: false });
    const begun = /^(\d+) \[app\] event=exit_begun/m.exec(existsSync(trace) ? readFileSync(trace, "utf8") : "");
    const elapsed = begun ? endedAt - Number(begun[1]) : null;
    expect({ rule: "ExitWithinBudget", begun: begun !== null, within: elapsed !== null && elapsed <= BUDGET_MS + MARGIN_MS }).toEqual({ rule: "ExitWithinBudget", begun: true, within: true });
    expect({ rule: "SessionResumable", committedOrMarked: ["committed", "marked"].includes(lastTurn(log)) }).toEqual({ rule: "SessionResumable", committedOrMarked: true });
    expect(readFileSync(join(run.root, "stderr.log"), "utf8")).toBe("");
  } finally {
    if (session) await session.kill();
    run.stop();
    rmSync(run.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test.skipIf(!canRun())("Esc says Cancelled once the mark is synced, and after a kill no later start continues the turn", async () => {
  const run = await startRun("kill", false);
  let session: any = null;
  try {
    session = await startScreen(run);
    expect(await within(waitFor(() => existsSync(run.marked)), "the cancel mark's sync")).toBe(true);
    // The turn's own end still holds, so only the synced mark lets the
    // screen say "Cancelled".
    await session.waitForText("Cancelled", TIMEOUT);
    expect(existsSync(run.endHeld)).toBe(true);
    const pid = session.processPid();
    process.kill(pid, "SIGKILL");
    await processGone(pid);
    await session.kill();
    session = null;
    const log = await logOf(run);
    keep(run, "kill-after-sync", log);
    expect({ step: "CancelMark", kinds: (await kinds(run)).filter((kind) => kind === "turn_cancelling" || kind === "turn_interrupted") }).toEqual({
      step: "CancelMark",
      kinds: ["turn_cancelling"],
    });
    await nextLaunchSendsNothing(run);
  } finally {
    if (session) await session.kill();
    run.stop();
    rmSync(run.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);
