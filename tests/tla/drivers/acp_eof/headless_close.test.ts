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
// - after a second kill of the continued request, the crash guard asks
//   before a third send, and `fx acp`, which cannot ask, ends the turn there
//   at once and says why (`tests/tla/recovery/Resume.tla`
//   NoWaitWithoutAsker, CrashLoopAsks).
//
//   bun test ./tests/tla/drivers/acp_eof/headless_close.test.ts
//
// Needs Java with tla2tools.jar and a built fx (FX_BIN or zig-out/bin/fx).
import { expect, test } from "bun:test";
import { spawn, type ChildProcess } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { TLA_ROOT, runTlc } from "../lib/tlc";
import { artifacts, binary, targetHelpers, targetModule, testEnvironment } from "../lib/context";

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
// a turn left open.
function turnEnd(log: string): string | null {
  let end: string | null = null;
  for (const line of log.split("\n")) {
    if (!line) continue;
    const entry = JSON.parse(line);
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

// The gateway holds the prompt's first `holds` requests and answers the next.
async function startRun(name: string, holds = 1): Promise<Run> {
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
      if (count <= holds) {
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

test("a request that killed fx acp twice is not sent a third time: continuing ends the turn and says why", async () => {
  const run = await startRun("crash-loop", 2);
  try {
    const { sessionId } = await promptAndEnd(run, "SIGKILL");
    // The second launch continues the request, which kills fx again.
    const second = startAcp(run.workspace, run.env);
    second.send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1 } });
    await within(second.response(1), "initialize");
    second.send({ jsonrpc: "2.0", id: 2, method: "session/load", params: { sessionId, cwd: run.workspace, mcpServers: [] } });
    await within(second.response(2), "session/load");
    second.send({ jsonrpc: "2.0", id: 3, method: "session/prompt", params: { sessionId, prompt: [], _meta: { fx: { continueRecovery: true } } } });
    const deadline = Date.now() + TIMEOUT;
    while (run.requests() < 2 && Date.now() < deadline) await Bun.sleep(10);
    expect(run.requests()).toBe(2);
    second.proc.kill("SIGKILL");
    await within(second.exited, "the second fx acp to die");
    const log = readFileSync(join((await targetModule("saved-sessions.ts")).sessionDir(run.home, sessionId), "log.jsonl"), "utf8");
    expect({ rule: "KillCounts", record: newestRecord(log) }).toEqual({
      rule: "KillCounts",
      record: { phase: 1, clean: false, deaths: 1 },
    });

    // The third launch: the crash guard asks, nobody can answer over ACP,
    // so the prompt ends at once with no third send.
    const third = startAcp(run.workspace, run.env);
    const updates: string[] = [];
    third.proc.stdout!.on("data", (chunk: Buffer) => updates.push(chunk.toString("utf8")));
    try {
      third.send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1 } });
      await within(third.response(1), "initialize");
      third.send({ jsonrpc: "2.0", id: 2, method: "session/load", params: { sessionId, cwd: run.workspace, mcpServers: [] } });
      await within(third.response(2), "session/load");
      third.send({ jsonrpc: "2.0", id: 3, method: "session/prompt", params: { sessionId, prompt: [], _meta: { fx: { continueRecovery: true } } } });
      const ended = await within(third.response(3), "the continued turn to end without an answer (NoWaitWithoutAsker)");
      expect({ rule: "NoWaitWithoutAsker", error: ended.error ?? null, stop: ended.result?.stopReason }).toEqual({
        rule: "NoWaitWithoutAsker",
        error: null,
        stop: "end_turn",
      });
      expect({ rule: "CrashLoopAsks", requests: run.requests() }).toEqual({ rule: "CrashLoopAsks", requests: 2 });
      const said = updates.join("");
      expect(said).toContain('"need":"crash_loop"');
      expect(said).toContain("This request crashed fx twice, so fx did not send it again.");
      expect(third.stderr()).toBe("");
      // The turn ended as Esc ends it, so nothing continues it again.
      third.send({ jsonrpc: "2.0", id: 4, method: "session/prompt", params: { sessionId, prompt: [], _meta: { fx: { continueRecovery: true } } } });
      const again = await within(third.response(4), "a second continue");
      expect(again.error?.message).toBe("No interrupted turn to resume");
      expect(run.requests()).toBe(2);
    } finally {
      third.proc.stdin!.end();
      await within(third.exited, "the third fx acp to end");
    }
  } finally {
    run.stop();
    rmSync(run.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);
