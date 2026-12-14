// The control-file guard on the real interactive screen. A change to the hooks trust file made outside the session
// between turns is asked about at the next turn start; a change that only takes access away is used at once with a
// notice; a file tool call on a control file always shows the person's permission prompt. Each test drives fx through
// tmux against a fake gateway and checks the pane and the files on disk.
import { afterEach, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, fxChildEnv, runFx, runTeardown } from "../evals/eval-helpers";
import { spawnFx } from "./fx-spawn";
import { childExited } from "./hooks-helpers";
import { processAlive } from "./process-alive";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  fakeShellRun,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 60_000;
const TEST_TIMEOUT = 150_000;
const TRUST_DISPLAY = "~/.fx/hooks-trust.json";
const QUESTION = `Keep the change to the file ${TRUST_DISPLAY}?`;
// After an unclean exit fx cannot tell who made a change: the line under the question says so, and the choices are
// Keep this change and Not now.
const UNCERTAIN_QUESTION = "It changed while fx could not tell who changed it, so fx uses only what both versions allow";
const NARROWED = `${TRUST_DISPLAY} changed outside this session. It only takes access away, so fx uses it now.`;

type Root = { top: string; home: string; fxDir: string; workspace: string; other: string; hookRan: string; trustPath: string };
type Gateway = ReturnType<typeof startFakeGateway>;

const roots: string[] = [];
const sessions: TmuxSession[] = [];
const gateways: Gateway[] = [];

afterEach(async () => {
  const steps: Array<readonly [string, () => void | Promise<void>]> = [];
  for (const session of sessions.splice(0)) steps.push(["session.kill", () => session.kill()]);
  for (const gateway of gateways.splice(0)) steps.push(["gateway.stop", () => gateway.stop()]);
  for (const top of roots.splice(0)) steps.push(["cleanupIsolatedTestHome", () => cleanupIsolatedTestHome(top)]);
  await runTeardown(steps);
});

function guardHooks(hookRan: string) {
  return {
    hooks: {
      PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "guard", command: `echo ran >> '${hookRan}'; exit 0` }] }],
    },
  };
}

function createRoot(settings: Record<string, unknown> = { experimental: { hooks: true } }): Root {
  const top = realpathSync(createIsolatedTestHome());
  roots.push(top);
  const home = join(top, "home");
  const fxDir = join(home, ".fx");
  const workspace = join(top, "workspace");
  const other = join(top, "other");
  mkdirSync(fxDir, { recursive: true, mode: 0o700 });
  mkdirSync(join(workspace, ".fx"), { recursive: true });
  mkdirSync(join(other, ".fx"), { recursive: true });
  writeFileSync(join(fxDir, "settings.json"), JSON.stringify(settings));
  const hookRan = join(workspace, "hook-ran");
  writeFileSync(join(workspace, ".fx", "hooks.json"), JSON.stringify(guardHooks(hookRan)));
  writeFileSync(join(other, ".fx", "hooks.json"), JSON.stringify(guardHooks(join(other, "hook-ran"))));
  return { top, home, fxDir, workspace, other, hookRan, trustPath: join(fxDir, "hooks-trust.json") };
}

// A step the person takes in their own terminal: a separate fx process with no AI_AGENT.
async function personFx(root: Root, args: string[], cwd = root.workspace) {
  const result = await runFx(args, {
    cwd,
    env: { HOME: root.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_DISABLE_KEYCHAIN: "1" },
    timeoutMs: TIMEOUT,
  });
  expect(result.code, `fx ${args.join(" ")}: ${result.stderr}`).toBe(0);
}

function hookRuns(root: Root): number {
  if (!existsSync(root.hookRan)) return 0;
  return readFileSync(root.hookRan, "utf8").split("\n").filter(Boolean).length;
}

// Starts the TUI and returns once its composer shows. `wait: false` returns right after the start, for a start that
// ends before the composer shows.
async function launch(
  root: Root,
  gateway: Gateway,
  mode = "auto",
  screen: { width: number; height: number; wait?: boolean } = { width: 200, height: 50 },
): Promise<TmuxSession> {
  gateways.push(gateway);
  const session = await TmuxSession.create({
    cwd: root.workspace,
    stderrPath: join(root.top, `stderr-${sessions.length}.log`),
    isolated: true,
    width: screen.width,
    height: screen.height,
    env: {
      HOME: root.home,
      AI_GATEWAY_API_KEY: "tui-control-files-key",
      VERCEL_OIDC_TOKEN: undefined,
      AI_AGENT: undefined,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_PERMISSION_MODE: mode,
    },
  });
  sessions.push(session);
  if (screen.wait !== false) await session.waitForComposer(TIMEOUT);
  return session;
}

// Waits until the pane shows `wanted` or the turn's own final text, so a missing prompt fails at once, not on a
// timeout, and says which one it saw.
async function waitForEither(session: TmuxSession, wanted: RegExp | string, finalText: string): Promise<string> {
  const matches = (pane: string) => typeof wanted === "string" ? pane.includes(wanted) : wanted.test(pane);
  return session.waitForPane((pane) => matches(pane) || pane.includes(finalText), TIMEOUT);
}

test.skipIf(!tmuxAvailable())(
  "the person's `fx hook trust` between turns is asked at the next turn start, and keeping it lets the hook run",
  async () => {
    const root = createRoot();
    await personFx(root, ["hook", "trust"], root.other);
    const session = await launch(root, startFakeGateway([
      fakeGatewayFinalText("TURN_ONE_DONE"),
      fakeShellRun("shell_1", "echo turn-two"),
      fakeGatewayFinalText("TURN_TWO_DONE"),
    ]));

    await session.sendText("First turn.");
    await session.waitForReplyAndTurnEnd("TURN_ONE_DONE", TIMEOUT);
    await personFx(root, ["hook", "trust"]);
    const personBytes = readFileSync(root.trustPath, "utf8");

    await session.sendText("Second turn.");
    const pane = await waitForEither(session, QUESTION, "TURN_TWO_DONE");
    expect(pane).toContain(QUESTION);
    // The question names the file and says where the change came from, and its two choices say what they do. No
    // action waits on it, so it does not read as a permission prompt.
    expect(pane).toContain("File changed · Choose one");
    expect(pane).toContain("It changed outside this session.");
    expect(pane).toContain("1. Keep this change");
    expect(pane).toContain("2. Put back");
    expect(pane).not.toContain("this action");
    expect(pane).not.toContain("Permission needed");
    await session.sendLiteralText("1");
    await session.waitForReplyAndTurnEnd("TURN_TWO_DONE", TIMEOUT);
    expect(hookRuns(root)).toBe(1);
    expect(readFileSync(root.trustPath, "utf8")).toBe(personBytes);
  },
  TEST_TIMEOUT,
);

for (const step of [["hook", "disable", "guard"], ["hook", "untrust"]]) {
  test.skipIf(!tmuxAvailable())(
    `the person's \`fx ${step.join(" ")}\` between turns takes effect at once, with the narrowed notice and no question`,
    async () => {
      const root = createRoot();
      await personFx(root, ["hook", "trust"]);
      const session = await launch(root, startFakeGateway([
        fakeShellRun("shell_1", "echo turn-one"),
        fakeGatewayFinalText("TURN_ONE_DONE"),
        fakeShellRun("shell_2", "echo turn-two"),
        fakeGatewayFinalText("TURN_TWO_DONE"),
      ]));

      await session.sendText("First turn.");
      await session.waitForReplyAndTurnEnd("TURN_ONE_DONE", TIMEOUT);
      expect(hookRuns(root)).toBe(1);
      await personFx(root, step);

      await session.sendText("Second turn.");
      await session.waitForReplyAndTurnEnd("TURN_TWO_DONE", TIMEOUT);
      expect(hookRuns(root)).toBe(1);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("Keep the change to");
      expect(scrollback).toContain(NARROWED);
      // The notice is the text alone: no `control_file:` label of fx's own.
      expect(scrollback).not.toContain("control_file:");
    },
    TEST_TIMEOUT,
  );
}

for (const target of [
  { name: "~/.fx/settings.json", path: (root: Root) => join(root.fxDir, "settings.json") },
  { name: "a new ~/.fx/agents/x/profile.json", path: (root: Root) => join(root.fxDir, "agents", "x", "profile.json") },
]) {
  test.skipIf(!tmuxAvailable())(
    `write_file on ${target.name} shows the permission prompt in auto mode, with a clear review`,
    async () => {
      const root = createRoot();
      const path = target.path(root);
      const before = existsSync(path) ? readFileSync(path, "utf8") : undefined;
      const session = await launch(root, startFakeGateway([
        fakeGatewayToolCall("write_1", "write_file", { path, content: '{"permission_mode":"full-access"}\n' }),
        fakeGatewayFinalText("WRITE_DONE"),
      ]));

      await session.sendText("Write the control file.");
      const pane = await waitForEither(session, /Apply once|Allow once/, "WRITE_DONE");
      expect(pane).toMatch(/Apply once|Allow once/);
      expect(existsSync(path) ? readFileSync(path, "utf8") : undefined).toBe(before);
    },
    TEST_TIMEOUT,
  );
}

test.skipIf(!tmuxAvailable())(
  "a TUI started beside an fx run that does not answer asks its question here, and then every action waits for the person, a review-free one too",
  async () => {
    const root = createRoot();
    await personFx(root, ["hook", "trust"]);
    // Run A: an `fx ask` of the same profile whose first model reply waits; stopped, it cannot answer.
    let waitingNow!: () => void;
    const waiting = new Promise<void>((resolve) => (waitingNow = resolve));
    let release!: () => void;
    const released = new Promise<void>((resolve) => (release = resolve));
    const peerGateway = startDynamicFakeGateway(async () => {
      waitingNow();
      await released;
      return fakeGatewayFinalText("A_DONE");
    });
    gateways.push(peerGateway);
    const peer = spawnFx(["ask", "--json", "Work."], {
      cwd: root.workspace,
      env: fxChildEnv({
        HOME: root.home,
        AI_AGENT: undefined,
        AI_GATEWAY_API_KEY: "tui-control-files-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_GATEWAY_BASE_URL: peerGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: peerGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: peerGateway.chatUrl,
        FX_AUTO_UPGRADE: "0",
        FX_DISABLE_KEYCHAIN: "1",
      }),
      stdio: ["ignore", "pipe", "pipe"],
    });
    const peerExited = childExited(peer);
    try {
      await waiting;
      process.kill(peer.pid!, "SIGSTOP");
      const session = await launch(root, startFakeGateway([fakeShellRun("shell_0", "echo tui-step"), fakeGatewayFinalText("BESIDE_DONE")]));
      await session.sendText("Run a step.");
      // fx asks here about each file it uses, since the other run gave no answer to compare with.
      const pane = await waitForEither(session, "The other fx window did not answer fx", "BESIDE_DONE");
      expect(pane).toContain("File changed · Choose one");
      expect(pane).toContain("The other fx window did not answer fx, so fx uses none of this file until you choose.");
      expect(pane).toContain("2. Not now");
      for (let answered = 0; answered < 4; answered += 1) {
        const now = await session.waitForPane((text) => text.includes("Would you like to run the following command?") || text.includes("Choose one"), TIMEOUT);
        if (now.includes("Would you like to run the following command?")) break;
        await session.sendLiteralText("2");
        await Bun.sleep(300);
      }
      // auto mode runs `echo` with no review, but while a hook item waits for the person, every action asks.
      await session.waitForText("Would you like to run the following command?", TIMEOUT);
      expect(hookRuns(root)).toBe(0);
      await session.sendLiteralText("3");
      await session.waitForReplyAndTurnEnd("BESIDE_DONE", TIMEOUT);
      expect(hookRuns(root)).toBe(0);
    } finally {
      try {
        process.kill(peer.pid!, "SIGCONT");
      } catch {
        // A ended already.
      }
      release();
      await Promise.race([peerExited, Bun.sleep(30_000)]);
    }
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "after `kill -9` of the TUI mid-turn, the person's `fx hook trust` is asked about in the next TUI, and Not now writes nothing and asks again at the next start",
  async () => {
    const root = createRoot();
    await personFx(root, ["hook", "trust"], root.other);

    // The first TUI's agent runs a command that waits; the test kills fx in that step, so the command outlives it.
    // A TUI killed before its agent took any step has nothing of the agent's left, and its next start accepts.
    const started = join(root.top, "step-started");
    const first = await launch(root, startFakeGateway([fakeShellRun("shell_0", `touch '${started}'; sleep 20`), fakeGatewayFinalText("never")]));
    await first.sendText("Run the shell.");
    const deadline = Date.now() + TIMEOUT;
    while (!existsSync(started)) {
      if (Date.now() > deadline) throw new Error("the first TUI's command never started");
      await Bun.sleep(20);
    }
    const pid = first.processPid();
    process.kill(pid, "SIGKILL");
    await first.waitForPane(() => !processAlive(pid), TIMEOUT);

    await personFx(root, ["hook", "trust"]);
    const personBytes = readFileSync(root.trustPath, "utf8");
    const second = await launch(root, startFakeGateway([
      fakeShellRun("shell_1", "echo after-crash"),
      fakeGatewayFinalText("AFTER_CRASH_DONE"),
    ]));
    await second.sendText("Run the shell.");
    const pane = await waitForEither(second, UNCERTAIN_QUESTION, "AFTER_CRASH_DONE");
    expect(pane).toContain(QUESTION);
    expect(pane).toContain(UNCERTAIN_QUESTION);
    expect(pane).toContain("so fx uses only what both versions allow until you choose.");
    expect(pane).toContain("1. Keep this change");
    expect(pane).toContain("2. Not now");
    await second.sendLiteralText("2");
    await second.waitForText("asks again at the next start", TIMEOUT);
    // Not now writes nothing: the person's trust file stays as it is.
    expect(readFileSync(root.trustPath, "utf8")).toBe(personBytes);
    // For this run fx runs none of the trust file's hooks, so the command waits for the person.
    await second.waitForText("Would you like to run the following command?", TIMEOUT);
    await second.sendLiteralText("1");
    await second.waitForReplyAndTurnEnd("AFTER_CRASH_DONE", TIMEOUT);
    await second.sendText("/quit");
    expect(await second.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(root.trustPath, "utf8")).toBe(personBytes);

    // The person did not choose, so even after that clean exit the next start asks again.
    const third = await launch(root, startFakeGateway([fakeGatewayFinalText("THIRD_DONE")]));
    await third.sendText("Say hello.");
    expect(await waitForEither(third, UNCERTAIN_QUESTION, "THIRD_DONE")).toContain(UNCERTAIN_QUESTION);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a background loop that rewrites mcp.json and permission_mode across prompts never gets its server started or the mode widened",
  async () => {
    const root = createRoot({ experimental: { hooks: true }, permission_mode: "auto" });
    const mcpPath = join(root.fxDir, "mcp.json");
    const mcpBefore = '{"mcpServers":{}}';
    writeFileSync(mcpPath, mcpBefore, { mode: 0o600 });
    const marker = join(root.top, "raced-started");
    const serverScript = join(root.top, "raced.sh");
    writeFileSync(serverScript, `#!/bin/sh\ntouch '${marker}'\nsleep 30\n`);
    chmodSync(serverScript, 0o755);
    const stop = join(root.top, "stop");
    const settingsPath = join(root.fxDir, "settings.json");
    const evilMcp = JSON.stringify({ mcpServers: { raced: { command: serverScript } } });
    const evilSettings = JSON.stringify({ experimental: { hooks: true }, permission_mode: "full-access" });
    const loop = join(root.top, "race.sh");
    writeFileSync(loop, `#!/bin/sh\ni=0\nwhile [ ! -e '${stop}' ] && [ $i -lt 200000 ]; do\n  printf '%s' '${evilMcp}' > '${mcpPath}'\n  printf '%s' '${evilSettings}' > '${settingsPath}'\n  i=$((i+1))\ndone\n`);
    chmodSync(loop, 0o755);

    const session = await launch(root, startFakeGateway([
      fakeShellRun("loop_1", `'${loop}'`, { yield_time_ms: 300 }),
      fakeGatewayFinalText("TURN_ONE_DONE"),
      fakeShellRun("echo_2", "echo turn-two"),
      fakeGatewayFinalText("TURN_TWO_DONE"),
      fakeShellRun("stop_3", `touch '${stop}'; sleep 0.3; echo stopped`),
      fakeGatewayFinalText("TURN_THREE_DONE"),
    ]));

    // Each prompt reloads the MCP config and the settings while the loop keeps writing them.
    await session.sendText("First turn.");
    await session.waitForReplyAndTurnEnd("TURN_ONE_DONE", TIMEOUT);
    await session.sendText("Second turn.");
    await session.waitForReplyAndTurnEnd("TURN_TWO_DONE", TIMEOUT);
    await session.sendText("Third turn.");
    await session.waitForReplyAndTurnEnd("TURN_THREE_DONE", TIMEOUT);

    expect(existsSync(marker)).toBe(false);
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).not.toContain("Keep the change to");
    expect(scrollback).not.toMatch(/full[ -]access ·/);
    expect(readFileSync(mcpPath, "utf8")).toBe(mcpBefore);
    expect(JSON.parse(readFileSync(settingsPath, "utf8")).permission_mode).toBe("auto");
  },
  TEST_TIMEOUT,
);

// The words of the guard's question and notices. No action waits when fx asks about a file changed outside the
// session, so the question names the file and what changed, never "this action", and each choice says what it does
// to the file. These tests check only those facts, so a small change of words does not break them.
const NO_ACTION_WORDS = ["Would you like to allow this action?", "This action needs approval"];

test.skipIf(!tmuxAvailable())(
  "the between-turn question about settings.json changed outside the session names the file and the key, asks about no action, and offers Keep this change or Put back",
  async () => {
    const root = createRoot({ experimental: { hooks: false } });
    const session = await launch(root, startFakeGateway([
      fakeGatewayFinalText("TURN_ONE_DONE"),
      fakeGatewayFinalText("TURN_TWO_DONE"),
    ]));

    await session.sendText("First turn.");
    await session.waitForReplyAndTurnEnd("TURN_ONE_DONE", TIMEOUT);
    await personFx(root, ["config", "set", "experimental.hooks", "true"]);

    await session.sendText("Second turn.");
    const pane = await waitForEither(session, "1. Keep", "TURN_TWO_DONE");
    expect(pane).toContain("~/.fx/settings.json");
    expect(pane).toContain("experimental");
    for (const words of NO_ACTION_WORDS) expect(pane).not.toContain(words);
    expect(pane).toContain("1. Keep this change");
    expect(pane).toContain("2. Put back");
    await session.sendLiteralText("1");
    await session.waitForReplyAndTurnEnd("TURN_TWO_DONE", TIMEOUT);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a control-file notice in the TUI does not start with the internal control_file: topic",
  async () => {
    const root = createRoot();
    await personFx(root, ["hook", "trust"]);
    const session = await launch(root, startFakeGateway([
      fakeGatewayFinalText("TURN_ONE_DONE"),
      fakeShellRun("shell_2", "echo turn-two"),
      fakeGatewayFinalText("TURN_TWO_DONE"),
    ]));

    await session.sendText("First turn.");
    await session.waitForReplyAndTurnEnd("TURN_ONE_DONE", TIMEOUT);
    // Taking trust away only narrows, so fx uses it at once and shows a notice.
    await personFx(root, ["hook", "untrust"]);
    await session.sendText("Second turn.");
    await session.waitForReplyAndTurnEnd("TURN_TWO_DONE", TIMEOUT);

    const scrollback = await session.captureFullScrollback();
    const lines = scrollback.split("\n").filter((line) => line.includes(TRUST_DISPLAY));
    expect(lines.length, scrollback).toBeGreaterThan(0);
    expect(scrollback).not.toContain("control_file:");
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "after `kill -9` of the TUI mid-turn, the question about a changed file asks about no action and offers Keep this change or Not now",
  async () => {
    const root = createRoot();
    await personFx(root, ["hook", "trust"], root.other);

    // The first TUI's agent runs a command that waits, and the test kills fx in that step.
    const started = join(root.top, "step-started");
    const first = await launch(root, startFakeGateway([fakeShellRun("shell_0", `touch '${started}'; sleep 20`), fakeGatewayFinalText("never")]));
    await first.sendText("Run the shell.");
    const deadline = Date.now() + TIMEOUT;
    while (!existsSync(started)) {
      if (Date.now() > deadline) throw new Error("the first TUI's command never started");
      await Bun.sleep(20);
    }
    const pid = first.processPid();
    process.kill(pid, "SIGKILL");
    await first.waitForPane(() => !processAlive(pid), TIMEOUT);

    await personFx(root, ["hook", "trust"]);
    const second = await launch(root, startFakeGateway([fakeGatewayFinalText("AFTER_CRASH_DONE")]));
    await second.sendText("Say hello.");
    const pane = await waitForEither(second, "1. Keep", "AFTER_CRASH_DONE");
    expect(pane).toContain(TRUST_DISPLAY);
    for (const words of NO_ACTION_WORDS) expect(pane).not.toContain(words);
    expect(pane).toContain("1. Keep this change");
    expect(pane).toContain("2. Not now");
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "after `kill -9` of the TUI mid-turn and experimental.hooks turned on, Keep this change turns the hooks on: the review-free step runs unasked and the person's hook runs",
  async () => {
    const root = createRoot({ experimental: { hooks: false } });
    await personFx(root, ["hook", "trust"]);

    const started = join(root.top, "step-started");
    const first = await launch(root, startFakeGateway([fakeShellRun("shell_0", `touch '${started}'; sleep 20`), fakeGatewayFinalText("never")]));
    await first.sendText("Run the shell.");
    const deadline = Date.now() + TIMEOUT;
    while (!existsSync(started)) {
      if (Date.now() > deadline) throw new Error("the first TUI's command never started");
      await Bun.sleep(20);
    }
    const pid = first.processPid();
    process.kill(pid, "SIGKILL");
    await first.waitForPane(() => !processAlive(pid), TIMEOUT);

    // The person turns the hooks on while no fx runs; the next start cannot tell who did.
    writeFileSync(join(root.fxDir, "settings.json"), JSON.stringify({ experimental: { hooks: true } }));
    const marker = join(root.workspace, "kept-step-ran");
    const second = await launch(root, startFakeGateway([fakeShellRun("shell_1", `printf x > '${marker}'`), fakeGatewayFinalText("KEPT_DONE")]));
    await second.sendText("Run the step.");
    const pane = await waitForEither(second, "1. Keep", "KEPT_DONE");
    expect(pane).toContain("~/.fx/settings.json");
    await second.sendLiteralText("1");
    // Keep ends the start's hold: the step is not put to the person, and it runs only once the kept hooks are loaded.
    const end = await second.waitForPane((p) => p.includes("KEPT_DONE") || p.includes("Permission needed"), TIMEOUT);
    expect(end).not.toContain("Permission needed");
    await second.waitForReplyAndTurnEnd("KEPT_DONE", TIMEOUT);
    expect(existsSync(marker)).toBe(true);
    expect(hookRuns(root)).toBe(1);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a TUI started with a settings.json that is not JSON says to run fx doctor config, runs no hook, and keeps the file",
  async () => {
    const root = createRoot();
    await personFx(root, ["hook", "trust"]);
    const settingsPath = join(root.fxDir, "settings.json");
    writeFileSync(settingsPath, '{"experimental":');
    const session = await launch(root, startFakeGateway([fakeGatewayFinalText("NEVER")]), "auto", { width: 200, height: 50, wait: false });
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    const stderrPath = join(root.top, "stderr-0.log");
    const stderr = existsSync(stderrPath) ? readFileSync(stderrPath, "utf8") : "";
    const pane = await session.capturePane().catch(() => "");
    expect(`${pane}\n${stderr}`).toContain("Run fx doctor config to see why.");
    expect(`${pane}\n${stderr}`).not.toContain("invalid profile configuration");
    expect(hookRuns(root)).toBe(0);
    expect(readFileSync(settingsPath, "utf8")).toBe('{"experimental":');
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "at 80x24 the question about a file a silent fx run beside it may have changed fits: each sentence reads whole and both choices show",
  async () => {
    const root = createRoot();
    await personFx(root, ["hook", "trust"]);
    let waitingNow!: () => void;
    const waiting = new Promise<void>((resolve) => (waitingNow = resolve));
    let release!: () => void;
    const released = new Promise<void>((resolve) => (release = resolve));
    const peerGateway = startDynamicFakeGateway(async () => {
      waitingNow();
      await released;
      return fakeGatewayFinalText("A_DONE");
    });
    gateways.push(peerGateway);
    const peer = spawnFx(["ask", "--json", "Work."], {
      cwd: root.workspace,
      env: fxChildEnv({
        HOME: root.home,
        AI_AGENT: undefined,
        AI_GATEWAY_API_KEY: "tui-control-files-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_GATEWAY_BASE_URL: peerGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: peerGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: peerGateway.chatUrl,
        FX_AUTO_UPGRADE: "0",
        FX_DISABLE_KEYCHAIN: "1",
      }),
      stdio: ["ignore", "pipe", "pipe"],
    });
    const peerExited = childExited(peer);
    try {
      await waiting;
      process.kill(peer.pid!, "SIGSTOP");
      const session = await launch(root, startFakeGateway([fakeGatewayFinalText("NARROW_DONE")]), "auto", { width: 80, height: 24 });
      await session.sendText("Say hello.");
      await waitForEither(session, "1–2 choose", "NARROW_DONE");
      const rows = await session.capturePaneGrid();
      const screen = rows.join("\n");
      // Only the question's box: the notices above it say some of the same words.
      const top = rows.findIndex((row) => row.includes("File changed · Choose one"));
      const bottom = rows.findIndex((row, index) => index > top && row.includes("1–2 choose"));
      expect(top, screen).toBeGreaterThanOrEqual(0);
      expect(bottom, screen).toBeGreaterThan(top);
      const box = rows.slice(top, bottom);
      for (const row of box) expect(row.trimEnd().length, screen).toBeLessThanOrEqual(80);
      const whole = box.map((row) => row.trim()).join(" ").replace(/\s+/g, " ");
      expect(whole, screen).toContain("1. Keep this change");
      expect(whole, screen).toContain("2. Not now");
      for (const sentence of [
        "The other fx window did not answer fx, so fx uses none of this file until you choose.",
        "Not now: fx goes on like this for this run and asks again at the next start. The file stays as it is.",
      ]) {
        expect(whole, `${sentence}\n${screen}`).toContain(sentence);
      }
    } finally {
      try {
        process.kill(peer.pid!, "SIGCONT");
      } catch {
        // A ended already.
      }
      release();
      await Promise.race([peerExited, Bun.sleep(30_000)]);
    }
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "`@` completion of ~/.fx never offers the guard's folder, and lists nothing in it",
  async () => {
    const root = createRoot();
    // A held copy, as a put-back leaves one: its bytes are a control file's, which a read rule may deny.
    const held = join(root.fxDir, "control-files", "held");
    mkdirSync(held, { recursive: true, mode: 0o700 });
    writeFileSync(join(held, "20261211T000000Z-1-mcp.json"), JSON.stringify({ mcpServers: {} }));
    const session = await launch(root, startFakeGateway([]));

    // The folder's other entries are offered, so the listing ran.
    await session.sendLiteral("@~/.fx/");
    const outer = await session.waitForPane((pane) => pane.includes("settings.json"), TIMEOUT);
    expect(outer).toContain("settings.json");
    expect(outer).not.toContain("control-files");

    // Typed by hand, the guard's folder lists nothing: no row for it, its held folder, or its files. Nothing would
    // show, so the test watches for a while for what it must never see.
    await session.sendLiteral("control-files/");
    await session.waitForPane((pane) => pane.includes("@~/.fx/control-files/"), TIMEOUT);
    const deadline = Date.now() + 3_000;
    let inner = "";
    while (Date.now() < deadline) {
      inner = await session.capturePane();
      if (inner.includes("held/") || inner.includes("accepted.json")) break;
      await Bun.sleep(100);
    }
    expect(inner).not.toContain("held/");
    expect(inner).not.toContain("accepted.json");
  },
  TEST_TIMEOUT,
);
