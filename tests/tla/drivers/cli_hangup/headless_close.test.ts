// Drives the built `fx ask` through HeadlessClose.tla's ends in the middle
// of a turn.
//
// TLC checks the model first: under headless-close-ask.cfg every rule holds,
// and under the two current configs, fx before the change, SIGTERM breaks
// CloseResumes and SIGHUP breaks NoFalseCrash. The real run then holds
// `fx ask`'s request at the fake gateway and ends fx with each signal:
//
// - SIGTERM and SIGHUP close: the turn stays open with its record marked
//   clean (NoFalseCrash), and `fx --resume` sends the request again on its
//   own (CloseResumes);
// - SIGINT cancels: the turn is ended `cancel` (InterruptCancels).
//
// Two more runs close while the request is on the wire and answer it after
// the save: no request of any kind, the safety review's included, reaches
// the server, and no hook runs, until the closer ends fx (NoStepAfterClose).
//
//   bun test ./tests/tla/drivers/cli_hangup/headless_close.test.ts
//
// Needs tmux, Java with tla2tools.jar, and a built fx (FX_TLA_BIN or
// zig-out/bin/fx).
import { expect, test } from "bun:test";
import { execFileSync, spawn } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { endPending, untilStopped } from "../../../e2e/fixtures/held-replies";
import { TLA_ROOT, runTlc } from "../lib/tlc";
import { artifacts, binary, shellQuote, targetHelpers, targetModule, testEnvironment } from "../lib/context";

const { parseEndedJsonlLines } = await targetModule("saved-sessions.ts");

const TIMEOUT = 30_000;
const RESUMED_TEXT = "ASK_TURN_RESUMED";

function tmuxAvailable(): boolean {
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

function sessionWithPrompt(saved: any, home: string, prompt: string): string | null {
  if (!existsSync(saved.storeRoot(home))) return null;
  for (const id of saved.savedSessionIds(home)) {
    const text = readFileSync(join(saved.sessionDir(home, id), "log.jsonl"), "utf8");
    if (text.includes(prompt)) return id;
  }
  return null;
}

type Record = { phase: number; clean: boolean; deaths: number };

// The newest `recovery` piece in the log: `{"record":"<64 hex>"}`, whose
// byte 1 is the phase (1 = sending), bit 0 of byte 2 is `clean_exit`, and
// byte 7 counts abrupt deaths (`src/core/recovery/recovery.zig` encode), or
// null once a saved response cleared it.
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

// How the log ended its turn: the reason of its `turn_interrupted` line,
// "completed" for `turn_completed`, or null for a turn left open. fx handled
// the signal and closed the log itself, so a torn last line is a bug.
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
  const dir = join(artifacts, "headless-close-tlc");
  const files = (cfg: string) => ["HeadlessClose.tla", cfg];
  const design = await runTlc(join(dir, "ask"), "HeadlessClose", "headless-close-ask.cfg", files("headless-close-ask.cfg"), join(TLA_ROOT, "recovery"));
  expect(design.exitCode).toBe(0);
  expect(design.violated).toBeNull();
  const term = await runTlc(join(dir, "term"), "HeadlessClose", "headless-close-ask-current-term.cfg", files("headless-close-ask-current-term.cfg"), join(TLA_ROOT, "recovery"));
  expect(term.violated).toBe("CloseResumes");
  const hup = await runTlc(join(dir, "hup"), "HeadlessClose", "headless-close-ask-current-hup.cfg", files("headless-close-ask-current-hup.cfg"), join(TLA_ROOT, "recovery"));
  expect(hup.violated).toBe("NoFalseCrash");
}

type Run = {
  root: string;
  home: string;
  workspace: string;
  env: Record<string, string | undefined>;
  prompt: string;
  requests: () => number;
  held: Promise<void>;
  resumed: Promise<void>;
  stop: () => void;
};

async function startRun(name: string): Promise<Run> {
  const helpers = await targetHelpers();
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-tla-headless-${name}-`)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }));
  const prompt = `Headless ask task held at ${name}.`;
  let count = 0;
  let heldNow = () => {};
  const held = new Promise<void>((resolve) => (heldNow = resolve));
  let resumedNow = () => {};
  const resumed = new Promise<void>((resolve) => (resumedNow = resolve));
  const gateway = helpers.startDynamicFakeGateway(async (body: string) => {
    if (body.includes(prompt)) {
      count += 1;
      if (count === 1) {
        heldNow();
        return new Promise<Response>(() => {});
      }
      resumedNow();
      return helpers.fakeGatewayFinalText(RESUMED_TEXT);
    }
    return helpers.fakeGatewayFinalText("UNRELATED");
  });
  const env = {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-headless-close-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    NO_COLOR: "1",
    FX_TRACE_LOG: join(root, "trace.log"),
  };
  return {
    root,
    home,
    workspace,
    env,
    prompt,
    requests: () => count,
    held,
    resumed,
    stop: () => gateway.stop(),
  };
}

// Starts `fx ask` with its request held, sends `signal`, and returns how fx
// ended and the saved session's log.
async function askAndSignal(run: Run, signal: NodeJS.Signals) {
  const saved = await targetModule("saved-sessions.ts");
  const child = spawn(binary, ["ask", run.prompt], {
    cwd: run.workspace,
    env: testEnvironment(run.env),
    stdio: ["ignore", "pipe", "pipe"],
  });
  let stderr = "";
  child.stderr!.on("data", (chunk: Buffer) => (stderr += chunk.toString("utf8")));
  const exited = new Promise<{ code: number | null; signal: string | null }>((resolve) =>
    child.on("exit", (code, sig) => resolve({ code, signal: sig })),
  );
  await within(run.held, "fx ask's held request");
  child.kill(signal);
  const end = await within(exited, `fx ask to end after ${signal}`);
  const id = sessionWithPrompt(saved, run.home, run.prompt);
  expect(id).not.toBeNull();
  const log = readFileSync(join(saved.sessionDir(run.home, id!), "log.jsonl"), "utf8");
  mkdirSync(join(artifacts, "headless-close"), { recursive: true });
  writeFileSync(join(artifacts, "headless-close", `${signal}.log.jsonl`), log);
  return { end, id: id!, log, stderr };
}

async function resumeSendsAgain(run: Run, id: string) {
  const helpers = await targetHelpers();
  const session = await helpers.TmuxSession.create({
    cmd: `${shellQuote(binary)} --resume ${shellQuote(id)}`,
    cwd: run.workspace,
    env: run.env,
    stderrPath: join(run.root, "resumed-stderr.log"),
    width: 100,
    height: 32,
  });
  try {
    await session.waitForComposer(TIMEOUT);
    await within(run.resumed, "the request to go out again (CloseResumes)");
    await session.waitForText(RESUMED_TEXT, TIMEOUT);
    expect(run.requests()).toBe(2);
    expect(readFileSync(join(run.root, "resumed-stderr.log"), "utf8")).toBe("");
  } finally {
    await session.kill();
  }
}

for (const signal of ["SIGTERM", "SIGHUP"] as const) {
  test.skipIf(!tmuxAvailable())(`fx ask closes on ${signal}: the turn stays open, clean, and resumes`, async () => {
    await modelVerdicts();
    const run = await startRun(signal.toLowerCase());
    try {
      const { end, id, log, stderr } = await askAndSignal(run, signal);
      expect(end.signal).toBe(signal);
      expect(stderr).not.toContain("panic");
      // CloseResumes: the turn stays open for the next launch.
      expect({ rule: "CloseResumes", end: turnEnd(log) }).toEqual({ rule: "CloseResumes", end: null });
      // NoFalseCrash: the record of the send on the wire is marked clean.
      const record = newestRecord(log);
      expect(record).not.toBeNull();
      expect({ rule: "NoFalseCrash", ...record! }).toEqual({ rule: "NoFalseCrash", phase: 1, clean: true, deaths: 0 });
      await resumeSendsAgain(run, id);
    } finally {
      run.stop();
      rmSync(run.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 4);
}

function lines(path: string): string[] {
  return existsSync(path) ? readFileSync(path, "utf8").split("\n").filter(Boolean) : [];
}

// Resolves true once `ready()` is true, or false after `ms`. fx writes the
// trace and marker files this waits for and gives no other sign, so it looks
// again every 10 ms.
async function eventually(ready: () => boolean, ms: number): Promise<boolean> {
  const start = Date.now();
  while (!ready()) {
    if (Date.now() - start >= ms) return false;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  return true;
}

// NoStepAfterClose for the steps beside the turn's own sends. The close
// saves while the first request is on the wire; its reply, a shell call that
// auto mode reviews, arrives after the save. Without hooks the turn's next
// step is the safety review's request; with hooks it is the PreToolUse hook
// before the reply's tools. Each must hold, so no request reaches the server
// and no hook runs after the save, until the closer ends fx by the signal.
for (const hooked of [false, true]) {
  const name = hooked ? "hooks" : "review";
  test(`fx ask sends no model request and runs no hook once its close saved (${name})`, async () => {
    const helpers = await targetHelpers();
    const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-tla-headless-after-close-${name}-`)));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace);
    const settings: object = { sandbox: "none", permission_mode: "auto", permission: {}, ...(hooked ? { experimental: { hooks: true } } : {}) };
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify(settings));
    const hookLog = join(root, "hooks.log");
    const env = {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-headless-after-close-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      NO_COLOR: "1",
    };
    if (hooked) {
      const hook = (event: string) => ({ command: "/bin/sh", args: ["-c", `echo ${event} >> ${shellQuote(hookLog)}`] });
      mkdirSync(join(workspace, ".fx"));
      writeFileSync(
        join(workspace, ".fx", "hooks.json"),
        JSON.stringify({
          hooks: {
            UserPromptSubmit: [{ id: "prompt", ...hook("UserPromptSubmit") }],
            PreToolUse: [{ id: "pre", tool: "shell", ...hook("PreToolUse") }],
          },
        }),
      );
      execFileSync(binary, ["hook", "trust"], { cwd: workspace, env: testEnvironment(env), stdio: "ignore" });
    }
    const held = join(root, "closer-held");
    const release = join(root, "closer-release");
    const trace = join(root, "trace.log");
    const prompt = `Clean up the scratch folder (${name}).`;
    const target = join(root, "scratch");
    mkdirSync(target);
    // Every request the server gets once the close saved, of any kind.
    const afterClose: string[] = [];
    let closed = false;
    let seeFirst = () => {};
    const firstSeen = new Promise<void>((resolve) => (seeFirst = resolve));
    let answerFirst = () => {};
    const firstAnswered = new Promise<void>((resolve) => (answerFirst = resolve));
    let turnRequests = 0;
    // The replies still out; the stop below ends them, so a held reply never stays parked.
    const pending = new Set<() => void>();
    const server = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      idleTimeout: 0,
      fetch: (req) => untilStopped(pending, (async () => {
        const body = req.method === "POST" ? await req.text() : "";
        const kind = body.includes("\"permission_decision\"")
          ? "review"
          : body.includes(helpers.TITLE_GENERATION_MARKER)
            ? "title"
            : `${req.method} ${new URL(req.url).pathname}`;
        if (closed) afterClose.push(kind);
        if (new URL(req.url).pathname === "/coding-agent/v1/models") {
          return Response.json({ data: [{ id: helpers.FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
        }
        if (kind === "review") return helpers.fakeGatewayPermissionDecision("clear");
        if (kind === "title") return helpers.fakeGatewayTitleDefault();
        if (req.method === "POST" && body.includes(prompt)) {
          turnRequests += 1;
          if (turnRequests === 1) {
            seeFirst();
            await firstAnswered;
            return helpers.fakeShellRun("call_after_close", `rm -rf ${shellQuote(target)}`);
          }
          return helpers.fakeGatewayFinalText("MUST_NOT_SEND");
        }
        if (req.method === "POST") return helpers.fakeGatewayFinalText("UNRELATED");
        return new Response("not found", { status: 404 });
      })(), "server stopped"),
    });
    const baseUrl = `http://127.0.0.1:${server.port}`;
    try {
      const child = spawn(binary, ["ask", "--permission-mode", "auto", prompt], {
        cwd: workspace,
        env: testEnvironment({
          ...env,
          FX_GATEWAY_BASE_URL: baseUrl,
          FX_GATEWAY_CHAT_URL: `${baseUrl}/v4/ai/language-model`,
          FX_TRACE_LOG: trace,
          FX_TEST_CLOSER_FINISH_HELD: held,
          FX_TEST_CLOSER_FINISH_RELEASE: release,
        }),
        stdio: ["ignore", "pipe", "pipe"],
      });
      let stderr = "";
      child.stderr!.on("data", (chunk: Buffer) => (stderr += chunk.toString("utf8")));
      const exited = new Promise<{ code: number | null; signal: string | null }>((resolve) =>
        child.on("exit", (code, sig) => resolve({ code, signal: sig })),
      );
      await within(firstSeen, "fx ask's first request");
      child.kill("SIGTERM");
      await within(eventually(() => existsSync(held), TIMEOUT), "the closer's save");
      closed = true;
      const hooksAtClose = lines(hookLog);
      if (hooked) expect(hooksAtClose).toEqual(["UserPromptSubmit"]);
      answerFirst();
      // Waits until the turn holds at its next step, or a step got past the
      // hold: a request reached the server or a hook ran.
      const holds = () => lines(trace).some((line) => line.includes("event=close_hold"));
      await eventually(() => holds() || afterClose.length > 0 || lines(hookLog).length > hooksAtClose.length, 10_000);
      const stepped = { requests: [...afterClose], hooks: lines(hookLog).slice(hooksAtClose.length) };
      writeFileSync(release, "");
      const end = await within(exited, "the closer to end fx");
      mkdirSync(join(artifacts, "headless-close"), { recursive: true });
      writeFileSync(join(artifacts, "headless-close", `after-close-${name}.trace.log`), lines(trace).join("\n"));
      expect({ rule: "NoStepAfterClose", ...stepped }).toEqual({ rule: "NoStepAfterClose", requests: [], hooks: [] });
      expect(holds()).toBe(true);
      expect(end.signal).toBe("SIGTERM");
      expect(stderr).not.toContain("panic");
      // The reviewed shell call never ran.
      expect(existsSync(target)).toBe(true);
    } finally {
      server.stop(true);
      endPending(pending);
      rmSync(root, { recursive: true, force: true });
    }
  }, TIMEOUT * 3);
}

function straceAvailable(): boolean {
  if (process.platform !== "linux") return false;
  try {
    execFileSync("strace", ["-V"], { stdio: "ignore" });
    return true;
  } catch {
    return false;
  }
}

// NoStepAfterClose for a running tool's own requests. web_fetch resolves and
// connects past net_proxy.open, so it can pin the addresses it checked. The
// close saves while the fetch waits at its lookup, and the lookup goes on
// only after the save: it must hold, and on Linux strace shows that no
// query or connection leaves fx after the save.
test("fx ask sends no web_fetch lookup or connect once its close saved", async () => {
  const helpers = await targetHelpers();
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-headless-fetch-after-close-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission_mode: "full-access", permission: {} }));
  const prompt = "Fetch a page across the close.";
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    idleTimeout: 0,
    async fetch(req) {
      const body = req.method === "POST" ? await req.text() : "";
      if (new URL(req.url).pathname === "/coding-agent/v1/models") {
        return Response.json({ data: [{ id: helpers.FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
      }
      if (body.includes(helpers.TITLE_GENERATION_MARKER)) return helpers.fakeGatewayTitleDefault();
      if (req.method === "POST" && body.includes(prompt) && !body.includes("call_fetch_after_close")) {
        return helpers.fakeGatewayToolCall("call_fetch_after_close", "web_fetch", { url: "https://example.com/" });
      }
      return helpers.fakeGatewayFinalText("MUST_NOT_SEND");
    },
  });
  const baseUrl = `http://127.0.0.1:${server.port}`;
  const held = join(root, "closer-held");
  const release = join(root, "closer-release");
  const dnsReady = join(root, "dns-ready");
  const dnsRelease = join(root, "dns-release");
  const trace = join(root, "trace.log");
  const straceLog = join(root, "strace.log");
  const useStrace = straceAvailable();
  const args = ["ask", "--permission-mode", "full-access", prompt];
  const child = spawn(
    useStrace ? "strace" : binary,
    useStrace ? ["-f", "-ttt", "-e", "trace=connect,sendto,sendmsg", "-o", straceLog, binary, ...args] : args,
    {
      cwd: workspace,
      env: testEnvironment({
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-headless-fetch-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: baseUrl,
        FX_GATEWAY_CHAT_URL: `${baseUrl}/v4/ai/language-model`,
        FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        NO_COLOR: "1",
        FX_TRACE_LOG: trace,
        FX_TEST_CLOSER_FINISH_HELD: held,
        FX_TEST_CLOSER_FINISH_RELEASE: release,
        FX_TEST_WEB_FETCH_DNS_READY: dnsReady,
        FX_TEST_WEB_FETCH_DNS_RELEASE: dnsRelease,
      }),
      stdio: ["ignore", "pipe", "pipe"],
    },
  );
  let stderr = "";
  child.stderr!.on("data", (chunk: Buffer) => (stderr += chunk.toString("utf8")));
  const exited = new Promise<{ code: number | null; signal: string | null }>((resolve) =>
    child.on("exit", (code, sig) => resolve({ code, signal: sig })),
  );
  try {
    await within(eventually(() => existsSync(dnsReady), TIMEOUT), "web_fetch at its lookup");
    // Under strace, fx is strace's only child.
    const fxPid = useStrace ? Number(execFileSync("pgrep", ["-P", String(child.pid)], { timeout: 10_000 }).toString().trim()) : child.pid!;
    process.kill(fxPid, "SIGTERM");
    await within(eventually(() => existsSync(held), TIMEOUT), "the closer's save");
    const closedAt = Date.now() / 1000;
    writeFileSync(dnsRelease, "");
    const holds = () => lines(trace).some((line) => line.includes("event=close_hold step=web_fetch_lookup"));
    await eventually(holds, 10_000);
    writeFileSync(release, "");
    const end = await within(exited, "the closer to end fx");
    // Each connect, sendto, or sendmsg after the save that leaves the machine.
    const outbound = lines(straceLog).filter((line) => {
      const at = Number(line.split(/\s+/)[1]);
      return at > closedAt && /\b(connect|sendto|sendmsg)\(/.test(line) && !/127\.0\.0\.1|AF_UNIX|AF_NETLINK|sun_path/.test(line);
    });
    expect({ rule: "NoStepAfterClose", holds: holds(), outbound }).toEqual({ rule: "NoStepAfterClose", holds: true, outbound: [] });
    // strace ends as its child did: by SIGTERM, or with the status it gives.
    expect(end.signal === "SIGTERM" || end.code === 128 + 15).toBe(true);
    expect(stderr).not.toContain("panic");
  } finally {
    if (!existsSync(dnsRelease)) writeFileSync(dnsRelease, "");
    if (!existsSync(release)) writeFileSync(release, "");
    server.stop(true);
    rmSync(root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("fx ask cancels on SIGINT: the turn ends and nothing resumes it", async () => {
  const run = await startRun("sigint");
  try {
    const { end, log, stderr } = await askAndSignal(run, "SIGINT");
    expect(end.code === 130 || end.signal === "SIGINT").toBe(true);
    expect(stderr).not.toContain("panic");
    // InterruptCancels: the turn is ended as cancelled, so no launch continues it.
    expect({ rule: "InterruptCancels", end: turnEnd(log) }).toEqual({ rule: "InterruptCancels", end: "cancel" });
  } finally {
    run.stop();
    rmSync(run.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);
