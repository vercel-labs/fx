// Drives the built `fx acp` through HeadlessClose.tla's ends in the middle
// of a turn.
//
// TLC checks the model first: under headless-close-acp.cfg every rule holds,
// and under the two current configs, fx before the change, the end of input
// breaks CloseResumes and a kill breaks KillCounts. The real run then holds
// the prompt's request at the fake gateway and ends `fx acp`:
//
// - the end of its input, SIGTERM, SIGHUP, and SIGINT close: the turn stays
//   open with its record marked clean (NoFalseCrash), and a prompt with
//   `continueRecovery` sends the request again (CloseResumes);
// - SIGKILL leaves the record of the send on the wire, so the next launch
//   counts the death (KillCounts);
// - an end of input while a SIGTERM close still runs waits, and the closer
//   ends fx by SIGTERM, with one close (OneEnd);
// - a resumed continuation whose commit fails after the close's mark is not
//   dropped, so the turn stays open (CloseResumes), and an MCP request to a
//   server on [::1] after the save holds before it connects
//   (NoStepAfterClose), the deep review of #4263's bugs 2 and 4.
//
//   bun test ./tests/tla/drivers/acp_eof/headless_close.test.ts
//
// Needs Java with tla2tools.jar and a built fx (FX_TLA_BIN or zig-out/bin/fx).
import { expect, test } from "bun:test";
import { spawn, type ChildProcess } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { TLA_ROOT, runTlc } from "../lib/tlc";
import { artifacts, binary, targetHelpers, targetModule, testEnvironment } from "../lib/context";

const { parseEndedJsonlLines } = await targetModule("saved-sessions.ts");

const TIMEOUT = 20_000;
const RESUMED_TEXT = "ACP_TURN_RESUMED";

function within<T>(event: Promise<T>, label: string, ms = TIMEOUT): Promise<T> {
  return Promise.race([
    event,
    new Promise<T>((_, reject) => setTimeout(() => reject(new Error(`timed out waiting for ${label}`)), ms)),
  ]);
}

type Acp = {
  proc: ChildProcess;
  send: (msg: object) => void;
  response: (id: number) => Promise<any>;
  exited: Promise<{ code: number | null; signal: string | null }>;
  stderr: () => string;
};

function startAcp(cwd: string, env: Record<string, string | undefined>): Acp {
  const proc = spawn(binary, ["acp"], { cwd, env: testEnvironment(env), stdio: ["pipe", "pipe", "pipe"] });
  let buf = "";
  let stderr = "";
  const answers = new Map<number, any>();
  const waiters = new Map<number, (msg: any) => void>();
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
  proc.stderr!.on("data", (chunk: Buffer) => (stderr += chunk.toString("utf8")));
  const exited = new Promise<{ code: number | null; signal: string | null }>((resolve) =>
    proc.on("exit", (code, signal) => resolve({ code, signal })),
  );
  return {
    proc,
    send: (msg) => proc.stdin!.write(`${JSON.stringify(msg)}\n`),
    response: (id) =>
      answers.has(id) ? Promise.resolve(answers.get(id)) : new Promise((resolve) => waiters.set(id, resolve)),
    exited,
    stderr: () => stderr,
  };
}

type Record = { phase: number; clean: boolean; deaths: number };

// The newest `recovery` piece in the log (`src/core/recovery/recovery.zig`
// encode): byte 1 is the phase (1 = sending), bit 0 of byte 2 is
// `clean_exit`, and byte 7 counts abrupt deaths.
function newestRecord(log: string): Record | null {
  let found: Record | null = null;
  for (const match of log.matchAll(/"record":(null|"([0-9a-f]{64})")/g)) {
    if (match[2] === undefined) {
      // A cleared record: the response that ends its request was saved.
      found = null;
      continue;
    }
    const bytes = Buffer.from(match[2], "hex");
    found = { phase: bytes[1], clean: (bytes[2] & 1) === 1, deaths: bytes[7] };
  }
  return found;
}

// The reason of the turn's `turn_interrupted` line, "completed", or null for
// a turn left open. fx handled the end of input or the signal and closed the
// log itself, so a torn or blank line is a bug.
function turnEnd(log: string): string | null {
  let end: string | null = null;
  for (const entry of parseEndedJsonlLines(log) as any[]) {
    if (entry.kind === "turn_started") end = null;
    if (entry.kind === "turn_interrupted") end = entry.reason;
    if (entry.kind === "turn_completed") end = "completed";
  }
  return end;
}

async function modelVerdicts() {
  const dir = join(artifacts, "headless-close-acp-tlc");
  const run = (name: string, cfg: string) =>
    runTlc(join(dir, name), "HeadlessClose", cfg, ["HeadlessClose.tla", cfg], join(TLA_ROOT, "recovery"));
  const design = await run("acp", "headless-close-acp.cfg");
  expect(design.exitCode).toBe(0);
  expect(design.violated).toBeNull();
  expect((await run("eof", "headless-close-acp-current-eof.cfg")).violated).toBe("CloseResumes");
  expect((await run("kill", "headless-close-acp-current-kill.cfg")).violated).toBe("KillCounts");
}

type Run = {
  root: string;
  home: string;
  workspace: string;
  env: Record<string, string | undefined>;
  prompt: string;
  requests: () => number;
  held: Promise<void>;
  stop: () => void;
};

async function startRun(name: string): Promise<Run> {
  const helpers = await targetHelpers();
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-tla-acp-close-${name}-`)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }));
  const prompt = `ACP task held at ${name}.`;
  let count = 0;
  let heldNow = () => {};
  const held = new Promise<void>((resolve) => (heldNow = resolve));
  const gateway = helpers.startDynamicFakeGateway(async (body: string) => {
    if (body.includes(prompt)) {
      count += 1;
      if (count === 1) {
        heldNow();
        return new Promise<Response>(() => {});
      }
      return helpers.fakeGatewayFinalText(RESUMED_TEXT);
    }
    return helpers.fakeGatewayFinalText("UNRELATED");
  });
  const env = {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-acp-close-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    NO_COLOR: "1",
  };
  return { root, home, workspace, env, prompt, requests: () => count, held, stop: () => gateway.stop() };
}

type How = "eof" | "SIGTERM" | "SIGHUP" | "SIGINT" | "SIGKILL";

// Starts a prompt whose request the gateway holds, ends `fx acp` by `how`,
// and returns how it ended and the session's log.
async function promptAndEnd(run: Run, how: How) {
  const saved = await targetModule("saved-sessions.ts");
  const acp = startAcp(run.workspace, run.env);
  acp.send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1 } });
  await within(acp.response(1), "initialize");
  acp.send({ jsonrpc: "2.0", id: 2, method: "session/new", params: { cwd: run.workspace, mcpServers: [] } });
  const created = await within(acp.response(2), "session/new");
  const sessionId: string = created.result.sessionId;
  acp.send({ jsonrpc: "2.0", id: 3, method: "session/prompt", params: { sessionId, prompt: [{ type: "text", text: run.prompt }] } });
  await within(run.held, "the prompt's held request");
  if (how === "eof") acp.proc.stdin!.end();
  else acp.proc.kill(how);
  const end = await within(acp.exited, `fx acp to end after ${how}`);
  const logPath = join(saved.sessionDir(run.home, sessionId), "log.jsonl");
  expect(existsSync(logPath)).toBe(true);
  const log = readFileSync(logPath, "utf8");
  mkdirSync(join(artifacts, "headless-close-acp"), { recursive: true });
  writeFileSync(join(artifacts, "headless-close-acp", `${how}.log.jsonl`), log);
  return { end, sessionId, log, stderr: acp.stderr() };
}

// Resolves once `ready()` is true. The product writes the files this waits
// for and gives no other sign, so it looks again every 10 ms.
function waitFor(ready: () => boolean): Promise<void> {
  return new Promise((resolve) => {
    const look = () => (ready() ? resolve() : setTimeout(look, 10));
    look();
  });
}

function readText(path: string): string {
  return existsSync(path) ? readFileSync(path, "utf8") : "";
}

// The next launch continues the stopped turn, and its request goes out again.
async function continueSendsAgain(run: Run, sessionId: string) {
  const acp = startAcp(run.workspace, run.env);
  try {
    acp.send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1 } });
    await within(acp.response(1), "initialize");
    acp.send({ jsonrpc: "2.0", id: 2, method: "session/load", params: { sessionId, cwd: run.workspace, mcpServers: [] } });
    expect((await within(acp.response(2), "session/load")).error).toBeUndefined();
    acp.send({ jsonrpc: "2.0", id: 3, method: "session/prompt", params: { sessionId, prompt: [], _meta: { fx: { continueRecovery: true } } } });
    const resumed = await within(acp.response(3), "the continued turn (CloseResumes)");
    expect({ rule: "CloseResumes", error: resumed.error ?? null }).toEqual({ rule: "CloseResumes", error: null });
    expect(resumed.result.stopReason).toBe("end_turn");
    expect(run.requests()).toBe(2);
    expect(acp.stderr()).toBe("");
  } finally {
    acp.proc.stdin!.end();
    await within(acp.exited, "the second fx acp to end");
  }
}

test("the model's ACP verdicts", async () => {
  await modelVerdicts();
}, TIMEOUT * 3);

for (const how of ["eof", "SIGTERM", "SIGHUP", "SIGINT"] as const) {
  test(`fx acp closes on ${how}: the turn stays open, clean, and continues`, async () => {
    const run = await startRun(how.toLowerCase());
    try {
      const { end, sessionId, log, stderr } = await promptAndEnd(run, how);
      if (how !== "eof") expect(end.signal).toBe(how);
      expect(stderr).not.toContain("panic");
      // CloseResumes: the turn stays open for the next launch.
      expect({ rule: "CloseResumes", end: turnEnd(log) }).toEqual({ rule: "CloseResumes", end: null });
      // CloseEnd under design_a: the record of the send on the wire is saved
      // and marked clean, so the close is not counted as a death (NoFalseCrash).
      expect({ step: "CloseEnd", record: newestRecord(log) }).toEqual({
        step: "CloseEnd",
        record: { phase: 1, clean: true, deaths: 0 },
      });
      await continueSendsAgain(run, sessionId);
    } finally {
      run.stop();
      rmSync(run.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 4);
}

test("a killed fx acp leaves the record of its send, so the next launch counts the death", async () => {
  const run = await startRun("sigkill");
  try {
    const { end, log } = await promptAndEnd(run, "SIGKILL");
    expect(end.signal).toBe("SIGKILL");
    // KillCounts: the record of the send on the wire, not marked clean.
    expect({ rule: "KillCounts", record: newestRecord(log) }).toEqual({
      rule: "KillCounts",
      record: { phase: 1, clean: false, deaths: 0 },
    });
  } finally {
    run.stop();
    rmSync(run.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

// NoStepAfterClose for a cancel that comes after the close's save: the
// client's session/cancel stops the request on the wire, and the turn's
// cancelled end holds where the session saves it, so the turn stays open,
// clean, and continues (CloseResumes).
test("a session/cancel after the close's save leaves the turn open, clean, and it continues", async () => {
  const run = await startRun("late-cancel");
  const held = join(run.root, "closer-held");
  const release = join(run.root, "closer-release");
  const trace = join(run.root, "trace.log");
  run.env.FX_TEST_CLOSER_FINISH_HELD = held;
  run.env.FX_TEST_CLOSER_FINISH_RELEASE = release;
  run.env.FX_TRACE_LOG = trace;
  try {
    const saved = await targetModule("saved-sessions.ts");
    const acp = startAcp(run.workspace, run.env);
    acp.send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1 } });
    await within(acp.response(1), "initialize");
    acp.send({ jsonrpc: "2.0", id: 2, method: "session/new", params: { cwd: run.workspace, mcpServers: [] } });
    const sessionId: string = (await within(acp.response(2), "session/new")).result.sessionId;
    acp.send({ jsonrpc: "2.0", id: 3, method: "session/prompt", params: { sessionId, prompt: [{ type: "text", text: run.prompt }] } });
    await within(run.held, "the prompt's held request");
    acp.proc.kill("SIGTERM");
    await within(waitFor(() => existsSync(held)), "the closer to hold after its save");
    const logPath = join(saved.sessionDir(run.home, sessionId), "log.jsonl");
    acp.send({ jsonrpc: "2.0", method: "session/cancel", params: { sessionId } });
    // The close was taken, so the reader drops the cancel at once
    // (`handleUserCancel`, LateCancelLoses): the turn never gets to end. A
    // cancel that reached the turn would end it, or hold at its end.
    const dropped = () => readText(trace).includes("event=cancel_dropped reason=close_taken");
    const holds = () => readText(trace).includes("event=close_hold step=turn_end");
    await within(waitFor(() => dropped() || holds() || turnEnd(readText(logPath)) !== null), "the cancel to be dropped, or the turn to end");
    // The same cancel as a request gets its answer at once: an error that
    // says fx is closing, never success for a cancel it did not take
    // (CancelKept, planted bug late_cancel_acked).
    acp.send({ jsonrpc: "2.0", id: 4, method: "session/cancel", params: { sessionId } });
    const answer = await within(acp.response(4), "the cancel request's answer");
    expect({ rule: "CancelKept", result: answer.result, code: answer.error?.code }).toEqual({ rule: "CancelKept", result: undefined, code: -32800 });
    const endAtHold = turnEnd(readText(logPath));
    writeFileSync(release, "");
    const end = await within(acp.exited, "fx acp to end once the closer goes on");
    const log = readText(logPath);
    expect({ rule: "CloseResumes", endAtHold, end: turnEnd(log) }).toEqual({ rule: "CloseResumes", endAtHold: null, end: null });
    expect({ rule: "LateCancelLoses", dropped: dropped(), endHeld: holds() }).toEqual({ rule: "LateCancelLoses", dropped: true, endHeld: false });
    expect(end).toEqual({ code: null, signal: "SIGTERM" });
    expect({ rule: "NoFalseCrash", record: newestRecord(log) }).toEqual({ rule: "NoFalseCrash", record: { phase: 1, clean: true, deaths: 0 } });
    expect(acp.stderr()).not.toContain("panic");
    delete run.env.FX_TEST_CLOSER_FINISH_HELD;
    delete run.env.FX_TEST_CLOSER_FINISH_RELEASE;
    await continueSendsAgain(run, sessionId);
  } finally {
    run.stop();
    rmSync(run.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test("an end of input while a SIGTERM close still runs waits, and fx ends by SIGTERM with one close", async () => {
  const run = await startRun("term-then-eof");
  // The closer holds after its save until the release file exists.
  const held = join(run.root, "closer-held");
  const release = join(run.root, "closer-release");
  const trace = join(run.root, "trace.log");
  run.env.FX_TEST_CLOSER_FINISH_HELD = held;
  run.env.FX_TEST_CLOSER_FINISH_RELEASE = release;
  run.env.FX_TRACE_LOG = trace;
  try {
    const acp = startAcp(run.workspace, run.env);
    acp.send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1 } });
    await within(acp.response(1), "initialize");
    acp.send({ jsonrpc: "2.0", id: 2, method: "session/new", params: { cwd: run.workspace, mcpServers: [] } });
    const created = await within(acp.response(2), "session/new");
    const sessionId: string = created.result.sessionId;
    acp.send({ jsonrpc: "2.0", id: 3, method: "session/prompt", params: { sessionId, prompt: [{ type: "text", text: run.prompt }] } });
    await within(run.held, "the prompt's held request");
    acp.proc.kill("SIGTERM");
    await within(waitFor(() => existsSync(held)), "the closer to hold after its save");
    acp.proc.stdin!.end();
    // The end of input either waits on the closer's claim or ends fx itself.
    const endedFirst = await within(
      Promise.race([waitFor(() => readText(trace).includes("event=close_claim_held")).then(() => null), acp.exited]),
      "the end of input to wait, or fx to end",
    );
    expect({ rule: "OneEnd", endedBeforeTheCloser: endedFirst }).toEqual({ rule: "OneEnd", endedBeforeTheCloser: null });
    writeFileSync(release, "");
    const end = await within(acp.exited, "fx acp to end once the closer goes on");
    expect({ rule: "OneEnd", end }).toEqual({ rule: "OneEnd", end: { code: null, signal: "SIGTERM" } });
    const lines = readText(trace);
    expect(lines.match(/event=closing signal=/g)?.length ?? 0).toBe(1);
    expect(lines).not.toContain("cause=end_of_input");
    expect(acp.stderr()).not.toContain("panic");
    const log = readFileSync(join((await targetModule("saved-sessions.ts")).sessionDir(run.home, sessionId), "log.jsonl"), "utf8");
    expect({ rule: "CloseResumes", end: turnEnd(log) }).toEqual({ rule: "CloseResumes", end: null });
    expect({ rule: "NoFalseCrash", record: newestRecord(log) }).toEqual({
      rule: "NoFalseCrash",
      record: { phase: 1, clean: true, deaths: 0 },
    });
  } finally {
    run.stop();
    rmSync(run.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

function logLines(path: string): string[] {
  return readText(path).split("\n").filter(Boolean);
}

// CloseResumes for a resumed continuation whose commit fails after the
// close's mark: the drop of the failed continuation is refused, as every
// end of a turn that did not complete is once the close marked the
// session, so the turn the close left open stays open.
test("a resumed continuation whose commit fails after the close's mark stays open", async () => {
  const helpers = await targetHelpers();
  const saved = await targetModule("saved-sessions.ts");
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-acp-close-failed-continuation-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }));
  const prompt = "ACP continuation whose commit fails after the close.";
  let count = 0;
  let firstSeen = () => {};
  const first = new Promise<void>((resolve) => (firstSeen = resolve));
  let secondSeen = () => {};
  const second = new Promise<void>((resolve) => (secondSeen = resolve));
  let answerSecond = () => {};
  const secondAnswered = new Promise<void>((resolve) => (answerSecond = resolve));
  const gateway = helpers.startDynamicFakeGateway(async (body: string) => {
    if (body.includes(helpers.TITLE_GENERATION_MARKER)) return helpers.fakeGatewayTitleDefault();
    if (!body.includes(prompt)) return helpers.fakeGatewayFinalText("UNRELATED");
    count += 1;
    if (count === 1) {
      firstSeen();
      return new Promise<Response>(() => {});
    }
    secondSeen();
    await secondAnswered;
    return helpers.fakeGatewayFinalText("Finished after the close, then the commit fails.");
  });
  const env: Record<string, string | undefined> = {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-acp-close-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    NO_COLOR: "1",
  };
  const held = join(root, "closer-held");
  const release = join(root, "closer-release");
  const trace = join(root, "trace.log");
  try {
    // The first launch closes in the middle of the turn, which stays open.
    const firstAcp = startAcp(workspace, env);
    firstAcp.send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1 } });
    await within(firstAcp.response(1), "initialize");
    firstAcp.send({ jsonrpc: "2.0", id: 2, method: "session/new", params: { cwd: workspace, mcpServers: [] } });
    const sessionId: string = (await within(firstAcp.response(2), "session/new")).result.sessionId;
    firstAcp.send({ jsonrpc: "2.0", id: 3, method: "session/prompt", params: { sessionId, prompt: [{ type: "text", text: prompt }] } });
    await within(first, "the first launch's held request");
    firstAcp.proc.kill("SIGTERM");
    await within(firstAcp.exited, "the first fx acp to close");
    const logPath = join(saved.sessionDir(home, sessionId), "log.jsonl");

    // The next launch continues the turn, and its commit fails.
    const acp = startAcp(workspace, {
      ...env,
      FX_TRACE_LOG: trace,
      FX_TEST_CLOSER_FINISH_HELD: held,
      FX_TEST_CLOSER_FINISH_RELEASE: release,
      FX_TEST_ACP_COMMIT_FAIL: "1",
    });
    acp.send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1 } });
    await within(acp.response(1), "initialize");
    acp.send({ jsonrpc: "2.0", id: 2, method: "session/load", params: { sessionId, cwd: workspace, mcpServers: [] } });
    await within(acp.response(2), "session/load");
    acp.send({ jsonrpc: "2.0", id: 3, method: "session/prompt", params: { sessionId, prompt: [], _meta: { fx: { continueRecovery: true } } } });
    await within(second, "the continued turn's request");
    acp.proc.kill("SIGTERM");
    await within(waitFor(() => existsSync(held)), "the closer to hold after its save and mark");
    const linesAtMark = logLines(logPath).length;
    // The reply arrives after the mark, and the commit fails: the failed
    // continuation's drop is refused, or, before the fix, it lands.
    answerSecond();
    const refused = () => readText(trace).includes("event=close_hold step=turn_end");
    await within(waitFor(() => refused() || readText(logPath).includes('"superseded"')), "the drop to be refused, or to land");
    const added = logLines(logPath).slice(linesAtMark);
    writeFileSync(release, "");
    const end = await within(acp.exited, "fx acp to end once the closer goes on");
    const ended = added.filter((line) => line.includes('"superseded"') || line.includes('"turn_interrupted"'));
    expect({ rule: "CloseResumes", ended }).toEqual({ rule: "CloseResumes", ended: [] });
    expect({ rule: "CloseResumes", end: turnEnd(readText(logPath)) }).toEqual({ rule: "CloseResumes", end: null });
    expect(refused()).toBe(true);
    expect(end).toEqual({ code: null, signal: "SIGTERM" });
    expect(acp.stderr()).not.toContain("panic");
  } finally {
    if (!existsSync(release)) writeFileSync(release, "");
    gateway.stop();
    rmSync(root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

// NoStepAfterClose for an MCP server on [::1]: once the close saved, the MCP
// client's next request holds at net_proxy.open, before any connection
// opens, so the server sees no new connection. Its first answer closes the
// connection, so that request needs a new one.
test("an MCP request to a server on [::1] after the close's save opens no connection", async () => {
  const helpers = await targetHelpers();
  let closed = false;
  let connectionsAfter = 0;
  let firstSeen = () => {};
  const first = new Promise<void>((resolve) => (firstSeen = resolve));
  let answerFirst = () => {};
  const firstAnswer = new Promise<void>((resolve) => (answerFirst = resolve));
  let connections = 0;
  const server = createServer((socket: Socket) => {
    if (closed) {
      connectionsAfter += 1;
      socket.destroy();
      return;
    }
    connections += 1;
    const own = connections;
    let request = "";
    socket.on("data", (chunk: Buffer) => {
      request += chunk.toString("utf8");
      if (own !== 1 || !request.includes("\r\n\r\n")) return;
      firstSeen();
      void firstAnswer.then(() => {
        const body = JSON.stringify({
          jsonrpc: "2.0",
          id: 1,
          result: { protocolVersion: "2025-11-25", capabilities: { tools: {} }, serverInfo: { name: "loopback", version: "1.0" } },
        });
        socket.end(
          "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nMCP-Session-Id: loopback-session\r\nConnection: close\r\n" +
            `Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`,
        );
      });
    });
  });
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "::1", () => resolve());
  });
  const port = (server.address() as { port: number }).port;
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-acp-close-mcp-loopback-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }));
  const held = join(root, "closer-held");
  const release = join(root, "closer-release");
  const trace = join(root, "trace.log");
  const gateway = helpers.startDynamicFakeGateway(async () => new Promise<Response>(() => {}));
  try {
    const acp = startAcp(workspace, {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-acp-close-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      NO_COLOR: "1",
      FX_TRACE_LOG: trace,
      FX_TEST_CLOSER_FINISH_HELD: held,
      FX_TEST_CLOSER_FINISH_RELEASE: release,
    });
    acp.send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1 } });
    await within(acp.response(1), "initialize");
    acp.send({
      jsonrpc: "2.0",
      id: 2,
      method: "session/new",
      params: { cwd: workspace, mcpServers: [{ type: "http", name: "loopback", url: `http://[::1]:${port}/mcp`, headers: [] }] },
    });
    const sessionId: string = (await within(acp.response(2), "session/new")).result.sessionId;
    acp.send({ jsonrpc: "2.0", id: 3, method: "session/prompt", params: { sessionId, prompt: [{ type: "text", text: "Hello with an MCP server." }] } });
    await within(first, "the MCP server's first request");
    acp.proc.kill("SIGTERM");
    await within(waitFor(() => existsSync(held)), "the closer to hold after its save");
    closed = true;
    const holds = () => readText(trace).match(/event=close_hold step=request/g)?.length ?? 0;
    const holdsBefore = holds();
    // The answer closes its connection, so the client's next request needs a
    // new one: it holds at the door, or, before the fix, it connects first.
    answerFirst();
    await within(waitFor(() => holds() > holdsBefore || connectionsAfter > 0), "the next MCP request to hold, or to connect");
    const connectedAfterClose = connectionsAfter;
    writeFileSync(release, "");
    const end = await within(acp.exited, "fx acp to end once the closer goes on");
    expect({ rule: "NoStepAfterClose", connectedAfterClose }).toEqual({ rule: "NoStepAfterClose", connectedAfterClose: 0 });
    expect(end).toEqual({ code: null, signal: "SIGTERM" });
    expect(acp.stderr()).not.toContain("panic");
  } finally {
    if (!existsSync(release)) writeFileSync(release, "");
    server.close();
    gateway.stop();
    rmSync(root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);
