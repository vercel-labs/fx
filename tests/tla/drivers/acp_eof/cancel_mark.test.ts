// Drives the built `fx acp` and `fx ask` through HeadlessClose.tla's cancel
// rules: a turn the person cancelled is never continued by a later start,
// whatever ends fx (D108).
//
// TLC checks the model first: under the design configs CancelKept,
// CloseKeepsCancel and NoCleanAfterCancel hold, and fx before the change
// (headless-close-cancel-today.cfg) breaks CloseKeepsCancel. The real runs
// hold the prompt's request at the fake gateway, cancel it, and hold the
// turn's own cancel end (`FX_TEST_CANCEL_END_HELD`), so fx sits between the
// cancel and the turn's end:
//
// - CancelKept: once the cancel mark is synced (`FX_TEST_CANCEL_MARK_SYNCED`),
//   `kill -9` ends fx, and the next launch ends the turn as cancelled and
//   sends nothing;
// - CloseKeepsCancel and NoCleanAfterCancel: with the marker held back
//   (`FX_TEST_CANCEL_MARK_DEFERRED`), a close (a signal, or the end of
//   `fx acp`'s input) writes the mark itself, no clean record and no
//   `turn_closing`, and the next launch sends nothing. Before that close,
//   with neither the mark nor the turn's end saved, fx has not said the turn
//   is cancelled (AckCancel).
//
//   bun test ./tests/tla/drivers/acp_eof/cancel_mark.test.ts
//
// Needs Java with tla2tools.jar and a built fx (FX_TLA_BIN or zig-out/bin/fx).
import { expect, test } from "bun:test";
import { spawn, type ChildProcess } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { TLA_ROOT, runTlc } from "../lib/tlc";
import { artifacts, binary, targetHelpers, targetModule, testEnvironment } from "../lib/context";

const saved = await targetModule("saved-sessions.ts");

const TIMEOUT = 20_000;
// How long a run looks for the cancel mark before it ends fx anyway: fx
// without the mark never writes it, and the next launch then shows why.
const MARK_WAIT_MS = 5_000;

function within<T>(event: Promise<T>, label: string, ms = TIMEOUT): Promise<T> {
  return Promise.race([
    event,
    new Promise<T>((_, reject) => setTimeout(() => reject(new Error(`timed out waiting for ${label}`)), ms)),
  ]);
}

// Resolves true once `ready()` is true, or false after `ms`. The product
// writes the files this waits for and gives no other sign, so it looks
// again every 10 ms.
function waitFor(ready: () => boolean, ms = TIMEOUT): Promise<boolean> {
  const deadline = Date.now() + ms;
  return new Promise((resolve) => {
    const look = () => (ready() ? resolve(true) : Date.now() > deadline ? resolve(false) : setTimeout(look, 10));
    look();
  });
}

type Proc = {
  proc: ChildProcess;
  send: (msg: object) => void;
  response: (id: number) => Promise<any>;
  answered: (id: number) => boolean;
  exited: Promise<{ code: number | null; signal: string | null }>;
  stderr: () => string;
  stdout: () => string;
};

function start(args: string[], cwd: string, env: Record<string, string | undefined>): Proc {
  const proc = spawn(binary, args, { cwd, env: testEnvironment(env), stdio: ["pipe", "pipe", "pipe"] });
  let buf = "";
  let stdout = "";
  let stderr = "";
  const answers = new Map<number, any>();
  const waiters = new Map<number, (msg: any) => void>();
  proc.stdout!.on("data", (chunk: Buffer) => {
    stdout += chunk.toString("utf8");
    if (args[0] !== "acp") return;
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
    answered: (id) => answers.has(id),
    exited,
    stderr: () => stderr,
    stdout: () => stdout,
  };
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

async function startRun(name: string, deferMark: boolean): Promise<Run> {
  const helpers = await targetHelpers();
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-tla-cancel-mark-${name}-`)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }));
  const prompt = `Task cancelled at ${name}.`;
  let count = 0;
  let heldNow = () => {};
  const held = new Promise<void>((resolve) => (heldNow = resolve));
  const gateway = helpers.startDynamicFakeGateway(async (body: string) => {
    if (!body.includes(prompt)) return helpers.fakeGatewayFinalText("UNRELATED");
    count += 1;
    if (count === 1) {
      heldNow();
      return new Promise<Response>(() => {});
    }
    return helpers.fakeGatewayFinalText("CANCELLED_TURN_CONTINUED");
  });
  const endHeld = join(root, "cancel-end-held");
  const marked = join(root, "cancel-mark-synced");
  const env: Record<string, string | undefined> = {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-cancel-mark-key",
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

type Host = "acp" | "ask";

// Starts the prompt on `host`, waits for its held request, and cancels it
// as the person does: `session/cancel`, or Ctrl+C for `fx ask`.
async function promptAndCancel(run: Run, host: Host) {
  if (host === "acp") {
    const acp = start(["acp"], run.workspace, run.env);
    acp.send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1 } });
    await within(acp.response(1), "initialize");
    acp.send({ jsonrpc: "2.0", id: 2, method: "session/new", params: { cwd: run.workspace, mcpServers: [] } });
    const sessionId: string = (await within(acp.response(2), "session/new")).result.sessionId;
    acp.send({ jsonrpc: "2.0", id: 3, method: "session/prompt", params: { sessionId, prompt: [{ type: "text", text: run.prompt }] } });
    await within(run.held, "the prompt's held request");
    acp.send({ jsonrpc: "2.0", method: "session/cancel", params: { sessionId } });
    return { fx: acp, sessionId };
  }
  const ask = start(["ask", run.prompt], run.workspace, run.env);
  await within(run.held, "the prompt's held request");
  ask.proc.kill("SIGINT");
  return { fx: ask, sessionId: "" };
}

function logOf(run: Run, sessionId: string): string {
  const id = sessionId || saved.onlySessionId(run.home);
  return readFileSync(join(saved.sessionDir(run.home, id), "log.jsonl"), "utf8");
}

function kinds(log: string): string[] {
  return (saved.parseEndedJsonlLines(log) as any[]).map((entry) => entry.kind);
}

// The reason of the newest turn's `turn_interrupted` line, or null.
function turnEnd(log: string): string | null {
  let end: string | null = null;
  for (const entry of saved.parseEndedJsonlLines(log) as any[]) {
    if (entry.kind === "turn_started") end = null;
    if (entry.kind === "turn_interrupted") end = entry.reason;
  }
  return end;
}

// The newest `recovery` piece's clean bit, or null for none
// (`src/core/recovery/recovery.zig` encode: bit 0 of byte 2).
function newestRecordClean(log: string): boolean | null {
  let clean: boolean | null = null;
  for (const match of log.matchAll(/"record":(null|"([0-9a-f]{64})")/g)) {
    clean = match[2] === undefined ? null : (Buffer.from(match[2], "hex")[2] & 1) === 1;
  }
  return clean;
}

// The next launch opens the session and asks it to continue its stopped
// turn, as an editor does after a restart. A cancelled turn has nothing to
// continue, so no request goes out again.
async function nextLaunchSendsNothing(run: Run, sessionId: string) {
  const id = sessionId || saved.onlySessionId(run.home);
  const acp = start(["acp"], run.workspace, run.env);
  try {
    acp.send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1 } });
    await within(acp.response(1), "initialize");
    acp.send({ jsonrpc: "2.0", id: 2, method: "session/load", params: { sessionId: id, cwd: run.workspace, mcpServers: [] } });
    expect((await within(acp.response(2), "session/load")).error).toBeUndefined();
    acp.send({ jsonrpc: "2.0", id: 3, method: "session/prompt", params: { sessionId: id, prompt: [], _meta: { fx: { continueRecovery: true } } } });
    const answer = await within(acp.response(3), "the next launch's answer");
    expect({ rule: "CancelKept", requests: run.requests(), error: answer.error?.message ?? null }).toEqual({
      rule: "CancelKept",
      requests: 1,
      error: "No interrupted turn to resume",
    });
  } finally {
    acp.proc.stdin!.end();
    await within(acp.exited, "the next fx acp to end");
  }
  expect({ rule: "CancelKept", end: turnEnd(logOf(run, sessionId)) }).toEqual({ rule: "CancelKept", end: "cancel" });
}

function keep(run: Run, name: string, sessionId: string) {
  mkdirSync(join(artifacts, "cancel-mark"), { recursive: true });
  writeFileSync(join(artifacts, "cancel-mark", `${name}.log.jsonl`), logOf(run, sessionId));
}

test("the model's cancel verdicts", async () => {
  const dir = join(artifacts, "cancel-mark-tlc");
  const run = (name: string, cfg: string) =>
    runTlc(join(dir, name), "HeadlessClose", cfg, ["HeadlessClose.tla", cfg], join(TLA_ROOT, "recovery"));
  for (const cfg of ["headless-close-acp.cfg", "headless-close-ask.cfg"]) {
    const design = await run(cfg, cfg);
    expect({ cfg, exitCode: design.exitCode, violated: design.violated }).toEqual({ cfg, exitCode: 0, violated: null });
  }
  expect((await run("today", "headless-close-cancel-today.cfg")).violated).toBe("CloseKeepsCancel");
  expect((await run("ignores", "headless-close-mutation-close-ignores-cancel.cfg")).violated).toBe("CloseKeepsCancel");
}, TIMEOUT * 6);

for (const host of ["acp", "ask"] as const) {
  test(`fx ${host}: a kill after the cancel mark is synced leaves a turn no later start continues`, async () => {
    const run = await startRun(`${host}-kill`, false);
    try {
      const { fx, sessionId } = await promptAndCancel(run, host);
      await within(waitFor(() => existsSync(run.endHeld)).then(() => undefined), "the turn to hold before its cancel end");
      const synced = await waitFor(() => existsSync(run.marked), MARK_WAIT_MS);
      fx.proc.kill("SIGKILL");
      expect((await within(fx.exited, `fx ${host} to end after SIGKILL`)).signal).toBe("SIGKILL");
      keep(run, `${host}-kill`, sessionId);
      // The kill came before the turn's own end.
      expect(turnEnd(logOf(run, sessionId))).toBeNull();
      await nextLaunchSendsNothing(run, sessionId);
      expect({ step: "MarkSync", synced, kinds: kinds(logOf(run, sessionId)).filter((kind) => kind === "turn_cancelling") }).toEqual({
        step: "MarkSync",
        synced: true,
        kinds: ["turn_cancelling"],
      });
    } finally {
      run.stop();
      rmSync(run.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 4);
}

const closes: [Host, "SIGTERM" | "SIGHUP" | "eof"][] = [
  ["acp", "SIGTERM"],
  ["acp", "SIGHUP"],
  ["acp", "eof"],
  ["ask", "SIGTERM"],
  ["ask", "SIGHUP"],
];

for (const [host, how] of closes) {
  test(`fx ${host}: a close by ${how} after the cancel and before its mark writes the mark and no clean record`, async () => {
    const run = await startRun(`${host}-${how.toLowerCase()}`, true);
    try {
      const { fx, sessionId } = await promptAndCancel(run, host);
      await within(waitFor(() => existsSync(run.endHeld)).then(() => undefined), "the turn to hold before its cancel end");
      // The marker leaves the mark to the close.
      expect(kinds(logOf(run, sessionId))).not.toContain("turn_cancelling");
      // AckCancel waits for a durable mark or end: with neither saved, fx has not
      // said the turn is cancelled, neither as `fx acp`'s prompt answer nor
      // in `fx ask`'s output.
      expect({ step: "AckCancel", acked: host === "acp" ? fx.answered(3) : /cancel/i.test(fx.stdout() + fx.stderr()) }).toEqual({
        step: "AckCancel",
        acked: false,
      });
      if (how === "eof") fx.proc.stdin!.end();
      else fx.proc.kill(how);
      const end = await within(fx.exited, `fx ${host} to end after ${how}`);
      if (how !== "eof") expect(end.signal).toBe(how);
      expect(fx.stderr()).not.toContain("panic");
      keep(run, `${host}-${how}`, sessionId);
      const log = logOf(run, sessionId);
      // CloseKeepsCancel: the close wrote the mark; NoCleanAfterCancel: and
      // neither a clean record nor its close mark.
      expect({ rule: "CloseKeepsCancel", marked: kinds(log).includes("turn_cancelling"), closing: log.includes('"type":"turn_closing"') }).toEqual({
        rule: "CloseKeepsCancel",
        marked: true,
        closing: false,
      });
      expect({ rule: "NoCleanAfterCancel", clean: newestRecordClean(log) === true }).toEqual({ rule: "NoCleanAfterCancel", clean: false });
      await nextLaunchSendsNothing(run, sessionId);
    } finally {
      run.stop();
      rmSync(run.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 4);
}
