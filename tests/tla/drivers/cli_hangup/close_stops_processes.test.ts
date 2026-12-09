// Drives the built fx through HeadlessClose.tla's CloseStop: a close stops
// every process fx started before fx ends.
//
// TLC checks the model first: under headless-close-ask.cfg ToolsStopped,
// StoppedToolUnsaved, StopsByKind, CancelScope, and ChildrenStopped hold,
// close-skips-stop (fx before #4350, where the close stopped only the helper
// groups fx lists) breaks ToolsStopped, stopped-tool-saves breaks
// StoppedToolUnsaved, chain-skips-hold breaks NoStepAfterClose, and the
// planted bugs of #4350's deep review break theirs: close-kills-launcher
// StopsByKind, cancel-stops-process-entry CancelScope, reserve-then-check
// NoStepAfterClose, and wait-skips-reserved ChildrenStopped. Each real run
// then starts a process that writes
// `started`, sleeps, and writes `finished`, closes fx by SIGTERM while it
// runs, and holds the closer after its stop
// (FX_TEST_CLOSER_FINISH_HELD). `finished` never appears, while the closer
// holds or after fx ended (ToolsStopped), for:
//
// - `fx ask`: a foreground shell command, a background one, a tty command,
//   and a hook; and a stdio MCP server that a call waits on, which is gone
//   while the closer holds;
// - `fx acp` and the interactive app: a foreground shell command.
//
// A second hook of a chain whose first one runs at the save never starts
// (#4263's deep review, bug 1).
//
// A tty command that ignores SIGHUP (`tty-hup`) ends only by its terminal's
// own stop, or by its launcher's watchdog once fx is gone. It ends, and its
// launcher never ends before it (StopsByKind), across `fx ask`'s close, its
// Ctrl+C, which stops only what the turns own (CancelScope), and the
// interactive app's hang-up while no turn runs (#4350's deep review, bugs 1
// and 2).
//
// A foreground command or an MCP call the close stopped saves no result: the
// log keeps the call running, so the next launch tells the model it may have
// partly run (StoppedToolUnsaved).
//
//   bun test ./tests/tla/drivers/cli_hangup/close_stops_processes.test.ts
//
// Needs Java with tla2tools.jar, tmux for the interactive app, and a built fx
// (FX_TLA_BIN or zig-out/bin/fx).
import { expect, test } from "bun:test";
import { execFileSync, spawn, type ChildProcess } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { TLA_ROOT, runTlc } from "../lib/tlc";
import { artifacts, binary, shellQuote, targetHelpers, targetModule, testEnvironment, worktree } from "../lib/context";

const TIMEOUT = 30_000;
const CALL_ID = "call_process_across_close";
const MCP_FIXTURE = join(worktree, "tests", "e2e", "fixtures", "mcp-modern-stdio.mjs");

function within<T>(event: Promise<T>, label: string, ms = TIMEOUT): Promise<T> {
  return Promise.race([
    event,
    new Promise<T>((_, reject) => setTimeout(() => reject(new Error(`timed out waiting for ${label}`)), ms)),
  ]);
}

// Resolves true once `ready()` is true, or false after `ms`. fx and the
// processes it starts write the files this waits for and give no other sign,
// so it looks again every 10 ms.
async function eventually(ready: () => boolean, ms: number): Promise<boolean> {
  const start = Date.now();
  while (!ready()) {
    if (Date.now() - start >= ms) return false;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  return true;
}

function lines(path: string): string[] {
  return existsSync(path) ? readFileSync(path, "utf8").split("\n").filter(Boolean) : [];
}

function tmuxAvailable(): boolean {
  try {
    execFileSync("tmux", ["-V"], { stdio: "ignore" });
    return true;
  } catch {
    return false;
  }
}

// Whether `pid` still runs: a zombie that its parent has not reaped yet has
// ended.
function alive(pid: number): boolean {
  try {
    process.kill(pid, 0);
  } catch {
    return false;
  }
  try {
    return !execFileSync("ps", ["-o", "stat=", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 }).trim().startsWith("Z");
  } catch (error) {
    // ps exits 1 for a process that is gone; any other failure, such as a ps
    // that timed out, also one that exited 1 on its deadline's SIGTERM, says
    // nothing about the process, so it throws.
    const { status, code, signal } = (error ?? {}) as { status?: number | null; code?: string; signal?: string | null };
    if (status !== 1 || code !== undefined || signal) {
      const reason = code === "ETIMEDOUT" ? "did not answer: ETIMEDOUT" : signal ? `did not answer: ended by ${signal}` : `failed: ${code ?? `exit status ${status}`}`;
      throw new Error(`ps -o stat= -p ${pid} ${reason}`, { cause: error });
    }
    return false;
  }
}

// The pid of fx's terminal launcher, the child fx starts for each tty
// command's terminal, or 0.
function launcherPid(fxPid: number): number {
  const out = execFileSync("ps", ["-A", "-o", "pid=,ppid=,args="], { encoding: "utf8", timeout: 10_000 });
  for (const line of out.split("\n")) {
    const [pid, ppid, ...args] = line.trim().split(/\s+/);
    if (Number(ppid) === fxPid && args.join(" ").includes("--fx-internal-terminal-launcher")) return Number(pid);
  }
  return 0;
}

// Watches a terminal from now until its command's shell ends, and resolves
// the longest time in ms that the launcher had ended while the shell still
// ran (StopsByKind). A terminal's own stop ends its command first, and the
// launcher, which leads the terminal's session, ends after it. A launcher
// killed first loses the terminal: what is left in its session is then
// nobody's to end. A launcher's end that only crosses the shell's in one
// look, as the two die together, stays far under the 500 ms grace that the
// terminal's own stop gives a command that ignores SIGHUP.
function watchTerminal(launcher: number, shell: number): () => Promise<number> {
  let longest = 0;
  let since: number | null = null;
  let watching = true;
  const done = (async () => {
    while (watching) {
      const shellRuns = alive(shell);
      if (!shellRuns) return;
      const now = Date.now();
      if (!alive(launcher)) {
        since ??= now;
        longest = Math.max(longest, now - since);
      } else {
        since = null;
      }
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
  })();
  return async () => {
    watching = false;
    await done;
    return longest;
  };
}

test("the model's CloseStop verdicts", async () => {
  const dir = join(artifacts, "close-stops-processes-tlc");
  const run = (name: string, cfg: string) =>
    runTlc(join(dir, name), "HeadlessClose", cfg, ["HeadlessClose.tla", cfg], join(TLA_ROOT, "recovery"));
  const design = await run("ask", "headless-close-ask.cfg");
  expect(design.exitCode).toBe(0);
  expect(design.violated).toBeNull();
  expect((await run("skip", "headless-close-mutation-close-skips-stop.cfg")).violated).toBe("ToolsStopped");
  expect((await run("saves", "headless-close-mutation-stopped-tool-saves.cfg")).violated).toBe("StoppedToolUnsaved");
  expect((await run("chain", "headless-close-mutation-chain-skips-hold.cfg")).violated).toBe("NoStepAfterClose");
  // #4350's deep review: the stop by kind (bug 1), the cancel's scope (bug
  // 2), and the start's one step with the stop check and the wait for it
  // (bug 3).
  expect((await run("launcher", "headless-close-mutation-close-kills-launcher.cfg")).violated).toBe("StopsByKind");
  expect((await run("cancel", "headless-close-mutation-cancel-stops-process-entry.cfg")).violated).toBe("CancelScope");
  expect((await run("reserve", "headless-close-mutation-reserve-then-check.cfg")).violated).toBe("NoStepAfterClose");
  expect((await run("wait", "headless-close-mutation-wait-skips-reserved.cfg")).violated).toBe("ChildrenStopped");
}, TIMEOUT * 3);

// `tty-hup` is a tty command that ignores SIGHUP, so only the terminal's
// own stop (hang-up, grace, kill of what is left in its session) ends it,
// never a hang-up of its pty alone. `tty-job` runs its work as a job of its
// own, in a process group of its own as job control makes one, so not even
// the launcher's watchdog, which kills the shell's group, reaches it.
type Kind = "foreground" | "background" | "tty" | "tty-hup" | "tty-job" | "hook" | "mcp";
type Host = "ask" | "acp" | "tui";

type Run = {
  root: string;
  home: string;
  workspace: string;
  started: string;
  finished: string;
  held: string;
  release: string;
  trace: string;
  mcpPid: string;
  shellPid: string;
  prompt: string;
  env: Record<string, string | undefined>;
  stop: () => void;
};

// The process each kind starts: it marks its start, and its end three
// seconds later, unless the close stopped it.
function slowScript(run: Run, kind: Kind = "foreground"): string {
  const body = `touch ${shellQuote(run.started)}; sleep 3; touch ${shellQuote(run.finished)}`;
  if (kind === "tty-hup") return `trap '' HUP; echo $$ > ${shellQuote(run.shellPid)}; ${body}`;
  if (kind === "tty-job") return `trap '' HUP; echo $$ > ${shellQuote(run.shellPid)}; set -m; ( ${body} ) & wait $!`;
  return body;
}

// `endTurn`: the turn's next request, after a command yielded, ends the turn
// with this text, so fx is idle while the command runs on in its terminal.
async function startRun(host: Host, kind: Kind, endTurn?: string): Promise<Run> {
  const helpers = await targetHelpers();
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-tla-close-stops-${host}-${kind}-`)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  const run: Run = {
    root,
    home,
    workspace,
    started: join(root, "started"),
    finished: join(root, "finished"),
    held: join(root, "closer-held"),
    release: join(root, "closer-release"),
    trace: join(root, "trace.log"),
    mcpPid: join(root, "mcp.pid"),
    shellPid: join(root, "shell.pid"),
    prompt: `Run a ${kind} process across the close (${host}).`,
    env: {},
    stop: () => {},
  };
  const settings: object = { sandbox: "none", permission_mode: "full-access", permission: {}, ...(kind === "hook" ? { experimental: { hooks: true } } : {}) };
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify(settings));
  if (kind === "mcp") {
    writeFileSync(
      join(home, ".fx", "mcp.json"),
      JSON.stringify({
        mcp: {
          fixture: {
            type: "local",
            command: [process.execPath, MCP_FIXTURE],
            enabled: true,
            // The call holds at the server, which writes its pid when the
            // call arrives; nothing releases it.
            environment: { FX_MCP_CALL_STARTED_PATH: run.mcpPid, FX_MCP_CALL_RELEASE_PATH: join(root, "mcp-release") },
          },
        },
      }),
    );
  }
  // The tool call the turn's first reply makes; a background or tty command
  // yields, and the turn's next request then waits at the gateway while it
  // runs.
  const firstReply = () => {
    switch (kind) {
      case "foreground":
        return helpers.fakeShellRun(CALL_ID, slowScript(run));
      case "background":
        return helpers.fakeShellRun(CALL_ID, slowScript(run), { yield_time_ms: 250 });
      case "tty":
      case "tty-hup":
      case "tty-job":
        return helpers.fakeShellRun(CALL_ID, slowScript(run, kind), { yield_time_ms: 250, tty: true });
      case "hook":
        return helpers.fakeShellRun(CALL_ID, "true");
      case "mcp":
        return helpers.fakeGatewayToolCall(CALL_ID, "toolbox", { run: "mcp_fixture_echo", arguments: { text: "across the close" } });
    }
  };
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
      if (req.method === "POST" && body.includes(run.prompt)) {
        if (!body.includes(CALL_ID)) return firstReply();
        if (endTurn !== undefined) return helpers.fakeGatewayFinalText(endTurn);
        // The turn's next request, after a command yielded: it waits here.
        return new Promise<Response>(() => {});
      }
      if (req.method === "POST") return helpers.fakeGatewayFinalText("UNRELATED");
      return new Response("not found", { status: 404 });
    },
  });
  const baseUrl = `http://127.0.0.1:${server.port}`;
  run.env = {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-close-stops-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: baseUrl,
    FX_GATEWAY_CHAT_URL: `${baseUrl}/v4/ai/language-model`,
    FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    NO_COLOR: "1",
    FX_TRACE_LOG: run.trace,
    FX_TEST_CLOSER_FINISH_HELD: run.held,
    FX_TEST_CLOSER_FINISH_RELEASE: run.release,
  };
  if (kind === "hook") {
    mkdirSync(join(workspace, ".fx"));
    writeFileSync(
      join(workspace, ".fx", "hooks.json"),
      JSON.stringify({ hooks: { PreToolUse: [{ hooks: [{ type: "command", command: slowScript(run) }] }] } }),
    );
    execFileSync(binary, ["hook", "trust"], { cwd: workspace, env: testEnvironment(run.env), stdio: "ignore" });
  }
  run.stop = () => server.stop(true);
  return run;
}

type Started = { pid: () => number; exited: Promise<{ code: number | null; signal: string | null }>; stderr: () => string; end: () => Promise<void> };

function startAsk(run: Run): Started {
  const child = spawn(binary, ["ask", "--permission-mode", "full-access", run.prompt], {
    cwd: run.workspace,
    env: testEnvironment(run.env),
    stdio: ["ignore", "pipe", "pipe"],
  });
  return fromChild(child);
}

function fromChild(child: ChildProcess): Started {
  let stderr = "";
  child.stderr!.on("data", (chunk: Buffer) => (stderr += chunk.toString("utf8")));
  const exited = new Promise<{ code: number | null; signal: string | null }>((resolve) =>
    child.on("exit", (code, sig) => resolve({ code, signal: sig })),
  );
  return { pid: () => child.pid!, exited, stderr: () => stderr, end: async () => {} };
}

async function startAcp(run: Run): Promise<Started> {
  const child = spawn(binary, ["acp"], { cwd: run.workspace, env: testEnvironment(run.env), stdio: ["pipe", "pipe", "pipe"] });
  const answers = new Map<number, (msg: any) => void>();
  let buf = "";
  child.stdout!.on("data", (chunk: Buffer) => {
    buf += chunk.toString("utf8");
    const all = buf.split("\n");
    buf = all.pop() ?? "";
    for (const line of all) {
      if (!line.trim()) continue;
      const msg = JSON.parse(line);
      if (msg.id !== undefined && msg.method === undefined) answers.get(msg.id)?.(msg);
    }
  });
  const ask = (id: number, method: string, params: object) => {
    const answered = new Promise<any>((resolve) => answers.set(id, resolve));
    child.stdin!.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    return answered;
  };
  const started = fromChild(child);
  await within(ask(1, "initialize", { protocolVersion: 1 }), "initialize");
  const created = await within(ask(2, "session/new", { cwd: run.workspace, mcpServers: [] }), "session/new");
  void ask(3, "session/prompt", { sessionId: created.result.sessionId, prompt: [{ type: "text", text: run.prompt }] });
  return started;
}

async function startTui(run: Run): Promise<Started> {
  const helpers = await targetHelpers();
  const session = await helpers.TmuxSession.create({
    cmd: shellQuote(binary),
    cwd: run.workspace,
    env: run.env,
    stderrPath: join(run.root, "tui-stderr.log"),
    width: 100,
    height: 32,
  });
  await session.waitForComposer(TIMEOUT);
  await session.sendText(run.prompt);
  const pid = session.processPid();
  const exited = (async () => {
    await eventually(() => !alive(pid), TIMEOUT * 2);
    return { code: null, signal: null };
  })();
  return {
    pid: () => pid,
    exited,
    stderr: () => (existsSync(join(run.root, "tui-stderr.log")) ? readFileSync(join(run.root, "tui-stderr.log"), "utf8") : ""),
    end: () => session.kill(),
  };
}

// The tool call's pieces in the saved log, for StoppedToolUnsaved: the
// running item that the call saved before it ran, and any result.
async function callPieces(run: Run) {
  const saved = await targetModule("saved-sessions.ts");
  let log = "";
  if (existsSync(saved.storeRoot(run.home))) {
    for (const id of saved.savedSessionIds(run.home)) {
      const text = readFileSync(join(saved.sessionDir(run.home, id), "log.jsonl"), "utf8");
      if (text.includes(run.prompt)) log = text;
    }
  }
  const withCall = log.split("\n").filter((line) => line.includes(CALL_ID));
  return {
    running: withCall.some((line) => line.includes('"tool_running"')),
    results: withCall.filter((line) => line.includes('"tool_result"') || line.includes('"cancelled_command"')).length,
  };
}

async function closeAcross(host: Host, kind: Kind) {
  const run = await startRun(host, kind);
  let fx: Started | null = null;
  try {
    fx = host === "ask" ? startAsk(run) : host === "acp" ? await startAcp(run) : await startTui(run);
    const ready = kind === "mcp" ? () => existsSync(run.mcpPid) && readFileSync(run.mcpPid, "utf8").trim() !== "" : () => existsSync(run.started);
    await within(eventually(ready, TIMEOUT), `the ${kind} process to start`);
    const mcpPid = kind === "mcp" ? Number(readFileSync(run.mcpPid, "utf8").trim()) : 0;
    const terminal = kind === "tty-hup" ? watchTerminal(launcherPid(fx.pid()), Number(readFileSync(run.shellPid, "utf8").trim())) : null;
    process.kill(fx.pid(), "SIGTERM");
    await within(eventually(() => existsSync(run.held), TIMEOUT), "the closer's save and stop");
    // The closer holds after its stop. The process would have ended by now.
    // The shared MCP owner stops the server once this fx's connection ends,
    // with SIGTERM and a grace.
    const ranOn = kind === "mcp"
      ? !(await eventually(() => !alive(mcpPid), 4_500))
      : await eventually(() => existsSync(run.finished), 4_500);
    writeFileSync(run.release, "");
    const end = await within(fx.exited, "the closer to end fx");
    // Nor does it run on once fx has ended.
    const ranAfterEnd = kind === "mcp" ? alive(mcpPid) : await eventually(() => existsSync(run.finished), 2_000);
    mkdirSync(join(artifacts, "close-stops-processes"), { recursive: true });
    writeFileSync(join(artifacts, "close-stops-processes", `${host}-${kind}.trace.log`), lines(run.trace).join("\n"));
    expect({ rule: "ToolsStopped", ranOn, ranAfterEnd }).toEqual({ rule: "ToolsStopped", ranOn: false, ranAfterEnd: false });
    if (terminal) {
      const launcherFirstMs = await terminal();
      expect({ rule: "StopsByKind", launcherEndedFirst: launcherFirstMs >= 100 }).toEqual({ rule: "StopsByKind", launcherEndedFirst: false });
    }
    if (kind === "foreground" || kind === "background" || kind === "tty" || kind === "tty-hup") {
      expect(lines(run.trace).some((line) => line.includes("event=close_children_stopped left=0"))).toBe(true);
    }
    if (kind === "foreground" || kind === "mcp") {
      expect({ rule: "StoppedToolUnsaved", ...(await callPieces(run)) }).toEqual({ rule: "StoppedToolUnsaved", running: true, results: 0 });
    }
    if (kind === "foreground") expect(lines(run.trace).some((line) => line.includes("event=close_hold step=tool_end"))).toBe(true);
    // The interactive app's end shows only as its process gone.
    if (host !== "tui") expect(end.signal).toBe("SIGTERM");
    expect(fx.stderr()).not.toContain("panic");
  } finally {
    if (!existsSync(run.release)) writeFileSync(run.release, "");
    await fx?.end();
    run.stop();
    rmSync(run.root, { recursive: true, force: true });
  }
}

for (const kind of ["foreground", "background", "tty", "tty-hup", "hook", "mcp"] as const) {
  test(`fx ask's close stops a running ${kind} process`, async () => {
    await closeAcross("ask", kind);
  }, TIMEOUT * 3);
}

// #4263's deep review, bug 1 (HeadlessClose.tla NoStepAfterClose, mutant
// chain_skips_hold): two PreModelRequest hooks match one step. The first
// starts before the close and is still running when the close saves; the
// second must never start, whether the first ends or the close's stop ends it.
test("fx ask starts no next hook of a chain once its close saved", async () => {
  const helpers = await targetHelpers();
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-close-stops-hook-chain-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(join(workspace, ".fx"), { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {}, experimental: { hooks: true } }));
  const firstReady = join(root, "first-ready");
  const firstRelease = join(root, "first-release");
  const hookLog = join(root, "hooks.log");
  const held = join(root, "closer-held");
  const release = join(root, "closer-release");
  const trace = join(root, "trace.log");
  const first = `touch ${shellQuote(firstReady)}; while [ ! -f ${shellQuote(firstRelease)} ]; do sleep 0.02; done; echo first >> ${shellQuote(hookLog)}`;
  const second = `echo second >> ${shellQuote(hookLog)}`;
  writeFileSync(
    join(workspace, ".fx", "hooks.json"),
    JSON.stringify({ hooks: { PreModelRequest: [{ hooks: [{ type: "command", command: first }, { type: "command", command: second }] }] } }),
  );
  const env = {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-close-stops-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    NO_COLOR: "1",
  };
  execFileSync(binary, ["hook", "trust"], { cwd: workspace, env: testEnvironment(env), stdio: "ignore" });
  const gateway = helpers.startDynamicFakeGateway(async () => helpers.fakeGatewayFinalText("MUST_NOT_SEND"));
  try {
    const child = spawn(binary, ["ask", "--permission-mode", "auto", "Say hello across the close."], {
      cwd: workspace,
      env: testEnvironment({
        ...env,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TRACE_LOG: trace,
        FX_TEST_CLOSER_FINISH_HELD: held,
        FX_TEST_CLOSER_FINISH_RELEASE: release,
      }),
      stdio: ["ignore", "pipe", "pipe"],
    });
    const started = fromChild(child);
    await within(eventually(() => existsSync(firstReady), TIMEOUT), "the first hook to start");
    process.kill(child.pid!, "SIGTERM");
    await within(eventually(() => existsSync(held), TIMEOUT), "the closer's save and stop");
    // The first hook may end now; the second must not start.
    writeFileSync(firstRelease, "");
    const secondRan = await eventually(() => lines(hookLog).includes("second"), 3_000);
    const holds = lines(trace).some((line) => line.includes("event=close_hold step=process_start"));
    writeFileSync(release, "");
    const end = await within(started.exited, "the closer to end fx");
    mkdirSync(join(artifacts, "close-stops-processes"), { recursive: true });
    writeFileSync(join(artifacts, "close-stops-processes", "ask-hook-chain.trace.log"), lines(trace).join("\n"));
    expect({ rule: "NoStepAfterClose", secondRan, holds }).toEqual({ rule: "NoStepAfterClose", secondRan: false, holds: true });
    expect(end.signal).toBe("SIGTERM");
    expect(started.stderr()).not.toContain("panic");
  } finally {
    if (!existsSync(firstRelease)) writeFileSync(firstRelease, "");
    if (!existsSync(release)) writeFileSync(release, "");
    gateway.stop();
    rmSync(root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("fx acp's close stops a running foreground command", async () => {
  await closeAcross("acp", "foreground");
}, TIMEOUT * 3);

test.skipIf(!tmuxAvailable())("the interactive app's close stops a running foreground command", async () => {
  await closeAcross("tui", "foreground");
}, TIMEOUT * 3);

// #4350's deep review, bug 2 (HeadlessClose.tla CancelScope): in fx ask a
// SIGINT cancels the turn, and a cancel stops only what the cancelled turn
// owns. A terminal belongs to fx, not to the turn, so the cancel leaves its
// launcher alone, and fx's exit then ends the terminal by its own stop. On
// #4350's head the SIGINT killed the launcher in the signal handler: the
// terminal was then lost, nothing ended its command, and fx waited 3 s for it
// (before #4350 fx ended in about 60 ms).
test("fx ask's SIGINT cancel ends a tty command that ignores SIGHUP, at once", async () => {
  const run = await startRun("ask", "tty-hup");
  // A SIGINT in fx ask is a cancel, not a close: no closer runs.
  delete run.env.FX_TEST_CLOSER_FINISH_HELD;
  delete run.env.FX_TEST_CLOSER_FINISH_RELEASE;
  let fx: Started | null = null;
  try {
    fx = startAsk(run);
    await within(eventually(() => existsSync(run.started), TIMEOUT), "the tty command to start");
    const terminal = watchTerminal(launcherPid(fx.pid()), Number(readFileSync(run.shellPid, "utf8").trim()));
    const sent = Date.now();
    process.kill(fx.pid(), "SIGINT");
    await within(fx.exited, "fx ask to end after its cancel");
    const exitMs = Date.now() - sent;
    const ranAfterEnd = await eventually(() => existsSync(run.finished), 4_000);
    const launcherFirstMs = await terminal();
    mkdirSync(join(artifacts, "close-stops-processes"), { recursive: true });
    writeFileSync(join(artifacts, "close-stops-processes", "ask-sigint-tty-hup.trace.log"), lines(run.trace).join("\n"));
    expect({ rule: "CancelScope", exitMs: exitMs < 1_500 ? "fast" : exitMs, ranAfterEnd }).toEqual({
      rule: "CancelScope",
      exitMs: "fast",
      ranAfterEnd: false,
    });
    expect({ rule: "StopsByKind", launcherEndedFirst: launcherFirstMs >= 100 }).toEqual({ rule: "StopsByKind", launcherEndedFirst: false });
    // The launcher outlived its session's processes only when something
    // other than the terminal's own stop ended it.
    expect(lines(run.trace).filter((line) => line.includes("terminal launcher kept until its session ends"))).toEqual([]);
    expect(fx.stderr()).not.toContain("panic");
  } finally {
    run.stop();
    rmSync(run.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

const BLOCK_SIGHUP =
  "python3 -c 'import os, signal, sys; signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGHUP}); os.execvp(sys.argv[1], sys.argv[1:])'";

// #4350's deep review, bugs 1 and 2 (HeadlessClose.tla StopsByKind), and
// #4464's deep review, bug 2 (ProcessGroup.tla HangupStop): the interactive
// app's window closes while no turn runs and a tty command's job runs on in
// its terminal, in a process group of its own and ignoring SIGHUP. In the
// blocked form fx starts with SIGHUP blocked, so it sees the hang-up first
// and stops its processes itself (closeOnHangup with no turn running). Each
// stops by its own kind: the terminal by its own stop, which ends the
// command. On #4350's head the hang-up SIGKILLed the terminal's launcher
// first, the terminal was lost, and the command ran on after fx ended.
//
// The plain form closes the window with SIGHUP free, as a person does: fx
// may see the hang-up before the signal, and its stop then ends the
// terminal before fx gives SIGHUP's default back, so the command ends in
// that form too (#4464's deep review, bug 2: the idle hang-up left the
// terminals to the shutdown, after the default came back). Both forms need a
// clean stderr: on macOS the terminal's release once answered ENOENT, and fx
// printed it as an unexpected errno.
for (const form of ["blocked", "plain"] as const)
test.skipIf(!tmuxAvailable())(form === "blocked"
  ? "the interactive app's idle hang-up ends a tty command that ignores SIGHUP"
  : "the interactive app's window close, with SIGHUP free, ends a tty command that ignores SIGHUP and leaves a clean stderr", async () => {
  const idle = "TTY_COMMAND_RUNS_ON";
  const run = await startRun("tui", "tty-job", idle);
  // With no turn running, the hang-up runs no closer.
  delete run.env.FX_TEST_CLOSER_FINISH_HELD;
  delete run.env.FX_TEST_CLOSER_FINISH_RELEASE;
  const helpers = await targetHelpers();
  let session: any = null;
  try {
    session = await helpers.TmuxSession.create({
      cmd: form === "blocked" ? `${BLOCK_SIGHUP} ${shellQuote(binary)}` : shellQuote(binary),
      cwd: run.workspace,
      env: run.env,
      stderrPath: join(run.root, "tui-stderr.log"),
      width: 100,
      height: 32,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText(run.prompt);
    await within(eventually(() => existsSync(run.started), TIMEOUT), "the tty command to start");
    await session.waitForReplyAndTurnEnd(idle, TIMEOUT);
    const pid = session.processPid();
    const terminal = watchTerminal(launcherPid(pid), Number(readFileSync(run.shellPid, "utf8").trim()));
    await session.kill();
    session = null;
    await within(eventually(() => !alive(pid), TIMEOUT), "fx to end after its window closed");
    const ranAfterEnd = await eventually(() => existsSync(run.finished), 4_000);
    const launcherFirstMs = await terminal();
    mkdirSync(join(artifacts, "close-stops-processes"), { recursive: true });
    writeFileSync(join(artifacts, "close-stops-processes", `tui-idle-hangup-tty-job-${form}.trace.log`), lines(run.trace).join("\n"));
    expect(readFileSync(join(run.root, "tui-stderr.log"), "utf8")).toBe("");
    // The terminals stop in the pass, before fx gives back its terminal and
    // SIGHUP's default; a close by SIGHUP releases nothing.
    const traced = lines(run.trace);
    const stopped = traced.findIndex((line) => line.includes("event=close_terminals_ended"));
    const released = traced.findIndex((line) => line.includes("name=terminal_released"));
    expect({ rule: "HangupStop", stoppedBeforeRelease: stopped >= 0 && (released < 0 || stopped < released) }).toEqual({
      rule: "HangupStop",
      stoppedBeforeRelease: true,
    });
    expect({ rule: "StopsByKind", ranAfterEnd, launcherEndedFirst: launcherFirstMs >= 100 }).toEqual({
      rule: "StopsByKind",
      ranAfterEnd: false,
      launcherEndedFirst: false,
    });
    expect(lines(run.trace).filter((line) => line.includes("terminal launcher kept until its session ends"))).toEqual([]);
  } finally {
    if (session) await session.kill();
    run.stop();
    rmSync(run.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);
