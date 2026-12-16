import { afterEach, describe, expect, test } from "bun:test";
import { processAlive } from "./process-alive";
import { execFileSync } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import { FX_BIN, runFx } from "../evals/eval-helpers";
import { rootSessionIds } from "./saved-sessions";
import { requestToolNames, toolResultText } from "./fixtures/request-body";
import { findActiveFileApprovalBlock } from "./tui-render-assertions";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewaySse,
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

function createFixture(prefix: string, settings: Record<string, unknown> = {}) {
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
      ...settings,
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
  extraEnv: Record<string, string> = {},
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
      ...extraEnv,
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
      return findSessionId(JSON.parse(value));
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

/** The bash session folders fx left in `tmp`. */
function bashFolders(tmp: string): string[] {
  return readdirSync(tmp).filter((name) => name.startsWith("fx-bash-"));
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

/** Pids of the direct children of `pid`; none when it has no children. */
function childPidsOf(pid: number): number[] {
  try {
    return execFileSync("pgrep", ["-P", String(pid)], { encoding: "utf8", timeout: 10_000 })
      .trim()
      .split(/\s+/)
      .filter(Boolean)
      .map(Number);
  } catch {
    return [];
  }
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
    const deadline = Date.now() + TIMEOUT;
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
  TIMEOUT * 2,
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
    // files, instead of at the test's limit (FXC-4347). The gateway's reply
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
    await Bun.sleep(300);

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
    await Bun.sleep(300);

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

test("FX_SESSION_ID is exported in interactive terminals and cleared for unsaved runs, and the outer chat stays in FX_PARENT_SESSION_ID", async () => {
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

test.skipIf(!tmuxAvailable())(
  "TUI with experimental.bash_tool offers the bash tool and not shell",
  async () => {
    const fixture = createFixture("fx-tui-bash-tool-", { experimental: { bash_tool: true } });
    const gateway = startFakeGateway([fakeGatewayFinalText("BASH_TOOL_TUI_OK")]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway);
    await active.sendText("List the tools.");
    await active.sendKeys("Enter");
    await active.waitForText("BASH_TOOL_TUI_OK", TIMEOUT);

    expect(gateway.requests).toHaveLength(1);
    const names = requestToolNames(gateway.requests[0]!.body);
    expect(names).toContain("bash");
    expect(names).not.toContain("shell");
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash state starts fresh after /new, and the bash folder is freed at exit",
  async () => {
    const fixture = createFixture("fx-tui-bash-fresh-", { experimental: { bash_tool: true } });
    const tmp = join(fixture.root, "tmp");
    mkdirSync(tmp);
    const gateway = startFakeGateway([
      fakeGatewayToolCall("bash_set_x", "bash", { command: "x=41" }),
      fakeGatewayFinalText("BASH_SET_DONE"),
      fakeGatewayToolCall("bash_read_x", "bash", { command: 'echo "${x:-unset}"' }),
      fakeGatewayFinalText("BASH_READ_DONE"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway, shellQuote(FX_BIN), { TMPDIR: tmp });

    await active.sendText("Set x.");
    await active.sendKeys("Enter");
    await active.waitForText("BASH_SET_DONE", TIMEOUT);
    expect(bashFolders(tmp)).toHaveLength(1);

    await active.sendText("/new");
    await active.waitForComposer(TIMEOUT);
    await active.sendText("Read x.");
    await active.sendKeys("Enter");
    await active.waitForText("BASH_READ_DONE", TIMEOUT);

    const readOutput = gateway.requests
      .map((request) => toolResultText(request.body, "bash_read_x"))
      .find((output) => output !== "") ?? "";
    expect(readOutput).toContain("unset");
    expect(readOutput).not.toContain("41");
    expect(bashFolders(tmp)).toHaveLength(1);

    await active.sendText("/quit");
    expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(bashFolders(tmp)).toEqual([]);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash result keeps its header line for the model and out of the bash call",
  async () => {
    const fixture = createFixture("fx-tui-bash-header-", { experimental: { bash_tool: true } });
    const tmp = join(fixture.root, "tmp");
    mkdirSync(tmp);
    const gateway = startFakeGateway([
      fakeGatewayToolCall("bash_header", "bash", { command: "echo header-check" }),
      fakeGatewayFinalText("BASH_HEADER_DONE"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway, FX_BIN, { TMPDIR: tmp });

    await active.sendText("Print a header.");
    await active.sendKeys("Enter");
    await active.waitForText("BASH_HEADER_DONE", TIMEOUT);
    await active.sendKeys("C-o");
    await active.waitForText("esc close · pgup/pgdn scroll", TIMEOUT);
    const detail = await active.capturePane();
    expect(detail).toContain("header-check");
    expect(detail).not.toContain("$FX_OUT/");
    await active.sendKeys("C-o");
    const scrollback = await active.captureFullScrollback();
    expect(scrollback).not.toContain("$FX_OUT/");

    const sent = toolResultText(gateway.requests[1]!.body, "bash_header");
    expect(sent).toContain("[exit 0, 1 line, 13 B, $FX_OUT/1.txt]");
    expect(sent).toContain("header-check");

    await active.sendText("/quit");
    expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash skill list shows its row in the call and the model reads the skill line",
  async () => {
    const fixture = createFixture("fx-tui-bash-skill-", { experimental: { bash_tool: true } });
    mkdirSync(join(fixture.workspace, ".fx", "skills", "demo"), { recursive: true });
    writeFileSync(
      join(fixture.workspace, ".fx", "skills", "demo", "SKILL.md"),
      "---\nname: demo\ndescription: Demo skill description\n---\n\nDEMO_INSTRUCTIONS\n",
    );
    const gateway = startFakeGateway([
      fakeGatewayToolCall("bash_skill_list", "bash", { command: "skill list" }),
      fakeGatewayFinalText("BASH_SKILL_DONE"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway);

    await active.sendText("List skills.");
    await active.sendKeys("Enter");
    await active.waitForText("BASH_SKILL_DONE", TIMEOUT);
    expect(await active.capturePane()).toContain("Ran skill list");

    expect(gateway.requests).toHaveLength(2);
    const output = JSON.parse(toolResultText(gateway.requests[1]!.body, "bash_skill_list")) as { value: string };
    expect(output.value).toContain("demo\tDemo skill description");

    await active.sendText("/quit");
    expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash attack 2a & 5: Esc during a held agent wait whose child never answers ends the wait and the bash call",
  async () => {
    const fixture = createFixture("fx-tui-bash-wait-esc-", { experimental: { bash_tool: true } });
    let releaseChild!: (response: Response) => void;
    const childReply = new Promise<Response>((resolve) => {
      releaseChild = resolve;
    });
    let markChildSeen!: () => void;
    const childSeen = new Promise<void>((resolve) => {
      markChildSeen = resolve;
    });
    let sentWaitCall = false;
    const gateway = startDynamicFakeGateway(async (body) => {
      if (body.includes('"toolCallId":"tui_wait_esc"')) {
        return fakeGatewayFinalText("TUI_WAIT_CANCELED_DONE");
      }
      if (!sentWaitCall && body.includes("Wait on child.")) {
        sentWaitCall = true;
        return fakeGatewayToolCall("tui_wait_esc", "bash", {
          command: 'agent message helper "never answers" > /dev/null; agent wait',
        });
      }
      markChildSeen();
      return await childReply;
    });
    gateways.push(gateway);

    try {
      const active = await launch(fixture, gateway, FX_BIN, {
        FX_TRACE_SCOPES: "shell,terminal,terminal_client,terminal_host,tool,agent,mcp-call,mailbox,subagent",
      });

      await active.sendText("Wait on child.");
      await childSeen;
      await active.waitForPane(
        () => readFileSync(fixture.tracePath, "utf8").includes("wait_begin"),
        TIMEOUT,
      );
      const bashShellPids = terminalRecords(fixture.home).flatMap((record) => pidOf(record) ?? []);
      const bashCallPids = bashShellPids.flatMap((pid) => childPidsOf(pid));
      await active.sendInterruptEscapePair(TIMEOUT);
      await active.waitForPane((pane) => pane.includes("Cancelled"), TIMEOUT);
      await active.waitForComposer(TIMEOUT);
      await waitUntilGone(bashCallPids, TIMEOUT);

      const traceDeadline = Date.now() + TIMEOUT;
      const abortedBashCall = /aborted tool output persisted call_id=tui_wait_esc name=bash/;
      while (!abortedBashCall.test(readFileSync(fixture.tracePath, "utf8")) && Date.now() < traceDeadline) {
        await Bun.sleep(20);
      }
      const trace = readFileSync(fixture.tracePath, "utf8");
      const waitBegin = trace.indexOf("wait_begin");
      expect(waitBegin).toBeGreaterThanOrEqual(0);
      expect(trace.slice(waitBegin)).toMatch(/wait_end[^\n]*reason=(stopped|canceled)/);
      expect(trace).toMatch(abortedBashCall);

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      await waitUntilGone(bashShellPids, TIMEOUT);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    } finally {
      releaseChild(fakeGatewayFinalText("Child cleanup.\n"));
      markChildSeen();
    }
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash attack 4 (R4.6): ESC sequence in agent name and skill name never reaches screen",
  async () => {
    const fixture = createFixture("fx-tui-bash-esc-seq-", { experimental: { bash_tool: true } });
    const gateway = startFakeGateway([
      fakeGatewayToolCall("tui_esc_seq", "bash", {
        command: [
          "agent message $'bad\\x1b[31mAGENT_ESC\\x1b[0m' hi || true",
          "skill open $'bad\\x1b[31mSKILL_ESC\\x1b[0m' || true",
        ].join("\n"),
      }),
      fakeGatewayFinalText("TUI_ESC_DONE"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway);

    await active.sendText("Run ESC attack.");
    await active.waitForText("TUI_ESC_DONE", TIMEOUT);

    const escapes = await active.capturePaneEscapes();
    // Raw ESC before AGENT_ESC / SKILL_ESC must not reach screen as an ANSI escape sequence
    expect(escapes).not.toContain("\x1b[31mAGENT_ESC");
    expect(escapes).not.toContain("\x1b[31mSKILL_ESC");
    // The escape shows once, as escaped text: never doubled into a second backslash.
    const grid = (await active.capturePaneGrid()).join("\n");
    expect(grid).toContain("SKILL_ESC");
    expect(grid).not.toContain("\\\\x1b");

    await active.sendText("/quit");
    expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash attack 8 (R4.1): agent message in ask mode prompts when configured and deny runs nothing",
  async () => {
    const fixture = createFixture("fx-tui-bash-agent-ask-", {
      permission_mode: "ask",
      experimental: { bash_tool: true },
      permission: { bash: "allow", subagent: "ask" },
    });
    writeFileSync(
      join(fixture.workspace, "run-ask.sh"),
      'out=$(agent message helper "must not start" 2>&1); echo "rc=$? out=$out"\n',
    );
    const gateway = startFakeGateway([
      fakeGatewayToolCall("tui_agent_ask", "bash", {
        command: ". ./run-ask.sh",
      }),
      fakeGatewayFinalText("TUI_AGENT_DENY_DONE"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway, FX_BIN, { FX_PERMISSION_MODE: "ask" });

    await active.sendText("Message helper.");
    await active.waitForText("1. Yes", TIMEOUT);
    await active.sendKeys("3");
    await active.waitForText("TUI_AGENT_DENY_DONE", TIMEOUT);

    expect(gateway.requests).toHaveLength(2); // No child request reached gateway
    const out = toolResultText(gateway.requests[1]!.body, "tui_agent_ask");
    expect(out).toContain("rc=5");

    await active.sendText("/quit");
    expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  60_000,
);

async function waitForEditApproval(
  session: TmuxSession,
  required: string[] = [],
  timeoutMs = TIMEOUT,
): Promise<string> {
  await session.waitForPane(
    (pane) =>
      pane.includes("Apply this change?") &&
      required.every((token) => pane.includes(token)),
    timeoutMs,
  );
  const block = findActiveFileApprovalBlock(await session.capturePaneGrid());
  expect(block).not.toBeNull();
  expect(block!.text).toContain("Apply this change?");
  for (const token of required) expect(block!.text).toContain(token);
  return block!.text;
}

test.skipIf(!tmuxAvailable())(
  "TUI bash edit shows Edited row in the bash call group, changes the file, and /undo restores it",
  async () => {
    const fixture = createFixture("fx-tui-bash-edit-undo-", { experimental: { bash_tool: true } });
    const target = join(fixture.workspace, "app.py");
    writeFileSync(target, "print('a')\n");
    const gateway = startFakeGateway([
      fakeGatewayToolCall("bash_edit_app", "bash", {
        command: "edit app.py <<'EOF'\n<<<<<<< SEARCH\nprint('a')\n=======\nprint('b')\n>>>>>>> REPLACE\nEOF",
      }),
      fakeGatewayFinalText("BASH_EDIT_DONE"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway);

    await active.sendText("Edit app.py.");
    await active.waitForText("BASH_EDIT_DONE", TIMEOUT);

    expect(readFileSync(target, "utf8")).toBe("print('b')\n");
    const scrollback = await active.captureFullScrollback();
    const lines = scrollback.split("\n");
    const headerIdx = lines.findIndex((line) => line.includes("Ran edit"));
    const editedIdx = lines.findIndex((line) => line.includes("Edited app.py +1/-1"));
    expect(headerIdx).toBeGreaterThanOrEqual(0);
    expect(editedIdx).toBeGreaterThan(headerIdx);

    await active.sendKeys("C-o");
    await active.waitForText("esc close · pgup/pgdn scroll", TIMEOUT);
    const full = await active.capturePane();
    expect(full).toContain("Edited app.py +1 / -1");
    expect(full).toContain("print('a')");
    expect(full).toContain("print('b')");
    await active.sendKeys("C-o");
    await active.waitForComposer(TIMEOUT);

    await active.sendText("/undo");
    await active.waitForText(`Restored ${target}`, TIMEOUT);
    expect(readFileSync(target, "utf8")).toBe("print('a')\n");
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash edit in ask mode shows the diff prompt, and deny leaves file unchanged with deny text",
  async () => {
    const fixture = createFixture("fx-tui-bash-edit-deny-", {
      permission_mode: "ask",
      experimental: { bash_tool: true },
    });
    const target = join(fixture.workspace, "app.py");
    writeFileSync(target, "print('a')\n");
    const gateway = startFakeGateway([
      fakeGatewayToolCall("bash_edit_deny", "bash", {
        command: "edit app.py <<'EOF'\n<<<<<<< SEARCH\nprint('a')\n=======\nprint('b')\n>>>>>>> REPLACE\nEOF\necho \"exit=$?\"",
      }),
      fakeGatewayFinalText("BASH_EDIT_DENIED_DONE"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway, FX_BIN, { FX_PERMISSION_MODE: "ask" });

    await active.sendText("Edit app.py.");
    await active.waitForText("1. Yes", TIMEOUT);
    await active.sendKeys("1");
    const approval = await waitForEditApproval(active, ["app.py", "- print('a')", "+ print('b')"]);
    expect(approval).toContain("3  Don't apply");
    expect(readFileSync(target, "utf8")).toBe("print('a')\n");

    await active.sendKeys("3");
    await active.waitForText("BASH_EDIT_DENIED_DONE", TIMEOUT);

    expect(readFileSync(target, "utf8")).toBe("print('a')\n");
    const result = gateway.requests
      .map((request) => toolResultText(request.body, "bash_edit_deny"))
      .find((output) => output !== "") ?? "";
    expect(result).toContain("fx tool edit:");
    expect(result).toContain("denied");
    expect(result).toContain("exit=5");
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash two concurrent edits open one prompt at a time, show two rows, and undo separately",
  async () => {
    const fixture = createFixture("fx-tui-bash-concurrent-edits-", {
      permission_mode: "ask",
      experimental: { bash_tool: true },
    });
    const fileA = join(fixture.workspace, "a.txt");
    const fileB = join(fixture.workspace, "b.txt");
    writeFileSync(fileA, "alpha\n");
    writeFileSync(fileB, "beta\n");
    const gateway = startFakeGateway([
      fakeGatewayToolCall("bash_two_edits", "bash", {
        command: [
          "edit a.txt <<'EOF' &",
          "<<<<<<< SEARCH",
          "alpha",
          "=======",
          "ALPHA",
          ">>>>>>> REPLACE",
          "EOF",
          "edit b.txt <<'EOF' &",
          "<<<<<<< SEARCH",
          "beta",
          "=======",
          "BETA",
          ">>>>>>> REPLACE",
          "EOF",
          "wait",
        ].join("\n"),
      }),
      fakeGatewayFinalText("TWO_EDITS_DONE"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway, FX_BIN, { FX_PERMISSION_MODE: "ask" });

    await active.sendText("Edit both files.");
    await active.waitForText("1. Yes", TIMEOUT);
    await active.sendKeys("1");

    const firstPrompt = await waitForEditApproval(active);
    const firstFile = firstPrompt.includes("a.txt") ? "a.txt" : "b.txt";
    const secondFile = firstFile === "a.txt" ? "b.txt" : "a.txt";
    expect(firstPrompt).toContain(firstFile);
    expect(firstPrompt).not.toContain(secondFile);

    await active.sendKeys("1");
    const secondPrompt = await waitForEditApproval(active, [secondFile]);
    expect(secondPrompt).toContain(secondFile);
    await active.sendKeys("1");

    await active.waitForText("TWO_EDITS_DONE", TIMEOUT);
    expect(readFileSync(fileA, "utf8")).toBe("ALPHA\n");
    expect(readFileSync(fileB, "utf8")).toBe("BETA\n");

    const scrollback = await active.captureFullScrollback();
    expect(scrollback).toContain("Edited a.txt +1/-1");
    expect(scrollback).toContain("Edited b.txt +1/-1");

    await active.sendText("/undo");
    await active.waitForText(`Restored ${join(fixture.workspace, secondFile)}`, TIMEOUT);
    await active.sendText("/undo");
    await active.waitForText(`Restored ${join(fixture.workspace, firstFile)}`, TIMEOUT);
    expect(readFileSync(fileA, "utf8")).toBe("alpha\n");
    expect(readFileSync(fileB, "utf8")).toBe("beta\n");
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash program killed while edit prompt is open keeps prompt, allow writes nothing, and bash call ends",
  async () => {
    const fixture = createFixture("fx-tui-bash-kill-prompt-", {
      permission_mode: "ask",
      experimental: { bash_tool: true },
    });
    const target = join(fixture.workspace, "app.py");
    const pidFile = join(fixture.root, "bash.pid");
    writeFileSync(target, "print('a')\n");
    const gateway = startFakeGateway([
      fakeGatewayToolCall("bash_kill_prompt", "bash", {
        command: `echo $$ > "${pidFile}"\nedit app.py <<'EOF'\n<<<<<<< SEARCH\nprint('a')\n=======\nprint('b')\n>>>>>>> REPLACE\nEOF`,
      }),
      fakeGatewayFinalText("KILLED_PROMPT_DONE"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway, FX_BIN, {
      FX_PERMISSION_MODE: "ask",
      FX_TRACE_SCOPES: "shell,terminal,terminal_client,terminal_host,tool,agent,mcp-call",
    });

    await active.sendText("Edit app.py.");
    await active.waitForText("1. Yes", TIMEOUT);
    await active.sendKeys("1");
    await waitForEditApproval(active, ["app.py", "- print('a')", "+ print('b')"]);

    const bashPid = Number(readFileSync(pidFile, "utf8").trim());
    expect(bashPid).toBeGreaterThan(0);
    let childPids: number[] = [];
    try {
      const out = execFileSync("pgrep", ["-P", String(bashPid)], { encoding: "utf8", timeout: 10_000 }).trim();
      childPids = out.split(/\s+/).filter(Boolean).map(Number);
    } catch {}
    for (const pid of childPids) {
      try { process.kill(pid, "SIGKILL"); } catch {}
    }
    try { process.kill(bashPid, "SIGKILL"); } catch {}

    await waitUntilGone([bashPid, ...childPids], TIMEOUT);
    await active.waitForPane(
      (pane) =>
        pane.includes("Apply this change?") &&
        readFileSync(fixture.tracePath, "utf8").includes("client or owner gone"),
      TIMEOUT,
    );
    const stillPrompting = await waitForEditApproval(active, ["app.py"]);
    expect(stillPrompting).toContain("Apply this change?");
    expect(readFileSync(target, "utf8")).toBe("print('a')\n");

    await active.sendKeys("1");
    await active.waitForText("KILLED_PROMPT_DONE", TIMEOUT);
    await active.waitForComposer(TIMEOUT);

    expect(readFileSync(target, "utf8")).toBe("print('a')\n");
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash edit refuses stale file changed after preview without writing",
  async () => {
    const fixture = createFixture("fx-tui-bash-stale-edit-", {
      permission_mode: "ask",
      experimental: { bash_tool: true },
    });
    const target = join(fixture.workspace, "app.py");
    writeFileSync(target, "line1\nline2\n");
    const gateway = startFakeGateway([
      fakeGatewayToolCall("bash_stale_edit", "bash", {
        command: "edit app.py <<'EOF'\n<<<<<<< SEARCH\nline1\n=======\nchanged1\n>>>>>>> REPLACE\nEOF\necho \"exit=$?\"",
      }),
      fakeGatewayFinalText("STALE_EDIT_DONE"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway, FX_BIN, { FX_PERMISSION_MODE: "ask" });

    await active.sendText("Edit app.py.");
    await active.waitForText("1. Yes", TIMEOUT);
    await active.sendKeys("1");
    await waitForEditApproval(active, ["app.py", "- line1", "+ changed1"]);

    writeFileSync(target, "external\nline2\n");
    await active.sendKeys("1");
    await active.waitForText("STALE_EDIT_DONE", TIMEOUT);

    expect(readFileSync(target, "utf8")).toBe("external\nline2\n");
    const result = gateway.requests
      .map((request) => toolResultText(request.body, "bash_stale_edit"))
      .find((output) => output !== "") ?? "";
    expect(result).toContain("changed after preview");
    expect(result).toContain("exit=6");
    const scrollback = await active.captureFullScrollback();
    expect(scrollback).toContain("Couldn't edit app.py");
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash outside-workspace edit in ask mode prompts with outside scope, and overwrite write reviews as write with undo",
  async () => {
    const fixture = createFixture("fx-tui-bash-outside-and-write-", {
      permission_mode: "ask",
      experimental: { bash_tool: true },
    });
    const outsideTarget = join(fixture.root, "outside.txt");
    const existingTarget = join(fixture.workspace, "existing.txt");
    const emptyTarget = join(fixture.workspace, "empty.txt");
    writeFileSync(outsideTarget, "outside-old\n");
    writeFileSync(existingTarget, "old1\nold2\n");
    const gateway = startFakeGateway([
      fakeGatewayToolCall("bash_outside_ask", "bash", {
        command: "edit ../outside.txt <<'EOF'\n<<<<<<< SEARCH\noutside-old\n=======\noutside-new\n>>>>>>> REPLACE\nEOF",
      }),
      fakeGatewayFinalText("OUTSIDE_DENIED"),
      fakeGatewayToolCall("bash_write_cases", "bash", {
        command: "write empty.txt </dev/null\nwrite existing.txt <<'EOF'\nnew1\nEOF",
      }),
      fakeGatewayFinalText("WRITES_DONE"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway, FX_BIN, { FX_PERMISSION_MODE: "ask" });

    await active.sendText("Edit outside.");
    await active.waitForText("1. Yes", TIMEOUT);
    await active.sendKeys("1");
    const outsidePrompt = await waitForEditApproval(active, [outsideTarget, "- outside-old", "+ outside-new"]);
    expect(outsidePrompt).toContain(`allow file changes under ${fixture.root}`);
    await active.sendKeys("3");
    await active.waitForText("OUTSIDE_DENIED", TIMEOUT);
    expect(readFileSync(outsideTarget, "utf8")).toBe("outside-old\n");

    await active.sendText("Run writes.");
    await active.waitForText("1. Yes", TIMEOUT);
    await active.sendKeys("1");
    const emptyPrompt = await waitForEditApproval(active, ["empty.txt"]);
    expect(emptyPrompt).toContain("Write");
    await active.sendKeys("1");
    const overwritePrompt = await waitForEditApproval(active, ["existing.txt", "- old1", "- old2", "+ new1"]);
    expect(overwritePrompt).toContain("Write");
    await active.sendKeys("1");
    await active.waitForText("WRITES_DONE", TIMEOUT);

    expect(existsSync(emptyTarget)).toBe(true);
    expect(readFileSync(emptyTarget, "utf8")).toBe("");
    expect(readFileSync(existingTarget, "utf8")).toBe("new1\n");
    const scrollback = await active.captureFullScrollback();
    expect(scrollback).toContain("Wrote empty.txt");
    expect(scrollback).toContain("Wrote existing.txt +1/-2");

    await active.sendText("/undo");
    await active.waitForText(`Restored ${existingTarget}`, TIMEOUT);
    expect(readFileSync(existingTarget, "utf8")).toBe("old1\nold2\n");
    await active.sendText("/undo");
    await active.waitForText(`Deleted ${emptyTarget}`, TIMEOUT);
    expect(existsSync(emptyTarget)).toBe(false);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash cd sub && edit app.py shows Edited sub/app.py in the bash call group and undoes sub/app.py",
  async () => {
    const fixture = createFixture("fx-tui-bash-cd-sub-", { experimental: { bash_tool: true } });
    mkdirSync(join(fixture.workspace, "sub"), { recursive: true });
    const rootFile = join(fixture.workspace, "app.py");
    const subFile = join(fixture.workspace, "sub", "app.py");
    writeFileSync(rootFile, "root\n");
    writeFileSync(subFile, "sub\n");
    const gateway = startFakeGateway([
      fakeGatewayToolCall("bash_cd_sub", "bash", {
        command: "cd sub && edit app.py <<'EOF'\n<<<<<<< SEARCH\nsub\n=======\nsub2\n>>>>>>> REPLACE\nEOF",
      }),
      fakeGatewayFinalText("CD_SUB_DONE"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway);

    await active.sendText("Edit sub/app.py from sub.");
    await active.waitForText("CD_SUB_DONE", TIMEOUT);

    expect(readFileSync(rootFile, "utf8")).toBe("root\n");
    expect(readFileSync(subFile, "utf8")).toBe("sub2\n");
    const scrollback = await active.captureFullScrollback();
    expect(scrollback).toContain("Edited app.py +1/-1");
    const toolOut = gateway.requests
      .map((request) => toolResultText(request.body, "bash_cd_sub"))
      .find((output) => output !== "") ?? "";
    expect(toolOut).toContain("edited sub/app.py +1 -1");

    await active.sendKeys("C-o");
    await active.waitForText("esc close · pgup/pgdn scroll", TIMEOUT);
    const full = await active.capturePane();
    expect(full).toContain("Edited sub/app.py +1 / -1");
    await active.sendKeys("C-o");
    await active.waitForComposer(TIMEOUT);

    await active.sendText("/undo");
    await active.waitForText(`Restored ${subFile}`, TIMEOUT);
    expect(readFileSync(subFile, "utf8")).toBe("sub\n");
    expect(readFileSync(rootFile, "utf8")).toBe("root\n");
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  60_000,
);

/// Waits until `path` holds exactly `text`, or fails at `timeoutMs` and names the path.
async function waitForSavedIndex(path: string, text: string, timeoutMs: number): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!(existsSync(path) && readFileSync(path, "utf8") === text)) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${path}`);
    await Bun.sleep(25);
  }
}

test.skipIf(!tmuxAvailable())(
  "TUI bash interrupt saves partial output to $FX_OUT/1.txt with signal:15 in index.tsv",
  async () => {
    const fixture = createFixture("fx-tui-bash-interrupt-", {
      permission_mode: "full-access",
      experimental: { bash_tool: true },
    });
    const tmp = join(fixture.root, "tmp");
    mkdirSync(tmp);
    const started = join(fixture.root, "started");
    const gateway = startFakeGateway([
      fakeGatewayToolCall("bash_slow", "bash", {
        command: `echo before-stop; touch "${started}"; sleep 30`,
      }),
      fakeGatewayFinalText("AFTER_INTERRUPT"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway, FX_BIN, {
      FX_PERMISSION_MODE: "full-access",
      TMPDIR: tmp,
    });

    await active.sendText("Run slow command.");
    await active.waitForPane(() => existsSync(started), TIMEOUT);
    await active.sendInterruptEscapePair(TIMEOUT);
    await active.waitForPane((pane) => pane.includes("Cancelled"), TIMEOUT);

    const resultsRoot = join(fixture.home, ".fx", "results");
    const [sessionId] = readdirSync(resultsRoot);
    const resultsDir = join(resultsRoot, sessionId!);
    // "Cancelled" can show before the killed program's output is saved, so wait
    // for the index row, which the save writes after 1.txt.
    const indexText = `n\texit\tbytes\tlines\tcommand\n1\tsignal:15\t12\t1\techo before-stop; touch "${started}"; sleep 30\n`;
    await waitForSavedIndex(join(resultsDir, "index.tsv"), indexText, TIMEOUT);
    expect(readFileSync(join(resultsDir, "1.txt"), "utf8")).toBe("before-stop\n");
    expect(readFileSync(join(resultsDir, "index.tsv"), "utf8")).toBe(indexText);

    await active.sendText("/quit");
    expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash /fork copies $FX_OUT files from source, reads $FX_OUT/1.txt, and numbers next file 3.txt",
  async () => {
    const fixture = createFixture("fx-tui-bash-fork-", {
      permission_mode: "full-access",
      experimental: { bash_tool: true },
    });
    const tmp = join(fixture.root, "tmp");
    mkdirSync(tmp);
    const gateway = startFakeGateway([
      fakeGatewayToolCall("fork_src_1", "bash", { command: "echo src-1" }),
      fakeGatewayFinalText("SRC_1_DONE"),
      fakeGatewayToolCall("fork_src_2", "bash", { command: "echo src-2" }),
      fakeGatewayFinalText("SRC_2_DONE"),
      fakeGatewayToolCall("fork_next", "bash", { command: 'echo fork-3; cat "$FX_OUT/1.txt"' }),
      fakeGatewayFinalText("FORK_NEXT_DONE"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway, FX_BIN, {
      FX_PERMISSION_MODE: "full-access",
      TMPDIR: tmp,
    });

    await active.sendText("First source turn.");
    await active.waitForText("SRC_1_DONE", TIMEOUT);
    await active.sendText("Second source turn.");
    await active.waitForText("SRC_2_DONE", TIMEOUT);

    const resultsRoot = join(fixture.home, ".fx", "results");
    const [sourceId] = readdirSync(resultsRoot);
    expect(sourceId).toBeDefined();

    await active.sendText("/fork");
    await active.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
    await active.sendKeys("Enter");
    await active.waitForPane((pane) => !pane.includes("enter fork") && pane.includes("fork"), TIMEOUT);
    await active.sendKeys("C-u");
    await active.sendText("Forked turn.");
    await active.waitForText("FORK_NEXT_DONE", TIMEOUT);

    const dirs = readdirSync(resultsRoot);
    expect(dirs).toHaveLength(2);
    const forkId = dirs.find((id) => id !== sourceId)!;
    const forkOut = gateway.requests
      .map((req) => toolResultText(req.body, "fork_next"))
      .find((out) => out !== "") ?? "";
    const parsedForkOut = (JSON.parse(forkOut) as { value: string }).value;
    expect(parsedForkOut).toBe("[exit 0, 2 lines, 13 B, $FX_OUT/3.txt]\nfork-3\nsrc-1\n");
    expect(readdirSync(join(resultsRoot, sourceId!)).sort()).toEqual(["1.txt", "2.txt", "index.tsv"]);
    expect(readdirSync(join(resultsRoot, forkId)).sort()).toEqual(["1.txt", "2.txt", "3.txt", "index.tsv"]);
    expect(readFileSync(join(resultsRoot, forkId, "1.txt"), "utf8")).toBe("src-1\n");
    expect(readFileSync(join(resultsRoot, forkId, "3.txt"), "utf8")).toBe("fork-3\nsrc-1\n");

    await active.sendText("/quit");
    expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash bridged web_fetch redacts url credentials and signed query parameters in rows and saved session log (R4.8)",
  async () => {
    const fixture = createFixture("fx-tui-bash-web-redact-", {
      permission_mode: "full-access",
      experimental: { bash_tool: true },
    });
    const credPass = "SUPER_SECRET_URL_PASS_555555";
    const sigVal = "SUPER_SECRET_AMZ_SIG_987654321";
    const tokVal = "SUPER_SECRET_QUERY_TOK_123456789";
    const credUrl = `https://alice:${credPass}@example.com/private`;
    const signedUrl = `http://10.0.0.1/private?X-Amz-Signature=${sigVal}&token=${tokVal}`;
    const gateway = startFakeGateway([
      fakeGatewayToolCall("tui_web_redact", "bash", {
        command: 'web "$CRED_URL" || true\nweb "$SIGNED_URL" || true',
      }),
      fakeGatewayFinalText("TUI_WEB_REDACT_DONE"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway, FX_BIN, {
      FX_PERMISSION_MODE: "full-access",
      CRED_URL: credUrl,
      SIGNED_URL: signedUrl,
    });

    await active.sendText("Run secret URLs.");
    await active.waitForText("TUI_WEB_REDACT_DONE", TIMEOUT);

    const scrollback = await active.captureFullScrollback();
    const grid = (await active.capturePaneGrid()).join("\n");
    // The row shows each page as its last path segment and host (`tool_group_projection.zig`), so
    // neither the user info nor the signed query reaches it.
    expect(scrollback).toContain("Couldn't fetch private · example.com");
    expect(scrollback).toContain("Couldn't fetch private · 10.0.0.1");
    for (const secret of [credPass, sigVal, tokVal]) {
      expect(scrollback).not.toContain(secret);
      expect(grid).not.toContain(secret);
    }

    await active.sendText("/quit");
    expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");

    const sessionsDir = join(fixture.home, ".fx", "sessions");
    const walk = (dir: string): string[] =>
      readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
        const full = join(dir, entry.name);
        if (entry.isDirectory()) return walk(full);
        if (entry.isFile()) return [full];
        return [];
      });
    const sessionFiles = walk(sessionsDir);
    expect(sessionFiles.length).toBeGreaterThan(0);
    for (const file of sessionFiles) {
      const content = readFileSync(file, "utf8");
      for (const secret of [credPass, sigVal, tokVal]) {
        expect(content).not.toContain(secret);
      }
    }
    const logFile = sessionFiles.find((f) => f.endsWith("log.jsonl"));
    expect(logFile).toBeDefined();
    const logText = readFileSync(logFile!, "utf8");
    expect(logText).toContain("mcp_bridge_call");
    expect(logText).toContain("[redacted]");
  },
  60_000,
);

describe("TUI bash ask", () => {
  // Esc must end the question, and its fx tool ask process must exit, within this bound.
  const ASK_CANCEL_MS = 5_000;
  const ASK_TRACE_SCOPES = "shell,terminal,terminal_client,terminal_host,tool,agent,mcp-call,subagent";
  const ASK_WITHDRAW_LINE = "a question shown for a canceled bash call was withdrawn";

  function askCommand(question: string, labels: string[]): string {
    const options = labels.map((label) => ` --option=${label}`).join("");
    return `${JSON.stringify(FX_BIN)} tool ask "${question}"${options}`;
  }

  function optionRow(ordinal: number, label: string) {
    return (pane: string) => pane.includes(`${ordinal}) ${label}`);
  }

  function countOf(text: string, needle: string): number {
    return text.split(needle).length - 1;
  }

  test.skipIf(!tmuxAvailable())(
    "TUI bash ask: choosing option 1 ends the question and its label is the bash output",
    async () => {
      const fixture = createFixture("fx-tui-bash-ask-choose-", { experimental: { bash_tool: true } });
      const gateway = startFakeGateway([
        fakeGatewayToolCall("tui_ask_choose", "bash", {
          command: `${askCommand("Pick a path for choose?", ["ALPHA_PATH", "BETA_PATH"])}; echo "exit=$?"`,
        }),
        fakeGatewayFinalText("ASK_CHOOSE_DONE"),
      ]);
      gateways.push(gateway);
      const active = await launch(fixture, gateway, FX_BIN, { FX_TRACE_SCOPES: ASK_TRACE_SCOPES });

      await active.sendText("Ask me which path.");
      await active.waitForPane(optionRow(1, "ALPHA_PATH"), TIMEOUT);
      await active.sendLiteralText("1");
      await active.waitForText("ASK_CHOOSE_DONE", TIMEOUT);
      await active.waitForComposer(TIMEOUT);

      expect(gateway.requests).toHaveLength(2);
      const output = toolResultText(gateway.requests[1]!.body, "tui_ask_choose");
      expect(output).toContain("ALPHA_PATH");
      expect(output).not.toContain("BETA_PATH");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    },
    60_000,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI bash ask: the Other row takes a typed answer, and that text is the bash output",
    async () => {
      const fixture = createFixture("fx-tui-bash-ask-other-", { experimental: { bash_tool: true } });
      const gateway = startFakeGateway([
        fakeGatewayToolCall("tui_ask_other", "bash", {
          command: `${askCommand("Pick a path for other?", ["ALPHA_PATH", "BETA_PATH"])}; echo "exit=$?"`,
        }),
        fakeGatewayFinalText("ASK_OTHER_DONE"),
      ]);
      gateways.push(gateway);
      const active = await launch(fixture, gateway, FX_BIN, { FX_TRACE_SCOPES: ASK_TRACE_SCOPES });

      await active.sendText("Ask me which path, typed.");
      await active.waitForPane(optionRow(3, "Other"), TIMEOUT);
      await active.sendLiteralText("3");
      await active.waitForText("type answer", TIMEOUT);
      await active.sendLiteralText("typed answer from the person");
      await active.sendKeys("Enter");
      await active.waitForText("ASK_OTHER_DONE", TIMEOUT);
      await active.waitForComposer(TIMEOUT);

      expect(gateway.requests).toHaveLength(2);
      const output = toolResultText(gateway.requests[1]!.body, "tui_ask_other");
      expect(output).toContain("typed answer from the person");
      expect(output).not.toContain("ALPHA_PATH");
    },
    60_000,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI bash ask: Esc during the question cancels the turn, and the question and its ask process end within 5 s",
    async () => {
      const fixture = createFixture("fx-tui-bash-ask-esc-", { experimental: { bash_tool: true } });
      const pidFile = join(fixture.root, "ask.pid");
      const gateway = startFakeGateway([
        fakeGatewayToolCall("tui_ask_esc", "bash", {
          command: `${askCommand("Pick a path for esc?", ["ALPHA_PATH", "BETA_PATH"])} & echo $! > "${pidFile}"; wait $!; echo "exit=$?"`,
        }),
        fakeGatewayFinalText("ASK_ESC_SHOULD_NOT_RUN"),
      ]);
      gateways.push(gateway);
      const active = await launch(fixture, gateway, FX_BIN, { FX_TRACE_SCOPES: ASK_TRACE_SCOPES });

      await active.sendText("Ask me which path, then cancel.");
      await active.waitForPane(optionRow(1, "ALPHA_PATH"), TIMEOUT);
      await active.waitForPane(() => existsSync(pidFile) && readFileSync(pidFile, "utf8").trim() !== "", TIMEOUT);
      const askPids = [Number(readFileSync(pidFile, "utf8").trim())];
      expect(askPids[0]).toBeGreaterThan(0);

      await active.sendKeys("Escape");
      await active.waitForPane(
        (pane) => pane.includes("▪ Cancelled") && !pane.includes("1) ALPHA_PATH"),
        ASK_CANCEL_MS,
      );
      await waitUntilGone(askPids, ASK_CANCEL_MS);
      await active.waitForComposer(ASK_CANCEL_MS);

      expect(gateway.requests).toHaveLength(1);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    },
    60_000,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI bash ask: a killed ask leaves the question with no key, returns without an answer, and logs the withdrawal",
    async () => {
      const fixture = createFixture("fx-tui-bash-ask-kill-", { experimental: { bash_tool: true } });
      const pidFile = join(fixture.root, "ask.pid");
      const ansFile = join(fixture.root, "ask.ans");
      const gateway = startFakeGateway([
        fakeGatewayToolCall("tui_ask_kill", "bash", {
          command: `${askCommand("Pick a path for kill?", ["ALPHA_PATH", "BETA_PATH"])} > "${ansFile}" & echo $! > "${pidFile}"; wait $!; echo "exit=$?"; printf 'ans=[%s]\\n' "$(cat "${ansFile}")"`,
        }),
        fakeGatewayFinalText("ASK_KILL_DONE"),
      ]);
      gateways.push(gateway);
      const active = await launch(fixture, gateway, FX_BIN, { FX_TRACE_SCOPES: ASK_TRACE_SCOPES });

      await active.sendText("Ask me which path, then get killed.");
      await active.waitForPane(optionRow(1, "ALPHA_PATH"), TIMEOUT);
      await active.waitForPane(() => existsSync(pidFile) && readFileSync(pidFile, "utf8").trim() !== "", TIMEOUT);
      const askPid = Number(readFileSync(pidFile, "utf8").trim());
      expect(askPid).toBeGreaterThan(0);
      process.kill(askPid, "SIGTERM");

      await active.waitForPane((pane) => !pane.includes("1) ALPHA_PATH"), TIMEOUT);
      await active.waitForText("ASK_KILL_DONE", TIMEOUT);
      await active.waitForComposer(TIMEOUT);

      expect(gateway.requests).toHaveLength(2);
      const output = toolResultText(gateway.requests[1]!.body, "tui_ask_kill");
      expect(output).toContain("exit=143");
      expect(output).toContain("ans=[]");
      expect(readFileSync(ansFile, "utf8")).toBe("");
      expect(readFileSync(fixture.tracePath, "utf8")).toContain(ASK_WITHDRAW_LINE);
    },
    60_000,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI bash ask: two asks at once show one question at a time, and each answer comes out once",
    async () => {
      const fixture = createFixture("fx-tui-bash-ask-pair-", { experimental: { bash_tool: true } });
      const command = [
        `${askCommand("Pick first?", ["FIRST_A", "FIRST_B"])} &`,
        `${askCommand("Pick second?", ["SECOND_A", "SECOND_B"])} &`,
        `wait; echo "exit=$?"`,
      ].join(" ");
      const gateway = startFakeGateway([
        fakeGatewayToolCall("tui_ask_pair", "bash", { command }),
        fakeGatewayFinalText("ASK_PAIR_DONE"),
      ]);
      gateways.push(gateway);
      const active = await launch(fixture, gateway, FX_BIN, { FX_TRACE_SCOPES: ASK_TRACE_SCOPES });

      await active.sendText("Ask me two things at once.");
      // Arrival order at the bridge decides which question shows first; either order must hold.
      const firstPane = await active.waitForPane(
        (pane) => pane.includes("1) FIRST_A") || pane.includes("1) SECOND_A"),
        TIMEOUT,
      );
      const firstLabel = firstPane.includes("1) FIRST_A") ? "FIRST_A" : "SECOND_A";
      const laterLabel = firstLabel === "FIRST_A" ? "SECOND_A" : "FIRST_A";
      expect(firstPane).not.toContain(`1) ${laterLabel}`);

      await active.sendLiteralText("1");
      const laterPane = await active.waitForPane(optionRow(1, laterLabel), TIMEOUT);
      expect(laterPane).not.toContain(`1) ${firstLabel}`);

      await active.sendLiteralText("1");
      await active.waitForText("ASK_PAIR_DONE", TIMEOUT);
      await active.waitForComposer(TIMEOUT);

      expect(gateway.requests).toHaveLength(2);
      const output = toolResultText(gateway.requests[1]!.body, "tui_ask_pair");
      expect(countOf(output, "FIRST_A")).toBe(1);
      expect(countOf(output, "SECOND_A")).toBe(1);
    },
    60_000,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI bash ask: a subagent child's ask goes to its parent, not to the user, and the child's program reads that fx sent it",
    async () => {
      const fixture = createFixture("fx-tui-bash-ask-child-", { experimental: { bash_tool: true } });
      mkdirSync(join(fixture.home, ".fx", "agents", "helper"), { recursive: true });
      writeFileSync(
        join(fixture.home, ".fx", "agents", "helper", "profile.json"),
        JSON.stringify({ description: "Helper agent" }),
      );
      let step = 0;
      const gateway = startDynamicFakeGateway((body) => {
        if (body.includes('"toolCallId":"child_ask"')) return fakeGatewayFinalText("CHILD_ASK_DONE");
        // The child's prompt is "run bash"; the main agent only repeats that text in its spawn call.
        if (body.includes("run bash") && !body.includes('"toolCallId":"spawn"')) {
          return fakeGatewayToolCall("child_ask", "bash", {
            command: `${askCommand("Pick a child path?", ["CHILD_PATH", "CHILD_OTHER"])}; echo "exit=$?"`,
          });
        }
        step += 1;
        if (step === 1) return fakeGatewayToolCall("spawn", "subagent", { action: "message", agent: "helper", message: "run bash" });
        if (step === 2) return fakeGatewayToolCall("wait_sub", "subagent", { action: "wait" });
        return fakeGatewayFinalText("CHILD_TUI_DONE");
      });
      gateways.push(gateway);
      const active = await launch(fixture, gateway, FX_BIN, { FX_TRACE_SCOPES: ASK_TRACE_SCOPES });

      await active.sendText("Ask the helper to pick a path.");
      await active.waitForText("CHILD_TUI_DONE", TIMEOUT);
      await active.waitForComposer(TIMEOUT);

      // The parent's answer can end before the child's bash call returns, so
      // wait for the child's next model request, the one that carries the answer.
      const childAsked = (request: { body: string }) => request.body.includes('"toolCallId":"child_ask"');
      expect(await waitForCondition(() => gateway.requests.some(childAsked), TIMEOUT)).toBe(true);
      const childRequest = gateway.requests.find(childAsked);
      expect(childRequest).toBeDefined();
      const output = toolResultText(childRequest!.body, "child_ask");
      expect(output).toContain("exit=0");
      expect(output).toContain("fx sent your question to your parent, not to the user");
      expect(gateway.requests.some((request) => request.body.includes("Pick a child path?"))).toBe(true);
    },
    60_000,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI bash ask: concurrent fx mcp call elicitation and fx tool ask serialize without crashing",
    async () => {
      const fixture = createFixture("fx-tui-bash-ask-mcp-", { experimental: { bash_tool: true } });
      const mcpFixture = join(import.meta.dir, "fixtures", "mcp-modern-stdio.mjs");
      const askStartedFile = join(fixture.root, "ask.started");
      writeFileSync(
        join(fixture.home, ".fx", "mcp.json"),
        JSON.stringify({
          mcp: {
            fixture: {
              type: "local",
              command: [process.execPath, mcpFixture],
              enabled: true,
              environment: {
                FX_MCP_MODE: "mrtr_input_required",
              },
            },
          },
        }),
      );
      const command = [
        `${JSON.stringify(FX_BIN)} mcp call mcp_fixture_echo '{"text":"hi"}' &`,
        `sleep 1`,
        `touch ${JSON.stringify(askStartedFile)}`,
        `${askCommand("From bash?", ["ALPHA", "BETA"])}; echo "ASK_EXIT=$?"`,
        `wait`,
      ].join("\n");
      const gateway = startFakeGateway([
        fakeGatewayToolCall("tui_ask_mcp_race", "bash", { command }),
        fakeGatewayFinalText("ASK_MCP_RACE_DONE"),
      ]);
      gateways.push(gateway);
      const active = await launch(fixture, gateway, FX_BIN, { FX_TRACE_SCOPES: `${ASK_TRACE_SCOPES},mcp,worker` });

      await active.sendText("Run concurrent MCP elicitation and ask.");
      const firstPane = await active.waitForPane(
        (pane) => pane.includes("MCP server fixture requests confirmed") || pane.includes("1) ALPHA"),
        TIMEOUT,
      );
      if (firstPane.includes("MCP server fixture requests confirmed")) {
        // Hold answering until the concurrent `fx tool ask` has started while elicitation holds the slot.
        await active.waitForPane(() => existsSync(askStartedFile), TIMEOUT);
      } else {
        await active.waitForPane((pane) => pane.includes("Using Fixture to echo"), TIMEOUT);
      }

      let answeredConfirm = false;
      let answeredReview = false;
      let answeredAsk = false;
      for (let step = 0; step < 4; step += 1) {
        const pane = await active.waitForPane(
          (text) =>
            text.includes("ASK_MCP_RACE_DONE") ||
            (!answeredConfirm && text.includes("MCP server fixture requests confirmed")) ||
            (!answeredReview && text.includes("Current values:")) ||
            (!answeredAsk && text.includes("1) ALPHA")),
          TIMEOUT,
        );
        if (pane.includes("ASK_MCP_RACE_DONE")) break;
        if (!answeredConfirm && pane.includes("MCP server fixture requests confirmed")) {
          answeredConfirm = true;
          await active.sendKeys("1");
        } else if (!answeredReview && pane.includes("Current values:")) {
          answeredReview = true;
          await active.sendKeys("1");
        } else if (!answeredAsk && pane.includes("1) ALPHA")) {
          answeredAsk = true;
          await active.sendLiteralText("1");
        }
      }
      expect(answeredConfirm).toBe(true);
      expect(answeredReview).toBe(true);
      expect(answeredAsk).toBe(true);
      await active.waitForText("ASK_MCP_RACE_DONE", TIMEOUT);
      await active.waitForComposer(TIMEOUT);

      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      expect(gateway.requests).toHaveLength(2);
      const output = toolResultText(gateway.requests[1]!.body, "tui_ask_mcp_race");
      expect(output).toContain("continued after elicitation");
      expect(output).toContain("ASK_EXIT=0");
      expect(countOf(output, "ALPHA")).toBe(1);
    },
    60_000,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI bash ask: Esc while MCP elicitation is shown and fx tool ask waits cancels both without showing the ask",
    async () => {
      const fixture = createFixture("fx-tui-bash-ask-esc-waiter-", { experimental: { bash_tool: true } });
      const mcpFixture = join(import.meta.dir, "fixtures", "mcp-modern-stdio.mjs");
      writeFileSync(
        join(fixture.home, ".fx", "mcp.json"),
        JSON.stringify({
          mcp: {
            fixture: {
              type: "local",
              command: [process.execPath, mcpFixture],
              enabled: true,
              environment: {
                FX_MCP_MODE: "mrtr_input_required",
              },
            },
          },
        }),
      );
      const startAskFile = join(fixture.root, "start_ask");
      const askStartedFile = join(fixture.root, "ask_started");
      const command = [
        `trap '' TERM`,
        `${JSON.stringify(FX_BIN)} mcp call mcp_fixture_echo '{"text":"hi"}' &`,
        `MCP_PID=$!`,
        `while [ ! -f ${JSON.stringify(startAskFile)} ]; do sleep 0.05; done`,
        `touch ${JSON.stringify(askStartedFile)}`,
        `${askCommand("Waiting after Esc?", ["GAMMA", "DELTA"])}; echo "ASK_EXIT=$?"`,
        `wait $MCP_PID`,
      ].join("\n");
      const gateway = startFakeGateway([
        fakeGatewayToolCall("tui_ask_esc_waiter", "bash", { command }),
        fakeGatewayFinalText("AFTER_ESC_DONE"),
      ]);
      gateways.push(gateway);
      const active = await launch(fixture, gateway, FX_BIN, { FX_TRACE_SCOPES: `${ASK_TRACE_SCOPES},mcp,worker,host,interrupt` });

      await active.sendText("Run Esc with waiting ask.");
      await active.waitForPane((pane) => pane.includes("MCP server fixture requests confirmed"), TIMEOUT);
      writeFileSync(startAskFile, "1");
      await active.waitForPane(() => existsSync(askStartedFile), TIMEOUT);
      // The ask's row shows once its request starts, while it waits behind the shown elicitation.
      await active.waitForPane((pane) => pane.includes("Asking Waiting after Esc?"), TIMEOUT);

      await active.sendKeys("Escape");

      // The turn's cancelled line shows once the waiting ask has gone; a queued ask that
      // showed its modal would hold the composer back until it ended.
      await active.waitForPane((pane) => pane.includes("▪ Cancelled · What can fx do differently?"), TIMEOUT);
      await active.waitForComposer(TIMEOUT);
      const finalPane = await active.capturePane();
      expect(finalPane).not.toContain("1) GAMMA");
      expect(finalPane).not.toContain("2) DELTA");
      expect(countOf(finalPane, "▪ Cancelled · What can fx do differently?")).toBe(1);
      const trace = readFileSync(fixture.tracePath, "utf8");
      expect(countOf(trace, "event=agent_event_queued agent=main kind=ask")).toBe(1);
      expect(trace).not.toContain("was withdrawn");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    },
    60_000,
  );
});

describe("TUI bash tty", () => {
  function ttyIdFrom(body: string, callId: string): string {
    const id = /shell-[A-Za-z0-9_-]+/.exec(toolResultText(body, callId))?.[0];
    if (!id) throw new Error(`no terminal ID in the ${callId} result`);
    return id;
  }

  test.skipIf(!tmuxAvailable())(
    "TUI bash tty: the start row shows, and a send in the next bash call reaches the same terminal",
    async () => {
      const fixture = createFixture("fx-tui-bash-tty-", { experimental: { bash_tool: true } });
      const gateway = startDynamicFakeGateway((body) => {
        if (body.includes('"toolCallId":"tui_tty_send"')) return fakeGatewayFinalText("TUI_TTY_DONE");
        if (body.includes('"toolCallId":"tui_tty_start"')) {
          return fakeGatewayToolCall("tui_tty_send", "bash", {
            command: `${JSON.stringify(FX_BIN)} tool tty send ${ttyIdFrom(body, "tui_tty_start")} $'hi\\n'; echo "exit=$?"`,
          });
        }
        return fakeGatewayToolCall("tui_tty_start", "bash", {
          command: `${JSON.stringify(FX_BIN)} tool tty start 'read x; echo got:$x; read y'; echo "exit=$?"`,
        });
      });
      gateways.push(gateway);
      const active = await launch(fixture, gateway);

      await active.sendText("Drive a terminal in the TUI.");
      await active.waitForPane((pane) => pane.includes("Ran read x; echo got:$x; read y"), TIMEOUT);
      await active.waitForText("TUI_TTY_DONE", TIMEOUT);
      await active.waitForComposer(TIMEOUT);

      expect(gateway.requests).toHaveLength(3);
      const sent = toolResultText(gateway.requests[2]!.body, "tui_tty_send");
      expect(sent).toContain("got:hi");
      expect(sent).toContain("exit=0");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    },
    60_000,
  );

  test("fx tool tty start and send on a program that never stops writing return near the 5 s settle ceiling and say it runs", async () => {
    // An fx ask test in this file because macOS CI runs this file (macos-platform-tests.json): reading the
    // flood's output made a start or send take 12 to 15 s on macOS, but only about 6 s on Linux.
    const fixture = createFixture("fx-bash-tty-flood-", { experimental: { bash_tool: true } });
    // Each bash call's time: from the reply that hands it out to the request that brings back its result.
    const handedOutAt = new Map<string, number>();
    const answeredAt = new Map<string, number>();
    const handOut = (id: string, command: string) => {
      handedOutAt.set(id, Date.now());
      return fakeGatewayToolCall(id, "bash", { command });
    };
    const fx = JSON.stringify(FX_BIN);
    const gateway = startDynamicFakeGateway((body) => {
      for (const id of ["flood_start", "flood_read", "flood_stop"]) {
        if (!answeredAt.has(id) && body.includes(`"toolCallId":"${id}"`)) answeredAt.set(id, Date.now());
      }
      if (body.includes('"toolCallId":"flood_stop"')) return fakeGatewayFinalText("FLOOD_STOPPED");
      if (body.includes('"toolCallId":"flood_read"')) {
        return handOut("flood_stop", `${fx} tool tty stop ${ttyIdFrom(body, "flood_start")}; echo "exit=$?"`);
      }
      if (body.includes('"toolCallId":"flood_start"')) {
        return handOut("flood_read", `${fx} tool tty send ${ttyIdFrom(body, "flood_start")} ""; echo "exit=$?"`);
      }
      return handOut("flood_start", `${fx} tool tty start 'yes'; echo "exit=$?"`);
    });
    gateways.push(gateway);

    const result = await runFx(["ask", "--json", "Start yes, read it, and stop it."], {
      cwd: fixture.workspace,
      env: askEnv(fixture, gateway),
      timeoutMs: 60_000,
    });

    expect(result.code).toBe(0);
    const callMs = (id: string) => answeredAt.get(id)! - handedOutAt.get(id)!;
    // The settle gives up after 5 s (tty_settle_ceiling_ms in src/tools/shell/shell.zig); 3 s more covers the bash call and the screen read.
    expect(callMs("flood_start")).toBeLessThan(8_000);
    expect(callMs("flood_read")).toBeLessThan(8_000);
    const bodyWith = (marker: string) => gateway.requests.find((item) => item.body.includes(marker))!.body;
    const started = toolResultText(bodyWith('"toolCallId":"flood_read"'), "flood_start");
    expect(started).toMatch(/shell-[A-Za-z0-9_-]+ is running/);
    expect(started).toContain("exit=0");
    const read = toolResultText(bodyWith('"toolCallId":"flood_stop"'), "flood_read");
    expect(read).toMatch(/shell-[A-Za-z0-9_-]+ is running/);
    expect(read).toContain("exit=0");
    const stopped = toolResultText(bodyWith('"toolCallId":"flood_stop"'), "flood_stop");
    expect(stopped).toContain("stopped shell-");
    expect(stopped).toContain("exit=0");
  }, 60_000);
});

describe("TUI bash tty in ask mode", () => {
  const APPROVAL = "Would you like";

  function ttyIdFrom(body: string, callId: string): string {
    const id = /shell-[A-Za-z0-9_-]+/.exec(toolResultText(body, callId))?.[0];
    if (!id) throw new Error(`no terminal ID in the ${callId} result`);
    return id;
  }

  test.skipIf(!tmuxAvailable())(
    "TUI bash tty in ask mode: each start and send is approved by its prompt, a denied send writes nothing, and the empty send reads the screen",
    async () => {
      const fixture = createFixture("fx-tui-bash-tty-ask-", {
        experimental: { bash_tool: true },
        permission_mode: "ask",
        permission: { bash: "allow" },
      });
      const gateway = startDynamicFakeGateway((body) => {
        if (body.includes('"toolCallId":"tui_tty_empty"')) return fakeGatewayFinalText("TUI_TTY_ASK_DONE");
        if (body.includes('"toolCallId":"tui_tty_deny"')) {
          return fakeGatewayToolCall("tui_tty_empty", "bash", {
            command: `${JSON.stringify(FX_BIN)} tool tty send ${ttyIdFrom(body, "tui_tty_start")} ""; echo "exit=$?"`,
          });
        }
        if (body.includes('"toolCallId":"tui_tty_send"')) {
          return fakeGatewayToolCall("tui_tty_deny", "bash", {
            command: `${JSON.stringify(FX_BIN)} tool tty send ${ttyIdFrom(body, "tui_tty_start")} $'x\\n'; echo "exit=$?"`,
          });
        }
        if (body.includes('"toolCallId":"tui_tty_start"')) {
          return fakeGatewayToolCall("tui_tty_send", "bash", {
            command: `${JSON.stringify(FX_BIN)} tool tty send ${ttyIdFrom(body, "tui_tty_start")} $'hi\\n'; echo "exit=$?"`,
          });
        }
        return fakeGatewayToolCall("tui_tty_start", "bash", {
          command: `${JSON.stringify(FX_BIN)} tool tty start 'read x; echo got:$x; read y; echo y:$y'; echo "exit=$?"`,
        });
      });
      gateways.push(gateway);
      const active = await launch(fixture, gateway, FX_BIN, { FX_PERMISSION_MODE: "ask" });

      // Each prompt is answered once, and the next one is waited for by its own text. In ask mode a
      // bash call asks first (its program), and then the terminal asks: the command of a start, or
      // the input of a send, which shows "shell interact" and not the keys or the session.
      const answer = async (marker: (pane: string) => boolean, keys: string) => {
        const pane = await active.waitForPane((value) => value.includes(APPROVAL) && marker(value), TIMEOUT);
        await active.sendKeys(keys);
        return pane;
      };
      await active.sendText("Drive an approved terminal in the TUI.");
      await answer((pane) => pane.includes("tool tty start"), "1");
      await answer((pane) => !pane.includes("tool tty start") && pane.includes("read x; echo"), "1");
      await answer((pane) => pane.includes("tool tty send") && pane.includes("$'hi"), "1");
      await answer((pane) => pane.includes("shell interact"), "1");
      await answer((pane) => pane.includes("tool tty send") && pane.includes("$'x"), "1");
      const denyPane = await answer((pane) => pane.includes("shell interact"), "3");
      expect(denyPane).toContain("shell interact");
      // The empty send is a read: in ask mode it still asks, as the shell tool's own empty interact does.
      await answer((pane) => pane.includes("tool tty send") && pane.includes('""; echo'), "1");
      await answer((pane) => pane.includes("shell interact"), "1");

      await active.waitForText("TUI_TTY_ASK_DONE", TIMEOUT);
      await active.waitForComposer(TIMEOUT);

      expect(gateway.classifierRequests).toHaveLength(0);
      const sent = toolResultText(gateway.requests.find((item) => item.body.includes('"toolCallId":"tui_tty_send"'))!.body, "tui_tty_send");
      expect(sent).toContain("got:hi");
      expect(sent).toContain("exit=0");
      const denied = toolResultText(gateway.requests.find((item) => item.body.includes('"toolCallId":"tui_tty_deny"'))!.body, "tui_tty_deny");
      expect(denied).toContain("exit=5");
      const screen = toolResultText(gateway.requests.find((item) => item.body.includes('"toolCallId":"tui_tty_empty"'))!.body, "tui_tty_empty");
      expect(screen).toContain("got:hi");
      expect(screen).not.toContain("y:x");
      expect(screen).toContain("exit=0");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    },
    120_000,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI bash tty in ask mode: an approved send with keys to a terminal whose program ended types nothing and exits 6 with the next step, and the empty send reads its last output",
    async () => {
      const fixture = createFixture("fx-tui-bash-tty-ended-", {
        experimental: { bash_tool: true },
        permission_mode: "ask",
        permission: { bash: "allow" },
      });
      const fx = JSON.stringify(FX_BIN);
      // Waits until fx has recorded the program's exit, so the next send finds it ended.
      const waitExited = `wait_exited() { n=0; until grep -qs '"lifecycle":"exited"' "$HOME"/.fx/terminal/*/terminal/state/record-"$1".json; do n=$((n+1)); if [ "$n" -gt 500 ]; then echo "WAIT_EXITED_TIMEOUT $1"; return 1; fi; sleep 0.02; done; }`;
      const gateway = startDynamicFakeGateway((body) => {
        if (body.includes('"toolCallId":"tui_ended_read"')) return fakeGatewayFinalText("TUI_TTY_ENDED_DONE");
        if (body.includes('"toolCallId":"tui_ended_keys"')) {
          return fakeGatewayToolCall("tui_ended_read", "bash", {
            command: `${fx} tool tty send ${ttyIdFrom(body, "tui_ended_start")} ""; echo "read=$?"`,
          });
        }
        if (body.includes('"toolCallId":"tui_ended_start"')) {
          return fakeGatewayToolCall("tui_ended_keys", "bash", {
            command: `${fx} tool tty send ${ttyIdFrom(body, "tui_ended_start")} $'x\\\\n'; echo "keys=$?"`,
          });
        }
        return fakeGatewayToolCall("tui_ended_start", "bash", {
          command: `id=$(${fx} tool tty start 'while [ ! -e go ]; do sleep 0.02; done; echo ENDED_LAST_63; exit 7' | sed -n 1p); echo "$id"; touch go; ${waitExited}; wait_exited "$id"`,
        });
      });
      gateways.push(gateway);
      const active = await launch(fixture, gateway, FX_BIN, { FX_PERMISSION_MODE: "ask" });

      const answer = async (marker: (pane: string) => boolean, keys: string) => {
        await active.waitForPane((value) => value.includes(APPROVAL) && marker(value), TIMEOUT);
        await active.sendKeys(keys);
      };
      await active.sendText("Type into a terminal that ended.");
      await answer((pane) => pane.includes("tool tty start"), "1");
      await answer((pane) => !pane.includes("tool tty start") && pane.includes("while [ ! -e go ]"), "1");
      await answer((pane) => pane.includes("tool tty send") && pane.includes("$'x"), "1");
      await answer((pane) => pane.includes("shell interact"), "1");
      await answer((pane) => pane.includes("tool tty send") && pane.includes('""; echo'), "1");
      await answer((pane) => pane.includes("shell interact"), "1");
      await active.waitForText("TUI_TTY_ENDED_DONE", TIMEOUT);
      await active.waitForComposer(TIMEOUT);

      const resultOf = (callId: string) =>
        toolResultText(gateway.requests.find((item) => item.body.includes(`"toolCallId":"${callId}"`))!.body, callId);
      const started = resultOf("tui_ended_start");
      expect(started).not.toContain("WAIT_EXITED_TIMEOUT");
      const id = /shell-[A-Za-z0-9_-]+/.exec(started)![0];
      const keys = resultOf("tui_ended_keys");
      expect(keys).toContain("keys=6");
      expect(keys).toContain(`Run tty send ${id} \\"\\" to read its last output and exit code.`);
      const read = resultOf("tui_ended_read");
      expect(read).toContain("ENDED_LAST_63");
      expect(read).toContain(`${id} exited with code 7`);
      expect(read).toContain("read=0");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    },
    120_000,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI bash tty in ask mode: choosing 2 on tty start skips the next identical tty start while a different command still asks",
    async () => {
      const fixture = createFixture("fx-tui-bash-tty-always-", {
        experimental: { bash_tool: true },
        permission_mode: "ask",
        permission: {
          bash: {
            "sh run-1.sh": "allow",
            "sh run-2.sh": "allow",
            "sh run-3.sh": "allow",
          },
        },
      });
      const fx = JSON.stringify(FX_BIN);
      writeFileSync(
        join(fixture.workspace, "run-1.sh"),
        `out1=$(${fx} tool tty start 'printf hi' 2>&1); rc1=$?\nprintf "rc1=%d out1=%s\\n" "$rc1" "$out1"\n`,
      );
      writeFileSync(
        join(fixture.workspace, "run-2.sh"),
        `out2=$(${fx} tool tty start 'printf hi' 2>&1); rc2=$?\nprintf "rc2=%d out2=%s\\n" "$rc2" "$out2"\n`,
      );
      writeFileSync(
        join(fixture.workspace, "run-3.sh"),
        `out3=$(${fx} tool tty start 'printf bye' 2>&1); rc3=$?\nprintf "rc3=%d out3=%s\\n" "$rc3" "$out3"\n`,
      );

      const gateway = startDynamicFakeGateway((body) => {
        if (body.includes('"toolCallId":"tty_always_3"')) return fakeGatewayFinalText("TUI_TTY_ALWAYS_DONE");
        if (body.includes('"toolCallId":"tty_always_2"')) {
          return fakeGatewayToolCall("tty_always_3", "bash", { command: "sh run-3.sh" });
        }
        if (body.includes('"toolCallId":"tty_always_1"')) {
          return fakeGatewayToolCall("tty_always_2", "bash", { command: "sh run-2.sh" });
        }
        return fakeGatewayToolCall("tty_always_1", "bash", { command: "sh run-1.sh" });
      });
      gateways.push(gateway);
      const active = await launch(fixture, gateway, FX_BIN, { FX_PERMISSION_MODE: "ask" });

      await active.sendText("Start printf hi twice and printf bye once.");
      const firstPrompt = await active.waitForPane(
        (pane) => pane.includes(APPROVAL) && pane.includes("printf hi"),
        TIMEOUT,
      );
      expect(firstPrompt).toContain("don't ask again for this exact command");
      await active.sendKeys("2");

      const hasCallResult = (callId: string) =>
        gateway.requests.some((item) => item.body.includes(`"toolCallId":"${callId}"`));
      await active.waitForPane(() => hasCallResult("tty_always_1"), TIMEOUT);

      // Wait for the second identical tty start to either finish without a prompt or prompt again.
      const seenPrompts: string[] = ["printf hi"];
      const secondEvent = await active.waitForPane(
        (pane) => hasCallResult("tty_always_2") || (pane.includes(APPROVAL) && pane.includes("printf hi")),
        TIMEOUT,
      );
      if (!hasCallResult("tty_always_2") && secondEvent.includes(APPROVAL) && secondEvent.includes("printf hi")) {
        seenPrompts.push("printf hi (unexpected 2nd prompt)");
        await active.sendKeys("1");
        await active.waitForPane(() => hasCallResult("tty_always_2"), TIMEOUT);
      }

      const byePrompt = await active.waitForPane(
        (pane) => pane.includes(APPROVAL) && pane.includes("printf bye"),
        TIMEOUT,
      );
      expect(byePrompt).toContain("printf bye");
      seenPrompts.push("printf bye");
      await active.sendKeys("1");
      await active.waitForText("TUI_TTY_ALWAYS_DONE", TIMEOUT);
      await active.waitForComposer(TIMEOUT);

      const resultOf = (callId: string) =>
        toolResultText(gateway.requests.find((item) => item.body.includes(`"toolCallId":"${callId}"`))!.body, callId);
      const out1 = resultOf("tty_always_1");
      const out2 = resultOf("tty_always_2");
      const out3 = resultOf("tty_always_3");
      expect({ seenPrompts, out1, out2, out3 }).toEqual({
        seenPrompts: ["printf hi", "printf bye"],
        out1: expect.stringContaining("rc1=0"),
        out2: expect.stringContaining("rc2=0"),
        out3: expect.stringContaining("rc3=0"),
      });
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    },
    120_000,
  );
});

test.skipIf(!tmuxAvailable())(
  "TUI bash search and web after a yield, during wait_more or with no call following, keep fx running",
  async () => {
    const searchReply = () =>
      fakeGatewaySse([
        { type: "tool-call", toolCallId: "search_worker_1", toolName: "exa_search", input: { query: "zig release notes" }, providerExecuted: true },
        { type: "tool-result", toolCallId: "search_worker_1", result: { results: [{ title: "Zig downloads", url: "https://ziglang.org/download/" }] } },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 5 }, outputTokens: { total: 7 } } },
      ]);
    const runs = [
      { op: "search", follow: "wait_more" },
      { op: "search", follow: "none" },
      { op: "web", follow: "wait_more" },
      { op: "web", follow: "none" },
    ] as const;
    for (const run of runs) {
      const fixture = createFixture(`fx-tui-bash-${run.op}-${run.follow}-after-yield-`, { experimental: { bash_tool: true } });
      // The web request's lookup waits at this hold, after its progress, and the
      // release is never written, so no query leaves the test.
      const dnsReady = join(fixture.root, "dns.ready");
      const dnsRelease = join(fixture.root, "dns.release");
      const go = join(fixture.workspace, "go");
      const searchExit = join(fixture.workspace, "search_exit.txt");
      const reached = run.op === "search" ? searchExit : dnsReady;
      const command = [
        "while [ ! -e go ]; do sleep 0.05; done",
        run.op === "search"
          ? 'search "zig release notes" > search_out.txt; echo "search=$?" > search_exit.txt'
          : 'web "https://example.invalid/after-yield" > web_out.txt; echo "web=$?" > web_exit.txt',
      ].join("\n");
      const done = `AFTER_YIELD_${run.op.toUpperCase()}_${run.follow === "none" ? "ALONE" : "WAITED"}_DONE`;
      let waitServed = false;
      const gateway = startDynamicFakeGateway(async (body) => {
        if (body.includes("gateway.exa_search")) return searchReply();
        if (toolResultText(body, "b_run") === "") return fakeGatewayToolCall("b_run", "bash", { command });
        if (run.follow === "wait_more" && toolResultText(body, "b_wait") === "") {
          waitServed = true;
          return fakeGatewayToolCall("b_wait", "bash", { command: "wait_more" });
        }
        if (run.follow === "none") {
          // The turn stays open, with no call following the program, until its request ran.
          writeFileSync(go, "");
          await waitForCondition(() => existsSync(reached), TIMEOUT);
        }
        return fakeGatewayFinalText(done);
      });
      gateways.push(gateway);
      const active = await launch(fixture, gateway, FX_BIN, {
        FX_TEST_WEB_FETCH_DNS_READY: dnsReady,
        FX_TEST_WEB_FETCH_DNS_RELEASE: dnsRelease,
      });

      await active.sendText(`Run the ${run.op} program.`);
      await active.waitForText("Running", TIMEOUT);
      // Steering makes the running call return, with the program still running.
      await active.sendText("Keep going.");
      if (run.follow === "wait_more") {
        await waitForCondition(() => waitServed, TIMEOUT);
        await active.waitForText("Running wait_more", TIMEOUT);
        writeFileSync(go, "");
      }
      await waitForCondition(() => existsSync(reached) || !active.isAlive(), TIMEOUT);
      if (!active.isAlive()) throw new Error(`fx ended after the ${run.op} request: ${readFileSync(fixture.stderrPath, "utf8")}`);
      if (run.op === "web" && run.follow === "wait_more") {
        // The request waits at its lookup, so the turn ends with Esc, and the
        // request stays where it is.
        await active.sendKeys("Escape");
        await active.waitForComposer(TIMEOUT);
      } else {
        await active.waitForText(done, TIMEOUT);
      }
      expect(active.isAlive()).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      expect(existsSync(reached)).toBe(true);
      if (run.op === "search") expect(readFileSync(searchExit, "utf8")).toBe("search=0\n");
      await active.kill();
    }
  },
  180_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash search under its row whose reply comes after its turn ended keeps fx running",
  async () => {
    const fixture = createFixture("fx-tui-bash-search-next-turn-", { experimental: { bash_tool: true } });
    const searchExit = join(fixture.workspace, "search_exit.txt");
    let searchAsked = false;
    let releaseSearch = false;
    const gateway = startDynamicFakeGateway(async (body) => {
      if (body.includes("gateway.exa_search")) {
        // The search's progress comes with its reply, held until the next turn runs.
        searchAsked = true;
        await waitForCondition(() => releaseSearch, TIMEOUT);
        return fakeGatewaySse([
          { type: "tool-call", toolCallId: "search_worker_1", toolName: "exa_search", input: { query: "zig release notes" }, providerExecuted: true },
          { type: "tool-result", toolCallId: "search_worker_1", result: { results: [{ title: "Zig downloads", url: "https://ziglang.org/download/" }] } },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 5 }, outputTokens: { total: 7 } } },
        ]);
      }
      if (body.includes("NEXT_TURN_PROMPT")) {
        releaseSearch = true;
        await waitForCondition(() => existsSync(searchExit), TIMEOUT);
        return fakeGatewayFinalText("SEARCH_NEXT_TURN_DONE");
      }
      if (toolResultText(body, "b_search") === "") {
        return fakeGatewayToolCall("b_search", "bash", { command: 'search "zig release notes" > search_out.txt; echo "search=$?" > search_exit.txt' });
      }
      return fakeGatewayFinalText("SEARCH_FIRST_TURN_DONE");
    });
    gateways.push(gateway);
    const active = await launch(fixture, gateway);

    // The search starts while its bash call follows the program, so it shows a
    // row in that call's turn.
    await active.sendText("Search for zig release notes.");
    await waitForCondition(() => searchAsked, TIMEOUT);
    // Steering makes the call return, and the turn ends with the search still running.
    await active.sendText("Keep going.");
    await active.waitForText("SEARCH_FIRST_TURN_DONE", TIMEOUT);
    await active.sendText("NEXT_TURN_PROMPT go on.");
    await waitForCondition(() => existsSync(searchExit) || !active.isAlive(), TIMEOUT);
    if (!active.isAlive()) throw new Error(`fx ended after the search's reply: ${readFileSync(fixture.stderrPath, "utf8")}`);
    await active.waitForText("SEARCH_NEXT_TURN_DONE", TIMEOUT);
    expect(active.isAlive()).toBe(true);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    expect(readFileSync(searchExit, "utf8")).toBe("search=0\n");
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash attack 9 (profile): profile leaving out subagent and skill refuses bridged agent and skill ops in yolo and ask mode",
  async () => {
    for (const mode of ["yolo", "ask"] as const) {
      const fixture = createFixture(`fx-tui-bash-profile-${mode}-`, {
        permission_mode: mode,
        experimental: { bash_tool: true },
        permission: { bash: "allow" },
      });
      const profileDir = join(fixture.home, ".fx", "agents", "bashonly");
      mkdirSync(profileDir, { recursive: true });
      writeFileSync(
        join(profileDir, "profile.json"),
        JSON.stringify({ description: "Bash only", tools: ["bash"] }) + "\n",
      );
      const skillDir = join(fixture.workspace, ".fx", "skills", "demo");
      mkdirSync(skillDir, { recursive: true });
      writeFileSync(
        join(skillDir, "SKILL.md"),
        "---\nname: demo\ndescription: Demo skill\n---\n\nBODY\n",
      );
      writeFileSync(
        join(fixture.workspace, "run-profile.sh"),
        [
          'a_out=$(agent message helper "child-should-not-start" 2>&1); a_rc=$?',
          's_out=$(skill open demo 2>&1); s_rc=$?',
          'printf "a_rc=%d a_out=%s\\ns_rc=%d s_out=%s\\n" "$a_rc" "$a_out" "$s_rc" "$s_out"',
        ].join("\n") + "\n",
      );

      const gateway = startFakeGateway([
        fakeGatewayToolCall(`tui_prof_${mode}`, "bash", {
          command: ". ./run-profile.sh",
        }),
        fakeGatewayFinalText(`PROFILE_${mode.toUpperCase()}_DONE`),
      ]);
      gateways.push(gateway);
      const active = await launch(
        fixture,
        gateway,
        `${shellQuote(FX_BIN)} --profile bashonly`,
        { FX_PERMISSION_MODE: mode },
      );

      await active.sendText("Run profile test.");
      await active.waitForText(`PROFILE_${mode.toUpperCase()}_DONE`, TIMEOUT);

      expect(gateway.requests).toHaveLength(2); // No child request reached gateway; no prompt needed in ask mode
      const out = toolResultText(gateway.requests[1]!.body, `tui_prof_${mode}`);
      expect(out).toContain("a_rc=5");
      expect(out).toContain("subagent tool is not available to this agent");
      expect(out).toContain("s_rc=5");
      expect(out).toContain("skill tool is not available to this agent");

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    }
  },
  90_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash attack 15 (hooks, ask): a PreToolUse deny hook for ask_user_question stops a bridged ask before its question shows",
  async () => {
    const fixture = createFixture("fx-tui-bash-ask-hook-", {
      permission_mode: "yolo",
      experimental: { bash_tool: true, hooks: true },
      permission: { bash: "allow" },
    });
    const askHookMarker = join(fixture.workspace, "ask-hook-ran");
    mkdirSync(join(fixture.workspace, ".fx"), { recursive: true });
    writeFileSync(
      join(fixture.workspace, ".fx", "hooks.json"),
      JSON.stringify({
        hooks: {
          PreToolUse: [
            {
              matcher: "ask_user_question",
              hooks: [{ type: "command", command: `touch '${askHookMarker}'; echo 'blocked by ask hook' >&2; exit 2` }],
            },
          ],
        },
      }),
    );
    const trust = await runFx(["hook", "trust"], {
      cwd: fixture.workspace,
      env: { HOME: fixture.home, AI_AGENT: undefined },
      timeoutMs: TIMEOUT,
    });
    expect(trust.code).toBe(0);
    writeFileSync(
      join(fixture.workspace, "run-ask-hook.sh"),
      [
        'a_out=$(ask "Pick?" --option=A --option=B 2>&1); a_rc=$?',
        'printf "a_rc=%d a_out=%s\\n" "$a_rc" "$a_out"',
      ].join("\n") + "\n",
    );

    const gateway = startFakeGateway([
      fakeGatewayToolCall("tui_ask_hook", "bash", {
        command: ". ./run-ask-hook.sh",
      }),
      fakeGatewayFinalText("ASK_HOOK_DONE"),
    ]);
    gateways.push(gateway);
    const active = await launch(fixture, gateway, FX_BIN, { FX_PERMISSION_MODE: "yolo" });

    await active.sendText("Run ask hook test.");
    await active.waitForText("ASK_HOOK_DONE", TIMEOUT);

    expect(existsSync(askHookMarker)).toBe(true);
    expect(gateway.requests).toHaveLength(2);
    const out = toolResultText(gateway.requests[1]!.body, "tui_ask_hook");
    expect(out).toContain("a_rc=5");
    expect(out).toContain("blocked by ask hook");

    await active.sendText("/quit");
    expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
  },
  90_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash attack 9 (profile, view and ask): profile leaving out read_file and ask_user_question refuses bridged view and ask in yolo and ask mode",
  async () => {
    for (const mode of ["yolo", "ask"] as const) {
      const fixture = createFixture(`fx-tui-bash-view-ask-profile-${mode}-`, {
        permission_mode: mode,
        experimental: { bash_tool: true },
        permission: { bash: "allow" },
      });
      const profileDir = join(fixture.home, ".fx", "agents", "viewless");
      mkdirSync(profileDir, { recursive: true });
      writeFileSync(
        join(profileDir, "profile.json"),
        JSON.stringify({ description: "Bash only", tools: ["bash"] }) + "\n",
      );
      writeFileSync(
        join(fixture.workspace, "run-view-ask-profile.sh"),
        [
          'v_out=$(view img.png 2>&1); v_rc=$?',
          'a_out=$(ask "Pick?" --option=A --option=B 2>&1); a_rc=$?',
          'printf "v_rc=%d v_out=%s\\na_rc=%d a_out=%s\\n" "$v_rc" "$v_out" "$a_rc" "$a_out"',
        ].join("\n") + "\n",
      );

      const gateway = startFakeGateway([
        fakeGatewayToolCall(`tui_view_ask_prof_${mode}`, "bash", {
          command: ". ./run-view-ask-profile.sh",
        }),
        fakeGatewayFinalText(`VIEW_ASK_PROFILE_${mode.toUpperCase()}_DONE`),
      ]);
      gateways.push(gateway);
      const active = await launch(
        fixture,
        gateway,
        `${shellQuote(FX_BIN)} --profile viewless`,
        { FX_PERMISSION_MODE: mode },
      );

      await active.sendText("Run view and ask profile test.");
      await active.waitForText(`VIEW_ASK_PROFILE_${mode.toUpperCase()}_DONE`, TIMEOUT);

      expect(gateway.requests).toHaveLength(2);
      const out = toolResultText(gateway.requests[1]!.body, `tui_view_ask_prof_${mode}`);
      expect(out).toContain("v_rc=5");
      expect(out).toContain("The read_file tool is not available to this agent.");
      expect(out).toContain("a_rc=5");
      expect(out).toContain("The ask_user_question tool is not available to this agent.");

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    }
  },
  90_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash attack 9 (profile, web): profile leaving out web_fetch and web_search refuses bridged web ops in yolo and ask mode",
  async () => {
    for (const mode of ["yolo", "ask"] as const) {
      const fixture = createFixture(`fx-tui-bash-web-profile-${mode}-`, {
        permission_mode: mode,
        experimental: { bash_tool: true },
        permission: { bash: "allow" },
      });
      const profileDir = join(fixture.home, ".fx", "agents", "webless");
      mkdirSync(profileDir, { recursive: true });
      writeFileSync(
        join(profileDir, "profile.json"),
        JSON.stringify({ description: "Bash only", tools: ["bash"] }) + "\n",
      );
      writeFileSync(
        join(fixture.workspace, "run-web-profile.sh"),
        [
          'f_out=$(web https://example.com/ 2>&1); f_rc=$?',
          's_out=$(search zig 2>&1); s_rc=$?',
          'printf "f_rc=%d f_out=%s\\ns_rc=%d s_out=%s\\n" "$f_rc" "$f_out" "$s_rc" "$s_out"',
        ].join("\n") + "\n",
      );

      const gateway = startFakeGateway([
        fakeGatewayToolCall(`tui_web_prof_${mode}`, "bash", {
          command: ". ./run-web-profile.sh",
        }),
        fakeGatewayFinalText(`WEB_PROFILE_${mode.toUpperCase()}_DONE`),
      ]);
      gateways.push(gateway);
      const active = await launch(
        fixture,
        gateway,
        `${shellQuote(FX_BIN)} --profile webless`,
        { FX_PERMISSION_MODE: mode },
      );

      await active.sendText("Run web profile test.");
      await active.waitForText(`WEB_PROFILE_${mode.toUpperCase()}_DONE`, TIMEOUT);

      expect(gateway.requests).toHaveLength(2);
      const out = toolResultText(gateway.requests[1]!.body, `tui_web_prof_${mode}`);
      expect(out).toContain("f_rc=5");
      expect(out).toContain("The web_fetch tool is not available to this agent.");
      expect(out).toContain("s_rc=5");
      expect(out).toContain("The web_search tool is not available to this agent.");

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    }
  },
  90_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash profile leaving out edit_file or write_file refuses bridged edit or write while default allows them",
  async () => {
    {
      const fixture = createFixture("fx-tui-bash-profile-no-file-", { experimental: { bash_tool: true } });
      const profileDir = join(fixture.home, ".fx", "agents", "bashonly");
      mkdirSync(profileDir, { recursive: true });
      writeFileSync(
        join(profileDir, "profile.json"),
        JSON.stringify({ description: "Bash only", tools: ["bash"] }) + "\n",
      );
      const target = join(fixture.workspace, "app.py");
      writeFileSync(target, "before\n");
      const gateway = startFakeGateway([
        fakeGatewayToolCall("bash_prof_none", "bash", {
          command: [
            "e_out=$(edit app.py <<'EOF' 2>&1\n<<<<<<< SEARCH\nbefore\n=======\nafter\n>>>>>>> REPLACE\nEOF\n); e_rc=$?",
            "w_out=$(write created.txt <<'EOF' 2>&1\nhi\nEOF\n); w_rc=$?",
            'printf "e_rc=%d e_out=%s\\nw_rc=%d w_out=%s\\n" "$e_rc" "$e_out" "$w_rc" "$w_out"',
          ].join("\n"),
        }),
        fakeGatewayFinalText("PROFILE_NONE_DONE"),
      ]);
      gateways.push(gateway);
      const active = await launch(fixture, gateway, `${shellQuote(FX_BIN)} --profile bashonly`);

      await active.sendText("Try edit and write.");
      await active.waitForText("PROFILE_NONE_DONE", TIMEOUT);

      expect(readFileSync(target, "utf8")).toBe("before\n");
      expect(existsSync(join(fixture.workspace, "created.txt"))).toBe(false);
      const out = toolResultText(gateway.requests[1]!.body, "bash_prof_none");
      expect(out).toContain("e_rc=5");
      expect(out).toContain("edit_file tool is not available to this agent");
      expect(out).toContain("w_rc=5");
      expect(out).toContain("write_file tool is not available to this agent");

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    }
    {
      const fixture = createFixture("fx-tui-bash-profile-editonly-", { experimental: { bash_tool: true } });
      const profileDir = join(fixture.home, ".fx", "agents", "editonly");
      mkdirSync(profileDir, { recursive: true });
      writeFileSync(
        join(profileDir, "profile.json"),
        JSON.stringify({ description: "Edit only", tools: ["bash", "edit_file"] }) + "\n",
      );
      const target = join(fixture.workspace, "app.py");
      writeFileSync(target, "before\n");
      const gateway = startFakeGateway([
        fakeGatewayToolCall("bash_prof_edit", "bash", {
          command: [
            "e_out=$(edit app.py <<'EOF' 2>&1\n<<<<<<< SEARCH\nbefore\n=======\nafter\n>>>>>>> REPLACE\nEOF\n); e_rc=$?",
            "w_out=$(write created.txt <<'EOF' 2>&1\nhi\nEOF\n); w_rc=$?",
            'printf "e_rc=%d e_out=%s\\nw_rc=%d w_out=%s\\n" "$e_rc" "$e_out" "$w_rc" "$w_out"',
          ].join("\n"),
        }),
        fakeGatewayFinalText("PROFILE_EDIT_DONE"),
      ]);
      gateways.push(gateway);
      const active = await launch(fixture, gateway, `${shellQuote(FX_BIN)} --profile editonly`);

      await active.sendText("Try edit and write.");
      await active.waitForText("PROFILE_EDIT_DONE", TIMEOUT);

      expect(readFileSync(target, "utf8")).toBe("after\n");
      expect(existsSync(join(fixture.workspace, "created.txt"))).toBe(false);
      const out = toolResultText(gateway.requests[1]!.body, "bash_prof_edit");
      expect(out).toContain("e_rc=0");
      expect(out).toContain("w_rc=5");
      expect(out).toContain("write_file tool is not available to this agent");

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    }
  },
  90_000,
);

test.skipIf(!tmuxAvailable())(
  "TUI bash attack 9 (profile, tty): profile leaving out shell refuses bridged tty ops in yolo and ask mode while allowing shell permits them",
  async () => {
    for (const mode of ["yolo", "ask"] as const) {
      const fixture = createFixture(`fx-tui-bash-tty-profile-${mode}-`, {
        permission_mode: mode,
        experimental: { bash_tool: true },
        permission: { bash: "allow" },
      });
      const profileDir = join(fixture.home, ".fx", "agents", "bashonly");
      mkdirSync(profileDir, { recursive: true });
      writeFileSync(
        join(profileDir, "profile.json"),
        JSON.stringify({ description: "Bash only", tools: ["bash"] }) + "\n",
      );
      writeFileSync(
        join(fixture.workspace, "run-tty-profile.sh"),
        [
          't_out=$(tty start "printf SHOULD_NOT_RUN; read x" 2>&1); t_rc=$?',
          'printf "t_rc=%d t_out=%s\\n" "$t_rc" "$t_out"',
        ].join("\n") + "\n",
      );

      const gateway = startFakeGateway([
        fakeGatewayToolCall(`tui_tty_prof_${mode}`, "bash", {
          command: ". ./run-tty-profile.sh",
        }),
        fakeGatewayFinalText(`TTY_PROFILE_${mode.toUpperCase()}_DONE`),
      ]);
      gateways.push(gateway);
      const active = await launch(
        fixture,
        gateway,
        `${shellQuote(FX_BIN)} --profile bashonly`,
        { FX_PERMISSION_MODE: mode },
      );

      await active.sendText("Run tty profile test.");
      await active.waitForText(`TTY_PROFILE_${mode.toUpperCase()}_DONE`, TIMEOUT);

      expect(gateway.requests).toHaveLength(2);
      const out = toolResultText(gateway.requests[1]!.body, `tui_tty_prof_${mode}`);
      expect(out).toContain("t_rc=5");
      expect(out).toContain("The shell tool is not available to this agent.");
      expect(out).not.toContain("SHOULD_NOT_RUN");

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    }
    {
      const fixture = createFixture("fx-tui-bash-tty-profile-shellok-", {
        permission_mode: "yolo",
        experimental: { bash_tool: true },
        permission: { bash: "allow" },
      });
      const profileDir = join(fixture.home, ".fx", "agents", "shellok");
      mkdirSync(profileDir, { recursive: true });
      writeFileSync(
        join(profileDir, "profile.json"),
        JSON.stringify({ description: "Bash and shell", tools: ["bash", "shell"] }) + "\n",
      );
      writeFileSync(
        join(fixture.workspace, "run-tty-ok.sh"),
        [
          'out=$(tty start "printf TTY_ALLOWED_OK; read x" 2>&1); rc=$?',
          'id=$(printf "%s\\n" "$out" | sed -n 1p)',
          'if [ "$rc" -eq 0 ] && [ -n "$id" ]; then tty stop "$id" >/dev/null 2>&1; fi',
          'printf "rc=%d out=%s\\n" "$rc" "$out"',
        ].join("\n") + "\n",
      );

      const gateway = startFakeGateway([
        fakeGatewayToolCall("tui_tty_prof_ok", "bash", {
          command: ". ./run-tty-ok.sh",
        }),
        fakeGatewayFinalText("TTY_PROFILE_OK_DONE"),
      ]);
      gateways.push(gateway);
      const active = await launch(
        fixture,
        gateway,
        `${shellQuote(FX_BIN)} --profile shellok`,
        { FX_PERMISSION_MODE: "yolo" },
      );

      await active.sendText("Run tty allowed profile test.");
      await active.waitForText("TTY_PROFILE_OK_DONE", TIMEOUT);

      const out = toolResultText(gateway.requests[1]!.body, "tui_tty_prof_ok");
      expect(out).toContain("rc=0");
      expect(out).toContain("TTY_ALLOWED_OK");

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    }
  },
  90_000,
);
