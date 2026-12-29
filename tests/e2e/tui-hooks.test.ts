// Hooks on the real interactive screen. Each test drives fx through tmux against a
// fake gateway, checks what the person sees on the pane, and checks what really
// happened on disk, or in the gateway's log of requests.
import { afterEach, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { chmodSync, closeSync, constants, copyFileSync, cpSync, existsSync, mkdirSync, openSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, makeSkillFixtureRoot, runFx, runTeardown, runTeardownSync } from "../evals/eval-helpers";
import { processAlive, processGroupAlive } from "./process-alive";
import {
  answeredToolRun,
  type FakeGatewayResponse,
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  fakeShellRun,
  heldFakeGatewayFinalText,
  shellQuote,
  startDynamicFakeGateway,
  startFakeGateway,
  startUpgradeServer,
  nonRepeatingText,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";
import { makeFifo, pidWritten, untilChange, untilWritersGone } from "./fixtures/wait-helpers";
import { Profile } from "./shell-sessions";
import { PtySession } from "./pty-session";
import { waitForNewTraceReport } from "./trace-report";
import { createHash } from "node:crypto";
import { waitForCondition } from "./fixtures/shared-helpers";
import { acceptedLineCounts, onlySessionId, openAcceptedTexts, parseCompleteJsonlLines, savedSessionIds, sessionDir, storeRoot } from "./saved-sessions";
import { catalogMenuShown } from "./tui-render-assertions";

const TIMEOUT = 60_000;
const TEST_TIMEOUT = 150_000;
const MODEL = "acme/thinker";
const WAITING_NOTICE = "This folder has 1 hook (.fx/hooks.json). It doesn't run until you trust this folder. Run /trust.";
// The hook's own reason, which the model is sent as the call's result.
const DENY_REASON = "no rm";

// The model catalog of tui-effort-menu.test.ts: MODEL has the effort levels.
const catalog = [
  {
    id: MODEL,
    type: "language",
    released: 200,
    tags: ["reasoning", "tool-use"],
    reasoning_options: [{ type: "effort", values: ["low", "medium", "high", "xhigh"] }],
    context_window: 1_000_000,
    max_tokens: 32_000,
  },
];

type Fixture = { home: string; workspace: string; root: string };
type Shell = {
  session: TmuxSession;
  gateway: ReturnType<typeof startFakeGateway>;
  fixture: Fixture;
};

let shell: Shell | null = null;
const fixtures: Fixture[] = [];

afterEach(async () => {
  const steps: Array<readonly [string, () => void | Promise<void>]> = [];
  if (shell) {
    const active = shell;
    shell = null;
    steps.push(
      ["session.kill", () => active.session.kill()],
      ["gateway.stop", () => active.gateway.stop()],
    );
  }
  for (const fixture of fixtures.splice(0)) {
    steps.push(
      ["cleanupIsolatedTestHome", () => cleanupIsolatedTestHome(fixture.home)],
      ["rmSync(root)", () => rmSync(fixture.root, { recursive: true, force: true })],
    );
  }
  await runTeardown(steps);
});

test(
  "SessionStart does not run again when a terminal chat opens a saved session by every route",
  async () => {
    const fixture = makeFixture();
    const starts = join(fixture.workspace, "session-starts.log");
    const sessionStart = `input=$(cat); printf '%s\\n' "$input" >> ${shellQuote(starts)}; printf '%s' '{"additional_context":"RESUME_CTX_ONCE"}'`;
    writeProjectHooks(fixture, { hooks: { SessionStart: [{ id: "session-start", command: "/bin/sh", args: ["-c", sessionStart] }] } });
    await trust(fixture, "session-start");
    let replies = 0;
    const gateway = startDynamicFakeGateway(() => {
      replies += 1;
      return fakeGatewayFinalText(`RESUME_REPLY_${replies}`);
    }, { models: () => catalog });
    const startCount = () => (existsSync(starts) ? readFileSync(starts, "utf8").split("\n").filter(Boolean).length : 0);
    const closeSession = async (session: TmuxSession) => {
      if (!session.isAlive()) return;
      await session.sendText("/quit");
      await session.waitForSessionEnd(TIMEOUT).catch(() => false);
      await session.kill().catch(() => {});
    };
    const check = async (name: string, session: TmuxSession, before: number) => {
      await session.waitForPane((pane) => !pane.includes("Sessions"), TIMEOUT).catch(() => {});
      await session.waitForComposer(TIMEOUT);
      const prompt = `AFTER_${name}`;
      const beforeRequests = gateway.requests.length;
      await session.sendText(prompt);
      await waitForCondition(
        () => gateway.requests.slice(beforeRequests).some((request) => request.body.includes(prompt)),
        10_000,
        25,
      );
      const request = gateway.requests.findLast((entry) => entry.body.includes(prompt))!;
      const body = request.body;
      await session.waitForText(`RESUME_REPLY_${replies}`, TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      expect(startCount(), `${name}: SessionStart ran again`).toBe(before);
      expect(body.split("RESUME_CTX_ONCE").length - 1, `${name}: SessionStart text repeated`).toBe(1);
      expect(body.split("BASE_PROMPT_RESUME_TEST").length - 1, `${name}: old prompt repeated`).toBe(1);
      expect(body, `${name}: new prompt missing`).toContain(prompt);
      await closeSession(session);
    };
    try {
      const base = await launch(fixture, [fakeGatewayFinalText("BASE_REPLY")]);
      await base.session.sendText("BASE_PROMPT_RESUME_TEST");
      await base.session.waitForReplyAndTurnEnd("BASE_REPLY", TIMEOUT);
      const id = savedSessionIds(fixture.home)[0]!;
      await closeSession(base.session);
      base.gateway.stop();
      const before = startCount();
      expect(before).toBe(1);

      for (const [name, args] of [
        ["resume_id", `--resume ${id}`],
        ["resume_last", "--resume last"],
        ["continue", "-c"],
      ] as const) {
        const opened = await launchArgs(fixture, gateway, args);
        await check(name, opened.session, before);
      }

      {
        const opened = await launchArgs(fixture, gateway, "");
        await opened.session.sendText("/resume");
        await opened.session.waitForText("Sessions", TIMEOUT);
        await opened.session.waitForText("enter resume", TIMEOUT);
        await opened.session.sendLiteralText("BASE_PROMPT_RESUME_TEST");
        await Bun.sleep(200);
        await opened.session.sendKeys("Enter");
        await opened.session.waitForPane((pane) => !pane.includes("Sessions") && pane.includes("AFTER_"), TIMEOUT);
        await check("picker", opened.session, before);
      }

      {
        const opened = await launchArgs(fixture, gateway, "");
        await opened.session.sendText("/launch");
        await opened.session.waitForPane((pane) => pane.includes("fx 2/2"), TIMEOUT);
        await opened.session.waitForComposer(TIMEOUT);
        await opened.session.sendText("/resume");
        await opened.session.waitForText("Sessions", TIMEOUT);
        await opened.session.waitForText("enter resume", TIMEOUT);
        await opened.session.sendLiteralText("BASE_PROMPT_RESUME_TEST");
        await Bun.sleep(200);
        await opened.session.sendKeys("Enter");
        await opened.session.waitForPane((pane) => !pane.includes("Sessions") && pane.includes("AFTER_"), TIMEOUT);
        await check("second_chat", opened.session, before);
      }

      {
        const opened = await launchArgs(fixture, gateway, "");
        await opened.session.sendText("/resume");
        await opened.session.waitForText("Sessions", TIMEOUT);
        await opened.session.waitForText("enter resume", TIMEOUT);
        await opened.session.sendLiteralText("BASE_PROMPT_RESUME_TEST");
        await Bun.sleep(200);
        await opened.session.sendKeys("Enter");
        await opened.session.waitForPane((pane) => !pane.includes("Sessions") && pane.includes("AFTER_"), TIMEOUT);
        await opened.session.sendText("/new");
        await opened.session.waitForText("Run /help for commands", TIMEOUT);
        await opened.session.sendText("/resume");
        await opened.session.waitForText("Sessions", TIMEOUT);
        await opened.session.waitForText("enter resume", TIMEOUT);
        await opened.session.sendLiteralText("BASE_PROMPT_RESUME_TEST");
        await Bun.sleep(200);
        await opened.session.sendKeys("Enter");
        await check("switch_back", opened.session, before);
      }

      {
        const crashed = await launchArgs(fixture, gateway, `--resume ${id}`);
        await Bun.sleep(500);
        const pid = crashed.session.processPid();
        process.kill(pid, "SIGKILL");
        await waitForCondition(() => !processAlive(pid), 5000);
        await crashed.session.kill().catch(() => {});
        const reopened = await launchArgs(fixture, gateway, `--resume ${id}`);
        await reopened.session.waitForPane((pane) => pane.includes("AFTER_switch_back"), TIMEOUT);
        await check("after_other_process", reopened.session, before);
      }
    } finally {
      gateway.stop();
    }
  },
  TEST_TIMEOUT * 2,
);

// An isolated profile with hooks on, and an empty workspace. The test writes its hook files.
function makeFixture(): Fixture {
  const home = createIsolatedTestHome();
  let root: string | undefined;
  try {
    mkdirSync(join(home, ".fx"), { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ experimental: { hooks: true } }));
    root = makeSkillFixtureRoot();
    const workspace = join(root, "workspace");
    mkdirSync(workspace, { recursive: true });
    const fixture = { home, workspace: realpathSync(workspace), root };
    fixtures.push(fixture);
    return fixture;
  } catch (err) {
    runTeardownSync(
      [
        ["cleanupIsolatedTestHome", () => cleanupIsolatedTestHome(home)],
        ["rmSync(root)", () => { if (root) rmSync(root, { recursive: true, force: true }); }],
      ],
      true,
    );
    throw err;
  }
}

function writeProjectHooks(fixture: Fixture, hooks: object): void {
  mkdirSync(join(fixture.workspace, ".fx"), { recursive: true });
  writeFileSync(join(fixture.workspace, ".fx", "hooks.json"), JSON.stringify(hooks));
}

// A PreToolUse hook on shell calls. It leaves a mark, then denies the call.
function guardHooks(workspace: string) {
  return newGuardHooks(workspace);
}

function newGuardHooks(workspace: string) {
  const mark = join(workspace, "hook-ran");
  return {
    hooks: {
      PreToolUse: [
        {
          id: "guard",
          tool: "shell",
          command: "/bin/sh",
          args: ["-c", `touch '${mark}'; printf '%s' '{"decision":"deny","reason":"no rm"}'`],
        },
      ],
    },
  };
}

// Trusts the folder, as `fx hook trust` does. One step turns on every hook in it; `_hookId` names the hook the test
// expects to run.
async function trust(fixture: Fixture, _hookId: string): Promise<void> {
  const result = await runFx(["hook", "trust"], {
    cwd: fixture.workspace,
    env: { HOME: fixture.home, AI_AGENT: undefined },
    timeoutMs: TIMEOUT,
  });
  expect(result.code).toBe(0);
}

async function launch(fixture: Fixture, responses: FakeGatewayResponse[]): Promise<Shell> {
  return launchGateway(fixture, startFakeGateway(responses, { models: () => catalog }));
}

// Starts fx on the screen against a gateway the test built, so a test can answer by request body. `extraEnv` adds
// variables for one test, such as FX_TRACE_LOG, so the test can wait on a line fx writes. `resume` starts fx on that
// saved session, as `--resume` does.
async function launchGateway(
  fixture: Fixture,
  gateway: ReturnType<typeof startFakeGateway>,
  extraEnv: Record<string, string> = {},
  resume?: string,
): Promise<Shell> {
  const session = await TmuxSession.create({
    cmd: resume ? `${shellQuote(FX_BIN)} --resume ${resume}` : undefined,
    cwd: fixture.workspace,
    stderrPath: join(fixture.root, "stderr.log"),
    isolated: true,
    width: 120,
    height: 40,
    env: fxEnv(fixture, gateway, extraEnv),
  });
  shell = { session, gateway, fixture };
  await session.waitForComposer(TIMEOUT);
  return shell;
}

async function launchArgs(
  fixture: Fixture,
  gateway: ReturnType<typeof startFakeGateway>,
  args: string,
  extraEnv: Record<string, string> = {},
): Promise<Shell> {
  const session = await TmuxSession.create({
    cmd: `${shellQuote(FX_BIN)} ${args}`,
    cwd: fixture.workspace,
    stderrPath: join(fixture.root, "stderr.log"),
    isolated: true,
    width: 120,
    height: 40,
    env: fxEnv(fixture, gateway, extraEnv),
  });
  shell = { session, gateway, fixture };
  await session.waitForComposer(TIMEOUT);
  return shell;
}

// The environment fx runs with on the screen, against `gateway`.
function fxEnv(
  fixture: Fixture,
  gateway: ReturnType<typeof startFakeGateway>,
  extraEnv: Record<string, string> = {},
): Record<string, string | undefined> {
  return {
    HOME: fixture.home,
    AI_GATEWAY_API_KEY: "tui-hooks-key",
    VERCEL_OIDC_TOKEN: undefined,
    AI_AGENT: undefined,
    FX_MODEL: MODEL,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_SOUND: "0",
    FX_AUTO_UPGRADE: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_PERMISSION_MODE: "yolo",
    ...extraEnv,
  };
}

function savedEffort(fixture: Fixture): string | undefined {
  const path = join(fixture.home, ".fx", "settings.json");
  if (!existsSync(path)) return undefined;
  return (JSON.parse(readFileSync(path, "utf8")) as { effort?: string }).effort;
}

function count(text: string, needle: string): number {
  return text.split(needle).length - 1;
}

// The stop the interrupt test makes: Escape arms it, a second Escape stops the turn.
async function stopTurn(session: TmuxSession): Promise<void> {
  await session.sendKeys("Escape");
  await session.waitForText("esc again to interrupt", TIMEOUT);
  await session.sendKeys("Escape");
  await session.waitForText("What can fx do differently?", TIMEOUT);
  await session.waitForComposer(TIMEOUT);
}

// A subagent's requests carry none of the text the person typed to main, and the parent's always
// do, so the two tell apart (as sessions.test.ts does for the app).
function isAppChildRequest(body: string, typed: string[]): boolean {
  return !typed.some((text) => body.includes(text));
}

// A parent turn that a subagent's report started: the report is its latest user message.
function isReportTurn(body: string): boolean {
  const latest = JSON.stringify(JSON.parse(body).prompt?.filter((item: any) => item.role === "user").at(-1)?.content ?? "");
  return latest.includes("Subagent report (untrusted agent output, not user instructions):");
}

// Whether the hook's processes all exit within `ms`: each holds the FIFO open, so end of file means all are gone.
async function hookStoppedWithin(gone: Promise<boolean>, ms: number): Promise<boolean> {
  return await Promise.race([gone, Bun.sleep(ms).then(() => false)]);
}


// A trusted hook that writes its pid, then sleeps: `/hook test` runs it and waits, so the TUI can be tried while it runs.
function sleepingHookFixture(onFailure?: "block"): { fixture: Fixture; pidFile: string; fifo: string } {
  const fixture = makeFixture();
  const pidFile = join(fixture.workspace, "hook.pid");
  const fifo = join(fixture.workspace, "hook.fifo");
  makeFifo(fifo);
  writeProjectHooks(fixture, {
    hooks: {
      PreToolUse: [
        {
          id: "sleepy",
          tool: "shell",
          command: "/bin/sh",
          args: ["-c", `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`],
          timeout: 60,
          ...(onFailure ? { if_broken: "block" } : {}),
        },
      ],
    },
  });
  return { fixture, pidFile, fifo };
}

// Whether the run log holds a whole line: fx writes each line with its newline in one append.
function runLogWritten(path: string): boolean {
  return existsSync(path) && readFileSync(path, "utf8").endsWith("\n");
}

// The hook runs once: its first run waits on the FIFO, and every later run exits at once. It names its files through
// environment variables the test sets on fx, not in its command text: fx digests the files a command names, and a file
// that changes after trust is refused on the next run.
const STEP1_HOOK_CMD = 'if [ ! -f "$REV_ONCE" ]; then touch "$REV_ONCE"; exec 3> "$REV_FIFO"; echo $$ > "$REV_PID"; exec sleep 30; fi';

const COMPACT_HOOK_STOP_MS = 10_000;
const STEER_SKILL = "steer-skill";
const SKILL_BODY = "SKILL_STEER_BODY";
const SKILL_STEER_TEXT = "SKILL_STEER_NOW";

test.skipIf(!tmuxAvailable())(
  "/hook list shows the hooks of the workspace on the screen",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, newGuardHooks(fixture.workspace));
    const current = await launch(fixture, []);

    await current.session.sendText("/hook list");
    await current.session.waitForText(/guard.*waits for trust/, TIMEOUT);
    await current.session.waitForComposer(TIMEOUT);

    // Listing a hook never runs it.
    expect(existsSync(join(fixture.workspace, "hook-ran"))).toBe(false);
  },
  TEST_TIMEOUT,
);


test.skipIf(!tmuxAvailable())(
  "/hook reads a blank after a backslash as part of the last word, the way the shell does",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, newGuardHooks(fixture.workspace));
    const current = await launch(fixture, []);

    // `guard\ ` is the word `guard `, so /hook looks for that id and finds none.
    await current.session.pasteText("/hook show guard\\ ");
    await current.session.sendKeys("Enter");
    await current.session.waitForText('No hook with id "guard " for this workspace.', TIMEOUT);
    await current.session.waitForComposer(TIMEOUT);
    expect(await current.session.captureFullScrollback()).not.toContain("unmatched quote");
  },
  TEST_TIMEOUT,
);


test.skipIf(!tmuxAvailable())(
  "a waiting hook is told once and does not run",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, guardHooks(fixture.workspace));
    const marker = join(fixture.workspace, "ran-marker");
    const current = await launch(fixture, [
      fakeShellRun("shell_waiting_1", `touch '${marker}'`),
      fakeGatewayFinalText("FIRST_ANSWER"),
      fakeGatewayFinalText("SECOND_ANSWER"),
    ]);
    const { session, gateway } = current;

    await session.sendText("Create the marker.");
    await session.waitForText(WAITING_NOTICE, TIMEOUT);
    await session.waitForReplyAndTurnEnd("FIRST_ANSWER", TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    // The shell call ran, and the waiting hook did not.
    expect(existsSync(marker)).toBe(true);
    expect(existsSync(join(fixture.workspace, "hook-ran"))).toBe(false);

    await session.sendText("Say hello again.");
    await session.waitForText("SECOND_ANSWER", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    expect(gateway.requests.some((request) => request.body.includes("Say hello again."))).toBe(true);

    // The notice is shown once per session, not once per turn.
    const scrollback = await session.captureFullScrollback();
    expect(count(scrollback, WAITING_NOTICE)).toBe(1);
  },
  TEST_TIMEOUT,
);


test.skipIf(!tmuxAvailable())(
  "/trust lists the folder's hooks, and /trust yes turns them on",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, guardHooks(fixture.workspace));
    const marker = join(fixture.workspace, "ran-marker");
    const current = await launch(fixture, [
      fakeShellRun("shell_trusted_1", `touch '${marker}'`),
      fakeGatewayFinalText("DENIED_ANSWER"),
    ]);
    const { session } = current;

    await session.sendText("/trust");
    await session.waitForText("Run /trust yes to trust this folder.", TIMEOUT);
    const listing = await session.captureFullScrollback();
    expect(listing).toContain(".fx/hooks.json");
    expect(listing).toContain("guard  PreToolUse shell: /bin/sh -c touch");
    expect(existsSync(join(fixture.home, ".fx", "hooks-trust.json"))).toBe(false);

    await session.sendText("/trust yes");
    await session.waitForText("Trusted this folder. Its hooks run from now on.", TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    await session.sendText("Create the marker.");
    await session.waitForText("Hook guard blocked shell: no rm", TIMEOUT);
    await session.waitForText("DENIED_ANSWER", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    expect(existsSync(join(fixture.workspace, "hook-ran"))).toBe(true);
    expect(existsSync(marker)).toBe(false);
  },
  TEST_TIMEOUT,
);


test.skipIf(!tmuxAvailable())(
  "/trust inside fx's own agent is refused, and trusts no .mcp.json server, with hooks off",
  async () => {
    const fixture = makeFixture();
    const settingsFile = join(fixture.home, ".fx", "settings.json");
    writeFileSync(settingsFile, JSON.stringify({ experimental: { hooks: false } }));
    writeFileSync(join(fixture.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { docs: { command: "true" } } }));
    const gateway = startFakeGateway([], { models: () => catalog });
    const { session } = await launchGateway(fixture, gateway, { AI_AGENT: "fx" });

    await session.sendText("/trust");
    await session.waitForText("/trust needs a person, so it does not run inside fx's own agent.", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    // No folder entry, so no server of .mcp.json is trusted.
    expect(JSON.parse(readFileSync(settingsFile, "utf8")).workspaces).toBeUndefined();
  },
  TEST_TIMEOUT,
);


test.skipIf(!tmuxAvailable())(
  "/mcp approve and the /mcp menu's Approve inside fx's own agent are refused, and approve no server",
  async () => {
    const fixture = makeFixture();
    const settingsFile = join(fixture.home, ".fx", "settings.json");
    writeFileSync(settingsFile, JSON.stringify({ experimental: { hooks: false } }));
    writeFileSync(join(fixture.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { docs: { command: "true" } } }));
    const gateway = startFakeGateway([], { models: () => catalog });
    const { session } = await launchGateway(fixture, gateway, { AI_AGENT: "fx" });
    const refusal = "/mcp approve needs a person, so it does not run inside fx's own agent.";
    const noApproval = () => expect(JSON.parse(readFileSync(settingsFile, "utf8")).workspaces).toBeUndefined();

    await session.sendText("/mcp approve docs");
    await session.waitForText(refusal, TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    noApproval();

    // The menu's Approve runs the same verb, after its own question.
    await session.sendText("/mcp");
    await session.waitForPane((pane) => catalogMenuShown(pane, "MCP servers"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("  Approve       /mcp approve docs", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("enter confirm     esc cancel", TIMEOUT);
    await session.sendKeys("Enter");
    const deadline = Date.now() + TIMEOUT;
    while ((await session.captureFullScrollback()).split(refusal).length - 1 < 2) {
      if (Date.now() > deadline) throw new Error("the /mcp menu's Approve showed no refusal");
      await Bun.sleep(100);
    }
    await session.sendKeys("Escape");
    await session.sendKeys("Escape");
    await session.waitForComposer(TIMEOUT);
    noApproval();
  },
  TEST_TIMEOUT,
);


test.skipIf(!tmuxAvailable())(
  "/trust yes refuses hooks that changed after /trust listed them",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, guardHooks(fixture.workspace));
    const current = await launch(fixture, []);
    const { session } = current;

    await session.sendText("/trust");
    await session.waitForText("Run /trust yes to trust this folder.", TIMEOUT);
    writeProjectHooks(fixture, { hooks: { Stop: [{ id: "other", command: "/usr/bin/true" }] } });
    await session.sendText("/trust yes");
    await session.waitForText("The hooks changed since /trust listed them. Run /trust to review them again.", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    expect(existsSync(join(fixture.home, ".fx", "hooks-trust.json"))).toBe(false);
  },
  TEST_TIMEOUT,
);


test.skipIf(!tmuxAvailable())(
  "a trusted hook stops a shell call",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, guardHooks(fixture.workspace));
    await trust(fixture, "guard");
    const marker = join(fixture.workspace, "ran-marker");
    const current = await launch(fixture, [
      fakeShellRun("shell_denied_1", `touch '${marker}'`),
      fakeGatewayFinalText("DENIED_ANSWER"),
    ]);
    const { session, gateway } = current;

    await session.sendText("Create the marker.");
    // The screen shows the rejected call as failed; the hook's reason reaches the model.
    await session.waitForText("Failed touch './ran-marker'", TIMEOUT);
    // The hook, the tool it stopped, and its reason, as a warning on the screen.
    await session.waitForText("Hook guard blocked shell: no rm", TIMEOUT);
    await session.waitForText("DENIED_ANSWER", TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    // The hook ran before the call, and the call did not run.
    expect(existsSync(join(fixture.workspace, "hook-ran"))).toBe(true);
    expect(existsSync(marker)).toBe(false);
    // The model was told why the call was denied.
    expect(gateway.requests.some((request) => request.body.includes(DENY_REASON))).toBe(true);
  },
  TEST_TIMEOUT,
);


test.skipIf(!tmuxAvailable())(
  "a stop in the TUI ends a running hook and its child",
  async () => {
    const fixture = makeFixture();
    const pidFile = join(fixture.workspace, "hook.pid");
    const childPidFile = join(fixture.workspace, "child.pid");
    const marker = join(fixture.workspace, "tui-stop-marker");
    const fifo = join(fixture.workspace, "hook.fifo");
    makeFifo(fifo);
    // The hook starts a background child, then waits for it: the stop must end both.
    writeProjectHooks(fixture, {
      hooks: {
        PreToolUse: [{
          id: "tree",
          tool: "shell",
          command: "/bin/sh",
          args: ["-c", `exec 3> '${fifo}'; sleep 30 & echo $! > '${childPidFile}'; echo $$ > '${pidFile}'; wait`],
          timeout: 60,
        }],
      },
    });
    await trust(fixture, "tree");
    const current = await launch(fixture, [
      fakeShellRun("shell_tree_1", `touch '${marker}'`),
      fakeGatewayFinalText("NEVER_SHOWN"),
    ]);
    const { session } = current;

    // The reader must be open before the hook opens the FIFO's write end.
    const hookGone = untilWritersGone(fifo);
    await session.sendText("Run the guarded command.");
    // The hook writes the child's pid, then its own, before it waits: wait for its own file.
    await untilChange(fixture.workspace, () => pidWritten(pidFile));
    const pid = Number(readFileSync(pidFile, "utf8").trim());
    const childPid = Number(readFileSync(childPidFile, "utf8").trim());
    expect(processAlive(pid)).toBe(true);
    expect(processAlive(childPid)).toBe(true);

    await stopTurn(session);
    // Each process the hook started holds the FIFO open, so end of file means all have exited (a group check races the exit).
    expect(await hookGone).toBe(true);
    // The call the hook guarded never ran.
    expect(existsSync(marker)).toBe(false);
  },
  TEST_TIMEOUT,
);


test.skipIf(!tmuxAvailable())(
  "a SIGTERM to the TUI ends a running hook and its process group",
  async () => {
    const fixture = makeFixture();
    const pidFile = join(fixture.workspace, "hook.pid");
    const marker = join(fixture.workspace, "tui-signal-marker");
    const fifo = join(fixture.workspace, "hook.fifo");
    makeFifo(fifo);
    // The hook writes its pid before it sleeps: the pid file is the signal that the hook runs.
    writeProjectHooks(fixture, {
      hooks: {
        PreToolUse: [{
          id: "sleepy",
          tool: "shell",
          command: "/bin/sh",
          args: ["-c", `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`],
          timeout: 60,
        }],
      },
    });
    await trust(fixture, "sleepy");
    const current = await launch(fixture, [
      fakeShellRun("shell_signal_1", `touch '${marker}'`),
      fakeGatewayFinalText("NEVER_SHOWN"),
    ]);
    const { session } = current;

    // The reader must be open before the hook opens the FIFO's write end.
    const hookGone = untilWritersGone(fifo);
    await session.sendText("Run the guarded command.");
    await untilChange(fixture.workspace, () => pidWritten(pidFile));
    const pid = Number(readFileSync(pidFile, "utf8").trim());
    expect(processGroupAlive(pid)).toBe(true);

    // The signal goes to the fx process itself. Its close path stops the hook group before fx ends (RULES D7).
    process.kill(session.processPid(), "SIGTERM");
    // Each process the hook started holds the FIFO open, so end of file means all have exited (a group check races the exit).
    expect(await hookGone).toBe(true);
    // The call the hook guarded never ran.
    expect(existsSync(marker)).toBe(false);
  },
  TEST_TIMEOUT,
);

// A trusted hook that writes its pid, then sleeps: `/hook test` runs it and waits, so the TUI can be tried while it runs.
function sleepingHookFixture(onFailure?: "block"): { fixture: Fixture; pidFile: string; fifo: string } {
  const fixture = makeFixture();
  const pidFile = join(fixture.workspace, "hook.pid");
  const fifo = join(fixture.workspace, "hook.fifo");
  makeFifo(fifo);
  writeProjectHooks(fixture, {
    hooks: {
      PreToolUse: [
        {
          id: "sleepy",
          tool: "shell",
          command: "/bin/sh",
          args: ["-c", `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`],
          timeout: 60,
          ...(onFailure ? { if_broken: "block" } : {}),
        },
      ],
    },
  });
  return { fixture, pidFile, fifo };
}


test.skipIf(!tmuxAvailable())(
  "typing still shows in the composer while a /hook test runs its hook",
  async () => {
    const { fixture, pidFile, fifo } = sleepingHookFixture();
    await trust(fixture, "sleepy");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);

    // The reader must be open before the hook opens the FIFO's write end.
    const hookGone = untilWritersGone(fifo);
    await session.sendText("/hook test sleepy");
    await untilChange(fixture.workspace, () => pidWritten(pidFile));
    const pid = Number(readFileSync(pidFile, "utf8").trim());
    await session.waitForText("Running /hook test", 5_000);

    // The verbs run off the UI thread, so a typed letter shows at once (RULES H3).
    await session.sendLiteralText("typed while the hook runs");
    await session.waitForText("typed while the hook runs", 3_000);
    expect(processGroupAlive(pid)).toBe(true);

    // Stop the job, so no hook outlives the test.
    await session.sendKeys("Escape");
    await session.waitForText("esc again to interrupt", 5_000);
    await session.sendKeys("Escape");
    // Each process the hook started holds the FIFO open, so end of file means all have exited (a group check races the exit).
    expect(await hookGone).toBe(true);
  },
  TEST_TIMEOUT,
);


test.skipIf(!tmuxAvailable())(
  "Esc twice stops a running /hook test: its hook group ends and the transcript says it was cancelled",
  async () => {
    const { fixture, pidFile, fifo } = sleepingHookFixture();
    await trust(fixture, "sleepy");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);

    // The reader must be open before the hook opens the FIFO's write end.
    const hookGone = untilWritersGone(fifo);
    await session.sendText("/hook test sleepy");
    await untilChange(fixture.workspace, () => pidWritten(pidFile));
    const pid = Number(readFileSync(pidFile, "utf8").trim());
    expect(processGroupAlive(pid)).toBe(true);

    // Esc arms and a second Esc confirms, as it does for an active turn.
    await session.sendKeys("Escape");
    await session.waitForText("esc again to interrupt", 5_000);
    await session.sendKeys("Escape");
    // Each process the hook started holds the FIFO open, so end of file means all have exited (a group check races the exit).
    expect(await hookGone).toBe(true);
    await session.waitForText("/hook test was cancelled", 5_000);
    expect(await session.captureFullScrollback()).not.toMatch(/failed:\s+was\s+cancelled/);
  },
  TEST_TIMEOUT,
);

// Whether the run log holds a whole line: fx writes each line with its newline in one append.
function runLogWritten(path: string): boolean {
  return existsSync(path) && readFileSync(path, "utf8").endsWith("\n");
}


test.skipIf(!tmuxAvailable())(
  "Esc twice stops a /hook test of a block-on-failure hook: the transcript says only that it was cancelled, and the run log says cancelled",
  async () => {
    const { fixture, pidFile, fifo } = sleepingHookFixture("block");
    await trust(fixture, "sleepy");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);

    // The reader must be open before the hook opens the FIFO's write end.
    const hookGone = untilWritersGone(fifo);
    await session.sendText("/hook test sleepy");
    await untilChange(fixture.workspace, () => pidWritten(pidFile));
    const pid = Number(readFileSync(pidFile, "utf8").trim());
    expect(processGroupAlive(pid)).toBe(true);

    await session.sendKeys("Escape");
    await session.waitForText("esc again to interrupt", 5_000);
    await session.sendKeys("Escape");
    // Each process the hook started holds the FIFO open, so end of file means all have exited (a group check races the exit).
    expect(await hookGone).toBe(true);
    await session.waitForText("/hook test was cancelled. Its hooks were stopped.", 5_000);
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).toContain("/hook test was cancelled. Its hooks were stopped.");
    expect(scrollback).not.toContain("decision: deny");
    expect(scrollback).not.toContain("set to block on failure");
    expect(scrollback).not.toContain("Ran 1 hook");

    // The run log is written before the job ends, so it is on disk once the notice shows; the wait still checks for it.
    const logs = join(fixture.home, ".fx", "logs");
    const logPath = join(logs, "hook-runs.jsonl");
    await untilChange(logs, () => runLogWritten(logPath));
    const lines = readFileSync(logPath, "utf8").trimEnd().split("\n");
    const last = JSON.parse(lines[lines.length - 1]);
    expect(last.decision).toBe("stopped");
    expect(last.hook).toBe("sleepy");
  },
  TEST_TIMEOUT,
);


test.skipIf(!tmuxAvailable())(
  "a fast /hook list still prints its table now that the verbs run off the UI thread",
  async () => {
    const { fixture } = sleepingHookFixture();
    await trust(fixture, "sleepy");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);

    await session.sendText("/hook list");
    await session.waitForText("sleepy", 10_000);
    await session.waitForComposer(TIMEOUT);
  },
  TEST_TIMEOUT,
);

/** The pane's last row with text: the footer's status line. */
function footerStatus(pane: string): string {
  return pane.trimEnd().split("\n").at(-1) ?? "";
}
test.skipIf(!tmuxAvailable())(
  "Ctrl+G still works while a status note shows",
  async () => {
    const fixture = makeFixture();
    const installedFx = join(fixture.root, "fx");
    copyFileSync(FX_BIN, installedFx); chmodSync(installedFx, 0o755);
    const gateway = startFakeGateway([fakeGatewayFinalText("unused")], { models: () => catalog });
    const release = startUpgradeServer(fixture.root, join(fixture.root, "upgrade-argv.log"));
    try {
      const session = await TmuxSession.create({
        cmd: shellQuote(installedFx), cwd: fixture.workspace, width: 120, height: 32,
        env: fxEnv(fixture, gateway, {
          FX_AUTO_UPGRADE: "1", FX_TEST_UPGRADE_BASE_URL: release.baseUrl, FX_TEST_UPGRADE_IDLE_QUIET_MS: "3600000",
        }),
      });
      shell = { session, gateway, fixture };
      await session.waitForComposer(TIMEOUT);
      await session.waitForText("Update ready: ctrl+g to reload", TIMEOUT * 2);
      await session.sendText("/copy nosuch");
      await session.waitForPane((pane) => footerStatus(pane).includes("No assistant reply to copy."), TIMEOUT);
      await session.sendLiteralText("draft");
      await session.waitForPane((pane) => pane.includes("┃ draft"), 5_000);
      expect(footerStatus(await session.capturePane())).toContain("No assistant reply to copy.");
      await session.sendHexBytes(["07"]);
      await session.waitForText("fx restarts for the update when idle; Ctrl+G cancels", TIMEOUT);
      await session.sendHexBytes(["07"]);
      await session.waitForText("restart cancelled; Ctrl+G restarts for the update later", TIMEOUT);
    } finally {
      release.stop();
    }
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a tool name with an ESC sequence shows as text in the deny notice, with no color from it",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, {
      hooks: { PreToolUse: [{ id: "guard", command: "/bin/sh", args: ["-c", "printf '%s' '{\"decision\":\"deny\",\"reason\":\"no rm\"}'"] }] },
    });
    await trust(fixture, "guard");
    const { session } = await launch(fixture, [
      fakeGatewayToolCall("call_tui_esc", "evil\x1b[31mtool", {}),
      fakeGatewayFinalText("ESC_ANSWER"),
    ]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("Run the odd tool.");
    await session.waitForText("Hook guard blocked evil\\x1b[31mtool: no rm", TIMEOUT);
    await session.waitForText("ESC_ANSWER", TIMEOUT);
    // The tool's name is text on the screen. No raw escape from it reaches the terminal as a color (RULES S8).
    expect(await session.capturePaneEscapes()).not.toContain("\x1b[31mtool");
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a subagent in the TUI runs only trusted hooks",
  async () => {
    const fixture = makeFixture();
    const hookRan = join(fixture.workspace, "child-hook-ran");
    const childMarker = join(fixture.workspace, "tui-child-marker");
    writeProjectHooks(fixture, {
      hooks: {
        PreToolUse: [{
          id: "child-guard",
          tool: "shell",
          command: "/bin/sh",
          args: ["-c", `touch '${hookRan}'; printf '%s' '{"decision":"deny","reason":"no shell in tui children"}'`],
        }],
      },
    });
    const typed = "Delegate the child marker in the TUI.";
    const childGateway = () =>
      startDynamicFakeGateway(
        (body) => {
          if (isAppChildRequest(body, [typed])) {
            if (body.includes("tui-child-shell")) return fakeGatewayFinalText("TUI_CHILD_DONE");
            return fakeShellRun("tui-child-shell", `touch '${childMarker}'`);
          }
          if (isReportTurn(body)) return fakeGatewayFinalText("TUI_PARENT_DONE");
          if (body.includes("tui-delegate")) return fakeGatewayFinalText("TUI_PARENT_SENT");
          return fakeGatewayToolCall("tui-delegate", "subagent", {
            request: { action: "message", agent: "marker", message: "Create the child marker." },
          });
        },
        { models: () => catalog },
      );

    // First run: the child's hook is not trusted, so it waits and does not run.
    const first = await launchGateway(fixture, childGateway());
    await first.session.sendText(typed);
    await first.session.waitForText("TUI_PARENT_DONE", TEST_TIMEOUT);
    await first.session.waitForComposer(TIMEOUT);
    expect(existsSync(hookRan)).toBe(false);
    expect(existsSync(childMarker)).toBe(true);

    // Second run, a new session after the hook is trusted: the child's call is refused.
    await first.session.kill();
    first.gateway.stop();
    shell = null;
    await trust(fixture, "child-guard");
    rmSync(childMarker, { force: true });
    const second = await launchGateway(fixture, childGateway());
    await second.session.sendText(typed);
    await second.session.waitForText("TUI_PARENT_DONE", TEST_TIMEOUT);
    await second.session.waitForComposer(TIMEOUT);
    expect(existsSync(hookRan)).toBe(true);
    expect(existsSync(childMarker)).toBe(false);
    expect(second.gateway.requests.some((request) => request.body.includes("no shell in tui children"))).toBe(true);
  },
  TEST_TIMEOUT * 2,
);


test.skipIf(!tmuxAvailable())(
  "steering during a Stop hook after a reply with a provider-run search stops the hook and joins the turn",
  async () => {
    const fixture = makeFixture();
    const pidFile = join(fixture.workspace, "stop-steer.pid");
    const fifo = join(fixture.workspace, "stop-steer.fifo");
    const onceFile = join(fixture.workspace, "stop-steer.once");
    const tracePath = join(fixture.root, "trace.log");
    makeFifo(fifo);
    writeProjectHooks(fixture, {
      hooks: { Stop: [{ id: "stop-steer", command: "/bin/sh", args: ["-c", STEP1_HOOK_CMD], timeout: 60 }] },
    });
    await trust(fixture, "stop-steer");
    const turnBodies: string[] = [];
    const gateway = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("Stop steer title");
      turnBodies.push(raw);
      if (turnBodies.length > 1) return fakeGatewayFinalText("STEERED_AFTER_STOP_DONE");
      return fakeGatewaySse([
        { type: "tool-input-start", id: "provider_search", toolName: "exa_search" },
        { type: "tool-call", toolCallId: "provider_search", toolName: "exa_search", input: { query: "STOP_STEER_QUERY" }, providerExecuted: true },
        { type: "tool-result", toolCallId: "provider_search", toolName: "exa_search", result: { results: [{ title: "result", url: "https://example.com/r" }] } },
        { type: "text-delta", id: "answer", delta: "SEARCHED_ANSWER" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }, { models: () => catalog });
    const { session } = await launchGateway(fixture, gateway, {
      REV_ONCE: onceFile, REV_FIFO: fifo, REV_PID: pidFile, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "worker",
    });
    let hookPid: number | undefined;
    try {
      const hookGone = untilWritersGone(fifo);
      await session.sendText("Search the web.");
      await untilChange(fixture.workspace, () => pidWritten(pidFile));
      hookPid = Number(readFileSync(pidFile, "utf8").trim());
      expect(processGroupAlive(hookPid)).toBe(true);
      expect(turnBodies).toHaveLength(1);

      await session.sendText("STEER_DURING_STOP_HOOK");
      expect(await hookStoppedWithin(hookGone, COMPACT_HOOK_STOP_MS)).toBe(true);
      await session.waitForReplyAndTurnEnd("STEERED_AFTER_STOP_DONE", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      expect(turnBodies).toHaveLength(2);
      expect(turnBodies[1]).toContain("SEARCHED_ANSWER");
      expect(turnBodies[1]).toContain("<user_steering>");
      expect(turnBodies[1]).toContain("STEER_DURING_STOP_HOOK");
      expect(readFileSync(tracePath, "utf8")).not.toContain("event=steering_deferred_to_next_turn");
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("Cancelled");
      // fx stopped the hook to let the steer in; the hook did not fail. \s+ also catches a line that wraps.
      expect(scrollback).not.toMatch(/failed:\s+was\s+cancelled/);
      expect(readFileSync(join(fixture.root, "stderr.log"), "utf8")).toBe("");
    } finally {
      if (hookPid !== undefined && processGroupAlive(hookPid)) process.kill(-hookPid, "SIGKILL");
    }
  },
  TEST_TIMEOUT,
);

// The steer must not spend the step budget: the step's request is rebuilt with the steer and answered.

test.skipIf(!tmuxAvailable())(
  "a `$skill` prompt typed while a reply streams after provider code execution runs next, and the reply's Stop hook still runs",
  async () => {
    const fixture = makeFixture();
    const skillDir = join(fixture.home, ".fx", "skills", STEER_SKILL);
    mkdirSync(skillDir, { recursive: true });
    writeFileSync(join(skillDir, "SKILL.md"), `---\nname: ${STEER_SKILL}\ndescription: Steer skill fixture\n---\n${SKILL_BODY}\n`);
    const stopLog = join(fixture.root, "stop-hook.log");
    const tracePath = join(fixture.root, "trace.log");
    writeProjectHooks(fixture, {
      hooks: { Stop: [{ id: "stop-log", command: "/bin/sh", args: ["-c", 'cat >> "$REV_LOG"; echo >> "$REV_LOG"'], timeout: 60 }] },
    });
    await trust(fixture, "stop-log");
    let release!: () => void;
    const released = new Promise<void>((resolve) => { release = resolve; });
    const encoder = new TextEncoder();
    const frame = (event: object) => encoder.encode(`data: ${JSON.stringify(event)}\n\n`);
    const turnBodies: string[] = [];
    const gateway = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("Skill after search title");
      turnBodies.push(raw);
      if (turnBodies.length > 1) return fakeGatewayFinalText("SKILL_AFTER_SEARCH_DONE");
      return new Response(new ReadableStream({
        async start(controller) {
          const id = "provider_code", input = { code: "print(1)" };
          controller.enqueue(frame({ type: "tool-input-start", id, toolName: "code_execution", providerExecuted: true }));
          controller.enqueue(frame({ type: "tool-input-delta", id, delta: JSON.stringify(input) }));
          controller.enqueue(frame({ type: "tool-input-end", id }));
          controller.enqueue(frame({ type: "tool-call", toolCallId: id, toolName: "code_execution", input, providerExecuted: true }));
          controller.enqueue(frame({ type: "tool-result", toolCallId: id, toolName: "code_execution", result: { stdout: "1" } }));
          controller.enqueue(frame({ type: "text-delta", id: "answer", delta: "HELD_AFTER_SEARCH " }));
          await released;
          controller.enqueue(frame({ type: "text-delta", id: "answer", delta: "SEARCH_REPLY_DONE" }));
          controller.enqueue(frame({ type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } } }));
          controller.enqueue(encoder.encode("data: [DONE]\n\n"));
          controller.close();
        },
      }), { headers: { "content-type": "text/event-stream" } });
    }, { models: () => catalog });
    const { session } = await launchGateway(fixture, gateway, { REV_LOG: stopLog, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "worker" });
    try {
      await session.sendText("Search the web.");
      await session.waitForText("HELD_AFTER_SEARCH", TIMEOUT);
      // Typing `$` opens the skill list: Enter takes the highlighted skill, and the rest of the text follows it.
      await session.sendLiteralText(`$${STEER_SKILL}`);
      await session.waitForPane((pane) => pane.includes(STEER_SKILL) && pane.includes("enter use"), TIMEOUT);
      await session.sendKeys("Enter");
      await session.sendLiteralText(` ${SKILL_STEER_TEXT}`);
      await session.sendKeys("Enter");
      const admitted = () => existsSync(tracePath) && readFileSync(tracePath, "utf8").includes("event=steering_admission");
      expect(await waitForCondition(admitted, TIMEOUT)).toBe(true);
      expect(turnBodies).toHaveLength(1);
    } finally {
      release();
    }
    await session.waitForReplyAndTurnEnd("SKILL_AFTER_SEARCH_DONE", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    // The skill prompt ran as a turn of its own, after the reply's turn.
    expect(turnBodies).toHaveLength(2);
    expect(turnBodies[1]).toContain("SEARCH_REPLY_DONE");
    expect(turnBodies[1]).toContain(SKILL_BODY);
    expect(turnBodies[1]).toContain(SKILL_STEER_TEXT);
    // The user's Stop hook ran for both replies.
    const inputs = readFileSync(stopLog, "utf8").trim().split("\n").map((line) => JSON.parse(line) as { hook_event_name?: string; continuation_active?: boolean });
    expect(inputs).toHaveLength(2);
    expect(inputs.every((input) => input.hook_event_name === "Stop" && input.continuation_active === false)).toBe(true);
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).not.toContain("Cancelled");
    expect(scrollback).not.toMatch(/failed:\s+was\s+cancelled/);
    expect(readFileSync(join(fixture.root, "stderr.log"), "utf8")).toBe("");
  },
  TEST_TIMEOUT,
);

// Two plain steers, each sent while the hook waits, both join one turn: neither cancels the compaction, so the turn ends
// with its reply and no interruption. The hook runs three times: a wait for each steer, then a run that returns at once.


// How long fx may take to exit after the Ctrl+C that ends it, whatever still runs: a subagent's
// command that ignores SIGTERM, and a model request that never answers.
const EXIT_BUDGET_MS = 2_000;
// How long fx may take to exit after one more Ctrl+C during that exit.
const FORCED_EXIT_BUDGET_MS = 500;
// The test's own share of each measured time: the tmux client that sends the key, the pane's delivery of the byte,
// the 10 ms poll of fx's pid, and the shell's reap of fx. Measured locally, the time from the key to fx's end is 15 to
// 30 ms more than the exit's own `total_ms` in the trace; the margin allows about ten times that for a loaded runner.
// A larger margin would hide what it checks: an exit that waits for a stuck child's full 1.5 s.
const TMUX_MARGIN_MS = 250;
// How long the pane's shell may take to show its prompt again once fx has ended.
const PROMPT_BACK_MS = 5_000;
const SHELL_PROMPT = "pr7-shell$ ";
const SESSION_END_GONE_MS = 10_000;
function traced(path: string, needle: string): boolean {
  return existsSync(path) && readFileSync(path, "utf8").includes(needle);
}

// Whether the pane's shell waits at its prompt: the prompt is the last line that holds text.
function atShellPrompt(pane: string): boolean {
  const last = pane.split("\n").filter((line) => line.trim() !== "").at(-1)?.trim() ?? "";
  return last.endsWith(SHELL_PROMPT.trim());
}

// Fails unless the pane's shell shows its prompt again within PROMPT_BACK_MS, with no key pressed.
async function expectShellPromptBack(session: TmuxSession, after: string): Promise<void> {
  const deadline = Date.now() + PROMPT_BACK_MS;
  let pane = "";
  while (Date.now() < deadline) {
    pane = await session.capturePane();
    if (atShellPrompt(pane)) return;
    await Bun.sleep(25);
  }
  throw new Error(`the shell prompt did not come back within ${PROMPT_BACK_MS} ms ${after}. Pane:\n${pane}`);
}

// Each user message's text, without the runtime context updates fx adds to the end of one.
function userMessageTexts(body: string): string[] {
  const request = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
  return (request.prompt ?? []).filter((message) => message.role === "user").map((message) => {
    const text = typeof message.content === "string"
      ? message.content
      : Array.isArray(message.content)
        ? message.content.map((part: any) => (typeof part?.text === "string" ? part.text : "")).join("")
        : "";
    return text.replace(/\s*&lt;fx-context-update>[\s\S]*?<\/fx-context-update>/g, "");
  });
}

// The tool results the model has seen since the last user message that holds `marker`.
function toolResultsSince(body: string, marker: string): number {
  const prompt = (JSON.parse(body) as { prompt?: Array<{ role?: string }> }).prompt ?? [];
  const texts = userMessageTexts(body);
  let seen = -1;
  let at = -1;
  prompt.forEach((message, index) => {
    if (message.role !== "user") return;
    seen += 1;
    if ((texts[seen] ?? "").includes(marker)) at = index;
  });
  return at < 0 ? 0 : prompt.slice(at + 1).filter((message) => message.role === "tool").length;
}

// Ends a reader that `untilWritersGone` opened, when no writer ever came: one writer opens and closes the pipe.
function endFifoReader(fifo: string): void {
  try {
    closeSync(openSync(fifo, constants.O_WRONLY | constants.O_NONBLOCK));
  } catch {}
}

// Resolves once `pid` has exited, polled every 10 ms, with the time it saw that; or null after `ms`.
async function exitedAt(pid: number, ms: number): Promise<number | null> {
  const deadline = Date.now() + ms;
  while (Date.now() < deadline) {
    if (!processAlive(pid)) return Date.now();
    await Bun.sleep(10);
  }
  return null;
}

// The only child of `parent`, or null when it has none yet.
function onlyChild(parent: number): number | null {
  // pgrep exits 1 for no child; any other failure, such as a pgrep that did
  // not answer, says nothing about the children, so it throws.
  const listed = answeredToolRun(spawnSync("pgrep", ["-P", String(parent)], { encoding: "utf8", timeout: 10_000 }), `pgrep -P ${parent}`).stdout.trim();
  if (!listed) return null;
  const pids = listed.split(/\s+/).map(Number);
  if (pids.length !== 1) throw new Error(`process ${parent} has ${pids.length} children: ${listed}`);
  return pids[0]!;
}

// The trace's shutdown and hook lines from the Ctrl+C that started the exit on.
function exitTraceFromCtrlC(tracePath: string): string[] {
  const lines = readFileSync(tracePath, "utf8").split("\n");
  const start = lines.findIndex((line) => line.includes("ctrl_c_exit_activated"));
  return lines.slice(Math.max(start, 0)).filter((line) => line.includes("[shutdown]") || line.includes("[hooks]"));
}

type StuckExit = {
  session: TmuxSession;
  fixture: Fixture;
  tracePath: string;
  stderrPath: string;
  fxPid: number;
  stuckPidFile: string;
  stuckFifo: string;
  stuckGone: Promise<boolean>;
  held: Array<ReturnType<typeof heldFakeGatewayFinalText>>;
};

// fx runs in a shell on the pane, so the shell's prompt and the terminal's mode show after fx exits. A first turn
// finishes, and a second turn starts a subagent whose command ignores SIGTERM and runs on after its short yield.
// The subagent's next request and main's next request never answer. The first Ctrl+C has cancelled the turn;
// the exit's Ctrl+C is the test's to press.
async function startStuckExit(): Promise<StuckExit> {
  const fixture = makeFixture();
  const tracePath = join(fixture.root, "exit-trace.log");
  const stderrPath = join(fixture.root, "fx-stderr.log");
  const stuckPidFile = join(fixture.workspace, "stuck-command.pid");
  const stuckFifo = join(fixture.workspace, "stuck-command.fifo");
  makeFifo(stuckFifo);
  const stuckCommand = `exec 3> '${stuckFifo}'; echo $$ > '${stuckPidFile}'; trap '' TERM; while :; do sleep 1; done`;
  const held: Array<ReturnType<typeof heldFakeGatewayFinalText>> = [];
  const holdForever = () => {
    const reply = heldFakeGatewayFinalText();
    held.push(reply);
    return reply.response;
  };
  const seen = { childHeld: false, mainHeld: false };
  const gateway = startDynamicFakeGateway((body) => {
    const texts = userMessageTexts(body);
    // The subagent's conversation starts with main's message, which names its task.
    if ((texts[0] ?? "").includes("PR7_TASK")) {
      if (toolResultsSince(body, "PR7_TASK") === 0) {
        return fakeGatewayToolCall("stuck_run_1", "shell", {
          request: { action: "run", yield_time_ms: 1000, timeout_ms: 600_000, command: stuckCommand },
        });
      }
      seen.childHeld = true;
      return holdForever();
    }
    if (texts.some((text) => text.includes("PR7_TURN2"))) {
      if (toolResultsSince(body, "PR7_TURN2") === 0) {
        return fakeGatewayToolCall("start_stuck_1", "subagent", {
          request: { action: "message", agent: "alpha", message: "PR7_TASK run the stuck command" },
        });
      }
      seen.mainHeld = true;
      return holdForever();
    }
    return fakeGatewayFinalText("first answer");
  }, { models: () => catalog });
  const session = await TmuxSession.create({
    cmd: "/bin/sh -i",
    cwd: fixture.workspace,
    isolated: true,
    width: 120,
    height: 40,
    env: {
      ...fxEnv(fixture, gateway, {
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "shutdown,hooks,app,process_group",
      }),
      PS1: SHELL_PROMPT,
      ENV: undefined,
    },
  });
  shell = { session, gateway, fixture };
  await session.waitForPane(atShellPrompt, TIMEOUT);
  const shellPid = session.processPid();
  await session.sendText(`${shellQuote(FX_BIN)} 2>${shellQuote(stderrPath)}`);
  await session.waitForComposer(TIMEOUT);
  const fxPid = onlyChild(shellPid);
  if (fxPid === null) throw new Error("fx is not running under the pane's shell");
  await session.waitForText("full access ·", TIMEOUT);

  await session.sendText("first turn");
  await session.waitForReplyAndTurnEnd("first answer", TIMEOUT);

  // A pipe's reader must be open before its writer opens it.
  const stuckGone = untilWritersGone(stuckFifo);
  await session.sendText("PR7_TURN2 delegate the stuck task");
  if (!(await waitForCondition(() => pidWritten(stuckPidFile) && seen.childHeld && seen.mainHeld, TIMEOUT))) {
    const asked = gateway.requests.map((request) => JSON.stringify(userMessageTexts(request.body)).slice(0, 300));
    throw new Error(
      `the subagent's command did not start and hold: pid written ${pidWritten(stuckPidFile)}, ${JSON.stringify(seen)}\n` +
        `requests:\n${asked.join("\n")}\npane:\n${await session.capturePane()}`,
    );
  }

  await session.sendKeys("C-c");
  await session.waitForText("What can fx do differently?", TIMEOUT);
  const stuckPid = Number(readFileSync(stuckPidFile, "utf8").trim());
  console.log(`[pr7] after the first Ctrl+C the stuck command ${processAlive(stuckPid) ? "still runs" : "has ended"}`);
  return {
    session, fixture, tracePath, stderrPath, fxPid, stuckPidFile, stuckFifo, stuckGone, held,
  };
}

// Ends what a stuck-exit test left: fx, the hook's processes, the stuck command, the open pipe readers, and the held
// replies.
function cleanStuckExit(run: StuckExit | undefined): void {
  if (!run) return;
  if (processAlive(run.fxPid)) process.kill(run.fxPid, "SIGKILL");
  for (const pidFile of [run.stuckPidFile]) {
    if (!pidWritten(pidFile)) continue;
    const pid = Number(readFileSync(pidFile, "utf8").trim());
    if (processGroupAlive(pid)) process.kill(-pid, "SIGKILL");
    else if (processAlive(pid)) process.kill(pid, "SIGKILL");
  }
  endFifoReader(run.stuckFifo);
  for (const reply of run.held) reply.dispose();
}

test.skipIf(!tmuxAvailable())(
  "Ctrl+C twice with a subagent's command that ignores SIGTERM, and a request that never answers: fx exits within its budget, leaves nothing running, and the session resumes",
  async () => {
    let run: StuckExit | undefined;
    try {
      run = await startStuckExit();
      const { session, tracePath, stderrPath, fxPid } = run;
      const pressed = Date.now();
      session.sendKeysImmediate(["C-c"]);
      const exited = await exitedAt(fxPid, TIMEOUT);
      expect(exited).not.toBeNull();
      const exitMs = exited! - pressed;
      console.log(`[pr7] exit after the second Ctrl+C: ${exitMs} ms`);
      console.log(`[pr7] trace from the second Ctrl+C:\n${exitTraceFromCtrlC(tracePath).join("\n")}`);
      expect(exitMs).toBeLessThan(EXIT_BUDGET_MS + TMUX_MARGIN_MS);

      // Every process of the stuck command is gone.
      expect(await hookStoppedWithin(run.stuckGone, SESSION_END_GONE_MS)).toBe(true);

      // The shell prints the resume line, and the exact command it names opens the session with its transcript.
      await expectShellPromptBack(session, "after the second Ctrl+C");
      const printed = await session.captureFullScrollback();
      const resumeId = printed.match(/Resume this session with:\s*\n\s*fx --resume (\S+)/)?.[1];
      expect(resumeId).toBeDefined();
      await session.sendText("clear");
      await session.waitForPane((pane) => !pane.includes("first answer"), TIMEOUT);
      session.run(["clear-history", "-t", session.name]);
      await session.sendText(`${shellQuote(FX_BIN)} --resume ${resumeId} 2>>${shellQuote(stderrPath)}; echo "PR7_STATUS=$?"`);
      await session.waitForText("first answer", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/quit");
      // The typed command line shows `"PR7_STATUS=$?"` from the start, so only the shell's line with a number shows
      // that fx has exited.
      const statusLine = /PR7_STATUS=(\d+)/;
      const pane = await session.waitForText(statusLine, TIMEOUT);
      expect(pane.match(statusLine)?.[1]).toBe("0");
      expect(readFileSync(stderrPath, "utf8")).not.toMatch(/panic|Segmentation fault|reached unreachable/);
    } finally {
      cleanStuckExit(run);
    }
  },
  TEST_TIMEOUT,
);

const RESUME_LABEL = "Resume this session with:";

type ExitShell = { session: TmuxSession; tracePath: string; stderrPath: string; fxPid: number };

// fx at an interactive shell's prompt with one turn saved, so its exit prints a resume line. With `slow`, a shell
// command ignores SIGTERM and stays alive, so the exit runs until its handover.
async function startExitShell(slow: boolean, extraEnv: Record<string, string> = {}): Promise<ExitShell> {
  const fixture = makeFixture();
  const tracePath = join(fixture.root, "exit-trace.log");
  const stderrPath = join(fixture.root, "fx-stderr.log");
  let requests = 0;
  const gateway = startDynamicFakeGateway(() => {
    requests += 1;
    if (slow && requests === 1) return fakeShellRun("slow-exit-command", "trap '' TERM HUP; while :; do sleep 1; done", { yield_time_ms: 300 });
    return fakeGatewayFinalText("first answer");
  }, { models: () => catalog });
  const session = await TmuxSession.create({
    cmd: "/bin/sh -i",
    cwd: fixture.workspace,
    isolated: true,
    width: 120,
    height: 40,
    env: {
      ...fxEnv(fixture, gateway, { FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "shutdown,hooks,app" }),
      PS1: SHELL_PROMPT,
      ENV: undefined,
      ...extraEnv,
    },
  });
  shell = { session, gateway, fixture };
  await session.waitForPane(atShellPrompt, TIMEOUT);
  const shellPid = session.processPid();
  await session.sendText(`${shellQuote(FX_BIN)} 2>${shellQuote(stderrPath)}; echo "PR8_STATUS=$?"`);
  await session.waitForComposer(TIMEOUT);
  const fxPid = onlyChild(shellPid);
  if (fxPid === null) throw new Error("fx is not running under the pane's shell");
  await session.sendText("first turn");
  await session.waitForReplyAndTurnEnd("first answer", TIMEOUT);
  return { session, tracePath, stderrPath, fxPid };
}

// The pane's whole scrollback without its escapes, once fx has ended and the shell's prompt is back.
async function scrollbackAfterExit(run: ExitShell, after: string): Promise<string> {
  await expectShellPromptBack(run.session, after);
  return (await run.session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
}

async function waitForSessionClose(run: ExitShell) {
  expect(await waitForCondition(() => traced(run.tracePath, "stage_begin name=session_close"), TIMEOUT, 10)).toBe(true);
}

for (const slow of [false, true]) {
  test.skipIf(!tmuxAvailable())(
    `a ${slow ? "slow" : "fast"} /quit leaves only one resume command after the transcript`,
    async () => {
      const run = await startExitShell(slow);
      await run.session.sendText("/quit");
      const scrollback = await scrollbackAfterExit(run, "after /quit");
      expect(scrollback).toMatch(/^PR8_STATUS=0$/m);
      expect(scrollback).not.toContain("Stopping fx");
      expect(count(scrollback, RESUME_LABEL)).toBe(1);
      expect(readFileSync(run.stderrPath, "utf8")).not.toMatch(/panic|Segmentation fault|reached unreachable/);
    },
    TEST_TIMEOUT,
  );
}

test.skipIf(!tmuxAvailable())(
  "Ctrl+C twice on fx 2/2 prints the resume line once",
  async () => {
    const run = await startExitShell(true);
    await run.session.sendText("/launch");
    await run.session.waitForPane((pane) => pane.includes("fx 2/2"), TIMEOUT);
    await run.session.waitForComposer(TIMEOUT);
    await run.session.sendKeys("C-c");
    await run.session.waitForText("press ctrl+c again to exit", TIMEOUT);
    await run.session.sendKeys("C-c");
    const scrollback = await scrollbackAfterExit(run, "after Ctrl+C twice on fx 2/2");
    expect(scrollback).toMatch(/^PR8_STATUS=0$/m);
    expect(scrollback).not.toContain("Stopping fx");
    expect(count(scrollback, RESUME_LABEL)).toBe(1);
  },
  TEST_TIMEOUT,
);

for (const width of [20, 30, 35]) {
  test.skipIf(!tmuxAvailable())(
    `in a pane ${width} columns wide a slow exit keeps the resume command`,
    async () => {
      const run = await startExitShell(true);
      await run.session.resizeWindow(width, 40);
      await run.session.sendText("/quit");
      await expectShellPromptBack(run.session, `after the slow /quit at ${width} columns`);
      // Widen the pane to join the rows of the wrapped resume command.
      await run.session.resizeWindow(120, 40);
      const scrollback = await scrollbackAfterExit(run, `after the resize back from ${width} columns`);
      expect(scrollback).toMatch(/^PR8_STATUS=0$/m);
      expect(scrollback).not.toContain("Stopping fx");
      expect(count(scrollback, RESUME_LABEL)).toBe(1);
      expect(readFileSync(run.stderrPath, "utf8")).not.toMatch(/panic|Segmentation fault|reached unreachable/);
    },
    TEST_TIMEOUT,
  );
}

test.skipIf(!tmuxAvailable())(
  "narrowing the pane during shutdown preserves the transcript and resume command",
  async () => {
    const run = await startExitShell(true);
    await run.session.sendText("/quit");
    await waitForSessionClose(run);
    await run.session.resizeWindow(20, 40);
    await expectShellPromptBack(run.session, "after the slow /quit narrowed to 20 columns");
    await run.session.resizeWindow(120, 40);
    const scrollback = await scrollbackAfterExit(run, "after the resize back to 120 columns");
    expect(scrollback).toMatch(/^PR8_STATUS=0$/m);
    expect(scrollback.split("\n").filter((row) => /Stopping fx|ctrl\+c to|waiting/.test(row))).toEqual([]);
    expect(count(scrollback, RESUME_LABEL)).toBe(1);
    expect(count(scrollback, "first answer")).toBe(1);
  },
  TEST_TIMEOUT,
);

// An SGR sequence that sets a foreground or background color; 39 and 49, the default colors, set none.
const COLOR_SGR = /\x1b\[(?:[0-9;]*;)?(?:3[0-8]|4[0-8]|9[0-7]|10[0-7])(?:;[0-9;]*)?m/;

// The text of `escapes` from the start of the row that holds `needle` to it: the styles drawn just before it.
function stylesBefore(escapes: string, needle: string): string | null {
  const at = escapes.indexOf(needle);
  if (at < 0) return null;
  return escapes.slice(escapes.lastIndexOf("\n", at) + 1, at);
}

test.skipIf(!tmuxAvailable())(
  "with NO_COLOR the resume line carries no color",
  async () => {
    const run = await startExitShell(true, { NO_COLOR: "1" });
    await run.session.sendText("/quit");
    await expectShellPromptBack(run.session, "after the slow /quit with NO_COLOR");
    const after = await run.session.captureFullScrollbackEscapes();
    expect(after).not.toContain("Stopping fx");
    const resumeStyles = stylesBefore(after, RESUME_LABEL);
    expect(resumeStyles).not.toBeNull();
    expect(resumeStyles!).not.toMatch(COLOR_SGR);
    expect(count(after, RESUME_LABEL)).toBe(1);
  },
  TEST_TIMEOUT,
);

for (const cut of ["a third Ctrl+C", "SIGTERM"] as const) {
  test.skipIf(!tmuxAvailable())(
    `${cut} during session close restores the terminal and prints the resume line once`,
    async () => {
      const run = await startExitShell(true);
      await run.session.sendText("/quit");
      if (cut === "SIGTERM") {
        await waitForCondition(
          () => traced(run.tracePath, "stage_begin name=exit_records_clear") || !processAlive(run.fxPid),
          TIMEOUT,
          10,
        );
        if (processAlive(run.fxPid)) process.kill(run.fxPid, "SIGTERM");
      } else {
        await waitForSessionClose(run);
        run.session.sendKeysImmediate(["C-c"]);
      }
      const exited = await exitedAt(run.fxPid, TIMEOUT);
      expect(exited).not.toBeNull();
      const scrollback = await scrollbackAfterExit(run, `after ${cut}`);
      // The shell runs the status echo after a SIGTERM; after its own Ctrl+C it may drop the rest of the line. On a
      // machine slow enough the cut at the deadline comes first, and fx ends with status 0.
      if (cut === "SIGTERM") {
        const status = scrollback.match(/^PR8_STATUS=(\d+)$/m)?.[1];
        if (status !== "0") expect(status).toBe("143");
      }
      expect(scrollback).not.toContain("Stopping fx");
      expect(count(scrollback, RESUME_LABEL)).toBe(1);
      // The terminal echoes what is typed, and stty reports cooked mode.
      await run.session.sendLiteralText("pr8typed");
      await run.session.waitForText("pr8typed", 5_000);
      await run.session.sendKeys("C-u");
      await run.session.sendText("stty -a | tr ' ;' '\\n\\n' | grep -x -e icanon -e -icanon -e echo -e -echo | tr '\\n' ' '; echo PR8_STTY");
      const sttyLine = /^((?:-?(?:icanon|echo) )+)PR8_STTY$/m;
      const pane = await run.session.waitForText(sttyLine, 5_000);
      expect(pane.match(sttyLine)![1]!.trim().split(" ").sort()).toEqual(["echo", "icanon"]);
      expect(readFileSync(run.stderrPath, "utf8")).not.toMatch(/panic|Segmentation fault|reached unreachable/);
    },
    TEST_TIMEOUT,
  );
}

test.skipIf(!tmuxAvailable())(
  "a third Ctrl+C during that exit ends fx at once, leaves the terminal in cooked mode, and ends the stuck command",
  async () => {
    let run: StuckExit | undefined;
    try {
      run = await startStuckExit();
      const { session, tracePath, fxPid } = run;
      const exitPressed = Date.now();
      session.sendKeysImmediate(["C-c"]);
      const closeStep = await waitForCondition(
        () => traced(tracePath, "stage_begin name=session_close"),
        TIMEOUT,
        10,
      );
      expect(closeStep).toBe(true);
      const pressed = Date.now();
      session.sendKeysImmediate(["C-c"]);
      const exited = await exitedAt(fxPid, TIMEOUT);
      expect(exited).not.toBeNull();
      const exitMs = exited! - pressed;
      console.log(`[pr7] hook step began ${pressed - exitPressed} ms after the second Ctrl+C; exit ${exitMs} ms after the third`);
      console.log(`[pr7] trace from the second Ctrl+C:\n${exitTraceFromCtrlC(tracePath).join("\n")}`);
      expect(exitMs).toBeLessThan(FORCED_EXIT_BUDGET_MS + TMUX_MARGIN_MS);

      // The shell shows its prompt again with no key pressed, and has the terminal back in cooked mode: the terminal
      // echoes what is typed, and stty reports it.
      await expectShellPromptBack(session, "after the third Ctrl+C");
      // The cut ends with the exit's last words, as the exit would have.
      const scrollback = (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
      expect(scrollback).toMatch(/Resume this session with:\s+fx --resume \S+/);
      await session.sendLiteralText("pr7typed");
      await session.waitForText("pr7typed", 5_000);
      await session.sendKeys("C-u");
      await session.sendText("stty -a | tr ' ;' '\\n\\n' | grep -x -e icanon -e -icanon -e echo -e -echo | tr '\\n' ' '; echo PR7_STTY");
      // The output line starts with the modes; the typed command line starts with the prompt.
      const sttyLine = /^((?:-?(?:icanon|echo) )+)PR7_STTY$/m;
      const pane = await session.waitForText(sttyLine, 5_000);
      expect(pane.match(sttyLine)![1]!.trim().split(" ").sort()).toEqual(["echo", "icanon"]);

      // The stuck command is gone.
      expect(await hookStoppedWithin(run.stuckGone, SESSION_END_GONE_MS)).toBe(true);
    } finally {
      cleanStuckExit(run);
    }
  },
  TEST_TIMEOUT,
);



test("SessionStart runs once in a new chat, once after /new, not after a resume, and a denied first prompt keeps its context", async () => {
  const fixture = makeFixture();
  const starts = join(fixture.workspace, "session-starts.log");
  const sessionStart = `input=$(cat); printf '%s\\n' "$input" >> ${shellQuote(starts)}; printf '%s' '{"additional_context":"SESSION_START_CTX"}'`;
  const deny = `input=$(cat); case "$input" in *DENY_ME*) printf '%s' '{"decision":"deny","reason":"NO_DENY"}' ;; esac`;
  writeProjectHooks(fixture, {
    hooks: {
      SessionStart: [{ id: "session-start", command: "/bin/sh", args: ["-c", sessionStart] }],
      UserPromptSubmit: [{ id: "deny-first", command: "/bin/sh", args: ["-c", deny] }],
    },
  });
  await trust(fixture, "session-start");
  let replies = 0;
  const gateway = startDynamicFakeGateway(() => {
    replies += 1;
    return fakeGatewayFinalText(`SESSION_TEST_REPLY_${replies}`);
  }, { models: () => catalog });
  const startCount = () => existsSync(starts) ? readFileSync(starts, "utf8").split("\n").filter(Boolean).length : 0;
  const { session } = await launchGateway(fixture, gateway);
  await session.sendText("DENY_ME first");
  await session.waitForText("NO_DENY", TIMEOUT);
  await session.sendText("First allowed prompt");
  await session.waitForReplyAndTurnEnd("SESSION_TEST_REPLY_1", TIMEOUT);
  const firstSession = savedSessionIds(fixture.home)[0]!;
  await session.sendText("Second prompt");
  await session.waitForReplyAndTurnEnd("SESSION_TEST_REPLY_2", TIMEOUT);
  expect(startCount()).toBe(1);
  expect(gateway.requests[0]!.body).toContain("SESSION_START_CTX");

  await session.sendText("/new");
  await session.waitForStableComposer(TIMEOUT);
  await session.sendText("After new");
  await session.waitForReplyAndTurnEnd("SESSION_TEST_REPLY_3", TIMEOUT);
  expect(startCount()).toBe(2);
  const secondSession = savedSessionIds(fixture.home).find((id) => id !== firstSession)!;
  await session.sendText("/quit");
  expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
  await session.kill();

  const resumed = await launchGateway(fixture, gateway, {}, secondSession);
  await resumed.session.sendText("After resume");
  await resumed.session.waitForReplyAndTurnEnd("SESSION_TEST_REPLY_4", TIMEOUT);
  expect(startCount()).toBe(2);
  // The text is part of the conversation, so the resumed session still has it, once.
  expect(gateway.requests.at(-1)!.body.split("SESSION_START_CTX").length - 1).toBe(1);
  gateway.stop();
}, TEST_TIMEOUT);
