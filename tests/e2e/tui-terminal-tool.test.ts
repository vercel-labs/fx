import { afterEach, describe, expect, test } from "bun:test";
import { processAlive } from "./process-alive";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  chmodSync,
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  renameSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  FX_BIN,
  runFx,
  runTeardown,
} from "../evals/eval-helpers";
import { ignoresFileModes } from "./file-modes";
import { rootSessionIds } from "./saved-sessions";
import { contentText, parseToolResultJson, stripCarriedContextNotes } from "./tool-result-json";
import {
  buildChannel,
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  startDynamicFakeGateway,
  startFakeGateway,
  terminalFixtureShell,
  TmuxSession,
  tmuxAvailable,
  shellQuote,
} from "./tmux-helpers";
import { execFxSync } from "./fx-spawn";
import { waitForCondition, waitForPath } from "./fixtures/shared-helpers";

const TIMEOUT = 30_000;
const sessions: TmuxSession[] = [];
const roots: string[] = [];
const gateways: Array<ReturnType<typeof startFakeGateway>> = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

function createFixture(prefix: string) {
  const root = realpathSync(mkdtempSync(join("/tmp", prefix)));
  roots.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const tracePath = join(root, "trace.log");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({
      permission_mode: "yolo",
      sandbox: "os",
      yolo_acknowledged: true,
      permission: {},
    }) + "\n",
  );
  writeFileSync(tracePath, "");
  writeFileSync(stderrPath, "");
  return {
    root,
    home,
    workspace: realpathSync(workspace),
    tracePath,
    stderrPath,
  };
}

/// Turns on `experimental.child_cooperation`, which gives each command its
/// session in FX_SESSION_ID and the outer chat in FX_PARENT_SESSION_ID.
function enableChildCooperation(home: string) {
  const path = join(home, ".fx", "settings.json");
  const settings = JSON.parse(readFileSync(path, "utf8"));
  settings.experimental = { ...settings.experimental, child_cooperation: true };
  writeFileSync(path, JSON.stringify(settings) + "\n");
}

async function launch(
  fixture: ReturnType<typeof createFixture>,
  gateway: ReturnType<typeof startFakeGateway>,
  cmd = shellQuote(FX_BIN),
) {
  const session = await TmuxSession.create({
    isolated: true,
    cmd,
    cwd: fixture.workspace,
    env: {
      HOME: fixture.home,
      SHELL: terminalFixtureShell(),
      AI_GATEWAY_API_KEY: "fake-shell-tool-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_AUTO_UPGRADE: "0",
      FX_PERMISSION_MODE: "yolo",
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TRACE_LOG: fixture.tracePath,
      FX_TRACE_SCOPES: "shell,terminal,terminal_client,terminal_host,tool,agent",
    },
    width: 120,
    height: 32,
    stderrPath: fixture.stderrPath,
  });
  sessions.push(session);
  await session.waitForComposer(TIMEOUT);
  return session;
}

function findSessionId(value: unknown): string | null {
  if (typeof value === "string") {
    if (!value.includes("session_id")) return null;
    try {
      return findSessionId(parseToolResultJson(value));
    } catch {
      return null;
    }
  }
  if (Array.isArray(value)) {
    for (let index = value.length - 1; index >= 0; index -= 1) {
      const found = findSessionId(value[index]);
      if (found) return found;
    }
    return null;
  }
  if (value && typeof value === "object") {
    const object = value as Record<string, unknown>;
    if (typeof object.session_id === "string" && object.session_id.length > 0) {
      return object.session_id;
    }
    return findSessionId(Object.values(object));
  }
  return null;
}

function toolResultEnvelope(body: string, toolCallId: string): string {
  const matches: string[] = [];
  const visit = (value: unknown): void => {
    if (Array.isArray(value)) {
      for (const item of value) visit(item);
      return;
    }
    if (!value || typeof value !== "object") return;
    const object = value as Record<string, unknown>;
    const id = object.toolCallId ?? object.tool_call_id;
    if (id === toolCallId) matches.push(JSON.stringify(object));
    for (const child of Object.values(object)) visit(child);
  };
  visit(JSON.parse(body));
  return matches.join("\n");
}

function schemaFromRequest(body: string): Record<string, unknown> {
  const parsed = JSON.parse(body) as Record<string, unknown>;
  const tools = parsed.tools as Array<Record<string, unknown>>;
  const shell = tools.find((tool) => tool.name === "shell");
  if (!shell) throw new Error("missing shell schema");
  return shell.inputSchema as Record<string, unknown>;
}

/// Every hosted terminal's record; their state lives under `~/.fx/terminal`
/// (D45).
function terminalRecords(home: string): Array<Record<string, unknown>> {
  const sessionsRoot = join(home, ".fx", "terminal");
  if (!existsSync(sessionsRoot)) return [];
  return readdirSync(sessionsRoot).flatMap((sessionId) => {
    const terminalRoot = join(sessionsRoot, sessionId, "terminal", "state");
    if (!existsSync(terminalRoot)) return [];
    return readdirSync(terminalRoot).flatMap((name) =>
      name.startsWith("record-") && name.endsWith(".json")
        ? [JSON.parse(readFileSync(join(terminalRoot, name), "utf8"))]
        : []
    );
  });
}

function askEnv(
  fixture: ReturnType<typeof createFixture>,
  gateway: ReturnType<typeof startFakeGateway>,
): Record<string, string | undefined> {
  return {
    HOME: fixture.home,
    SHELL: terminalFixtureShell(),
    AI_GATEWAY_API_KEY: "fake-shell-tool-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_DISABLE_KEYCHAIN: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_AUTO_UPGRADE: "0",
    FX_PERMISSION_MODE: "yolo",
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TRACE_LOG: fixture.tracePath,
    FX_TRACE_SCOPES: "shell,terminal,terminal_client,terminal_host,terminal_store,shutdown",
  };
}

/** Pids of processes whose command line contains `fragment`. */
function processesMatching(fragment: string, options: { exact?: boolean } = {}): number[] {
  const listing = execFileSync("ps", ["-ww", "-axo", "pid=,command="], { encoding: "utf8", timeout: 10_000 });
  return listing.split("\n").flatMap((line) => {
    const match = line.trim().match(/^(\d+)\s+(.*)$/);
    if (!match) return [];
    const command = match[2]!.trim();
    const matches = options.exact ? command === fragment : command.includes(fragment);
    return matches ? [Number(match[1])] : [];
  });
}

async function waitUntilGone(pids: number[], timeoutMs: number): Promise<number> {
  const started = Date.now();
  while (pids.some(processAlive)) {
    if (Date.now() - started > timeoutMs) {
      throw new Error(`processes still running after ${timeoutMs}ms: ${pids.filter(processAlive)}`);
    }
    await Bun.sleep(10);
  }
  return Date.now() - started;
}

function expectNoTerminalHostDaemon(fixture: ReturnType<typeof createFixture>): void {
  expect(processesMatching(`${FX_BIN} --fx-internal-terminal-host`)).toEqual([]);
  expect(existsSync(join(fixture.home, ".fx", "terminal-host-v7"))).toBe(false);
}

function terminalRecord(home: string, sessionId: string): Record<string, unknown> {
  const record = terminalRecords(home).find((candidate) => candidate.session_id === sessionId);
  if (!record) throw new Error(`missing terminal record ${sessionId}`);
  return record;
}

/** The shell pid a record holds, or null while its terminal is still starting. */
function pidOf(record: Record<string, unknown>): number | null {
  const pid = Number(record.pid);
  return Number.isInteger(pid) && pid > 0 ? pid : null;
}

/** The shell pid in a terminal record, or null before its launcher reports it. */
function recordedPid(home: string, sessionId: string): number | null {
  return pidOf(terminalRecord(home, sessionId));
}

/** A running handle can return before the launcher records the shell pid. */
async function waitForRecordedPid(home: string, sessionId: string): Promise<number> {
  const started = Date.now();
  while (Date.now() - started < TIMEOUT) {
    const pid = recordedPid(home, sessionId);
    if (pid !== null) return pid;
    await Bun.sleep(10);
  }
  throw new Error(`terminal ${sessionId} never recorded its shell pid`);
}

function ttyRun(id: string, command: string, extra: Record<string, unknown> = {}) {
  return fakeGatewayToolCall(id, "shell", {
    request: { action: "run", command, profile: "clean", tty: true, ...extra },
  });
}

test.skipIf(!tmuxAvailable())(
  "shell captured empty observation floors short waits without respawn",
  async () => {
    const fixture = createFixture("fx-shell-captured-");
    let sessionId = "";
    const gateway = startFakeGateway([
      fakeGatewayToolCall("shell_run", "shell", {
        request: {
          action: "run",
          command: "sleep 2; printf CAPTURED_DONE",
          profile: "clean",
          yield_time_ms: 0,
        },
      }),
      (body) => {
        sessionId = findSessionId(JSON.parse(body)) ?? "";
        if (!sessionId) return new Response("missing session id", { status: 500 });
        return fakeGatewayToolCall("shell_interact", "shell", {
          request: {
            action: "interact",
            session_id: sessionId,
            yield_time_ms: 1_000,
          },
        });
      },
      fakeGatewayFinalText("SHELL_CAPTURED_OK"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway);
    await active.sendText("Run the captured managed shell flow.");
    await active.sendKeys("Enter");
    await active.waitForText("SHELL_CAPTURED_OK", TIMEOUT);

    expect(sessionId.length).toBeGreaterThan(0);
    expect(gateway.requests).toHaveLength(3);
    const schema = schemaFromRequest(gateway.requests[0]!.body);
    const properties = schema.properties as Record<string, any>;
    expect(properties.request).toBeUndefined();
    expect(schema.required).toEqual(["action"]);
    expect(properties.action.enum).toEqual(["run", "interact", "stop"]);
    expect(gateway.requests[0]!.body).not.toContain('"name":"terminal"');
    const runResult = toolResultEnvelope(
      gateway.requests[1]!.body,
      "shell_run",
    );
    const interactResult = toolResultEnvelope(
      gateway.requests[2]!.body,
      "shell_interact",
    );
    expect(runResult).not.toContain('\\"next_action\\"');
    expect(runResult).toContain(`\\"session_id\\":\\"${sessionId}\\"`);
    expect(interactResult).toContain('\\"state\\":\\"completed\\"');
    expect(interactResult).toContain("CAPTURED_DONE");
    const scrollback = await active.captureFullScrollback();
    // The run returned before the command ended, and its session's input
    // joins its row, which shows the launch command's steps in short form
    // with the session's latest state.
    // The check found the command ended, so the row says it ran.
    expect(scrollback).toContain("● Ran sleep, printf · 2 calls");
    expect(scrollback).not.toContain("Observed sleep, printf");
    expect(scrollback).not.toContain("Still running sleep, printf");
    expect(scrollback).not.toContain(`Observed session ${sessionId}`);
    expect(scrollback).not.toContain(`Ran session ${sessionId}`);
    expect(scrollback).not.toContain("Using terminal");
    expect(scrollback).not.toContain("Used terminal");
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a command check row keeps one verb while its command runs and after a resume",
  async () => {
    const fixture = createFixture("fx-shell-check-verb-");
    // A here-document whose body has an apostrophe: folded onto one line, as
    // the check's display holds it, the body no longer lexes.
    const command = [
      "python3 - <<'EOF'",
      "import time",
      "note = '''it's still running'''",
      "time.sleep(60)",
      "EOF",
    ].join("\n");
    let sessionId = "";
    let releaseFinal: () => void = () => {};
    const finalHeld = new Promise<void>((resolve) => {
      releaseFinal = resolve;
    });
    const gateway = startFakeGateway([
      fakeGatewayToolCall("shell_check_run", "shell", {
        request: { action: "run", command, profile: "clean", yield_time_ms: 0 },
      }),
      (body) => {
        sessionId = findSessionId(JSON.parse(body)) ?? "";
        if (!sessionId) return new Response("missing session id", { status: 500 });
        return fakeGatewayToolCall("shell_check_wait", "shell", {
          request: { action: "interact", session_id: sessionId, yield_time_ms: 200 },
        });
      },
      async () => {
        await finalHeld;
        return fakeGatewayFinalText("CHECK_VERB_DONE");
      },
    ]);
    gateways.push(gateway);
    const session = await TmuxSession.create({
      isolated: true,
      cmd: "/bin/sh -i",
      cwd: fixture.workspace,
      env: {
        HOME: fixture.home,
        SHELL: terminalFixtureShell(),
        AI_GATEWAY_API_KEY: "fake-shell-tool-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "yolo",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        PS1: "CHECK_SHELL> ",
      },
      width: 100,
      height: 36,
    });
    sessions.push(session);
    const row = async (prefix: string) =>
      (await session.capturePaneGrid()).map((line) => line.trimEnd()).find((line) => line.startsWith(prefix));
    await session.waitForText("CHECK_SHELL>", TIMEOUT);
    await session.sendText(`${shellQuote(FX_BIN)} 2>${fixture.stderrPath}; echo "CHECK_EXIT=$?"`);
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("Start the script and check on it.");

    // The check came back while the command runs on, and the turn goes on:
    // the row still waits, and names the command by its short form. The
    // third model request starts only after the check came back.
    const deadline = Date.now() + TIMEOUT * 2;
    while (gateway.requests.length < 3 && Date.now() < deadline) await Bun.sleep(25);
    expect(gateway.requests).toHaveLength(3);
    expect(toolResultEnvelope(gateway.requests[2]!.body, "shell_check_wait")).toContain('\\"state\\":\\"running\\"');
    await session.waitForText("● Waiting for python3 · 2 calls", TIMEOUT);
    expect(await row("● Waiting for ")).toBe("● Waiting for python3 · 2 calls");
    const running = (await session.capturePaneGrid()).join("\n");
    expect(running).not.toContain("Observed");
    expect(running).not.toContain("<<'EOF'");

    // The turn ends with the command still running.
    releaseFinal();
    await session.waitForReplyAndTurnEnd("CHECK_VERB_DONE", TIMEOUT);
    await session.waitForText("● Waited for python3 · 2 calls", TIMEOUT);
    await session.sendText("/quit");
    // The prompt is on screen from the launch line, and that line shows `"CHECK_EXIT=$?"` from the start, so only the
    // shell's line with a number shows that fx has exited.
    const checkExit = /CHECK_EXIT=(\d+)/;
    expect((await session.waitForText(checkExit, TIMEOUT)).match(checkExit)?.[1]).toBe("0");

    // The resumed row says the same.
    const fxSessionIds = rootSessionIds(fixture.home);
    expect(fxSessionIds).toHaveLength(1);
    await session.sendText(`clear; ${shellQuote(FX_BIN)} --resume ${fxSessionIds[0]} 2>>${fixture.stderrPath}`);
    await session.waitForText("session resumed", TIMEOUT);
    await session.waitForStableComposer(TIMEOUT);
    expect(await row("● Waited for ")).toBe("● Waited for python3 · 2 calls");
    expect((await session.capturePaneGrid()).join("\n")).not.toContain("Observed");
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a command check row stays on Ran in every frame while the model checks the ended command again",
  async () => {
    const fixture = createFixture("fx-shell-recheck-");
    const tapePath = join(fixture.root, "recheck.fxtape");
    const rechecks = 200;
    let sessionId = "";
    const check = (id: string, wait: number) => (body: string) => {
      sessionId = sessionId || (findSessionId(JSON.parse(body)) ?? "");
      if (!sessionId) return new Response("missing session id", { status: 500 });
      return fakeGatewayToolCall(id, "shell", {
        request: { action: "interact", session_id: sessionId, yield_time_ms: wait },
      });
    };
    const gateway = startFakeGateway([
      fakeGatewayToolCall("shell_recheck_run", "shell", {
        request: { action: "run", command: "sleep 1; printf done", profile: "clean", yield_time_ms: 0 },
      }),
      // The first check waits until the command ends; each later check
      // finds it ended at once.
      check("shell_recheck_end", 10_000),
      ...Array.from({ length: rechecks }, (_, index) => check(`shell_recheck_${index}`, 1_000)),
      fakeGatewayFinalText("RECHECK_DONE"),
    ]);
    gateways.push(gateway);
    const session = await TmuxSession.create({
      isolated: true,
      cwd: fixture.workspace,
      env: {
        HOME: fixture.home,
        SHELL: terminalFixtureShell(),
        AI_GATEWAY_API_KEY: "fake-shell-tool-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "yolo",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_RECORD: tapePath,
      },
      width: 100,
      height: 36,
      stderrPath: fixture.stderrPath,
    });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Run the command and keep checking it.");
    await session.waitForText("RECHECK_DONE", TIMEOUT);
    expect(gateway.requests).toHaveLength(rechecks + 3);
    expect(toolResultEnvelope(gateway.requests[2]!.body, "shell_recheck_end")).toContain('\\"state\\":\\"completed\\"');
    await session.waitForText(`● Ran sleep, printf · ${rechecks + 2} calls ✓`, TIMEOUT);

    // Every frame the terminal drew: once the row says the command ran, it
    // never says it waits for it again while a later check runs.
    const replay = execFxSync(["replay", tapePath, "--frames"], {
      encoding: "utf8",
      maxBuffer: 64 * 1024 * 1024,
    });
    const sessionRows = replay
      .split(/^--- frame \d+ .*---$/m)
      .slice(1)
      .map((frame) =>
        frame
          .split("\n")
          .filter((line) => line.startsWith("|"))
          .map((line) => line.slice(1).replace(/\|$/, "").trimEnd())
          .find((line) => line.includes("sleep, printf"))
      )
      .filter((line): line is string => line !== undefined);
    const firstRan = sessionRows.findIndex((line) => line.startsWith("● Ran sleep, printf"));
    expect(firstRan).toBeGreaterThanOrEqual(0);
    expect(sessionRows.slice(firstRan).filter((line) => !/^● Ran sleep, printf · \d+ calls ✓$/.test(line))).toEqual([]);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "running shell survives a model-completed turn without handoff policy",
  async () => {
    const fixture = createFixture("fx-shell-cross-turn-");
    let sessionId = "";
    const gateway = startFakeGateway([
      fakeGatewayToolCall("shell_cross_turn_run", "shell", {
        request: {
          action: "run",
          command: "printf HANDOFF_READY; sleep 30",
          profile: "clean",
          yield_time_ms: 0,
        },
      }),
      (body) => {
        sessionId = findSessionId(JSON.parse(body)) ?? "";
        if (!sessionId) return new Response("missing session id", { status: 500 });
        return fakeGatewayFinalText("PHASE_ONE_READY");
      },
      (body) => {
        return fakeGatewayToolCall("shell_cross_turn_stop", "shell", {
          request: {
            action: "stop",
            session_id: sessionId,
            force: true,
          },
        });
      },
      fakeGatewayFinalText("PHASE_TWO_READY"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway);

    await active.sendText("Start the command and return control while it remains active.");
    await active.sendKeys("Enter");
    await active.waitForReplyAndTurnEnd("PHASE_ONE_READY", TIMEOUT);
    expect(sessionId.length).toBeGreaterThan(0);
    expect(toolResultEnvelope(
      gateway.requests[1]!.body,
      "shell_cross_turn_run",
    )).not.toContain('\\"next_action\\"');

    await active.sendText("Stop the exact retained command now.");
    await active.sendKeys("Enter");
    await active.waitForText("PHASE_TWO_READY", TIMEOUT);
    const scrollback = await active.captureFullScrollback();
    expect(scrollback).toContain("Stopped printf, sleep");
    expect(scrollback).not.toContain(`Stopped session ${sessionId}`);
    expect(toolResultEnvelope(
      gateway.requests[3]!.body,
      "shell_cross_turn_stop",
    )).toContain('\\"state\\":\\"stopped\\"');
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "force stop settles a stubborn captured command and permits later work",
  async () => {
    const fixture = createFixture("fx-shell-force-stop-");
    const pidPath = join(fixture.workspace, "stubborn.pid");
    // The redirect creates the file empty before printf writes, so the pid
    // goes to a temporary file named for this shell that a rename puts in
    // place whole.
    const pidTempPath = `${pidPath}.$$.tmp`;
    // The wait for the command's start ends well inside the test's own
    // limit, so a start that never comes fails here, with the folder's
    // files, instead of at the test's limit. The gateway's reply
    // and the test both wait on this one wait.
    const startWaitMs = 20_000;
    const stubbornStarted = waitForPath(pidPath, startWaitMs);
    stubbornStarted.catch(() => {});
    let sessionId = "";
    const gateway = startFakeGateway([
      fakeGatewayToolCall("shell_stubborn_run", "shell", {
        request: {
          action: "run",
          command: `trap '' TERM; printf '%s' "$$" > ${JSON.stringify(pidTempPath)} && mv ${JSON.stringify(pidTempPath)} ${JSON.stringify(pidPath)}; while :; do sleep 1; done`,
          profile: "clean",
          yield_time_ms: 0,
        },
      }),
      async (body) => {
        sessionId = findSessionId(JSON.parse(body)) ?? "";
        if (!sessionId) return new Response("missing session id", { status: 500 });
        // The run returns before its shell starts. Stop only once the shell
        // ignores TERM, so the stop must force it; a stop before the start is
        // "a force stop that lands before its command starts reports it
        // stopped" in src/core/execution/managed_execution.zig.
        await stubbornStarted;
        return fakeGatewayToolCall("shell_stubborn_stop", "shell", {
          request: {
            action: "stop",
            session_id: sessionId,
            force: true,
          },
        });
      },
      fakeGatewayToolCall("shell_after_stop", "shell", {
        request: {
          action: "run",
          command: "printf AFTER_STOP",
          profile: "clean",
        },
      }),
      fakeGatewayFinalText("SHELL_FORCE_STOP_OK"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway);
    await active.sendText("Force-stop the stubborn command, then run the follow-up command.");
    await active.sendKeys("Enter");
    await stubbornStarted;
    await active.waitForText("SHELL_FORCE_STOP_OK", TIMEOUT);

    expect(sessionId.length).toBeGreaterThan(0);
    const stopResult = toolResultEnvelope(
      gateway.requests[2]!.body,
      "shell_stubborn_stop",
    );
    expect(stopResult).toContain('\\"state\\":\\"stopped\\"');
    expect(stopResult).not.toContain("termination_indeterminate");
    expect(toolResultEnvelope(
      gateway.requests[3]!.body,
      "shell_after_stop",
    )).toContain("AFTER_STOP");
    const pid = Number(readFileSync(pidPath, "utf8"));
    expect(Number.isSafeInteger(pid) && pid > 0).toBe(true);
    const deadline = Date.now() + 3_000;
    while (Date.now() < deadline && processAlive(pid)) await Bun.sleep(25);
    expect(processAlive(pid)).toBe(false);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "reused provider call ids start distinct captured commands",
  async () => {
    const fixture = createFixture("fx-shell-reused-call-id-");
    const firstMarker = join(fixture.workspace, "first-command.txt");
    const secondMarker = join(fixture.workspace, "second-command.txt");
    const gateway = startFakeGateway([
      fakeGatewayToolCall("reused_shell_call", "shell", {
        request: {
          action: "run",
          command: `printf first > ${JSON.stringify(`${firstMarker}.tmp`)} && mv ${JSON.stringify(`${firstMarker}.tmp`)} ${JSON.stringify(firstMarker)}; sleep 30`,
          profile: "clean",
          yield_time_ms: 0,
        },
      }),
      fakeGatewayFinalText("FIRST_REUSED_CALL_DONE"),
      fakeGatewayToolCall("reused_shell_call", "shell", {
        request: {
          action: "run",
          command: `printf second > ${JSON.stringify(`${secondMarker}.tmp`)} && mv ${JSON.stringify(`${secondMarker}.tmp`)} ${JSON.stringify(secondMarker)}; sleep 30`,
          profile: "clean",
          yield_time_ms: 0,
        },
      }),
      fakeGatewayFinalText("SECOND_REUSED_CALL_DONE"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway);

    await active.sendText("Run the first captured command.");
    await active.sendKeys("Enter");
    await active.waitForReplyAndTurnEnd("FIRST_REUSED_CALL_DONE", TIMEOUT);
    await active.sendText("Run the second captured command.");
    await active.sendKeys("Enter");
    await active.waitForReplyAndTurnEnd("SECOND_REUSED_CALL_DONE", TIMEOUT);

    const firstSessionId = findSessionId(JSON.parse(gateway.requests[1]!.body));
    const secondSessionId = findSessionId(JSON.parse(gateway.requests[3]!.body));
    expect(firstSessionId).not.toBeNull();
    expect(secondSessionId).not.toBeNull();
    expect(firstSessionId).not.toBe(secondSessionId);
    await Promise.all([waitForPath(firstMarker, TIMEOUT), waitForPath(secondMarker, TIMEOUT)]);
    expect(readFileSync(firstMarker, "utf8")).toBe("first");
    expect(readFileSync(secondMarker, "utf8")).toBe("second");

    await active.sendText("/quit");
    expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "overlapping captured shell handles keep lifecycle output isolated",
  async () => {
    const fixture = createFixture("fx-shell-overlap-");
    let firstSessionId = "";
    let secondSessionId = "";
    const gateway = startFakeGateway([
      fakeGatewayToolCall("shell_overlap_first", "shell", {
        request: {
          action: "run",
          command: "sleep 0.4; printf FIRST_OVERLAP",
          profile: "clean",
          yield_time_ms: 0,
        },
      }),
      (body) => {
        firstSessionId = findSessionId(JSON.parse(body)) ?? "";
        return fakeGatewayToolCall("shell_overlap_second", "shell", {
          request: {
            action: "run",
            command: "sleep 0.2; printf SECOND_OVERLAP",
            profile: "clean",
            yield_time_ms: 0,
          },
        });
      },
      (body) => {
        secondSessionId = findSessionId(JSON.parse(body)) ?? "";
        return fakeGatewayToolCall("shell_overlap_wait_first", "shell", {
          request: {
            action: "interact",
            session_id: firstSessionId,
            yield_time_ms: 5_000,
          },
        });
      },
      () => fakeGatewayToolCall("shell_overlap_wait_second", "shell", {
        request: {
          action: "interact",
          session_id: secondSessionId,
          yield_time_ms: 5_000,
        },
      }),
      fakeGatewayFinalText("SHELL_OVERLAP_OK"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway);
    await active.sendText("Run both overlapping managed shell commands.");
    await active.sendKeys("Enter");
    await active.waitForText("SHELL_OVERLAP_OK", TIMEOUT);

    expect(firstSessionId.length).toBeGreaterThan(0);
    expect(secondSessionId.length).toBeGreaterThan(0);
    expect(secondSessionId).not.toBe(firstSessionId);
    const firstResult = toolResultEnvelope(
      gateway.requests[3]!.body,
      "shell_overlap_wait_first",
    );
    const secondResult = toolResultEnvelope(
      gateway.requests[4]!.body,
      "shell_overlap_wait_second",
    );
    expect(firstResult).toContain("FIRST_OVERLAP");
    expect(firstResult).not.toContain("SECOND_OVERLAP");
    expect(secondResult).toContain("SECOND_OVERLAP");
    expect(secondResult).not.toContain("FIRST_OVERLAP");
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "shell TTY execution writes atomically drains final output and closes host state",
  async () => {
    const fixture = createFixture("fx-shell-tty-");
    let sessionId = "";
    const gateway = startFakeGateway([
      fakeGatewayToolCall("shell_tty_run", "shell", {
        request: {
          action: "run",
          command:
            "printf 'TTY_READY\\n'; IFS= read -r line; printf 'TTY_ECHO:%s\\n' \"$line\"",
          profile: "clean",
          tty: true,
          yield_time_ms: 0,
        },
      }),
      (body) => {
        sessionId = findSessionId(JSON.parse(body)) ?? "";
        if (!sessionId) return new Response("missing session id", { status: 500 });
        return fakeGatewayToolCall("shell_tty_interact", "shell", {
          request: {
            action: "interact",
            session_id: sessionId,
            chars: "violet comet\n",
          },
        });
      },
      fakeGatewayFinalText("SHELL_TTY_OK"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway);
    await active.sendText("Run the interactive managed shell flow.");
    await active.sendKeys("Enter");
    await active.waitForText("SHELL_TTY_OK", TIMEOUT);

    expect(sessionId).toMatch(/^shell-[A-Za-z0-9_-]{22}$/);
    const writeResult = toolResultEnvelope(
      gateway.requests[2]!.body,
      "shell_tty_interact",
    );
    expect(writeResult).toContain("TTY_ECHO:violet comet");
    expect(writeResult).toContain('\\"state\\":\\"completed\\"');
    expect(writeResult).toContain('\\"exit_code\\":0');
    const records = terminalRecords(fixture.home);
    expect(records.some((record) =>
      record.session_id === sessionId && record.lifecycle === "closed"
    )).toBe(true);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "session command statuses reclip to the live width instead of the activity cap",
  async () => {
    const fixture = createFixture("fx-shell-session-width-");
    const launchCommand = `echo ${"f".repeat(100)} >/dev/null; sleep 60`;
    let sessionId = "";
    const gateway = startFakeGateway([
      fakeGatewayToolCall("shell_width_run", "shell", {
        request: {
          action: "run",
          command: launchCommand,
          profile: "clean",
          tty: true,
          yield_time_ms: 0,
        },
      }),
      (body) => {
        sessionId = findSessionId(JSON.parse(body)) ?? "";
        if (!sessionId) return new Response("missing session id", { status: 500 });
        return fakeGatewayToolCall("shell_width_observe", "shell", {
          request: { action: "interact", session_id: sessionId, chars: "" },
        });
      },
      (body) => {
        const id = sessionId || findSessionId(JSON.parse(body)) || "";
        return fakeGatewayToolCall("shell_width_stop", "shell", {
          request: { action: "stop", session_id: id },
        });
      },
      fakeGatewayFinalText("WIDTH_FLOW_DONE"),
    ]);
    gateways.push(gateway);
    const session = await TmuxSession.create({
      isolated: true,
      cwd: fixture.workspace,
      env: {
        HOME: fixture.home,
        SHELL: terminalFixtureShell(),
        AI_GATEWAY_API_KEY: "fake-shell-tool-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "yolo",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TRACE_LOG: fixture.tracePath,
        FX_TRACE_SCOPES: "shell,terminal,terminal_client,terminal_host,tool,agent",
      },
      width: 160,
      height: 32,
      stderrPath: fixture.stderrPath,
    });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Run and observe the session.");
    await session.waitForReplyAndTurnEnd("WIDTH_FLOW_DONE", TIMEOUT);
    await session.waitForStableComposer(TIMEOUT);

    // The 126-column activity cap used to freeze these phrases with trailing
    // marks; at 160 columns the full launch command fits and must render
    // without an ellipsis for captured runs, tty runs, and session actions.
    const grid = await session.capturePaneGrid();
    const row = (prefix: string) =>
      grid.map((line) => line.trimEnd()).find((line) => line.startsWith(prefix));
    // The run, the session's input, and its stop share one row with its
    // latest state, so the row is the group's line.
    expect(row("● Stopped ")).toBe("● Stopped echo, sleep · 3 calls ✓");
    expect(row("├ Still running ")).toBeUndefined();
    expect(row("├ Observed ")).toBeUndefined();
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "Ctrl-O shows session launch commands in full while the main view shortens them",
  async () => {
    const fixture = createFixture("fx-shell-full-transcript-width-");
    const words = Array.from({ length: 30 }, (_, index) => `word${index}`).join(" ");
    const launchCommand = `echo ${words} FULL_LAUNCH_TAIL >/dev/null; sleep 60`;
    let sessionId = "";
    const gateway = startFakeGateway([
      fakeGatewayToolCall("shell_full_width_run", "shell", {
        request: {
          action: "run",
          command: launchCommand,
          profile: "clean",
          tty: true,
          yield_time_ms: 0,
        },
      }),
      (body) => {
        sessionId = findSessionId(JSON.parse(body)) ?? "";
        if (!sessionId) return new Response("missing session id", { status: 500 });
        return fakeGatewayToolCall("shell_full_width_observe", "shell", {
          request: { action: "interact", session_id: sessionId, chars: "" },
        });
      },
      (body) => {
        const id = sessionId || findSessionId(JSON.parse(body)) || "";
        return fakeGatewayToolCall("shell_full_width_stop", "shell", {
          request: { action: "stop", session_id: id },
        });
      },
      fakeGatewayFinalText("FULL_WIDTH_FLOW_DONE"),
    ]);
    gateways.push(gateway);
    const session = await TmuxSession.create({
      isolated: true,
      cwd: fixture.workspace,
      env: {
        HOME: fixture.home,
        SHELL: terminalFixtureShell(),
        AI_GATEWAY_API_KEY: "fake-shell-tool-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "yolo",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      },
      width: 100,
      height: 72,
      stderrPath: fixture.stderrPath,
    });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Run and observe the session.");
    await session.waitForReplyAndTurnEnd("FULL_WIDTH_FLOW_DONE", TIMEOUT);
    await session.waitForStableComposer(TIMEOUT);

    // The main view shows the launch command's steps in short form. The
    // run, the session's input, and its stop share one row, whose note stays.
    const mainRows = (await session.capturePaneGrid()).map((line) => line.trimEnd());
    const mainSession = mainRows.find((line) => line.startsWith("● Stopped "));
    expect(mainSession).toBe("● Stopped echo, sleep · 3 calls ✓");
    expect(mainRows.join("\n")).not.toContain("FULL_LAUNCH_TAIL");

    // `interact` carries no command argument, so the Observed heading is the
    // only place Ctrl-O can show the launch command. It must wrap instead of
    // trailing. The heading opens with the tool's mark and ends at a blank
    // row, an argument row ("    key: value") or the tool's time
    // ("    12:00:00").
    const fullObservedHeading = (grid: string[]) => {
      const rows = grid.map((line) => line.trimEnd());
      const start = rows.findIndex((line) => line.startsWith("● Observed "));
      if (start < 0) return null;
      const parts = [rows[start]!.slice("● ".length).trim()];
      for (const line of rows.slice(start + 1)) {
        if (line.trim() === "" || /^ {4}[a-z_]+: /.test(line) || /^ {4}\d{2}:\d{2}:\d{2}\b/.test(line)) break;
        parts.push(line.trim());
      }
      return parts.join(" ");
    };
    const expectedHeading = `Observed ${launchCommand}`;
    const settledFullGrid = async () => {
      const deadline = Date.now() + TIMEOUT;
      let grid = await session.capturePaneGrid();
      while (fullObservedHeading(grid) !== expectedHeading && Date.now() < deadline) {
        await Bun.sleep(50);
        grid = await session.capturePaneGrid();
      }
      return grid;
    };
    await session.sendKeys("C-o");
    await session.waitForText("esc close · pgup/pgdn scroll", TIMEOUT);
    let grid = await settledFullGrid();
    expect(fullObservedHeading(grid), grid.join("\n")).toBe(expectedHeading);
    expect(grid.join("\n")).toContain("action: interact");
    expect(grid.join("\n")).not.toContain("…");

    await session.resizeWindow(60, 72);
    grid = await settledFullGrid();
    expect(fullObservedHeading(grid), grid.join("\n")).toBe(expectedHeading);
    expect(grid.join("\n")).not.toContain("…");

    // Closing Ctrl-O returns to the trailing main view and leaks none of the
    // full-detail rows into scrollback.
    await session.sendKeys("C-o");
    await session.waitForPane((pane) => !pane.includes("esc close · pgup/pgdn scroll"), TIMEOUT);
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).toContain("● Stopped echo, sleep · 3 calls ✓");
    expect(scrollback).not.toContain("FULL_LAUNCH_TAIL");
    expect(scrollback).not.toContain("action: interact");
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "resumed session rows reclip to the live width from recorded launch commands",
  async () => {
    const fixture = createFixture("fx-shell-resume-width-");
    const launchCommand = `echo ${"r".repeat(100)} >/dev/null; sleep 60`;
    let sessionId = "";
    const gateway = startFakeGateway([
      fakeGatewayToolCall("shell_resume_run", "shell", {
        request: {
          action: "run",
          command: launchCommand,
          profile: "clean",
          tty: true,
          yield_time_ms: 0,
        },
      }),
      (body) => {
        sessionId = findSessionId(JSON.parse(body)) ?? "";
        if (!sessionId) return new Response("missing session id", { status: 500 });
        return fakeGatewayToolCall("shell_resume_observe", "shell", {
          request: { action: "interact", session_id: sessionId, chars: "" },
        });
      },
      (body) => {
        const id = sessionId || findSessionId(JSON.parse(body)) || "";
        return fakeGatewayToolCall("shell_resume_stop", "shell", {
          request: { action: "stop", session_id: id },
        });
      },
      fakeGatewayFinalText("RESUME_WIDTH_DONE"),
    ]);
    gateways.push(gateway);
    const session = await TmuxSession.create({
      isolated: true,
      cmd: "/bin/sh -i",
      cwd: fixture.workspace,
      env: {
        HOME: fixture.home,
        SHELL: terminalFixtureShell(),
        AI_GATEWAY_API_KEY: "fake-shell-tool-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "yolo",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TRACE_LOG: fixture.tracePath,
        FX_TRACE_SCOPES: "shell,terminal,terminal_client,terminal_host,tool,agent",
        PS1: "RESUME_SHELL> ",
      },
      width: 160,
      height: 36,
    });
    sessions.push(session);
    await session.waitForText("RESUME_SHELL>", TIMEOUT);
    await session.sendText(`${shellQuote(FX_BIN)} 2>${fixture.stderrPath}; echo "RESUME_EXIT=$?"`);
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("Run and observe the session.");
    await session.waitForReplyAndTurnEnd("RESUME_WIDTH_DONE", TIMEOUT);
    await session.sendText("/quit");
    // The prompt is on screen from the launch line, and that line shows `"RESUME_EXIT=$?"` from the start, so only the
    // shell's line with a number shows that fx has exited.
    const resumeExit = /RESUME_EXIT=(\d+)/;
    expect((await session.waitForText(resumeExit, TIMEOUT)).match(resumeExit)?.[1]).toBe("0");

    const fxSessionIds = rootSessionIds(fixture.home);
    expect(fxSessionIds).toHaveLength(1);

    await session.sendText(`${shellQuote(FX_BIN)} --resume ${fxSessionIds[0]} 2>>${fixture.stderrPath}`);
    await session.waitForText("session resumed", TIMEOUT);
    await session.waitForStableComposer(TIMEOUT);

    // The resumed transcript must rebuild full-width rows: the 120-column
    // activity cap would leave trailing marks, and an unrecorded tty session
    // would fall back to the raw session id.
    const grid = await session.capturePaneGrid();
    const row = (prefix: string) =>
      grid.map((line) => line.trimEnd()).find((line) => line.startsWith(prefix));
    // The run, the session's input, and its stop share one row with its
    // latest state, so the row is the group's line.
    expect(row("● Stopped ")).toBe("● Stopped echo, sleep · 3 calls ✓");
    expect(row("├ Still running ")).toBeUndefined();
    expect(row("├ Observed ")).toBeUndefined();
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "shell TTY writes advance one runtime-owned cursor without duplicate output",
  async () => {
    const fixture = createFixture("fx-shell-tty-cursor-");
    let sessionId = "";
    const gateway = startFakeGateway([
      fakeGatewayToolCall("shell_tty_cursor_run", "shell", {
        request: {
          action: "run",
          command:
            "printf 'CURSOR_READY\\n'; IFS= read -r _; printf 'CURSOR_FIRST\\n'; IFS= read -r _; printf 'CURSOR_SECOND\\n'",
          profile: "clean",
          tty: true,
          yield_time_ms: 0,
        },
      }),
      (body) => {
        sessionId = findSessionId(JSON.parse(body)) ?? "";
        if (!sessionId) return new Response("missing session id", { status: 500 });
        return fakeGatewayToolCall("shell_tty_cursor_interact", "shell", {
          request: {
            action: "interact",
            session_id: sessionId,
            chars: "continue\n",
            yield_time_ms: 0,
          },
        });
      },
      () => fakeGatewayToolCall("shell_tty_cursor_interact_two", "shell", {
        request: {
          action: "interact",
          session_id: sessionId,
          chars: "next\n",
        },
      }),
      fakeGatewayFinalText("SHELL_TTY_CURSOR_OK"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway);
    await active.sendText("Run the TTY cursor flow.");
    await active.sendKeys("Enter");
    await active.waitForText("SHELL_TTY_CURSOR_OK", TIMEOUT);

    const first = toolResultEnvelope(
      gateway.requests[2]!.body,
      "shell_tty_cursor_interact",
    );
    const second = toolResultEnvelope(
      gateway.requests[3]!.body,
      "shell_tty_cursor_interact_two",
    );
    expect(first).toContain("CURSOR_FIRST");
    expect(first).not.toContain("CURSOR_SECOND");
    expect(second).toContain("CURSOR_SECOND");
    expect(second).not.toContain("CURSOR_FIRST");
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "shell interact sends exact control characters",
  async () => {
    const fixture = createFixture("fx-shell-tty-control-");
    let sessionId = "";
    const gateway = startFakeGateway([
      fakeGatewayToolCall("shell_tty_control_run", "shell", {
        request: {
          action: "run",
          command:
            "python3 -u -c 'import signal,sys; signal.signal(signal.SIGINT, lambda *_: (print(\"TTY_INTERRUPT_SEEN\", flush=True), sys.exit(0))); print(\"TTY_INTERRUPT_READY\", flush=True); signal.pause()'",
          profile: "clean",
          tty: true,
          yield_time_ms: 0,
        },
      }),
      (body) => {
        sessionId = findSessionId(JSON.parse(body)) ?? "";
        if (!sessionId) return new Response("missing session id", { status: 500 });
        return fakeGatewayToolCall("shell_tty_control_ready", "shell", {
          request: {
            action: "interact",
            session_id: sessionId,
            yield_time_ms: 5_000,
          },
        });
      },
      () => {
        return fakeGatewayToolCall("shell_tty_control_interact", "shell", {
          request: {
            action: "interact",
            session_id: sessionId,
            chars: "\u0003",
            yield_time_ms: 5_000,
          },
        });
      },
      fakeGatewayFinalText("SHELL_TTY_CONTROL_OK"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway);
    await active.sendText("Interrupt the exact managed TTY through Shell input.");
    await active.sendKeys("Enter");
    await active.waitForText("SHELL_TTY_CONTROL_OK", TIMEOUT);

    const ready = toolResultEnvelope(
      gateway.requests[2]!.body,
      "shell_tty_control_ready",
    );
    expect(ready).toContain("TTY_INTERRUPT_READY");
    const result = toolResultEnvelope(
      gateway.requests[3]!.body,
      "shell_tty_control_interact",
    );
    expect(result).toContain("TTY_INTERRUPT_SEEN");
    expect(result).toContain('\\"state\\":\\"completed\\"');
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "shell TTY timeout stops the owned process and reports the deadline",
  async () => {
    const fixture = createFixture("fx-shell-tty-timeout-");
    let sessionId = "";
    const gateway = startFakeGateway([
      fakeGatewayToolCall("shell_tty_timeout_run", "shell", {
        request: {
          action: "run",
          command: "printf 'TTY_TIMEOUT_READY\\n'; sleep 30",
          profile: "clean",
          tty: true,
          yield_time_ms: 0,
          timeout_ms: 250,
        },
      }),
      (body) => {
        sessionId = findSessionId(JSON.parse(body)) ?? "";
        return fakeGatewayToolCall("shell_tty_timeout_wait", "shell", {
          request: {
            action: "interact",
            session_id: sessionId,
            yield_time_ms: 5_000,
          },
        });
      },
      fakeGatewayFinalText("SHELL_TTY_TIMEOUT_OK"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway);
    await active.sendText("Run the managed TTY timeout flow.");
    await active.sendKeys("Enter");
    await active.waitForText("SHELL_TTY_TIMEOUT_OK", TIMEOUT);

    expect(sessionId.length).toBeGreaterThan(0);
    const waitResult = toolResultEnvelope(
      gateway.requests[2]!.body,
      "shell_tty_timeout_wait",
    );
    expect(waitResult).toContain('\\"state\\":\\"completed\\"');
    expect(waitResult).toContain('\\"error\\":\\"TimeoutExpired\\"');
    expect(waitResult).not.toContain("termination_indeterminate");
    const record = terminalRecords(fixture.home).find((candidate) =>
      candidate.session_id === sessionId
    );
    expect(record?.timed_out).toBe(true);
    expect(record?.lifecycle).toBe("closed");
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  TIMEOUT,
);

test("shell TTY timeout stops a nested interactive shell before its next command", async () => {
  const fixture = createFixture("fx-shell-tty-timeout-tree-");
  const pidFile = join(fixture.root, "nested-shell.pid");
  const marker = join(fixture.root, "after-timeout");
  const gateway = startFakeGateway([
    // An interactive bash moves itself and its job out of the terminal's
    // process group, so killing only that group leaves it to run `touch`.
    ttyRun(
      "shell_tty_tree_timeout_run",
      `bash --norc --noprofile -i -c 'printf %s $$ > ${pidFile}; sleep 3; touch ${marker}'`,
      { yield_time_ms: 30_000, timeout_ms: 1_000 },
    ),
    fakeGatewayFinalText("TREE_TIMEOUT_DONE"),
  ]);
  gateways.push(gateway);

  const result = await runFx(["ask", "--json", "Run the nested shell."], {
    cwd: fixture.workspace,
    env: askEnv(fixture, gateway),
    timeoutMs: TIMEOUT,
  });
  expect(result.code).toBe(0);
  const runResult = toolResultEnvelope(gateway.requests[1]!.body, "shell_tty_tree_timeout_run");
  expect(runResult).toContain('\\"error\\":\\"TimeoutExpired\\"');
  await waitUntilGone([Number(readFileSync(pidFile, "utf8"))], 1_000);
  expect(existsSync(marker)).toBe(false);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())(
  "quit ends a managed TTY and resume reports it as ended",
  async () => {
    const fixture = createFixture("fx-shell-tty-resume-");
    let sessionId = "";
    const gateway = startFakeGateway([
      ttyRun(
        "shell_tty_resume_run",
        "printf 'TTY_RESUME_READY\\n'; sleep 37.25",
        { yield_time_ms: 0 },
      ),
      (body) => {
        sessionId = findSessionId(JSON.parse(body)) ?? "";
        return fakeGatewayFinalText("SHELL_TTY_RESUME_STARTED");
      },
      () => fakeGatewayToolCall("shell_tty_resume_interact", "shell", {
        request: { action: "interact", session_id: sessionId, chars: "x" },
      }),
      () => fakeGatewayToolCall("shell_tty_resume_stop", "shell", {
        request: { action: "stop", session_id: sessionId, force: true },
      }),
      fakeGatewayFinalText("SHELL_TTY_RESUME_OK"),
    ]);
    gateways.push(gateway);

    const first = await launch(fixture, gateway);
    await first.sendText("Start the managed TTY.");
    await first.waitForReplyAndTurnEnd("SHELL_TTY_RESUME_STARTED", TIMEOUT);
    expect(sessionId).toMatch(/^shell-[A-Za-z0-9_-]{22}$/);
    const shellPid = await waitForRecordedPid(fixture.home, sessionId);
    expect(processAlive(shellPid)).toBe(true);
    await first.sendText("/quit");
    expect(await first.waitForSessionEnd(TIMEOUT)).toBe(true);

    // The terminal belonged to the fx process and ended with it, with no prompt.
    await waitUntilGone([shellPid, ...processesMatching("sleep 37.25")], 1_000);
    expect(terminalRecord(fixture.home, sessionId).lifecycle).toBe("lost");
    expectNoTerminalHostDaemon(fixture);

    const resumed = await launch(
      fixture,
      gateway,
      `${shellQuote(FX_BIN)} --resume last`,
    );
    await resumed.sendText("Use the earlier managed TTY.");
    await resumed.waitForText("SHELL_TTY_RESUME_OK", TIMEOUT);

    // Neither interact nor stop reattaches; both tell the agent to start anew.
    for (const [index, id] of [
      [3, "shell_tty_resume_interact"],
      [4, "shell_tty_resume_stop"],
    ] as const) {
      const result = toolResultEnvelope(gateway.requests[index]!.body, id);
      expect(result).toContain("TerminalEnded");
      expect(result).toContain("ended when the fx process that started it exited");
      expect(result).toContain("Start a new terminal");
    }
    // The transcript shows why the terminal is gone.
    expect(await resumed.captureFullScrollback()).toContain("ended when fx exited");
    expect(terminalRecord(fixture.home, sessionId).lifecycle).toBe("lost");
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test("fx ask exit ends its TTY terminal within one second", async () => {
  const fixture = createFixture("fx-shell-tty-ask-exit-");
  let sessionId = "";
  const gateway = startFakeGateway([
    ttyRun("shell_tty_ask_run", "sleep 37.25", { yield_time_ms: 0 }),
    (body) => {
      sessionId = findSessionId(JSON.parse(body)) ?? "";
      return fakeGatewayFinalText("ASK_TTY_STARTED");
    },
  ]);
  gateways.push(gateway);

  const result = await runFx(["ask", "--json", "Start a long TTY."], {
    cwd: fixture.workspace,
    env: askEnv(fixture, gateway),
    timeoutMs: TIMEOUT,
  });
  const exitedAt = Date.now();
  expect(result.code).toBe(0);
  expect(JSON.parse(result.stdout).output).toBe("ASK_TTY_STARTED");
  expect(sessionId).toMatch(/^shell-[A-Za-z0-9_-]{22}$/);

  // fx may exit before the launcher records the shell pid.
  const shellPid = recordedPid(fixture.home, sessionId);
  // Match the exact command line of a duration nothing else uses, so other
  // processes that merely mention it do not count.
  const sleepers = processesMatching("sleep 37.25", { exact: true });
  for (const pid of [...(shellPid === null ? [] : [shellPid]), ...sleepers]) {
    if (!processAlive(pid)) continue;
    await waitUntilGone([pid], Math.max(0, 1_000 - (Date.now() - exitedAt)));
  }
  if (shellPid !== null) expect(processAlive(shellPid)).toBe(false);
  expect(terminalRecord(fixture.home, sessionId).lifecycle).toBe("lost");
  expectNoTerminalHostDaemon(fixture);
  expect(readFileSync(fixture.tracePath, "utf8")).toContain(
    "ended 1 terminal(s) for process exit",
  );
}, TIMEOUT);

test("TTY runs in the requested cwd on a real PTY and reports the exact exit", async () => {
  const fixture = createFixture("fx-shell-tty-pty-");
  const nested = join(fixture.workspace, "nested");
  mkdirSync(nested);
  const gateway = startFakeGateway([
    ttyRun(
      "shell_tty_pty_run",
      "printf 'CWD:%s\\n' \"$PWD\"; " +
        "if [ -t 0 ] && [ -t 1 ]; then printf 'PTY:yes\\n'; fi; " +
        "printf 'SIZE:%s\\n' \"$(stty size)\"; exit 7",
      { cwd: nested, yield_time_ms: 30_000 },
    ),
    fakeGatewayFinalText("PTY_DONE"),
  ]);
  gateways.push(gateway);

  const result = await runFx(["ask", "--json", "Probe the PTY."], {
    cwd: fixture.workspace,
    env: askEnv(fixture, gateway),
    timeoutMs: TIMEOUT,
  });
  expect(result.code).toBe(0);
  const envelope = toolResultEnvelope(gateway.requests[1]!.body, "shell_tty_pty_run");
  expect(envelope).toContain(`CWD:${nested}`);
  expect(envelope).toContain("PTY:yes");
  expect(envelope).toContain("SIZE:24 80");
  expect(envelope).toContain('\\"exit_code\\":7');
  expect(envelope).toContain('\\"backend\\":\\"tty\\"');
}, TIMEOUT);

test.skipIf(!tmuxAvailable())(
  "another fx process can neither drive nor end a running owner's terminal",
  async () => {
    const fixture = createFixture("fx-shell-tty-owner-");
    let ownerTerminal = "";
    const ownerGateway = startFakeGateway([
      ttyRun("shell_tty_owner_run", "sleep 41.5", { yield_time_ms: 0 }),
      (body) => {
        ownerTerminal = findSessionId(JSON.parse(body)) ?? "";
        return fakeGatewayFinalText("OWNER_TTY_STARTED");
      },
    ]);
    gateways.push(ownerGateway);
    const owner = await launch(fixture, ownerGateway);
    await owner.sendText("Start the owned TTY.");
    await owner.waitForText("OWNER_TTY_STARTED", TIMEOUT);
    const shellPid = await waitForRecordedPid(fixture.home, ownerTerminal);

    const intruderGateway = startFakeGateway([
      () => fakeGatewayToolCall("intruder_interact", "shell", {
        request: { action: "interact", session_id: ownerTerminal, chars: "exit\n" },
      }),
      () => fakeGatewayToolCall("intruder_stop", "shell", {
        request: { action: "stop", session_id: ownerTerminal, force: true },
      }),
      fakeGatewayFinalText("INTRUDER_DONE"),
    ]);
    gateways.push(intruderGateway);
    const intruder = await runFx(["ask", "--json", "Touch the other terminal."], {
      cwd: fixture.workspace,
      env: askEnv(fixture, intruderGateway),
      timeoutMs: TIMEOUT,
    });
    expect(intruder.code).toBe(0);
    const intrusion = JSON.parse(intruder.stdout) as {
      tool_calls: Array<{ name: string; status: string }>;
    };
    expect(intrusion.tool_calls.map(({ status }) => status)).toEqual(["error", "error"]);

    // The other process exited, but this terminal is still owned and running.
    await Bun.sleep(300);
    expect(processAlive(shellPid)).toBe(true);
    expect(terminalRecord(fixture.home, ownerTerminal).lifecycle).toBe("running");

    await owner.sendText("/quit");
    expect(await owner.waitForSessionEnd(TIMEOUT)).toBe(true);
    await waitUntilGone([shellPid], 1_000);
    expect(terminalRecord(fixture.home, ownerTerminal).lifecycle).toBe("lost");
  },
  60_000,
);

test("TTY stop reaches a background job the terminal started", async () => {
  const fixture = createFixture("fx-shell-tty-signal-");
  const pidFile = join(fixture.root, "background.pid");
  let sessionId = "";
  const gateway = startFakeGateway([
    ttyRun(
      "shell_tty_signal_run",
      `sleep 43.5 & printf '%s' "$!" > ${JSON.stringify(`${pidFile}.$$.tmp`)} && mv ${JSON.stringify(`${pidFile}.$$.tmp`)} ${JSON.stringify(pidFile)}; printf 'BG_READY\\n'; wait`,
      { yield_time_ms: 0 },
    ),
    async (body) => {
      sessionId = findSessionId(JSON.parse(body)) ?? "";
      await waitForPath(pidFile, TIMEOUT);
      return fakeGatewayToolCall("shell_tty_signal_stop", "shell", {
        request: { action: "stop", session_id: sessionId, force: true },
      });
    },
    fakeGatewayFinalText("SIGNAL_DONE"),
  ]);
  gateways.push(gateway);

  const result = await runFx(["ask", "--json", "Stop the background job."], {
    cwd: fixture.workspace,
    env: askEnv(fixture, gateway),
    timeoutMs: TIMEOUT,
  });
  expect(result.code).toBe(0);
  const stopResult = toolResultEnvelope(gateway.requests[2]!.body, "shell_tty_signal_stop");
  expect(stopResult).toContain('\\"state\\":\\"stopped\\"');
  const backgroundPid = Number(readFileSync(pidFile, "utf8"));
  await waitUntilGone([backgroundPid], 1_000);
  expect(terminalRecord(fixture.home, sessionId).lifecycle).toBe("closed");
}, TIMEOUT);

test("the full terminal budget starts, refuses one more, and ends together at exit", async () => {
  const fixture = createFixture("fx-shell-tty-capacity-");
  const budget = 64;
  const responses: Parameters<typeof startFakeGateway>[0] = [];
  for (let index = 0; index <= budget; index += 1) {
    responses.push(ttyRun(`shell_tty_capacity_${index}`, "sleep 45.75", { yield_time_ms: 0 }));
  }
  responses.push(fakeGatewayFinalText("CAPACITY_DONE"));
  const gateway = startFakeGateway(responses);
  gateways.push(gateway);

  const result = await runFx(["ask", "--json", "Fill the terminal budget."], {
    cwd: fixture.workspace,
    env: { ...askEnv(fixture, gateway), FX_MAX_AGENT_STEPS: "100" },
    timeoutMs: 120_000,
  });
  const exitedAt = Date.now();
  expect(result.code).toBe(0);
  const statuses = (JSON.parse(result.stdout) as {
    tool_calls: Array<{ status: string }>;
  }).tool_calls.map(({ status }) => status);
  expect(statuses.slice(0, budget).every((status) => status === "success")).toBe(true);
  expect(statuses[budget]).toBe("error");
  expect(toolResultEnvelope(gateway.requests[budget + 1]!.body, `shell_tty_capacity_${budget}`))
    .toContain("Capacity");

  const records = terminalRecords(fixture.home);
  expect(records).toHaveLength(budget);
  // A terminal still starting when fx exits has no shell pid yet; its
  // command is still found by name below.
  const shellPids = records.flatMap((record) => pidOf(record) ?? []);
  await waitUntilGone(
    [...shellPids, ...processesMatching("sleep 45.75")],
    Math.max(0, 1_500 - (Date.now() - exitedAt)),
  );
  expect(records.every((record) => record.lifecycle === "lost")).toBe(true);
}, 150_000);

test("a process an ended terminal left in its session ends at exit after a full budget of later terminals", async () => {
  const fixture = createFixture("fx-shell-tty-kept-slot-");
  const budget = 64;
  const pidFile = join(fixture.root, "left.pid");
  // The command ends at once and leaves a process that ignores the hangup in
  // the terminal's session, so the host keeps the terminal's launcher.
  const responses: Parameters<typeof startFakeGateway>[0] = [
    ttyRun(
      "shell_tty_kept_slot_left",
      `nohup sleep 47.25 >/dev/null 2>&1 & printf '%s' "$!" > ${JSON.stringify(`${pidFile}.tmp`)} && mv ${JSON.stringify(`${pidFile}.tmp`)} ${JSON.stringify(pidFile)}; disown; exit 0`,
      { yield_time_ms: 30_000 },
    ),
  ];
  // A full budget of terminals that end at once: the last one needs a slot
  // that a gone terminal held.
  for (let index = 0; index < budget; index += 1) {
    responses.push(ttyRun(`shell_tty_kept_slot_${index}`, "true", { yield_time_ms: 30_000 }));
  }
  responses.push(fakeGatewayFinalText("KEPT_SLOT_DONE"));
  const gateway = startFakeGateway(responses);
  gateways.push(gateway);

  const result = await runFx(["ask", "--json", "Leave a process, then run a full budget of terminals."], {
    cwd: fixture.workspace,
    env: { ...askEnv(fixture, gateway), FX_MAX_AGENT_STEPS: "100" },
    timeoutMs: 120_000,
  });
  const exitedAt = Date.now();
  expect(result.code).toBe(0);
  const statuses = (JSON.parse(result.stdout) as {
    tool_calls: Array<{ status: string }>;
  }).tool_calls.map(({ status }) => status);
  expect(statuses).toHaveLength(budget + 1);
  expect(statuses.every((status) => status === "success")).toBe(true);

  const leftPid = Number(readFileSync(pidFile, "utf8"));
  expect(leftPid).toBeGreaterThan(0);
  await waitUntilGone([leftPid], Math.max(0, 1_500 - (Date.now() - exitedAt)));
}, 150_000);

test("a tty command gets its access as FX_SOCKET and FX_TOKEN beside the older names only on dev with experimental.child_cooperation on, never an outer fx's, and with it off a person's own FX_SOCKET and FX_TOKEN, never an outer fx's", async () => {
  // An outer fx with the experiment on gave its command the same access under
  // both pairs, and that command started this fx.
  const outer = { FX_SOCKET: "/tmp/fx-mcp-outer/s", FX_TOKEN: "outer-token", FX_MCP_CALL_SOCKET: "/tmp/fx-mcp-outer/s", FX_MCP_CALL_TOKEN: "outer-token" };
  // A person's own FX_SOCKET and FX_TOKEN, for another tool.
  const own = { ...outer, FX_SOCKET: "/tmp/own-tool/s", FX_TOKEN: "own-token" };
  const cases = [
    { name: "on", on: true, inherited: outer },
    { name: "off-own", on: false, inherited: own },
    { name: "off-outer", on: false, inherited: outer },
  ];
  for (const { name, on, inherited } of cases) {
    const fixture = createFixture(`fx-tty-names-${name}-`);
    if (on) enableChildCooperation(fixture.home);
    const gateway = startFakeGateway([
      ttyRun("shell_tty_names", "printf 'NAMES=%s|%s|%s|%s|\\n' \"${FX_SOCKET-unset}\" \"${FX_TOKEN-unset}\" \"${FX_MCP_CALL_SOCKET-unset}\" \"${FX_MCP_CALL_TOKEN-unset}\""),
      fakeGatewayFinalText("TTY_NAMES_DONE"),
    ]);
    gateways.push(gateway);
    const result = await runFx(["ask", "--json", "Show the terminal's names."], {
      cwd: fixture.workspace,
      env: { ...askEnv(fixture, gateway), ...inherited },
      timeoutMs: TIMEOUT,
    });
    expect({ name, code: result.code }).toEqual({ name, code: 0 });
    const output = toolResultEnvelope(gateway.requests[1]!.body, "shell_tty_names");
    // The output, not the command's own text, whose values are `%s`.
    const values = output.match(/NAMES=(\/[^|]*|unset)\|([^|]*)\|([^|]*)\|([^|]*)\|/)?.slice(1);
    expect({ name, found: values !== undefined }).toEqual({ name, found: true });
    const [socket, token, olderSocket, olderToken] = values!;
    if (on && buildChannel === "dev") {
      expect(olderSocket).toStartWith("/");
      expect(olderSocket).not.toBe("/tmp/fx-mcp-outer/s");
      expect(olderToken).toMatch(/^[0-9a-f]{64}$/);
      expect({ socket, token }).toEqual({ socket: olderSocket, token: olderToken });
    } else if (inherited === own) {
      // fx leaves a person's own new names as they are, and with no MCP tools
      // the bridge registers no command (mcp-stdio.test.ts has the case with tools).
      expect([socket, token, olderSocket, olderToken]).toEqual(["/tmp/own-tool/s", "own-token", "unset", "unset"]);
    } else {
      // New names that hold the older names' values are the outer fx's, and go with them.
      expect([socket, token, olderSocket, olderToken]).toEqual(["unset", "unset", "unset", "unset"]);
    }
  }
}, TIMEOUT * 3);

test("[dev-experiment:child_cooperation] FX_SESSION_ID is exported in interactive terminals and cleared for unsaved runs, and the outer chat stays in FX_PARENT_SESSION_ID", async () => {
  const fixture = createFixture("fx-session-id-tty-");
  enableChildCooperation(fixture.home);
  const ttyGateway = startFakeGateway([
    ttyRun("shell_tty_sid", "printf 'TTY_SID=%s TTY_PARENT=%s\\n' \"$FX_SESSION_ID\" \"${FX_PARENT_SESSION_ID-unset}\""),
    fakeGatewayFinalText("TTY_SID_DONE"),
  ]);
  gateways.push(ttyGateway);

  const saved = await runFx(["ask", "--json", "Check TTY session id."], {
    cwd: fixture.workspace,
    env: { ...askEnv(fixture, ttyGateway), FX_SESSION_ID: "outer-inherited-session" },
    timeoutMs: TIMEOUT,
  });
  expect(saved.code).toBe(0);
  const [savedSessionId] = rootSessionIds(fixture.home);
  expect(savedSessionId).toBeDefined();
  const ttyOutput = toolResultEnvelope(ttyGateway.requests[1]!.body, "shell_tty_sid");
  expect(ttyOutput).toContain(`TTY_SID=${savedSessionId} TTY_PARENT=outer-inherited-session`);
  expect(ttyOutput).not.toContain("TTY_SID=outer-inherited-session");

  const unsavedGateway = startFakeGateway([
    fakeGatewayToolCall("shell_unsaved_clean", "shell", {
      request: {
        action: "run",
        command: "printf 'UNSAVED_CLEAN=%s/%s' \"${FX_SESSION_ID-unset}\" \"${FX_PARENT_SESSION_ID-unset}\"",
        profile: "clean",
      },
    }),
    fakeGatewayToolCall("shell_unsaved_user", "shell", {
      request: {
        action: "run",
        command: "printf 'UNSAVED_USER=%s/%s' \"${FX_SESSION_ID-unset}\" \"${FX_PARENT_SESSION_ID-unset}\"",
        profile: "user",
      },
    }),
    fakeGatewayFinalText("UNSAVED_SID_DONE"),
  ]);
  gateways.push(unsavedGateway);

  const unsaved = await runFx(["ask", "--no-save", "--json", "Check unsaved session id."], {
    cwd: fixture.workspace,
    env: { ...askEnv(fixture, unsavedGateway), FX_SESSION_ID: "outer-inherited-session" },
    timeoutMs: TIMEOUT,
  });
  expect(unsaved.code).toBe(0);
  expect(toolResultEnvelope(unsavedGateway.requests[1]!.body, "shell_unsaved_clean")).toContain(
    "UNSAVED_CLEAN=unset/outer-inherited-session",
  );
  expect(toolResultEnvelope(unsavedGateway.requests[2]!.body, "shell_unsaved_user")).toContain(
    "UNSAVED_USER=unset/outer-inherited-session",
  );
}, TIMEOUT);

/// A workspace script that sends `fx session status` twice, each after the
/// test creates a go file, then ends after the last one. The script builds
/// the mark, so the row's own line, which shows the command the model
/// wrote, never holds it.
function writeStatusScript(workspace: string): void {
  writeFileSync(
    join(workspace, "status.sh"),
    [
      "mark=STATUS",
      '"$FX_BIN" session status "$mark-MARK one" || exit 9',
      "while [ ! -f go1 ]; do sleep 0.05; done",
      '"$FX_BIN" session status "$mark-MARK two" || exit 9',
      "while [ ! -f go2 ]; do sleep 0.05; done",
      "printf 'status script done\\n'",
    ].join("\n") + "\n",
    { mode: 0o755 },
  );
}

test.skipIf(!tmuxAvailable())(
  "[dev-experiment:child_cooperation] a command's fx session status shows dim after its running row's own line, a newer one takes its place, and the row's end takes it away",
  async () => {
    const fixture = createFixture("fx-shell-status-row-");
    enableChildCooperation(fixture.home);
    writeStatusScript(fixture.workspace);
    const gateway = startFakeGateway([
      fakeGatewayToolCall("shell_status", "shell", {
        request: { action: "run", command: "./status.sh", profile: "clean", yield_time_ms: 60_000 },
      }),
      fakeGatewayFinalText("STATUS_ROW_DONE"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway);
    await active.sendText("Run the status script.");
    await active.sendKeys("Enter");

    const first = await active.waitForPane((pane) => pane.includes("STATUS-MARK one"), TIMEOUT);
    const firstRow = first.split("\n").filter((line) => line.includes("STATUS-MARK"));
    expect(firstRow).toHaveLength(1);
    expect(firstRow[0]!.trimEnd()).toMatch(/Running .*status\.sh \u00b7 STATUS-MARK one$/);
    // The status is dim, as the row's verb is.
    const escapes = await active.capturePaneEscapes();
    const styleBefore = (marker: string) =>
      [...escapes.slice(0, escapes.indexOf(marker)).matchAll(/\x1b\[[0-9;]*m/g)].at(-1)?.[0];
    expect(styleBefore("Running ")).toBeDefined();
    expect(styleBefore(" \u00b7 STATUS-MARK one")).toBe(styleBefore("Running "));

    writeFileSync(join(fixture.workspace, "go1"), "");
    const second = await active.waitForPane((pane) => pane.includes("STATUS-MARK two"), TIMEOUT);
    expect(second).not.toContain("STATUS-MARK one");
    expect(second.split("\n").filter((line) => line.includes("STATUS-MARK"))).toHaveLength(1);

    writeFileSync(join(fixture.workspace, "go2"), "");
    await active.waitForReplyAndTurnEnd("STATUS_ROW_DONE", TIMEOUT);
    const scrollback = await active.captureFullScrollback();
    expect(scrollback).not.toContain("STATUS-MARK");
    expect(scrollback).toMatch(/Ran .*status\.sh/);
    // The model reads the command's output, never its status.
    expect(toolResultEnvelope(gateway.requests[1]!.body, "shell_status")).toContain("status script done");
    for (const request of gateway.requests) expect(request.body).not.toContain("STATUS-MARK");
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "[dev-experiment:child_cooperation] fx ask in a terminal shows a command's fx session status after its running row, as the TUI does, and the row's end takes it away",
  async () => {
    const fixture = createFixture("fx-shell-status-ask-");
    enableChildCooperation(fixture.home);
    writeStatusScript(fixture.workspace);
    const gateway = startFakeGateway([
      fakeGatewayToolCall("ask_status", "shell", {
        request: { action: "run", command: "./status.sh", profile: "clean", yield_time_ms: 60_000 },
      }),
      fakeGatewayFinalText("ASK_STATUS_DONE"),
    ]);
    gateways.push(gateway);
    const ask = [FX_BIN, "ask", "Run the status script."].map(shellQuote).join(" ");
    const session = await TmuxSession.create({
      isolated: true,
      cmd: `/bin/sh -c ${shellQuote(`${ask}; printf '\\n__FX_EXIT_%s__\\n' "$?"`)}`,
      cwd: fixture.workspace,
      env: askEnv(fixture, gateway),
      width: 120,
      height: 32,
      remainOnExit: true,
    });
    sessions.push(session);

    const first = await session.waitForPane((pane) => pane.includes("STATUS-MARK one"), TIMEOUT);
    const firstRow = first.split("\n").filter((line) => line.includes("STATUS-MARK"));
    expect(firstRow).toHaveLength(1);
    expect(firstRow[0]!.trimEnd()).toMatch(/Running .*status\.sh \u00b7 STATUS-MARK one$/);

    writeFileSync(join(fixture.workspace, "go1"), "");
    const second = await session.waitForPane((pane) => pane.includes("STATUS-MARK two"), TIMEOUT);
    expect(second).not.toContain("STATUS-MARK one");

    writeFileSync(join(fixture.workspace, "go2"), "");
    await session.waitForText("__FX_EXIT_0__", TIMEOUT);
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).not.toContain("STATUS-MARK");
    // fx ask's row keeps its verb when its call ends, with no status after it.
    const rows = scrollback.split("\n").map((line) => line.trimEnd()).filter((line) => /^[●├└] /.test(line));
    expect(rows).toEqual(["● Running ./status.sh"]);
    expect(scrollback).toContain("ASK_STATUS_DONE");
    for (const request of gateway.requests) expect(request.body).not.toContain("STATUS-MARK");
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "[dev-experiment:child_cooperation] a subagent's command's fx session status shows on that command's own row on the subagent's screen, and goes when the command ends",
  async () => {
    const fixture = createFixture("fx-shell-status-child-");
    enableChildCooperation(fixture.home);
    writeStatusScript(fixture.workspace);
    const childBodies: string[] = [];
    const gateway = startDynamicFakeGateway((body) => {
      if (!body.includes("MAIN_STATUS_PROMPT")) {
        childBodies.push(body);
        if (body.includes('"child_status"')) return fakeGatewayFinalText("CHILD_STATUS_DONE");
        return fakeGatewayToolCall("child_status", "shell", {
          request: { action: "run", command: "./status.sh", profile: "clean", yield_time_ms: 60_000 },
        });
      }
      if (body.includes("Subagent report")) return fakeGatewayFinalText("REPORT_NOTED");
      if (body.includes('"main_child"')) return fakeGatewayFinalText("DISPATCHED");
      return fakeGatewayToolCall("main_child", "subagent", {
        request: { action: "message", agent: "builder", message: "CHILD_STATUS_TASK run the script" },
      });
    });
    gateways.push(gateway);
    const active = await launch(fixture, gateway);
    await active.sendText("MAIN_STATUS_PROMPT");
    await active.sendKeys("Enter");
    await active.waitForReplyAndTurnEnd("DISPATCHED", TIMEOUT);
    await waitForCondition(() => childBodies.length > 0, TIMEOUT);

    // The subagent's screen, opened from the agent list: Down opens it on
    // main's row, the next Down selects the subagent, and Enter switches.
    await active.sendKeys("Down");
    await active.waitForPane((pane) => pane.includes("esc back") && /[├└] builder /.test(pane), TIMEOUT);
    await active.sendKeys("Down");
    await active.waitForText("enter switch", TIMEOUT);
    await active.sendKeys("Enter");
    const first = await active.waitForPane(
      (pane) => pane.includes("STATUS-MARK one") && !pane.includes("esc back"),
      TIMEOUT,
    );
    const firstRow = first.split("\n").filter((line) => line.includes("STATUS-MARK"));
    expect(firstRow).toHaveLength(1);
    expect(firstRow[0]!.trimEnd()).toMatch(/Running .*status\.sh \u00b7 STATUS-MARK one$/);

    writeFileSync(join(fixture.workspace, "go1"), "");
    const second = await active.waitForPane((pane) => pane.includes("STATUS-MARK two"), TIMEOUT);
    expect(second).not.toContain("STATUS-MARK one");

    writeFileSync(join(fixture.workspace, "go2"), "");
    const ended = await active.waitForPane((pane) => pane.includes("CHILD_STATUS_DONE"), TIMEOUT);
    expect(ended).not.toContain("STATUS-MARK");
    expect(ended).toMatch(/Ran .*status\.sh/);
    // The child's model reads the command's output, never its status.
    for (const body of childBodies) expect(body).not.toContain("STATUS-MARK");
    expect(childBodies.some((body) => body.includes("status script done"))).toBe(true);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  TIMEOUT * 2,
);

describe("shell pre-launch failure errors", () => {
  const NOT_DIR_RE = /NotDir|not a directory|ENOTDIR/i;
  const ACCESS_DENIED_RE = /AccessDenied|access denied|permission denied|EACCES|EPERM/i;
  const NOT_FOUND_RE = /FileNotFound|no such file|ENOENT/i;
  const SCOPED_RULES_DEFER_MARKER = "Scoped project instructions were added before execution";

  type IsolatedShellEnv = {
    home: string;
    workspace: string;
    tracePath: string;
  };

  type ToolOutcome = {
    raw: string;
    stripped: string;
    parsed: Record<string, unknown> | null;
    status: string | undefined;
    commandResult: Record<string, unknown> | undefined;
    returnedRunning: boolean;
  };

  function isJsonRecord(value: unknown): value is Record<string, unknown> {
    return value !== null && typeof value === "object" && !Array.isArray(value);
  }

  function tryParseJsonObject(text: string): Record<string, unknown> | null {
    if (!text.startsWith("{")) return null;
    try {
      const parsed: unknown = JSON.parse(text);
      return isJsonRecord(parsed) ? parsed : null;
    } catch (error) {
      if (error instanceof SyntaxError) return null;
      throw error;
    }
  }

  function mulberry32(seed: number): () => number {
    let state = seed >>> 0;
    return () => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }

  function createIsolatedShellEnv(permissionMode: "yolo" | "auto" = "yolo"): IsolatedShellEnv {
    const home = realpathSync(createIsolatedTestHome());
    const fxHome = join(home, ".fx");
    const workspace = join(home, "workspace");
    const tracePath = join(home, "trace.log");
    mkdirSync(fxHome, { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(
      join(fxHome, "settings.json"),
      `${JSON.stringify({
        permission_mode: permissionMode,
        sandbox: "os",
        yolo_acknowledged: true,
        permission: {},
      })}\n`,
    );
    return { home, workspace, tracePath };
  }

  function isolatedAskEnv(
    env: IsolatedShellEnv,
    gateway: ReturnType<typeof startDynamicFakeGateway>,
    permissionMode: "yolo" | "auto" = "yolo",
    extra: Record<string, string | undefined> = {},
  ): Record<string, string | undefined> {
    return {
      HOME: env.home,
      FX_HOME: join(env.home, ".fx"),
      SHELL: terminalFixtureShell(),
      AI_GATEWAY_API_KEY: "fake-shell-tool-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_PERMISSION_MODE: permissionMode,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:9",
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/v1/models`,
      FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits",
      FX_TRACE_LOG: env.tracePath,
      FX_TRACE_SCOPES: "shell,terminal,terminal_client,terminal_host,tool",
      ...extra,
    };
  }

  function readToolOutputText(requestBody: string, callId: string): string {
    const parsed = JSON.parse(requestBody) as {
      prompt?: Array<{ role?: string; content?: Array<Record<string, unknown>> }>;
    };
    for (const message of parsed.prompt ?? []) {
      if (message.role !== "tool" || !Array.isArray(message.content)) continue;
      for (const part of message.content) {
        if ((part.toolCallId ?? part.tool_call_id) === callId) {
          return contentText(part.output);
        }
      }
    }
    throw new Error(`missing tool output for ${callId}`);
  }

  function restoreModes(paths: readonly { path: string; mode: number }[]): void {
    for (let i = paths.length - 1; i >= 0; i -= 1) {
      const entry = paths[i]!;
      if (existsSync(entry.path)) chmodSync(entry.path, entry.mode);
    }
  }

  function expectPrelaunchError(outcome: ToolOutcome, osReason: RegExp, label: string): void {
    expect(outcome.stripped.length, `${label}: empty tool output`).toBeGreaterThan(0);
    expect(outcome.returnedRunning, `${label}: must fail before returning state=running: ${outcome.stripped}`).toBe(
      false,
    );
    expect(
      outcome.stripped,
      `${label}: termination_indeterminate must be omitted: ${outcome.stripped}`,
    ).not.toContain("termination_indeterminate");
    expect(
      outcome.stripped,
      `${label}: must not report indeterminate execution: ${outcome.stripped}`,
    ).not.toContain("Execution status is indeterminate");
    expect(outcome.stripped, `${label}: missing OS reason in ${outcome.stripped}`).toMatch(osReason);
    if (outcome.parsed !== null) {
      expect(outcome.parsed.state, `${label}: state must not be lost`).not.toBe("lost");
      expect(outcome.parsed.state, `${label}: state must not be running`).not.toBe("running");
      expect(outcome.parsed.state, `${label}: state must not be completed`).not.toBe("completed");
      expect(Object.hasOwn(outcome.parsed, "termination_indeterminate")).toBe(false);
    }
    expect(outcome.status, `${label}: call status must not be success`).not.toBe("success");
    if (outcome.commandResult !== undefined) {
      expect(Object.hasOwn(outcome.commandResult, "termination_indeterminate")).toBe(false);
    }
  }

  async function runShellSequence(
    env: IsolatedShellEnv,
    requests: readonly { label: string; input: Record<string, unknown>; followUp?: "interact" | "stop" }[],
    options: { permissionMode?: "yolo" | "auto"; maxSteps?: number; timeoutMs?: number } = {},
  ): Promise<ToolOutcome[]> {
    const mode = options.permissionMode ?? "yolo";
    const outcomes: Array<Omit<ToolOutcome, "status" | "commandResult">> = [];
    let reqIndex = 0;
    let callSeq = 0;
    let lastCallId = "";
    let retriedScopedDefer = false;
    let followUpPolls = 0;
    let returnedRunning = false;
    const finalCallIdByIndex: string[] = [];

    const gateway = startDynamicFakeGateway((body) => {
      if (lastCallId.length > 0) {
        const raw = readToolOutputText(body, lastCallId);
        const stripped = stripCarriedContextNotes(raw).trim();
        const currentReq = requests[reqIndex - 1]!;
        if (stripped.includes(SCOPED_RULES_DEFER_MARKER) && !retriedScopedDefer) {
          retriedScopedDefer = true;
          callSeq += 1;
          lastCallId = `shell_retry_${callSeq}`;
          finalCallIdByIndex[reqIndex - 1] = lastCallId;
          return fakeGatewayToolCall(lastCallId, "shell", currentReq.input);
        }
        const parsed = tryParseJsonObject(stripped);
        const runningSessionId =
          parsed !== null && parsed.state === "running" && typeof parsed.session_id === "string"
            ? parsed.session_id
            : "";
        if (runningSessionId.length > 0) returnedRunning = true;
        if (currentReq.followUp !== undefined && runningSessionId.length > 0 && followUpPolls < 4) {
          followUpPolls += 1;
          callSeq += 1;
          lastCallId = `shell_follow_${callSeq}`;
          finalCallIdByIndex[reqIndex - 1] = lastCallId;
          const action = followUpPolls === 1 ? currentReq.followUp : "interact";
          return fakeGatewayToolCall(
            lastCallId,
            "shell",
            action === "stop"
              ? { action: "stop", session_id: runningSessionId, force: false }
              : { action: "interact", session_id: runningSessionId, yield_time_ms: 3_000 },
          );
        }
        outcomes.push({ raw, stripped, parsed, returnedRunning });
      }
      if (reqIndex < requests.length) {
        retriedScopedDefer = false;
        followUpPolls = 0;
        returnedRunning = false;
        callSeq += 1;
        lastCallId = `shell_req_${callSeq}`;
        finalCallIdByIndex[reqIndex] = lastCallId;
        const input = requests[reqIndex]!.input;
        reqIndex += 1;
        return fakeGatewayToolCall(lastCallId, "shell", input);
      }
      return fakeGatewayFinalText("SEQUENCE_DONE");
    });

    try {
      const result = await runFx(["ask", "--json", "Run the shell sequence."], {
        cwd: env.workspace,
        env: isolatedAskEnv(env, gateway, mode, {
          FX_MAX_AGENT_STEPS: String(options.maxSteps ?? requests.length * 4 + 4),
        }),
        timeoutMs: options.timeoutMs ?? TIMEOUT,
      });
      expect(result.code, `fx ask failed: ${result.stderr}`).toBe(0);
      const report = JSON.parse(result.stdout) as {
        tool_calls?: Array<{ call_id?: string; status?: string; command_result?: Record<string, unknown> }>;
      };
      const byId = new Map((report.tool_calls ?? []).map((call) => [call.call_id, call]));
      expect(outcomes).toHaveLength(requests.length);
      return outcomes.map((outcome, index) => {
        const record = byId.get(finalCallIdByIndex[index]);
        return { ...outcome, status: record?.status, commandResult: record?.command_result };
      });
    } finally {
      gateway.stop();
    }
  }

  test("valid cwd and nonexistent cwd guards hold for non-TTY and TTY runs", async () => {
    const env = createIsolatedShellEnv("yolo");
    let bodyFailed = false;
    try {
      const subDir = join(env.workspace, "valid-sub");
      mkdirSync(subDir);
      const outcomes = await runShellSequence(env, [
        { label: "non-tty valid", input: { action: "run", command: "echo PLAIN_OK", cwd: "valid-sub", tty: false, profile: "clean" } },
        { label: "tty valid", input: { action: "run", command: "echo TTY_OK", cwd: "valid-sub", tty: true, profile: "clean" } },
        { label: "non-tty missing", input: { action: "run", command: "pwd", cwd: "no-such-dir", tty: false, profile: "clean" } },
        { label: "tty missing", input: { action: "run", command: "pwd", cwd: "no-such-dir", tty: true, profile: "clean" } },
      ]);
      expect(outcomes[0]!.parsed).toMatchObject({ state: "completed", exit_code: 0 });
      expect(outcomes[0]!.stripped).toContain("PLAIN_OK");
      expect(outcomes[0]!.stripped).not.toContain("termination_indeterminate");
      expect(outcomes[1]!.parsed).toMatchObject({ state: "completed", exit_code: 0, backend: "tty" });
      expect(outcomes[1]!.stripped).toContain("TTY_OK");
      expect(outcomes[1]!.stripped).not.toContain("termination_indeterminate");
      expect(outcomes[2]!.stripped).toContain("shell run cwd is invalid: FileNotFound");
      expect(outcomes[3]!.stripped).toContain("shell run cwd is invalid: FileNotFound");
      expectPrelaunchError(outcomes[2]!, NOT_FOUND_RE, "non-tty missing cwd");
      expectPrelaunchError(outcomes[3]!, NOT_FOUND_RE, "tty missing cwd");
    } catch (error) {
      bodyFailed = true;
      throw error;
    } finally {
      await runTeardown([["remove home", () => cleanupIsolatedTestHome(env.home)]], bodyFailed);
    }
  }, TIMEOUT);

  test("non-TTY regular-file cwd returns NotDir immediately across yolo, auto, and yield_time_ms 0", async () => {
    const yoloEnv = createIsolatedShellEnv("yolo");
    const autoEnv = createIsolatedShellEnv("auto");
    let bodyFailed = false;
    try {
      writeFileSync(join(yoloEnv.workspace, "plain-file"), "not a directory\n");
      const marker = join(yoloEnv.workspace, "must-not-exist");
      const yoloOutcomes = await runShellSequence(yoloEnv, [
        {
          label: "yolo regfile",
          input: { action: "run", command: `touch ${shellQuote(marker)}`, cwd: "plain-file", tty: false, profile: "clean" },
        },
        {
          label: "yolo regfile yield=0",
          input: {
            action: "run",
            command: `touch ${shellQuote(marker)}`,
            cwd: "plain-file",
            tty: false,
            profile: "clean",
            yield_time_ms: 0,
          },
          followUp: "interact",
        },
      ]);
      expect(existsSync(marker)).toBe(false);
      expectPrelaunchError(yoloOutcomes[0]!, NOT_DIR_RE, "yolo non-tty regfile cwd");
      expectPrelaunchError(yoloOutcomes[1]!, NOT_DIR_RE, "yolo non-tty regfile cwd yield=0");

      writeFileSync(join(autoEnv.workspace, "plain-file"), "not a directory\n");
      const autoOutcomes = await runShellSequence(
        autoEnv,
        [{ label: "auto regfile", input: { action: "run", command: "ls", cwd: "plain-file", tty: false, profile: "clean" } }],
        { permissionMode: "auto" },
      );
      expectPrelaunchError(autoOutcomes[0]!, NOT_DIR_RE, "auto non-tty regfile cwd");
    } catch (error) {
      bodyFailed = true;
      throw error;
    } finally {
      await runTeardown(
        [
          ["remove yolo home", () => cleanupIsolatedTestHome(yoloEnv.home)],
          ["remove auto home", () => cleanupIsolatedTestHome(autoEnv.home)],
        ],
        bodyFailed,
      );
    }
  }, TIMEOUT);

  test.skipIf(ignoresFileModes())(
    "non-TTY unsearchable cwd (0000 and 0444) returns AccessDenied while execute-only (0111) still runs",
    async () => {
      const env = createIsolatedShellEnv("yolo");
      const locked: Array<{ path: string; mode: number }> = [];
      let bodyFailed = false;
      try {
        const marker = join(env.workspace, "must-not-exist");
        for (const [name, mode] of [
          ["locked-000", 0o000],
          ["locked-444", 0o444],
          ["exec-111", 0o111],
        ] as const) {
          const full = join(env.workspace, name);
          mkdirSync(full, { mode: 0o755 });
          locked.push({ path: full, mode: 0o755 });
          chmodSync(full, mode);
        }
        const outcomes = await runShellSequence(env, [
          {
            label: "non-tty 000",
            input: { action: "run", command: `touch ${shellQuote(marker)}`, cwd: "locked-000", tty: false, profile: "clean" },
          },
          {
            label: "non-tty 000 yield=0",
            input: {
              action: "run",
              command: `touch ${shellQuote(marker)}`,
              cwd: "locked-000",
              tty: false,
              profile: "clean",
              yield_time_ms: 0,
            },
            followUp: "interact",
          },
          {
            label: "non-tty 444",
            input: { action: "run", command: `touch ${shellQuote(marker)}`, cwd: "locked-444", tty: false, profile: "clean" },
          },
          {
            label: "non-tty 111",
            input: { action: "run", command: "echo EXEC_ONLY_OK", cwd: "exec-111", tty: false, profile: "clean" },
          },
        ]);
        expect(existsSync(marker)).toBe(false);
        expectPrelaunchError(outcomes[0]!, ACCESS_DENIED_RE, "non-tty chmod 000 cwd");
        expectPrelaunchError(outcomes[1]!, ACCESS_DENIED_RE, "non-tty chmod 000 cwd yield=0");
        expectPrelaunchError(outcomes[2]!, ACCESS_DENIED_RE, "non-tty chmod 444 cwd");
        expect(outcomes[3]!.parsed).toMatchObject({ state: "completed", exit_code: 0 });
        expect(outcomes[3]!.stripped).toContain("EXEC_ONLY_OK");
      } catch (error) {
        bodyFailed = true;
        throw error;
      } finally {
        await runTeardown(
          [
            ["restore modes", () => restoreModes(locked)],
            ["remove home", () => cleanupIsolatedTestHome(env.home)],
          ],
          bodyFailed,
        );
      }
    },
    TIMEOUT,
  );

  test("symlink cwd targets resolve cleanly for non-TTY and TTY runs", async () => {
    const env = createIsolatedShellEnv("yolo");
    let bodyFailed = false;
    try {
      const targetDir = join(env.workspace, "real-dir");
      const targetFile = join(env.workspace, "real-file");
      mkdirSync(targetDir);
      writeFileSync(targetFile, "file\n");
      symlinkSync(targetDir, join(env.workspace, "link-dir"));
      symlinkSync(targetFile, join(env.workspace, "link-file"));
      symlinkSync(join(env.workspace, "missing-target"), join(env.workspace, "link-dangling"));
      const marker = join(env.workspace, "must-not-exist");

      const outcomes = await runShellSequence(env, [
        { label: "non-tty link-dir", input: { action: "run", command: "echo LINK_DIR_OK", cwd: "link-dir", tty: false, profile: "clean" } },
        { label: "non-tty link-file", input: { action: "run", command: `touch ${shellQuote(marker)}`, cwd: "link-file", tty: false, profile: "clean" } },
        { label: "non-tty link-dangling", input: { action: "run", command: `touch ${shellQuote(marker)}`, cwd: "link-dangling", tty: false, profile: "clean" } },
        { label: "tty link-dir", input: { action: "run", command: "echo TTY_LINK_DIR_OK", cwd: "link-dir", tty: true, profile: "clean" } },
        { label: "tty link-file", input: { action: "run", command: `touch ${shellQuote(marker)}`, cwd: "link-file", tty: true, profile: "clean" } },
        { label: "tty link-dangling", input: { action: "run", command: `touch ${shellQuote(marker)}`, cwd: "link-dangling", tty: true, profile: "clean" } },
      ]);
      expect(existsSync(marker)).toBe(false);
      expect(outcomes[0]!.parsed).toMatchObject({ state: "completed", exit_code: 0 });
      expect(outcomes[0]!.stripped).toContain("LINK_DIR_OK");
      expectPrelaunchError(outcomes[1]!, NOT_DIR_RE, "non-tty symlink-to-file cwd");
      expectPrelaunchError(outcomes[2]!, NOT_FOUND_RE, "non-tty dangling symlink cwd");
      expect(outcomes[3]!.parsed).toMatchObject({ state: "completed", exit_code: 0, backend: "tty" });
      expect(outcomes[3]!.stripped).toContain("TTY_LINK_DIR_OK");
      expectPrelaunchError(outcomes[4]!, NOT_DIR_RE, "tty symlink-to-file cwd");
      expectPrelaunchError(outcomes[5]!, NOT_FOUND_RE, "tty dangling symlink cwd");
    } catch (error) {
      bodyFailed = true;
      throw error;
    } finally {
      await runTeardown([["remove home", () => cleanupIsolatedTestHome(env.home)]], bodyFailed);
    }
  }, TIMEOUT);

  test("TTY regular-file and unsearchable cwd are rejected before launch", async () => {
    const env = createIsolatedShellEnv("yolo");
    const locked: Array<{ path: string; mode: number }> = [];
    let bodyFailed = false;
    try {
      writeFileSync(join(env.workspace, "not-a-dir"), "file\n");
      const marker = join(env.workspace, "must-not-exist");
      const cases: Array<{ label: string; input: Record<string, unknown>; reason: RegExp }> = [
        {
          label: "tty regfile cwd",
          input: { action: "run", command: `touch ${shellQuote(marker)}`, cwd: "not-a-dir", tty: true, profile: "clean" },
          reason: NOT_DIR_RE,
        },
      ];
      if (!ignoresFileModes()) {
        const lockedDir = join(env.workspace, "locked-tty-dir");
        mkdirSync(lockedDir, { mode: 0o755 });
        locked.push({ path: lockedDir, mode: 0o755 });
        chmodSync(lockedDir, 0o000);
        cases.push({
          label: "tty chmod 000 cwd",
          input: { action: "run", command: `touch ${shellQuote(marker)}`, cwd: "locked-tty-dir", tty: true, profile: "clean" },
          reason: ACCESS_DENIED_RE,
        });
      }
      const outcomes = await runShellSequence(env, cases);
      expect(existsSync(marker)).toBe(false);
      for (let i = 0; i < cases.length; i += 1) {
        expectPrelaunchError(outcomes[i]!, cases[i]!.reason, cases[i]!.label);
      }
    } catch (error) {
      bodyFailed = true;
      throw error;
    } finally {
      await runTeardown(
        [
          ["restore modes", () => restoreModes(locked)],
          ["remove home", () => cleanupIsolatedTestHome(env.home)],
        ],
        bodyFailed,
      );
    }
  }, TIMEOUT);

  test("deterministic fixed-seed fuzz of shell cwd paths across non-TTY and TTY", async () => {
    const seed = 0x5eedb722;
    const next = mulberry32(seed);
    const env = createIsolatedShellEnv("yolo");
    const locked: Array<{ path: string; mode: number }> = [];
    const violations: string[] = [];
    let bodyFailed = false;
    try {
      const kinds = !ignoresFileModes()
        ? (["valid", "regfile", "chmod000", "chmod444", "link_file", "link_dangling", "missing", "link_dir"] as const)
        : (["valid", "regfile", "link_file", "link_dangling", "missing", "link_dir"] as const);
      const marker = join(env.workspace, "fuzz-must-not-exist");
      const cases: Array<{
        label: string;
        ok: boolean;
        followUp?: "interact" | "stop";
        reason?: RegExp;
        input: Record<string, unknown>;
      }> = [];

      const trials = 16;
      for (let i = 0; i < trials; i += 1) {
        const tty = next() < 0.5;
        const kind = kinds[Math.floor(next() * kinds.length)]!;
        const yieldZero = !tty && next() < 0.5;
        const ok = kind === "valid" || kind === "link_dir";
        const yieldExtra = yieldZero ? { yield_time_ms: 0 } : {};
        const followUp: "interact" | "stop" | undefined = yieldZero ? "interact" : undefined;
        const label = `seed=${seed.toString(16)} trial=${i} tty=${tty} yield0=${yieldZero} kind=${kind}`;
        if (kind === "valid") {
          const name = `ok-${i}`;
          mkdirSync(join(env.workspace, name));
          cases.push({
            label,
            ok: true,
            followUp,
            input: { action: "run", command: `echo FUZZ_OK_${i}`, cwd: name, tty, profile: "clean", ...yieldExtra },
          });
        } else if (kind === "link_dir") {
          const target = join(env.workspace, `target-dir-${i}`);
          const name = `ld-${i}`;
          mkdirSync(target);
          symlinkSync(target, join(env.workspace, name));
          cases.push({
            label,
            ok: true,
            followUp,
            input: { action: "run", command: `echo FUZZ_OK_${i}`, cwd: name, tty, profile: "clean", ...yieldExtra },
          });
        } else if (kind === "regfile") {
          const name = `rf-${i}`;
          writeFileSync(join(env.workspace, name), "x\n");
          cases.push({
            label,
            ok: false,
            followUp,
            reason: NOT_DIR_RE,
            input: { action: "run", command: `touch ${shellQuote(marker)}`, cwd: name, tty, profile: "clean", ...yieldExtra },
          });
        } else if (kind === "link_file") {
          const target = join(env.workspace, `target-file-${i}`);
          const name = `lf-${i}`;
          writeFileSync(target, "x\n");
          symlinkSync(target, join(env.workspace, name));
          cases.push({
            label,
            ok: false,
            followUp,
            reason: NOT_DIR_RE,
            input: { action: "run", command: `touch ${shellQuote(marker)}`, cwd: name, tty, profile: "clean", ...yieldExtra },
          });
        } else if (kind === "link_dangling") {
          const name = `lx-${i}`;
          symlinkSync(join(env.workspace, `absent-target-${i}`), join(env.workspace, name));
          cases.push({
            label,
            ok: false,
            followUp,
            reason: NOT_FOUND_RE,
            input: { action: "run", command: `touch ${shellQuote(marker)}`, cwd: name, tty, profile: "clean", ...yieldExtra },
          });
        } else if (kind === "chmod000" || kind === "chmod444") {
          const name = `locked-${i}`;
          const full = join(env.workspace, name);
          mkdirSync(full, { mode: 0o755 });
          locked.push({ path: full, mode: 0o755 });
          chmodSync(full, kind === "chmod000" ? 0o000 : 0o444);
          cases.push({
            label,
            ok: false,
            followUp,
            reason: ACCESS_DENIED_RE,
            input: { action: "run", command: `touch ${shellQuote(marker)}`, cwd: name, tty, profile: "clean", ...yieldExtra },
          });
        } else {
          cases.push({
            label,
            ok: false,
            followUp,
            reason: NOT_FOUND_RE,
            input: { action: "run", command: `touch ${shellQuote(marker)}`, cwd: `absent-${i}`, tty, profile: "clean", ...yieldExtra },
          });
        }
        expect(ok).toBe(cases[cases.length - 1]!.ok);
      }

      const outcomes = await runShellSequence(env, cases, { maxSteps: trials * 5 + 4, timeoutMs: 60_000 });
      if (existsSync(marker)) violations.push("invalid cwd created sentinel marker file");
      for (let i = 0; i < cases.length; i += 1) {
        const entry = cases[i]!;
        const outcome = outcomes[i]!;
        try {
          if (entry.ok) {
            expect(outcome.parsed, `${entry.label}: expected JSON result`).toMatchObject({ state: "completed", exit_code: 0 });
            expect(outcome.stripped).not.toContain("termination_indeterminate");
          } else {
            expectPrelaunchError(outcome, entry.reason!, entry.label);
          }
        } catch (error) {
          violations.push(error instanceof Error ? error.message : String(error));
        }
      }
    } catch (error) {
      bodyFailed = true;
      throw error;
    } finally {
      await runTeardown(
        [
          ["restore modes", () => restoreModes(locked)],
          ["remove home", () => cleanupIsolatedTestHome(env.home)],
        ],
        bodyFailed,
      );
    }

    expect(violations, `${violations.length} cwd fuzz violation(s):\n${violations.slice(0, 5).join("\n")}`).toEqual([]);
  }, 60_000);
});

describe("shell PTY partial write error", () => {
  const PAYLOAD_ALPHABET = "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ-_";
  const IS_DARWIN = process.platform === "darwin";
  // macOS PTY input queues ~1 KiB; Linux n_tty plus tty_buffer queues ~68 KiB.
  // Keep every interact write <= 60_000 bytes (below the 65_536-byte cap).
  const LINUX_CHUNK_BYTES = 60_000;
  const FORBIDDEN_WRITE_ERROR_FIELDS = [
    "written_bytes",
    "bytes_written",
    "partial_bytes",
    "accepted_bytes",
    "shortfall_bytes",
    "remaining_bytes",
  ] as const;

  type PtyReaderReport = { read_bytes: number; sha256: string };
  type PartialRecord = { written: number; total: number; durationMs: number; raw: string };

  function isJsonRecord(value: unknown): value is Record<string, unknown> {
    return value !== null && typeof value === "object" && !Array.isArray(value);
  }

  function tryParseJsonObject(text: string): Record<string, unknown> | null {
    if (!text.startsWith("{")) return null;
    try {
      const parsed: unknown = JSON.parse(text);
      return isJsonRecord(parsed) ? parsed : null;
    } catch (error) {
      if (error instanceof SyntaxError) return null;
      throw error;
    }
  }

  function sha256Hex(text: string): string {
    return createHash("sha256").update(text, "utf8").digest("hex");
  }

  function mulberry32(seed: number): () => number {
    let state = seed >>> 0;
    return () => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }

  function randInt(next: () => number, min: number, max: number): number {
    return min + Math.floor(next() * (max - min + 1));
  }

  function buildPayload(next: () => number, length: number, canonicalMultiLine: boolean): string {
    if (!canonicalMultiLine) {
      let out = "";
      for (let i = 0; i < length; i += 1) {
        out += PAYLOAD_ALPHABET[Math.floor(next() * PAYLOAD_ALPHABET.length)]!;
      }
      return out;
    }
    const parts: string[] = [];
    let remaining = length;
    while (remaining > 0) {
      // Keep every canonical line well below macOS MAX_CANON (1024 bytes).
      const lineLen = remaining <= 200 ? remaining : randInt(next, 24, 180);
      let line = "";
      for (let i = 0; i < lineLen - 1; i += 1) {
        line += PAYLOAD_ALPHABET[Math.floor(next() * PAYLOAD_ALPHABET.length)]!;
      }
      parts.push(`${line}\n`);
      remaining -= lineLen;
    }
    return parts.join("");
  }

  function overflowChunks(next: () => number, darwinBytes: number, canonicalMultiLine: boolean, linuxChunkCount = 4): string[] {
    if (IS_DARWIN) return [buildPayload(next, darwinBytes, canonicalMultiLine)];
    const chunks: string[] = [];
    for (let i = 0; i < linuxChunkCount; i += 1) {
      chunks.push(buildPayload(next, LINUX_CHUNK_BYTES, canonicalMultiLine));
    }
    return chunks;
  }

  function readToolOutputText(requestBody: string, callId: string): string {
    const parsed = JSON.parse(requestBody) as {
      prompt?: Array<{ role?: string; content?: Array<Record<string, unknown>> }>;
    };
    for (const message of parsed.prompt ?? []) {
      if (message.role !== "tool" || !Array.isArray(message.content)) continue;
      for (const part of message.content) {
        if ((part.toolCallId ?? part.tool_call_id) === callId) {
          return contentText(part.output);
        }
      }
    }
    throw new Error(`missing tool output for ${callId}`);
  }

  function extractWriteErrorObject(parsed: Record<string, unknown> | null): Record<string, unknown> | null {
    if (parsed === null) return null;
    if (isJsonRecord(parsed.failure)) return parsed.failure;
    if (isJsonRecord(parsed.error)) return parsed.error;
    return parsed;
  }

  function parseAndCheckPartialWriteError(
    raw: string,
    sessionId: string,
    sentBytes: number,
    label: string,
  ): { written: number; total: number } {
    const stripped = stripCarriedContextNotes(raw).trim();
    const parsed = tryParseJsonObject(stripped);
    expect(parsed, `${label}: expected JSON error payload, got ${stripped}`).not.toBeNull();
    const errObj = extractWriteErrorObject(parsed)!;
    expect(errObj.retryable, `${label}: expected retryable=true in ${stripped}`).toBe(true);
    expect(errObj.code, `${label}: must not be invalid_request in ${stripped}`).not.toBe("invalid_request");
    for (const container of [parsed!.failure, parsed!.error]) {
      if (!isJsonRecord(container)) continue;
      for (const extraField of FORBIDDEN_WRITE_ERROR_FIELDS) {
        expect(
          Object.hasOwn(container, extraField),
          `${label}: unexpected error JSON field ${extraField} in ${stripped}`,
        ).toBe(false);
      }
    }
    const redacted = sessionId.length > 0 ? stripped.split(sessionId).join("") : stripped;
    const match = /\b(\d+)\s+of\s+(\d+)\s+bytes\b/i.exec(redacted);
    expect(match, `${label}: expected "X of Y bytes" in ${stripped}`).not.toBeNull();
    const written = Number(match![1]);
    const total = Number(match![2]);
    expect(total, `${label}: reported total must equal sentBytes in ${stripped}`).toBe(sentBytes);
    expect(written, `${label}: written must be >= 0`).toBeGreaterThanOrEqual(0);
    expect(written, `${label}: written must be < sentBytes`).toBeLessThan(sentBytes);
    return { written, total };
  }

  function writePtyReaderScript(
    scriptPath: string,
    config: {
      raw: boolean;
      mode: "fast" | "stopped" | "retry";
      expectedBytes: number;
      readyFile: string;
      drainFile: string;
      drainedFile: string;
      stopFile: string;
      outFile: string;
      pidFile: string;
    },
  ): void {
    const script = [
      "import fcntl, hashlib, json, os, select, sys, termios, time, tty",
      `cfg = json.loads(${JSON.stringify(JSON.stringify(config))})`,
      "def atomic_write(path, data):",
      "    tmp = path + '.tmp'",
      "    with open(tmp, 'w', encoding='utf-8') as handle:",
      "        handle.write(data)",
      "    os.replace(tmp, path)",
      "atomic_write(cfg['pidFile'], str(os.getpid()))",
      "fd = sys.stdin.fileno()",
      "if cfg['raw']:",
      "    tty.setraw(fd)",
      "else:",
      "    attrs = termios.tcgetattr(fd)",
      "    attrs[3] &= ~termios.ECHO",
      "    termios.tcsetattr(fd, termios.TCSANOW, attrs)",
      "atomic_write(cfg['readyFile'], 'ready')",
      "deadline = time.monotonic() + 25.0",
      "if cfg['mode'] in ('stopped', 'retry'):",
      "    while time.monotonic() < deadline:",
      "        if os.path.exists(cfg['stopFile']):",
      "            break",
      "        if cfg['mode'] == 'retry' and os.path.exists(cfg['drainFile'] + '.1'):",
      "            break",
      "        select.select([], [], [], 0.005)",
      "def disable_icanon():",
      "    attrs = termios.tcgetattr(fd)",
      "    if attrs[3] & termios.ICANON:",
      "        attrs[3] &= ~termios.ICANON",
      "        termios.tcsetattr(fd, termios.TCSANOW, attrs)",
      "if cfg['mode'] == 'stopped' or os.path.exists(cfg['stopFile']):",
      "    disable_icanon()",
      "flags = fcntl.fcntl(fd, fcntl.F_GETFL)",
      "fcntl.fcntl(fd, fcntl.F_SETFL, flags | os.O_NONBLOCK)",
      "buf = bytearray()",
      "drain_round = 1",
      "eof = False",
      "while time.monotonic() < deadline:",
      "    hit_block = False",
      "    while True:",
      "        try:",
      "            chunk = os.read(fd, 65536)",
      "        except BlockingIOError:",
      "            hit_block = True",
      "            break",
      "        if not chunk:",
      "            eof = True",
      "            break",
      "        buf.extend(chunk)",
      "    if cfg['mode'] == 'retry':",
      "        while True:",
      "            req = f\"{cfg['drainFile']}.{drain_round}\"",
      "            if not os.path.exists(req):",
      "                break",
      "            with open(req, 'r', encoding='utf-8') as rf:",
      "                target = int(rf.read().strip())",
      "            if len(buf) < target and not eof:",
      "                break",
      "            atomic_write(f\"{cfg['drainedFile']}.{drain_round}\", str(len(buf)))",
      "            drain_round += 1",
      "    if eof:",
      "        break",
      "    if cfg['mode'] in ('fast', 'retry') and not os.path.exists(cfg['stopFile']) and len(buf) >= cfg['expectedBytes']:",
      "        break",
      "    if cfg['mode'] == 'stopped' or os.path.exists(cfg['stopFile']):",
      "        disable_icanon()",
      "        ready, _, _ = select.select([fd], [], [], 0.05)",
      "        if not ready:",
      "            break",
      "    elif hit_block:",
      "        select.select([], [], [], 0.005)",
      "atomic_write(cfg['outFile'], json.dumps({'read_bytes': len(buf), 'sha256': hashlib.sha256(buf).hexdigest()}))",
    ].join("\n");
    writeFileSync(scriptPath, `${script}\n`, "utf8");
  }

  function createIsolatedShellEnv(): { home: string; workspace: string } {
    const home = realpathSync(createIsolatedTestHome());
    const fxHome = join(home, ".fx");
    const workspace = join(home, "workspace");
    mkdirSync(fxHome, { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(
      join(fxHome, "settings.json"),
      `${JSON.stringify({ permission_mode: "yolo", sandbox: "os", yolo_acknowledged: true, permission: {} })}\n`,
    );
    return { home, workspace };
  }

  async function runPtyPartialCase(options: {
    raw: boolean;
    mode: "fast" | "stopped" | "retry";
    chunks: readonly string[];
    label: string;
    maxRetries?: number;
  }): Promise<{
    exitCode: number | null;
    sessionId: string;
    totalAccepted: number;
    partials: PartialRecord[];
    report: PtyReaderReport;
  }> {
    const env = createIsolatedShellEnv();
    const readyFile = join(env.workspace, "ready");
    const drainFile = join(env.workspace, "drain");
    const drainedFile = join(env.workspace, "drained");
    const stopFile = join(env.workspace, "stop");
    const outFile = join(env.workspace, "out.json");
    const pidFile = join(env.workspace, "reader.pid");
    const scriptPath = join(env.workspace, "reader.py");
    const totalExpected = options.chunks.reduce((sum, c) => sum + c.length, 0);
    const maxRetries = options.maxRetries ?? 24;
    writePtyReaderScript(scriptPath, {
      raw: options.raw,
      mode: options.mode,
      expectedBytes: totalExpected,
      readyFile,
      drainFile,
      drainedFile,
      stopFile,
      outFile,
      pidFile,
    });

    const queue = [...options.chunks];
    let step = 0;
    let callSeq = 0;
    let sessionId = "";
    let childPid: number | null = null;
    let activeChunk = "";
    let writeStartedAt = 0;
    let totalAccepted = 0;
    let retries = 0;
    let drainRound = 0;
    const partials: PartialRecord[] = [];
    let handlerError: unknown = null;
    const teardownAbort = new AbortController();

    const waitForDrain = async (targetBytes: number): Promise<void> => {
      drainRound += 1;
      const req = `${drainFile}.${drainRound}`;
      const tmp = `${req}.tmp`;
      writeFileSync(tmp, String(targetBytes));
      renameSync(tmp, req);
      await waitForPath(`${drainedFile}.${drainRound}`, 10_000, 10, teardownAbort.signal);
    };

    const dispatchNext = (): Response => {
      activeChunk = queue.shift()!;
      callSeq += 1;
      writeStartedAt = Date.now();
      return fakeGatewayToolCall(`pty_write_${callSeq}`, "shell", {
        action: "interact",
        session_id: sessionId,
        chars: activeChunk,
        yield_time_ms: options.mode === "fast" && queue.length === 0 ? 1_000 : 0,
      });
    };

    const gateway = startDynamicFakeGateway(async (body) => {
      try {
        step += 1;
        if (step === 1) {
          return fakeGatewayToolCall("pty_run", "shell", {
            action: "run",
            tty: true,
            profile: "clean",
            command: `python3 ${shellQuote(scriptPath)}`,
            yield_time_ms: 0,
            timeout_ms: 25_000,
          });
        }
        if (step === 2) {
          const started = parseToolResultJson<{ session_id?: string }>(readToolOutputText(body, "pty_run"));
          sessionId = started.session_id ?? "";
          if (!/^shell-/.test(sessionId)) throw new Error(`unexpected session_id: ${sessionId}`);
          await waitForPath(readyFile, 10_000, 10, teardownAbort.signal);
          if (existsSync(pidFile)) childPid = Number(readFileSync(pidFile, "utf8").trim());
          return dispatchNext();
        }
        const durationMs = Date.now() - writeStartedAt;
        const raw = (() => {
          try {
            return readToolOutputText(body, `pty_write_${callSeq}`);
          } catch (error) {
            throw new Error(
              `${error instanceof Error ? error.message : String(error)} (step=${step} retries=${retries} drainRound=${drainRound} totalAccepted=${totalAccepted} queue=${queue.length})`,
            );
          }
        })();
        const parsed = tryParseJsonObject(stripCarriedContextNotes(raw).trim());
        const failed =
          parsed === null ||
          isJsonRecord(parsed.failure) ||
          isJsonRecord(parsed.error) ||
          typeof parsed.error === "string" ||
          typeof parsed.accepted_bytes !== "number";
        if (!failed) {
          totalAccepted += parsed.accepted_bytes as number;
          if (queue.length > 0) {
            if (options.mode === "retry" && retries > 0) await waitForDrain(totalAccepted);
            return dispatchNext();
          }
        } else {
          const { written, total } = parseAndCheckPartialWriteError(raw, sessionId, activeChunk.length, options.label);
          partials.push({ written, total, durationMs, raw });
          totalAccepted += written;
          if (options.mode === "retry" && retries < maxRetries) {
            retries += 1;
            const remaining = activeChunk.slice(written);
            if (remaining.length > 0) queue.unshift(remaining);
            await waitForDrain(totalAccepted);
            if (queue.length > 0) return dispatchNext();
          }
        }
        if (options.mode === "stopped" || queue.length > 0) {
          if (!existsSync(stopFile)) writeFileSync(stopFile, "stop");
        }
        await waitForPath(outFile, 10_000, 10, teardownAbort.signal);
        return fakeGatewayFinalText("done");
      } catch (error) {
        handlerError = error;
        if (existsSync(env.workspace) && !existsSync(stopFile)) writeFileSync(stopFile, "stop");
        return fakeGatewayFinalText("error");
      }
    });

    let bodyFailed = false;
    try {
      const result = await runFx(["ask", "--json", "Drive the PTY reader."], {
        cwd: env.workspace,
        env: {
          HOME: env.home,
          FX_HOME: join(env.home, ".fx"),
          SHELL: terminalFixtureShell(),
          AI_GATEWAY_API_KEY: "fake-shell-tool-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:9",
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/v1/models`,
          FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits",
          FX_MAX_AGENT_STEPS: String(options.chunks.length + maxRetries + 8),
        },
        timeoutMs: TIMEOUT,
      });
      if (handlerError !== null) throw handlerError;
      if (!existsSync(outFile)) {
        if (!existsSync(stopFile)) writeFileSync(stopFile, "stop");
        await waitForPath(outFile, 5_000, 10);
      }
      const report = JSON.parse(readFileSync(outFile, "utf8")) as PtyReaderReport;
      return { exitCode: result.code, sessionId, totalAccepted, partials, report };
    } catch (error) {
      bodyFailed = true;
      throw error;
    } finally {
      teardownAbort.abort();
      await runTeardown(
        [
          ["signal reader", () => { if (existsSync(env.workspace) && !existsSync(stopFile)) writeFileSync(stopFile, "stop"); }],
          ["kill reader", () => {
            if (childPid !== null && Number.isInteger(childPid) && childPid > 0 && processAlive(childPid)) {
              try { process.kill(childPid, "SIGKILL"); } catch (error) { if ((error as NodeJS.ErrnoException).code !== "ESRCH") throw error; }
            }
          }],
          ["stop gateway", () => gateway.stop()],
          ["remove isolated home", () => cleanupIsolatedTestHome(env.home)],
        ],
        bodyFailed,
      );
    }
  }

  test("normal short raw and canonical PTY writes report full accepted_bytes", async () => {
    const rawPayload = "short-raw-payload-0123456789";
    const rawRun = await runPtyPartialCase({ raw: true, mode: "fast", chunks: [rawPayload], label: "short raw" });
    expect(rawRun.exitCode).toBe(0);
    expect(rawRun.partials).toHaveLength(0);
    expect(rawRun.totalAccepted).toBe(rawPayload.length);
    expect(rawRun.report.read_bytes).toBe(rawPayload.length);
    expect(rawRun.report.sha256).toBe(sha256Hex(rawPayload));

    const canonPayload = "first line\nsecond line\nthird line\n";
    const canonRun = await runPtyPartialCase({ raw: false, mode: "fast", chunks: [canonPayload], label: "short canonical" });
    expect(canonRun.exitCode).toBe(0);
    expect(canonRun.partials).toHaveLength(0);
    expect(canonRun.totalAccepted).toBe(canonPayload.length);
    expect(canonRun.report.read_bytes).toBe(canonPayload.length);
    expect(canonRun.report.sha256).toBe(sha256Hex(canonPayload));
  }, TIMEOUT);

  test("raw full-buffer PTY write returns immediately with retryable exact byte count", async () => {
    const chunks = overflowChunks(mulberry32(0x21c3), 4_096, false, 4);
    const full = chunks.join("");
    const run = await runPtyPartialCase({ raw: true, mode: "stopped", chunks, label: "raw full-buffer" });
    expect(run.exitCode).toBe(0);
    expect(run.partials).toHaveLength(1);
    const partial = run.partials[0]!;
    if (IS_DARWIN) expect(partial.written).toBeGreaterThan(0);
    expect(partial.durationMs, `expected immediate return without waiting, took ${partial.durationMs}ms`).toBeLessThan(3_000);
    expect(run.report.read_bytes, `raw response: ${partial.raw}`).toBe(run.totalAccepted);
    expect(run.report.sha256).toBe(sha256Hex(full.slice(0, run.totalAccepted)));
  }, TIMEOUT);

  test("model retry sends remaining tail after drain with zero lost or duplicated bytes", async () => {
    const chunks = overflowChunks(mulberry32(0x21d4), 4_096, false, 3);
    const full = chunks.join("");
    const run = await runPtyPartialCase({ raw: true, mode: "retry", chunks, label: "model retry", maxRetries: 40 });
    expect(run.exitCode).toBe(0);
    expect(run.partials.length).toBeGreaterThan(0);
    expect(run.totalAccepted).toBe(full.length);
    expect(run.report.read_bytes).toBe(full.length);
    expect(run.report.sha256).toBe(sha256Hex(full));
  }, TIMEOUT);

  test("canonical multi-line full-buffer PTY write returns retryable exact byte count", async () => {
    const chunks = overflowChunks(mulberry32(0x21e5), 2_400, true, 4);
    const full = chunks.join("");
    const run = await runPtyPartialCase({ raw: false, mode: "stopped", chunks, label: "canonical full-buffer" });
    expect(run.exitCode).toBe(0);
    expect(run.partials).toHaveLength(1);
    const partial = run.partials[0]!;
    expect(partial.durationMs, `expected immediate return without waiting, took ${partial.durationMs}ms`).toBeLessThan(3_000);
    expect(run.report.read_bytes, `raw response: ${partial.raw}`).toBe(run.totalAccepted);
    expect(run.report.sha256).toBe(sha256Hex(full.slice(0, run.totalAccepted)));
  }, TIMEOUT);

  test("deterministic fixed-seed outside fuzz matches exact written and drained bytes", async () => {
    const next = mulberry32(0x5eedb721);
    let sawSmall = false;
    let sawPartial = false;
    for (let i = 0; i < 8; i += 1) {
      const raw = i % 2 === 0;
      const shouldOverflow = i % 3 !== 0;
      const chunks = shouldOverflow
        ? overflowChunks(next, randInt(next, 1_500, 6_000), !raw, 4)
        : [buildPayload(next, randInt(next, 16, 256), !raw)];
      const full = chunks.join("");
      const run = await runPtyPartialCase({
        raw,
        mode: shouldOverflow ? "stopped" : "fast",
        chunks,
        label: `fuzz[${i}] raw=${raw} overflow=${shouldOverflow}`,
      });
      expect(run.exitCode).toBe(0);
      if (shouldOverflow) {
        expect(run.partials).toHaveLength(1);
        expect(run.partials[0]!.durationMs).toBeLessThan(3_000);
        sawPartial = true;
      } else {
        expect(run.partials).toHaveLength(0);
        expect(run.totalAccepted).toBe(full.length);
        sawSmall = true;
      }
      expect(run.report.read_bytes).toBe(run.totalAccepted);
      expect(run.report.sha256).toBe(sha256Hex(full.slice(0, run.totalAccepted)));
    }
    expect(sawSmall).toBe(true);
    expect(sawPartial).toBe(true);
  }, TIMEOUT * 3);
});

describe("terminal checkpoint combining suffix bounds", () => {
  const MAX_CELL_TEXT_BYTES = 64;
  const CHECKPOINT_REVISIONS = [1, 2, 3, 4] as const;

  class BinWriter {
    private readonly chunks: Buffer[] = [];
    bytes(value: Buffer | Uint8Array | string): void {
      this.chunks.push(typeof value === "string" ? Buffer.from(value, "utf8") : Buffer.from(value));
    }
    u8(value: number): void {
      const b = Buffer.alloc(1);
      b.writeUInt8(value, 0);
      this.chunks.push(b);
    }
    bool(value: boolean): void {
      this.u8(value ? 1 : 0);
    }
    u16(value: number): void {
      const b = Buffer.alloc(2);
      b.writeUInt16LE(value, 0);
      this.chunks.push(b);
    }
    u32(value: number): void {
      const b = Buffer.alloc(4);
      b.writeUInt32LE(value, 0);
      this.chunks.push(b);
    }
    u64(value: bigint): void {
      const b = Buffer.alloc(8);
      b.writeBigUInt64LE(value, 0);
      this.chunks.push(b);
    }
    sized(value: Buffer | Uint8Array): void {
      this.u32(value.length);
      this.bytes(value);
    }
    finish(): Buffer {
      return Buffer.concat(this.chunks);
    }
  }

  function makeSuffix(length: number): Buffer {
    const out = Buffer.alloc(length);
    for (let i = 0; i < length; i += 2) {
      if (i + 1 < length) {
        out[i] = 0xcc;
        out[i + 1] = 0x81;
      } else {
        out[i] = 0x20;
      }
    }
    return out;
  }

  function encodeCheckpoint(opts: {
    rows: number;
    cols: number;
    revision: 1 | 2 | 3 | 4;
    codepoint?: number;
    cellWidth?: number;
    suffixLen: number;
    referenced: boolean;
    hyperlinkUri?: string;
    pendingUtf8?: Uint8Array;
    pendingUtf8Expected?: number;
  }): Buffer {
    const e = new BinWriter();
    const codepoint = opts.codepoint ?? "a".charCodeAt(0);
    const width = opts.cellWidth ?? (codepoint > 0xffff ? 2 : 1);
    const linkId = opts.hyperlinkUri ? 1 : 0;
    const count = opts.rows * opts.cols;
    e.bytes("FXTE");
    e.u16(opts.revision);
    e.u16(opts.rows);
    e.u16(opts.cols);
    e.u32(count);
    for (let i = 0; i < count; i += 1) {
      if (i === 0) {
        e.u32(codepoint);
        e.u8(width);
        e.u32(opts.suffixLen > 0 && opts.referenced ? 1 : 0);
        e.u8(0);
        e.u8(0);
        e.u8(0);
        e.u32(linkId);
      } else if (i === 1 && width === 2) {
        e.u32(0);
        e.u8(0);
        e.u32(0);
        e.u8(0);
        e.u8(0);
        e.u8(0);
        e.u32(linkId);
      } else {
        e.u32(" ".charCodeAt(0));
        e.u8(1);
        e.u32(0);
        e.u8(0);
        e.u8(0);
        e.u8(0);
        e.u32(0);
      }
    }
    e.u16(0); // row_origin
    e.u16(1); // cursor_row
    e.u16(Math.min(opts.cols, width + 1)); // cursor_col
    e.bool(true); // autowrap
    e.bool(false); // pending_wrap
    e.bool(true); // cursor_visible
    e.u8(0); // cursor_shape
    e.bool(false); // cursor_blinking
    e.u16(1); // scroll_top
    e.u16(opts.rows); // scroll_bottom
    e.bool(false); // origin_mode
    e.bool(false); // insert_mode
    e.bool(false); // bracketed_paste
    e.u16(0); // mouse_modes
    e.bool(false); // focus_tracking
    e.bool(false); // application_cursor_keys
    e.bool(false); // application_keypad
    e.bool(false); // keyboard_protocol
    for (let c = 0; c < opts.cols; c += 1) e.bool(c % 8 === 0);
    e.bool(false); // sync_active
    e.bool(false); // defer_sync_updates
    e.sized(Buffer.alloc(0)); // sync_buffer
    e.u8(0); e.u8(0); e.u8(0); e.u32(0); // current_style
    e.u8(0); // state = normal
    for (let i = 0; i < 16; i += 1) e.u16(0);
    e.u8(0); // csi_param_count
    e.bool(false); // csi_has_digit
    e.u8(0); // csi_private
    e.bytes(Buffer.alloc(2)); // csi_intermediates
    e.u8(0); // csi_intermediate_count
    e.bool(false); // osc_saw_esc
    e.sized(Buffer.alloc(0)); // osc_buffer
    e.bool(false); // dcs_saw_esc
    e.sized(Buffer.alloc(0)); // dcs_buffer
    const utf8 = Buffer.alloc(4);
    if (opts.pendingUtf8) Buffer.from(opts.pendingUtf8).copy(utf8, 0, 0, Math.min(4, opts.pendingUtf8.length));
    e.bytes(utf8);
    e.u8(opts.pendingUtf8?.length ?? 0);
    e.u8(opts.pendingUtf8Expected ?? 0);
    if (opts.hyperlinkUri) {
      e.u32(1);
      e.sized(Buffer.from(opts.hyperlinkUri, "utf8"));
      if (opts.revision >= 2) e.sized(Buffer.alloc(0));
    } else {
      e.u32(0);
    }
    if (opts.suffixLen > 0) {
      e.u32(1);
      e.sized(makeSuffix(opts.suffixLen));
    } else {
      e.u32(0);
    }
    e.sized(Buffer.alloc(0)); // active_hyperlink_params
    e.bool(false); // saved_normal_screen
    e.bool(false); // saved_cursor
    e.bool(true); // last_printable_idx present
    e.u64(0n); // idx = 0
    if (opts.revision >= 3) e.bool(false); // last_column_write
    return e.finish();
  }

  function wrapCheckpoint(payload: Buffer, revision: number, segment: bigint, offset: bigint) {
    const digest = createHash("sha256").update(payload).digest();
    const e = new BinWriter();
    e.bytes("FXCP");
    e.u16(1);
    e.u16(revision);
    e.u64(segment);
    e.u64(offset);
    e.u32(payload.length);
    e.bytes(digest);
    e.bytes(payload);
    return { bytes: e.finish(), checksum: Array.from(digest) };
  }

  function mulberry32(seed: number): () => number {
    let state = seed >>> 0;
    return () => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }

  async function createExitedTtyTemplate() {
    const fixture = createFixture("fx-term-cp-tpl-");
    let ttyId = "";
    const command = "printf '\\033[?1049ha\\314\\201\\314\\201\\314\\201\\314\\201\\314\\201\\314\\201\\314\\201\\314\\201'";
    const gateway = startFakeGateway([
      () => ttyRun("cp_tpl_run", command, { yield_time_ms: 0 }),
      async (body) => {
        ttyId = findSessionId(JSON.parse(body)) ?? "";
        const exited = await waitForCondition(
          () => ttyId.length > 0 && terminalRecords(fixture.home).some((r) => r.session_id === ttyId && r.lifecycle === "exited"),
          TIMEOUT,
        );
        expect(exited).toBe(true);
        return fakeGatewayFinalText("TPL_DONE");
      },
    ]);
    gateways.push(gateway);
    const res = await runFx(["ask", "--json", "seed tty"], {
      cwd: fixture.workspace,
      env: askEnv(fixture, gateway),
      timeoutMs: TIMEOUT,
    });
    expect(res.code).toBe(0);
    const sessionId = readdirSync(join(fixture.home, ".fx", "terminal"))[0]!;
    const stateDir = join(fixture.home, ".fx", "terminal", sessionId, "terminal", "state");
    const recName = readdirSync(stateDir).find((n) => n.startsWith("record-") && n.endsWith(".json"))!;
    const record = JSON.parse(readFileSync(join(stateDir, recName), "utf8")) as Record<string, any>;
    expect(record.lifecycle).toBe("exited");
    expect(record.authority_revoked).toBe(false);
    return { fixture, sessionId, ttyId: String(record.session_id), recName, record };
  }

  async function runResumeCase(
    tpl: Awaited<ReturnType<typeof createExitedTtyTemplate>>,
    opts: {
      revision: 1 | 2 | 3 | 4;
      codepoint?: number;
      cellWidth?: number;
      suffixLen: number;
      referenced: boolean;
      tailBytes: number;
      rawReplayExact: boolean;
      hyperlinkUri?: string;
      pendingUtf8?: Uint8Array;
      pendingUtf8Expected?: number;
    },
  ) {
    const runRoot = realpathSync(mkdtempSync(join("/tmp", "fx-term-cp-run-")));
    roots.push(runRoot);
    const home = join(runRoot, "home");
    const tracePath = join(runRoot, "trace.log");
    cpSync(tpl.fixture.home, home, { recursive: true });
    writeFileSync(tracePath, "");
    const stateDir = join(home, ".fx", "terminal", tpl.sessionId, "terminal", "state");
    const recPath = join(stateDir, tpl.recName);
    const rec = JSON.parse(readFileSync(recPath, "utf8")) as Record<string, any>;
    const rows = Number(rec.dimensions.rows);
    const cols = Number(rec.dimensions.columns);
    const segment = BigInt(rec.output_cursor.segment);
    const appliedOffset = Math.max(0, Number(rec.output_cursor.offset) - opts.tailBytes);
    const payload = encodeCheckpoint({
      rows,
      cols,
      revision: opts.revision,
      codepoint: opts.codepoint,
      cellWidth: opts.cellWidth,
      suffixLen: opts.suffixLen,
      referenced: opts.referenced,
      hyperlinkUri: opts.hyperlinkUri,
      pendingUtf8: opts.pendingUtf8,
      pendingUtf8Expected: opts.pendingUtf8Expected,
    });
    const wrapped = wrapCheckpoint(payload, opts.revision, segment, BigInt(appliedOffset));
    const gen = Number(rec.checkpoint_generation ?? 0) + 1;
    const cpPath = join(stateDir, `checkpoint-${tpl.ttyId}-${gen}.bin`);
    writeFileSync(cpPath, wrapped.bytes, { mode: 0o600 });
    chmodSync(cpPath, 0o600);
    rec.checkpoint_generation = gen;
    rec.checkpoint_payload_bytes = payload.length;
    rec.raw_replay_exact = opts.rawReplayExact;
    rec.screen_recovery = {
      available: {
        engine_schema_revision: opts.revision,
        applied_cursor: { segment: Number(segment), offset: appliedOffset },
        payload_len: payload.length,
        checksum: wrapped.checksum,
      },
    };
    writeFileSync(recPath, JSON.stringify(rec) + "\n", { mode: 0o600 });
    chmodSync(recPath, 0o600);

    const gateway = startFakeGateway([
      () => fakeGatewayToolCall("cp_interact", "shell", {
        request: { action: "interact", session_id: tpl.ttyId, yield_time_ms: 0 },
      }),
      fakeGatewayFinalText("CP_RESUMED"),
    ]);
    try {
      const result = await runFx(["ask", "--json", "--resume", tpl.sessionId, "resume tty"], {
        cwd: tpl.fixture.workspace,
        env: askEnv({ ...tpl.fixture, home, tracePath }, gateway),
        timeoutMs: TIMEOUT,
      });
      const after = JSON.parse(readFileSync(recPath, "utf8")) as Record<string, any>;
      const toolText = gateway.requests.length >= 2 ? toolResultEnvelope(gateway.requests[1]!.body, "cp_interact") : "";
      return { result, after, toolText, trace: readFileSync(tracePath, "utf8") };
    } finally {
      gateway.stop();
    }
  }

  test("accepts checkpoints with combining suffixes up to 64 bytes and long hyperlinks", async () => {
    const tpl = await createExitedTtyTemplate();
    for (const revision of CHECKPOINT_REVISIONS) {
      const exactUnref = await runResumeCase(tpl, {
        revision,
        suffixLen: MAX_CELL_TEXT_BYTES,
        referenced: false,
        tailBytes: 2,
        rawReplayExact: false,
        hyperlinkUri: "https://example.com/" + "p".repeat(200),
      });
      expect(exactUnref.result.code, `rev=${revision} stderr=${exactUnref.result.stderr}`).toBe(0);
      expect(exactUnref.after.screen_recovery).toHaveProperty("available");
      expect(exactUnref.toolText).toContain("a\u0301");
    }
    const referencedFits = await runResumeCase(tpl, {
      revision: 3,
      suffixLen: 60,
      referenced: true,
      tailBytes: 2,
      rawReplayExact: false,
    });
    expect(referencedFits.result.code, referencedFits.result.stderr).toBe(0);
    expect(referencedFits.after.screen_recovery).toHaveProperty("available");
    expect(referencedFits.toolText).toContain(`a${"\u0301".repeat(31)}`);
  }, TIMEOUT * 2);

  test("refuses oversized combining suffix entries across boundaries without crashing", async () => {
    const tpl = await createExitedTtyTemplate();
    const corruptCases = [
      { label: "len=200 referenced", suffixLen: 200, referenced: true, codepoint: "a".charCodeAt(0), tailBytes: 2 },
      { label: "len=65 4-byte cp + 16-byte tail", suffixLen: MAX_CELL_TEXT_BYTES + 1, referenced: true, codepoint: 0x1f600, tailBytes: 16 },
      { label: "len=65 unreferenced", suffixLen: MAX_CELL_TEXT_BYTES + 1, referenced: false, codepoint: "a".charCodeAt(0), tailBytes: 0 },
      { label: "len=4096 referenced", suffixLen: 4096, referenced: true, codepoint: "a".charCodeAt(0), tailBytes: 2 },
    ] as const;
    for (const c of corruptCases) {
      const run = await runResumeCase(tpl, {
        revision: 3,
        codepoint: c.codepoint,
        suffixLen: c.suffixLen,
        referenced: c.referenced,
        tailBytes: c.tailBytes,
        rawReplayExact: false,
      });
      expect(run.result.code, `${c.label} stderr=${run.result.stderr}`).toBe(0);
      expect(run.result.signal, c.label).toBeNull();
      expect(run.result.stderr, c.label).not.toContain("panic:");
      expect(run.after.screen_recovery, c.label).toEqual({ unavailable: "corrupt" });
    }

    const fallback = await runResumeCase(tpl, {
      revision: 3,
      suffixLen: 200,
      referenced: true,
      tailBytes: 2,
      rawReplayExact: true,
    });
    expect(fallback.result.code, fallback.result.stderr).toBe(0);
    expect(fallback.result.signal).toBeNull();
    expect(fallback.after.screen_recovery).toEqual({ unavailable: "corrupt" });
    expect(fallback.toolText).toContain(`a${"\u0301".repeat(8)}`);
  }, TIMEOUT * 2);

  test("deterministic fixed-seed outside fuzz rejects only oversized combining suffixes", async () => {
    const tpl = await createExitedTtyTemplate();
    const next = mulberry32(0x54435032);
    const lengths = [1, 16, 62, 64, 65, 66, 82, 128, 512, 4096] as const;
    let sawValid = false;
    let sawOversized = false;
    for (let i = 0; i < 16; i += 1) {
      const revision = CHECKPOINT_REVISIONS[Math.floor(next() * CHECKPOINT_REVISIONS.length)]!;
      const suffixLen = lengths[i < lengths.length ? i : Math.floor(next() * lengths.length)]!;
      const oversized = suffixLen > MAX_CELL_TEXT_BYTES;
      const referenced = oversized ? next() < 0.75 : false;
      const rawReplayExact = oversized && next() < 0.35;
      const splitUtf8 = next() < 0.25;
      const tailBytes = splitUtf8 ? 1 : [0, 2, 16][Math.floor(next() * 3)]!;
      const run = await runResumeCase(tpl, {
        revision,
        codepoint: next() < 0.3 ? 0x1f600 : "a".charCodeAt(0),
        suffixLen,
        referenced,
        tailBytes,
        rawReplayExact,
        hyperlinkUri: next() < 0.5 ? "https://example.com/" + "h".repeat(120) : undefined,
        pendingUtf8: splitUtf8 ? new Uint8Array([0xcc]) : undefined,
        pendingUtf8Expected: splitUtf8 ? 2 : 0,
      });
      const tag = `i=${i} rev=${revision} len=${suffixLen} ref=${referenced} exact=${rawReplayExact} split=${splitUtf8}`;
      expect(run.result.code, `${tag} stderr=${run.result.stderr}`).toBe(0);
      expect(run.result.signal, tag).toBeNull();
      expect(run.result.stderr, tag).not.toContain("panic:");
      if (oversized) {
        sawOversized = true;
        expect(run.after.screen_recovery, tag).toEqual({ unavailable: "corrupt" });
        if (rawReplayExact) expect(run.toolText, tag).toContain(`a${"\u0301".repeat(8)}`);
      } else {
        sawValid = true;
        expect(run.after.screen_recovery, tag).toHaveProperty("available");
      }
    }
    expect(sawValid).toBe(true);
    expect(sawOversized).toBe(true);
  }, TIMEOUT * 3);
});

describe("shell TTY interact exit and timeout reporting", () => {
  type TtyPermissionMode = "auto" | "full-access";

  type IsolatedTtyEnv = {
    home: string;
    fxHome: string;
    workspace: string;
    tracePath: string;
  };

  type GatewayToolResultOutput = {
    type?: unknown;
    value?: unknown;
  };

  type StreamToolEndEvent = {
    type: "tool_end";
    call_id?: string;
    name?: string;
    status?: string;
  };

  type StreamToolCallEntry = {
    call_id?: string;
    name?: string;
    status?: string;
    error?: { category?: string; code?: string };
    command_result?: { exit_code?: number | null; timed_out?: boolean };
  };

  type StreamResultEvent = {
    type: "result";
    exit_code?: number;
    final_output?: string;
    tool_calls?: StreamToolCallEntry[];
  };

  function mulberry32(seed: number): () => number {
    let state = seed >>> 0;
    return () => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }

  function createIsolatedTtyEnv(mode: TtyPermissionMode): IsolatedTtyEnv {
    const home = realpathSync(createIsolatedTestHome());
    const fxHome = join(home, ".fx");
    const workspace = join(home, "workspace");
    const tracePath = join(home, "trace.log");
    mkdirSync(fxHome, { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(
      join(fxHome, "settings.json"),
      `${JSON.stringify({
        permission_mode: mode === "full-access" ? "yolo" : "auto",
        sandbox: "os",
        yolo_acknowledged: true,
        permission: {},
      })}\n`,
    );
    writeFileSync(tracePath, "");
    return { home, fxHome, workspace, tracePath };
  }

  function ttyAskEnv(
    env: IsolatedTtyEnv,
    gateway: ReturnType<typeof startDynamicFakeGateway>,
    mode: TtyPermissionMode,
  ): Record<string, string | undefined> {
    return {
      HOME: env.home,
      FX_HOME: env.fxHome,
      SHELL: terminalFixtureShell(),
      AI_GATEWAY_API_KEY: "fake-shell-tool-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_E2E_BUILD_CHANNEL: "dev",
      FX_PERMISSION_MODE: mode,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits",
      FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:9",
      FX_TRACE_LOG: env.tracePath,
      FX_TRACE_SCOPES: "shell,terminal,terminal_client,terminal_host,terminal_store,shutdown,tool,agent",
    };
  }

  function findToolResultOutput(body: string, callId: string): GatewayToolResultOutput | undefined {
    const parsed = JSON.parse(body) as {
      prompt?: Array<{ role?: string; content?: Array<Record<string, unknown>> }>;
    };
    for (const message of parsed.prompt ?? []) {
      if (message.role !== "tool" || !Array.isArray(message.content)) continue;
      for (const part of message.content) {
        if (part.type === "tool-result" && (part.toolCallId ?? part.tool_call_id) === callId) {
          const output = part.output;
          if (output && typeof output === "object" && !Array.isArray(output)) {
            return output as GatewayToolResultOutput;
          }
        }
      }
    }
    return undefined;
  }

  function parseStreamEvents(stdout: string): {
    toolEnds: StreamToolEndEvent[];
    resultEvent: StreamResultEvent | undefined;
  } {
    const toolEnds: StreamToolEndEvent[] = [];
    let resultEvent: StreamResultEvent | undefined;
    for (const rawLine of stdout.split("\n")) {
      const line = rawLine.trim();
      if (line.length === 0) continue;
      const event = JSON.parse(line) as Record<string, unknown>;
      if (event.type === "tool_end") {
        toolEnds.push(event as StreamToolEndEvent);
      } else if (event.type === "result") {
        resultEvent = event as StreamResultEvent;
      }
    }
    return { toolEnds, resultEvent };
  }

  function afterToolExecutionKinds(trace: string, callId: string): string[] {
    const kinds: string[] = [];
    const wantCall = `call_id=${callId}`;
    for (const rawLine of trace.split("\n")) {
      const line = rawLine.trim();
      if (line.length === 0) continue;
      const tokens = line.split(/\s+/);
      if (!tokens.includes("event=after_tool_execution")) continue;
      if (!tokens.includes(wantCall)) continue;
      for (const token of tokens) {
        if (token.startsWith("result_kind=")) {
          kinds.push(token.slice("result_kind=".length));
        }
      }
    }
    return kinds;
  }

  function traceLinesForCall(trace: string, callId: string): string {
    const wantCall = `call_id=${callId}`;
    return trace
      .split("\n")
      .filter((line) => line.includes(wantCall) || line.includes("event=tty_timeout_settle"))
      .join(" | ");
  }

  function ttyTimeoutSettleStates(trace: string): string[] {
    const states: string[] = [];
    for (const rawLine of trace.split("\n")) {
      const line = rawLine.trim();
      if (line.length === 0) continue;
      const tokens = line.split(/\s+/);
      if (!tokens.includes("event=tty_timeout_settle")) continue;
      for (const token of tokens) {
        if (token.startsWith("state=")) {
          states.push(token.slice("state=".length));
        }
      }
    }
    return states;
  }

  test("shell TTY interact with chars reports error on exit 124 and non-zero exit", async () => {
    const cases = [
      {
        label: "exit-124",
        runId: "tty_interact_run_124",
        interactId: "tty_interact_124",
        chars: "exit 124\n",
        expectedExitCode: 124,
        expectedStreamStatus: "failed",
        expectedCallStatus: "error",
        expectedOutputType: "error-text",
        expectedTraceKind: "error",
      },
      {
        label: "exit-0",
        runId: "tty_interact_run_0",
        interactId: "tty_interact_0",
        chars: "exit 0\n",
        expectedExitCode: 0,
        expectedStreamStatus: "completed",
        expectedCallStatus: "success",
        expectedOutputType: "text",
        expectedTraceKind: "model_output",
      },
      {
        label: "exit-7",
        runId: "tty_interact_run_7",
        interactId: "tty_interact_7",
        chars: "exit 7\n",
        expectedExitCode: 7,
        expectedStreamStatus: "failed",
        expectedCallStatus: "error",
        expectedOutputType: "error-text",
        expectedTraceKind: "error",
      },
    ] as const;

    const env = createIsolatedTtyEnv("auto");
    const runOutputs = new Map<string, GatewayToolResultOutput | undefined>();
    const interactNextBodies = new Map<string, string>();
    let step = 0;

    let gateway: ReturnType<typeof startDynamicFakeGateway> | undefined;
    let bodyFailed = false;
    try {
      gateway = startDynamicFakeGateway((body) => {
        const current = step;
        step += 1;
        if (current >= 2 && current % 2 === 0) {
          const previous = cases[current / 2 - 1];
          if (previous) interactNextBodies.set(previous.interactId, body);
        }
        if (current === cases.length * 2) {
          return fakeGatewayFinalText("TTY_INTERACT_EXITS_DONE");
        }
        const entry = cases[Math.floor(current / 2)];
        if (!entry) {
          return fakeGatewayFinalText("TTY_INTERACT_UNEXPECTED_STEP");
        }
        if (current % 2 === 0) {
          return ttyRun(entry.runId, "sh", { yield_time_ms: 200 });
        }
        const runOutput = findToolResultOutput(body, entry.runId);
        runOutputs.set(entry.runId, runOutput);
        let sessionId = "";
        try {
          const parsed = runOutput ? parseToolResultJson<Record<string, unknown>>(runOutput.value) : null;
          if (typeof parsed?.session_id === "string") sessionId = parsed.session_id;
        } catch {
          sessionId = "";
        }
        if (sessionId.length === 0) {
          return fakeGatewayFinalText(`TTY_INTERACT_MISSING_SESSION_${entry.label}`);
        }
        return fakeGatewayToolCall(entry.interactId, "shell", {
          request: {
            action: "interact",
            session_id: sessionId,
            chars: entry.chars,
            yield_time_ms: 2_000,
          },
        });
      }, { classifierDecision: "clear" });

      const ask = await runFx(
        [
          "ask",
          "--permission-mode",
          "auto",
          "--stream-events",
          "Run the interactive TTY exit cases.",
        ],
        {
          cwd: env.workspace,
          env: ttyAskEnv(env, gateway, "auto"),
          timeoutMs: TIMEOUT,
        },
      );
      const trace = existsSync(env.tracePath) ? readFileSync(env.tracePath, "utf8") : "";
      const baseDiag = `trace=${env.tracePath} stderr=${ask.stderr}`;
      expect(ask.code, baseDiag).toBe(0);
      expect(ask.signal, baseDiag).toBeNull();

      const { toolEnds, resultEvent } = parseStreamEvents(ask.stdout);
      expect(resultEvent, `${baseDiag} missing result event stdout=${ask.stdout}`).toBeDefined();
      expect(resultEvent!.final_output, `${baseDiag} stdout=${ask.stdout}`).toBe("TTY_INTERACT_EXITS_DONE");
      expect(Array.isArray(resultEvent!.tool_calls), `${baseDiag} stdout=${ask.stdout}`).toBe(true);

      for (const entry of cases) {
        const nextBody = interactNextBodies.get(entry.interactId);
        const runOutput = runOutputs.get(entry.runId);
        const output = nextBody ? findToolResultOutput(nextBody, entry.interactId) : undefined;
        const toolEnd = toolEnds.find((event) => event.call_id === entry.interactId);
        const toolCall = resultEvent!.tool_calls!.find((call) => call.call_id === entry.interactId);
        const diag =
          `case=${entry.label} ${baseDiag} run_output=${JSON.stringify(runOutput)} ` +
          `output=${JSON.stringify(output)} tool_end=${JSON.stringify(toolEnd)} ` +
          `tool_call=${JSON.stringify(toolCall)} trace_lines=${traceLinesForCall(trace, entry.interactId)}`;

        expect(nextBody, `${diag} missing next gateway request`).toBeDefined();
        expect(output, `${diag} missing tool-result output`).toBeDefined();
        expect(toolEnd, `${diag} missing tool_end event`).toBeDefined();
        expect(toolCall, `${diag} missing result.tool_calls entry`).toBeDefined();

        const parsed = parseToolResultJson<Record<string, unknown>>(output!.value);
        expect(parsed.state, `${diag} parsed=${JSON.stringify(parsed)}`).toBe("completed");
        expect(parsed.accepted_bytes, diag).toBe(entry.chars.length);
        expect(toolEnd!.status, diag).toBe(entry.expectedStreamStatus);
        expect(toolCall!.status, diag).toBe(entry.expectedCallStatus);
        expect(output!.type, diag).toBe(entry.expectedOutputType);
        expect(toolCall!.command_result?.exit_code, diag).toBe(entry.expectedExitCode);
        if (entry.expectedExitCode !== 0) {
          expect(toolCall!.error?.category, diag).toBe("command_failed");
          expect(toolCall!.error?.code, diag).toBe("nonzero_exit");
        } else {
          expect(toolCall!.error, diag).toBeUndefined();
        }
        expect(afterToolExecutionKinds(trace, entry.interactId), diag).toEqual([entry.expectedTraceKind]);
      }
    } catch (error) {
      bodyFailed = true;
      throw error;
    } finally {
      await runTeardown(
        [
          ["stop gateway", () => gateway?.stop()],
          ["cleanup isolated home", () => cleanupIsolatedTestHome(env.home)],
        ],
        bodyFailed,
      );
    }
  }, TIMEOUT);

  test("shell TTY timeout never returns running with TimeoutExpired across fuzzed yields", async () => {
    const next = mulberry32(0x24681357);
    const randInt = (min: number, max: number) => min + Math.floor(next() * (max - min + 1));
    const trialCount = 20;
    const trials = Array.from({ length: trialCount }, (_, index) => {
      const mode: TtyPermissionMode = index % 2 === 0 ? "full-access" : "auto";
      let timeoutMs: number;
      let yieldTimeMs: number;
      if (index < 6) {
        timeoutMs = index < 4 ? randInt(180, 220) : randInt(100, 250);
        yieldTimeMs = timeoutMs;
      } else if (index < 14) {
        timeoutMs = randInt(180, 220);
        yieldTimeMs = Math.max(0, timeoutMs + randInt(-25, 20));
      } else {
        timeoutMs = randInt(100, 250);
        yieldTimeMs = Math.max(0, timeoutMs + randInt(-25, 20));
      }
      return { index, mode, timeoutMs, yieldTimeMs };
    });

    let timedOutCount = 0;

    async function runTrial(trial: (typeof trials)[number]): Promise<void> {
      const env = createIsolatedTtyEnv(trial.mode);
      const runCallId = `tty_timeout_fuzz_run_${trial.index}`;
      const stopCallId = `tty_timeout_fuzz_stop_${trial.index}`;
      let step = 0;
      let step1Body = "";
      let stoppedSession = false;

      let gateway: ReturnType<typeof startDynamicFakeGateway> | undefined;
      let bodyFailed = false;
      try {
        gateway = startDynamicFakeGateway((body) => {
          const current = step;
          step += 1;
          if (current === 0) {
            return ttyRun(runCallId, "sleep 30", {
              timeout_ms: trial.timeoutMs,
              yield_time_ms: trial.yieldTimeMs,
            });
          }
          if (current === 1) {
            step1Body = body;
            let parsedStep1: Record<string, unknown> | null = null;
            try {
              const output = findToolResultOutput(body, runCallId);
              if (output) parsedStep1 = parseToolResultJson<Record<string, unknown>>(output.value);
            } catch {
              parsedStep1 = null;
            }
            if (
              parsedStep1?.state === "running" &&
              typeof parsedStep1.session_id === "string" &&
              parsedStep1.session_id.length > 0
            ) {
              stoppedSession = true;
              return fakeGatewayToolCall(stopCallId, "shell", {
                request: {
                  action: "stop",
                  session_id: parsedStep1.session_id,
                  force: true,
                },
              });
            }
            return fakeGatewayFinalText("TTY_TIMEOUT_FUZZ_DONE");
          }
          return fakeGatewayFinalText("TTY_TIMEOUT_FUZZ_DONE");
        }, { classifierDecision: "clear" });

        const ask = await runFx(
          [
            "ask",
            "--permission-mode",
            trial.mode,
            "--stream-events",
            "Run the timed TTY command.",
          ],
          {
            cwd: env.workspace,
            env: ttyAskEnv(env, gateway, trial.mode),
            timeoutMs: TIMEOUT,
          },
        );
        const trace = existsSync(env.tracePath) ? readFileSync(env.tracePath, "utf8") : "";
        const tag =
          `trial=${trial.index} mode=${trial.mode} timeout_ms=${trial.timeoutMs} ` +
          `yield_time_ms=${trial.yieldTimeMs} trace=${env.tracePath}`;
        expect(ask.code, `${tag} stderr=${ask.stderr}`).toBe(0);
        expect(ask.signal, tag).toBeNull();
        expect(step1Body.length, `${tag} missing step 1 request`).toBeGreaterThan(0);

        const output = findToolResultOutput(step1Body, runCallId);
        expect(output, `${tag} missing tool-result for ${runCallId}`).toBeDefined();
        const parsed = parseToolResultJson<Record<string, unknown>>(output!.value);
        const { resultEvent } = parseStreamEvents(ask.stdout);
        expect(resultEvent, `${tag} missing result event stdout=${ask.stdout}`).toBeDefined();
        expect(Array.isArray(resultEvent!.tool_calls), `${tag} stdout=${ask.stdout}`).toBe(true);
        const toolCall = resultEvent!.tool_calls!.find((entry) => entry.call_id === runCallId);
        expect(toolCall, `${tag} missing tool_call entry stdout=${ask.stdout}`).toBeDefined();

        const diag =
          `${tag} output=${JSON.stringify(output)} parsed=${JSON.stringify(parsed)} ` +
          `tool_call=${JSON.stringify(toolCall)} trace_lines=${traceLinesForCall(trace, runCallId)}`;

        expect(["running", "completed", "stopped", "lost"], diag).toContain(parsed.state);
        expect(!(parsed.state === "running" && parsed.error === "TimeoutExpired"), diag).toBe(true);

        if (parsed.error === "TimeoutExpired") {
          timedOutCount += 1;
          expect(toolCall!.status, diag).toBe("error");
          expect(output!.type, diag).toBe("error-text");
          expect(["completed", "stopped", "lost"], diag).toContain(parsed.state);
          expect(parsed.session_id, diag).toBeUndefined();
          expect(toolCall!.command_result?.timed_out, diag).toBe(true);
          expect(afterToolExecutionKinds(trace, runCallId), diag).toEqual(["error"]);
        } else if (parsed.state === "running") {
          expect(parsed.error, diag).toBeUndefined();
          expect(typeof parsed.session_id, diag).toBe("string");
          expect(stoppedSession, `${diag} expected stop follow-up for running TTY`).toBe(true);
        } else {
          expect(parsed.error, diag).toBe("TimeoutExpired");
        }

        const expectedRunKind = toolCall!.status === "error" ? "error" : "model_output";
        expect(afterToolExecutionKinds(trace, runCallId), diag).toEqual([expectedRunKind]);

        for (const settleState of ttyTimeoutSettleStates(trace)) {
          expect(settleState, `${diag} unexpected running state in tty_timeout_settle`).not.toBe("running");
        }
      } catch (error) {
        bodyFailed = true;
        throw error;
      } finally {
        await runTeardown(
          [
            ["stop gateway", () => gateway?.stop()],
            ["cleanup isolated home", () => cleanupIsolatedTestHome(env.home)],
          ],
          bodyFailed,
        );
      }
    }

    const concurrency = 5;
    let cursor = 0;
    let firstError: unknown = null;
    let hasError = false;
    const workers = Array.from({ length: Math.min(concurrency, trials.length) }, async () => {
      while (!hasError && cursor < trials.length) {
        const trial = trials[cursor]!;
        cursor += 1;
        try {
          await runTrial(trial);
        } catch (error) {
          if (!hasError) {
            firstError = error;
            hasError = true;
          }
          break;
        }
      }
    });
    await Promise.allSettled(workers);
    if (hasError) throw firstError;
    expect(timedOutCount).toBeGreaterThan(0);
  }, TIMEOUT * 2);
});
