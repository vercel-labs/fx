// Hooks on the real interactive screen. Each test drives fx through tmux against a
// fake gateway, checks what the person sees on the pane, and checks what really
// happened on disk, or in the gateway's log of requests.
import { afterEach, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { chmodSync, closeSync, constants, copyFileSync, cpSync, existsSync, mkdirSync, openSync, readdirSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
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
import { makeFifo, pidWritten, untilChange, untilWritersGone } from "./hooks-helpers";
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
  const mark = join(workspace, "hook-ran");
  return {
    hooks: {
      PreToolUse: [
        {
          matcher: "shell",
          hooks: [{ type: "command", id: "guard", command: `touch '${mark}'; echo 'no rm' >&2; exit 2` }],
        },
      ],
    },
  };
}

// A ConfigChange hook that fails: fx keeps the change and shows a warning.
function failingConfigChangeHooks() {
  return {
    hooks: {
      ConfigChange: [{ hooks: [{ type: "command", id: "cfg-fail", command: "echo oops >&2; exit 1" }] }],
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

/// Turns on `experimental.child_cooperation`, which gives each hook the chat
/// in FX_SESSION_ID, the subagent in FX_AGENT, and the outer chat in FX_PARENT_SESSION_ID.
function enableChildCooperation(fixture: Fixture): void {
  const path = join(fixture.home, ".fx", "settings.json");
  const settings = JSON.parse(readFileSync(path, "utf8"));
  settings.experimental = { ...settings.experimental, child_cooperation: true };
  writeFileSync(path, JSON.stringify(settings));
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

test.skipIf(!tmuxAvailable())(
  "/hook list shows the hooks of the workspace on the screen",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, guardHooks(fixture.workspace));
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
    writeProjectHooks(fixture, guardHooks(fixture.workspace));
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
    expect(listing).toContain("guard  PreToolUse shell: touch");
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
    writeProjectHooks(fixture, { hooks: { Stop: [{ hooks: [{ type: "command", id: "other", command: "true" }] }] } });
    await session.sendText("/trust yes");
    await session.waitForText("The hooks changed since /trust listed them. Run /trust to review them again.", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    expect(existsSync(join(fixture.home, ".fx", "hooks-trust.json"))).toBe(false);
  },
  TEST_TIMEOUT,
);

const MCP_CHANGED_NOTICE = "This folder's .mcp.json changed since /trust ran. Run /trust again.";
const TRUSTED_HOOKS_NOTICE = "Trusted this folder. Its hooks run from now on.";
const TRUST_PROMPT_NOTICE = "Run /trust yes to trust this folder.";

async function waitForNoticeCount(
  session: TmuxSession,
  needle: string,
  expected: number,
  label: string,
  tracePath: string,
  failOn?: { needle: string; baseline: number; label: string },
): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  while (true) {
    const scrollback = await session.captureFullScrollback();
    if (count(scrollback, needle) >= expected) return;
    if (failOn && count(scrollback, failOn.needle) > failOn.baseline) {
      throw new Error(`expected ${label}, got unexpected ${failOn.label} (trace: ${tracePath})`);
    }
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${expected}x ${label} (trace: ${tracePath})`);
    await Bun.sleep(50);
  }
}

test.skipIf(!tmuxAvailable())(
  "/trust yes refuses .mcp.json added or edited after /trust listed hooks, and saves nothing until re-run",
  async () => {
    const fixture = makeFixture();
    const mcpPath = join(fixture.workspace, ".mcp.json");
    const trustFile = join(fixture.home, ".fx", "hooks-trust.json");
    const settingsFile = join(fixture.home, ".fx", "settings.json");
    const tracePath = join(fixture.home, ".fx", "trace.log");
    writeProjectHooks(fixture, guardHooks(fixture.workspace));
    const { session } = await launchGateway(fixture, startFakeGateway([], { models: () => catalog }), {
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: "mcp,hooks,config",
    });

    // Absent at /trust, then added before /trust yes.
    await session.sendText("/trust");
    await waitForNoticeCount(session, TRUST_PROMPT_NOTICE, 1, "trust prompt", tracePath);
    writeFileSync(mcpPath, JSON.stringify({ mcpServers: { added: { command: "true" } } }));
    await session.sendText("/trust yes");
    await waitForNoticeCount(session, MCP_CHANGED_NOTICE, 1, "mcp changed notice", tracePath, {
      needle: TRUSTED_HOOKS_NOTICE,
      baseline: 0,
      label: "trusted notice",
    });
    await session.waitForComposer(TIMEOUT);
    expect(existsSync(trustFile)).toBe(false);
    expect(JSON.parse(readFileSync(settingsFile, "utf8")).workspaces).toBeUndefined();

    // Edited from v1 to v2 between /trust and /trust yes.
    writeFileSync(mcpPath, JSON.stringify({ mcpServers: { docs: { command: "true", args: ["v1"] } } }));
    await session.sendText("/trust");
    await waitForNoticeCount(session, TRUST_PROMPT_NOTICE, 2, "second trust prompt", tracePath);
    expect((await session.captureFullScrollback()).includes("It also trusts the servers in .mcp.json.")).toBe(true);
    writeFileSync(mcpPath, JSON.stringify({ mcpServers: { docs: { command: "true", args: ["v2"] } } }));
    await session.sendText("/trust yes");
    await waitForNoticeCount(session, MCP_CHANGED_NOTICE, 2, "second mcp changed notice", tracePath, {
      needle: TRUSTED_HOOKS_NOTICE,
      baseline: 0,
      label: "trusted notice",
    });
    await session.waitForComposer(TIMEOUT);
    expect(existsSync(trustFile)).toBe(false);
    expect(JSON.parse(readFileSync(settingsFile, "utf8")).workspaces).toBeUndefined();

    // Re-running /trust then /trust yes with v2 unchanged succeeds and pins docs.
    await session.sendText("/trust");
    await waitForNoticeCount(session, TRUST_PROMPT_NOTICE, 3, "third trust prompt", tracePath);
    await session.sendText("/trust yes");
    await waitForNoticeCount(session, TRUSTED_HOOKS_NOTICE, 1, "trusted notice", tracePath);
    await session.waitForComposer(TIMEOUT);
    expect(existsSync(trustFile)).toBe(true);
    const saved = JSON.parse(readFileSync(settingsFile, "utf8")).workspaces?.[fixture.workspace]?.enabledMcpjsonServers;
    expect(Array.isArray(saved)).toBe(true);
    expect(saved).toHaveLength(1);
    expect(saved[0]).toMatch(/^docs\t[0-9a-f]{16}$/);
    expect((await session.captureFullScrollback()).includes("Trusted this folder. Approved its MCP servers: docs")).toBe(true);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "/trust yes refuses randomized .mcp.json mutations and commits only when unchanged",
  async () => {
    const fixture = makeFixture();
    const mcpPath = join(fixture.workspace, ".mcp.json");
    const targetPath = join(fixture.root, "target-mcp.json");
    const trustFile = join(fixture.home, ".fx", "hooks-trust.json");
    const settingsFile = join(fixture.home, ".fx", "settings.json");
    const tracePath = join(fixture.home, ".fx", "trace.log");
    writeFileSync(targetPath, JSON.stringify({ mcpServers: { linked: { command: "true" } } }));
    writeProjectHooks(fixture, guardHooks(fixture.workspace));
    const { session } = await launchGateway(fixture, startFakeGateway([], { models: () => catalog }), {
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: "mcp,hooks,config",
    });

    type Mutation = "unchanged" | "added" | "edited" | "deleted" | "symlink";
    const kinds: Mutation[] = ["unchanged", "added", "edited", "deleted", "symlink"];
    let seed = 0x20260419;
    const next = () => {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      return seed;
    };
    const rounds: Mutation[] = [...kinds, kinds[next() % kinds.length]!, kinds[next() % kinds.length]!, kinds[next() % kinds.length]!];
    for (let i = rounds.length - 1; i > 0; i--) {
      const j = next() % (i + 1);
      [rounds[i], rounds[j]] = [rounds[j]!, rounds[i]!];
    }

    let prompts = 0;
    let refused = 0;
    let trusted = 0;
    for (let i = 0; i < rounds.length; i++) {
      const kind = rounds[i]!;
      rmSync(mcpPath, { force: true });
      if (kind !== "added") {
        writeFileSync(mcpPath, JSON.stringify({ mcpServers: { docs: { command: "true", args: [`v1-${i}`] } } }));
      }
      await session.sendText("/trust");
      prompts += 1;
      await waitForNoticeCount(session, TRUST_PROMPT_NOTICE, prompts, `prompt ${i} (${kind})`, tracePath);

      if (kind === "added") {
        writeFileSync(mcpPath, JSON.stringify({ mcpServers: { added: { command: "true", args: [`r${i}`] } } }));
      } else if (kind === "edited") {
        writeFileSync(mcpPath, JSON.stringify({ mcpServers: { docs: { command: "true", args: [`v2-${i}`] } } }));
      } else if (kind === "deleted") {
        rmSync(mcpPath, { force: true });
      } else if (kind === "symlink") {
        rmSync(mcpPath, { force: true });
        symlinkSync(targetPath, mcpPath);
      }

      await session.sendText("/trust yes");
      if (kind === "unchanged") {
        trusted += 1;
        await waitForNoticeCount(session, TRUSTED_HOOKS_NOTICE, trusted, `trusted ${i}`, tracePath, {
          needle: MCP_CHANGED_NOTICE,
          baseline: refused,
          label: "mcp changed notice",
        });
        await session.waitForComposer(TIMEOUT);
        expect(existsSync(trustFile)).toBe(true);
        const saved = JSON.parse(readFileSync(settingsFile, "utf8")).workspaces?.[fixture.workspace]?.enabledMcpjsonServers;
        expect(saved).toHaveLength(1);
        expect(saved[0]).toMatch(/^docs\t[0-9a-f]{16}$/);
        rmSync(trustFile, { force: true });
        writeFileSync(settingsFile, JSON.stringify({ experimental: { hooks: true } }));
      } else {
        refused += 1;
        await waitForNoticeCount(session, MCP_CHANGED_NOTICE, refused, `refused ${i} (${kind})`, tracePath, {
          needle: TRUSTED_HOOKS_NOTICE,
          baseline: trusted,
          label: "trusted notice",
        });
        await session.waitForComposer(TIMEOUT);
        expect(existsSync(trustFile)).toBe(false);
        expect(JSON.parse(readFileSync(settingsFile, "utf8")).workspaces).toBeUndefined();
      }
    }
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
  "a failing ConfigChange hook is shown as a warning, and the setting still changes",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, failingConfigChangeHooks());
    await trust(fixture, "cfg-fail");
    const current = await launch(fixture, []);
    const { session } = current;

    await session.sendText("/effort high");
    await session.waitForText(/!\s+hooks:\s+Hook cfg-fail failed: exited with code 1: oops/, TIMEOUT);
    await session.waitForText("Reasoning effort set to high for acme/thinker", TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    // A failing hook does not refuse the change, so the setting is saved.
    expect(savedEffort(fixture)).toBe("high");
  },
  TEST_TIMEOUT,
);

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

test.skipIf(!tmuxAvailable())(
  "an Interrupt hook runs when the person stops a turn, and reports the turn's own mode",
  async () => {
    const fixture = makeFixture();
    const log = join(fixture.workspace, "interrupt.log");
    // The hook keeps its input before it writes its line, so the input is whole once the line lands.
    const payload = join(fixture.workspace, "interrupt.json");
    writeProjectHooks(fixture, {
      hooks: { Interrupt: [{ hooks: [{ type: "command", id: "stop-log", command: `cat > '${payload}'; echo stopped >> '${log}'` }] }] },
    });
    await trust(fixture, "stop-log");
    const current = await launch(fixture, [
      fakeShellRun("shell_slow_1", "sleep 20"),
      fakeGatewayFinalText("NEVER_SHOWN"),
    ]);
    const { session } = current;

    await session.sendText("Run the slow check.");
    await session.waitForText("Running sleep 20", TIMEOUT);
    await stopTurn(session);

    // The Interrupt hook runs once, after the stop, and its line lands in the workspace.
    await untilChange(fixture.workspace, () => existsSync(log) && readFileSync(log, "utf8").endsWith("\n"));
    expect(readFileSync(log, "utf8").split("\n").filter((line) => line.length > 0)).toHaveLength(1);
    // fx runs this screen in full access (FX_PERMISSION_MODE=yolo), and the hook reports it.
    expect(JSON.parse(readFileSync(payload, "utf8")).permission_mode).toBe("full-access");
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
        PreToolUse: [
          {
            matcher: "shell",
            hooks: [
              {
                type: "command",
                id: "tree",
                command: `exec 3> '${fifo}'; sleep 30 & echo $! > '${childPidFile}'; echo $$ > '${pidFile}'; wait`,
                timeout: 60,
              },
            ],
          },
        ],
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
        PreToolUse: [
          {
            matcher: "shell",
            hooks: [{ type: "command", id: "sleepy", command: `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`, timeout: 60 }],
          },
        ],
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
          matcher: "shell",
          hooks: [{ type: "command", id: "sleepy", command: `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`, timeout: 60, ...(onFailure ? { on_failure: onFailure } : {}) }],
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
    await session.sendText("/hook test PreToolUse --match shell");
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
    await session.sendText("/hook test PreToolUse --match shell");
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
    await session.sendText("/hook test PreToolUse --match shell");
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
    const logPath = join(logs, "hooks.jsonl");
    await untilChange(logs, () => runLogWritten(logPath));
    const lines = readFileSync(logPath, "utf8").trimEnd().split("\n");
    const last = JSON.parse(lines[lines.length - 1]);
    expect(last.decision).toBe("cancelled");
    expect(last.decided_by).toBeNull();
    expect(last.reason).toBeNull();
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

// A trusted ConfigChange hook with one id. Shift+Tab changes the permission mode through it.
function configChangeHooks(id: string, command: string) {
  return { hooks: { ConfigChange: [{ hooks: [{ type: "command", id, command, timeout: 60 }] }] } };
}

test.skipIf(!tmuxAvailable())(
  "Shift+Tab waits for a ConfigChange hook: the working line shows, typing still works, and the mode changes when the hook allows",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "gate-open");
    writeProjectHooks(fixture, configChangeHooks("waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "waiter");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendKeys("BTab");
    await session.waitForText("Checking hooks for the permission mode", 5_000);
    // The UI thread keeps reading keys while the hook waits (RULES H3).
    await session.sendLiteralText("typed while the check runs");
    await session.waitForText("typed while the check runs", 3_000);
    expect(await session.capturePane()).toContain("full access ·");

    // The hook allows the change once its gate file exists.
    writeFileSync(gate, "");
    await session.waitForText("ask ·", 10_000);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "Esc twice stops a Shift+Tab check: its hook group ends, the mode keeps its value, and the notice says it was cancelled",
  async () => {
    const fixture = makeFixture();
    const pidFile = join(fixture.workspace, "config-hook.pid");
    const fifo = join(fixture.workspace, "hook.fifo");
    makeFifo(fifo);
    writeProjectHooks(fixture, configChangeHooks("sleepy", `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`));
    await trust(fixture, "sleepy");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    // The reader must be open before the hook opens the FIFO's write end.
    const hookGone = untilWritersGone(fifo);
    await session.sendKeys("BTab");
    await untilChange(fixture.workspace, () => pidWritten(pidFile));
    const pid = Number(readFileSync(pidFile, "utf8").trim());
    expect(processGroupAlive(pid)).toBe(true);

    // Esc arms and a second Esc confirms, as it does for an active turn.
    await session.sendKeys("Escape");
    await session.waitForText("esc again to interrupt", 5_000);
    await session.sendKeys("Escape");
    // Each process the hook started holds the FIFO open, so end of file means all have exited (a group check races the exit).
    expect(await hookGone).toBe(true);
    await session.waitForText("The permission mode change was cancelled", 5_000);
    expect(await session.captureFullScrollback()).not.toMatch(/failed:\s+was\s+cancelled/);
    expect(await session.capturePane()).toContain("full access ·");
  },
  TEST_TIMEOUT,
);

/** The pane's last row with text: the footer's status line. */
function footerStatus(pane: string): string {
  return pane.trimEnd().split("\n").at(-1) ?? "";
}
test.skipIf(!tmuxAvailable())(
  "Ctrl+G and Esc twice still work while a status note shows",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, configChangeHooks("slow", `echo $$ > '${join(fixture.workspace, "hook.pid")}'; exec sleep 60`));
    await trust(fixture, "slow");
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
      await session.sendKeys("BTab");
      await untilChange(fixture.workspace, () => pidWritten(join(fixture.workspace, "hook.pid")));
      await session.sendText("/copy nosuch");
      await session.waitForPane((pane) => footerStatus(pane).includes("No assistant reply to copy."), TIMEOUT);
      await session.sendKeys("Escape");
      await session.waitForText("esc again to interrupt", 5_000);
      await session.sendKeys("Escape");
      await session.waitForText("The permission mode change was cancelled", 5_000);
      await session.sendLiteralText("draft");
      await session.waitForPane((pane) => pane.includes("┃ draft"), 5_000);
      expect(footerStatus(await session.capturePane())).toContain("No assistant reply to copy.");
      await session.sendHexBytes(["07"]);
      await session.waitForText("fx restarts for the update when idle; ctrl+g cancels", TIMEOUT);
      await session.sendHexBytes(["07"]);
      await session.waitForText("restart cancelled; ctrl+g restarts for the update later", TIMEOUT);
    } finally {
      release.stop();
    }
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a ConfigChange hook that refuses keeps the permission mode and shows its refusal",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, configChangeHooks("refuser", "echo 'no mode change' >&2; exit 2"));
    await trust(fixture, "refuser");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendKeys("BTab");
    await session.waitForText("A hook refused this setting change: no mode change", TIMEOUT);
    expect(await session.capturePane()).toContain("full access ·");
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a second Shift+Tab while a hook check waits is refused with a notice, and starts nothing",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "gate-never");
    writeProjectHooks(fixture, configChangeHooks("waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "waiter");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendKeys("BTab");
    await session.waitForText("Checking hooks for the permission mode", 5_000);
    await session.sendKeys("BTab");
    await session.waitForText("A hook check is still running. Press esc twice to stop it.", 5_000);

    // Esc twice stops the first check, so the test ends with no hook left running.
    await session.sendKeys("Escape");
    await session.waitForText("esc again to interrupt", 5_000);
    await session.sendKeys("Escape");
    await session.waitForText("The permission mode change was cancelled", 5_000);
    expect(await session.capturePane()).toContain("full access ·");
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a ConfigChange refusal whose reason holds an ESC sequence shows the sequence as text, with no color from it",
  async () => {
    const fixture = makeFixture();
    // printf writes an ESC sequence to stderr, and that is the hook's refusal reason.
    writeProjectHooks(fixture, configChangeHooks("colored", "printf '\\033[31mred alert\\033[0m' >&2; exit 2"));
    await trust(fixture, "colored");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendKeys("BTab");
    await session.waitForText("A hook refused this setting change: \\x1b[31mred alert\\x1b[0m", TIMEOUT);
    // The hook's sequence is text on the screen. No raw escape from the hook reaches the terminal as a color (RULES S8).
    expect(await session.capturePaneEscapes()).not.toContain("\x1b[31mred alert");
    expect(await session.capturePane()).toContain("full access ·");
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a tool name with an ESC sequence shows as text in the deny notice, with no color from it",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, {
      hooks: { PreToolUse: [{ hooks: [{ type: "command", id: "guard", command: "echo 'no rm' >&2; exit 2" }] }] },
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

// A second model for the switch tests. MODEL keeps its effort levels, and this one has none.
const SWITCH_MODEL = "acme/other";
const switchCatalog = [
  ...catalog,
  { id: SWITCH_MODEL, type: "language", released: 200, tags: ["tool-use"], context_window: 1_000_000, max_tokens: 32_000 },
];

// A hook on one event, with its id and command.
function eventHooks(event: string, id: string, command: string) {
  return { hooks: { [event]: [{ hooks: [{ type: "command", id, command }] }] } };
}

// Starts fx on a gateway that lists the second model, so /model can switch to it.
async function launchSwitchable(fixture: Fixture, responses: FakeGatewayResponse[]): Promise<Shell> {
  return launchGateway(fixture, startFakeGateway(responses, { models: () => switchCatalog }));
}

// Runs a /model line for the second model. sendText types the line and presses Enter, as the other TUI tests do.
async function runModelSwitch(session: TmuxSession): Promise<void> {
  await session.sendText(`/model ${SWITCH_MODEL}`);
}

test.skipIf(!tmuxAvailable())(
  "a PreModelSwitch hook that waits holds /model: the working line shows, typing still works, and the model changes when the hook allows",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "model-gate-open");
    writeProjectHooks(fixture, eventHooks("PreModelSwitch", "model-waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "model-waiter");
    const { session } = await launchSwitchable(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await runModelSwitch(session);
    await session.waitForText("Checking hooks for the model change", 5_000);
    // The UI thread keeps reading keys while the hook waits (RULES H3).
    await session.sendLiteralText("typed while the check runs");
    await session.waitForText("typed while the check runs", 3_000);
    expect(await session.capturePane()).not.toContain(`Switched to ${SWITCH_MODEL}`);

    // The hook allows the change once its gate file exists.
    writeFileSync(gate, "");
    await session.waitForText(`Switched to ${SWITCH_MODEL}`, 10_000);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "Esc twice stops a /model check: the model keeps its value, the hook's process group ends, and the notice says it was cancelled",
  async () => {
    const fixture = makeFixture();
    const pidFile = join(fixture.workspace, "model-hook.pid");
    const fifo = join(fixture.workspace, "hook.fifo");
    makeFifo(fifo);
    writeProjectHooks(fixture, eventHooks("PreModelSwitch", "model-sleepy", `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`));
    await trust(fixture, "model-sleepy");
    const { session } = await launchSwitchable(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    // The reader must be open before the hook opens the FIFO's write end.
    const hookGone = untilWritersGone(fifo);
    await runModelSwitch(session);
    await untilChange(fixture.workspace, () => pidWritten(pidFile));
    const pid = Number(readFileSync(pidFile, "utf8").trim());
    expect(processGroupAlive(pid)).toBe(true);

    // Esc arms and a second Esc confirms, as it does for an active turn.
    await session.sendKeys("Escape");
    await session.waitForText("esc again to interrupt", 5_000);
    await session.sendKeys("Escape");
    // Each process the hook started holds the FIFO open, so end of file means all have exited (a group check races the exit).
    expect(await hookGone).toBe(true);
    await session.waitForText("The model change was cancelled. Its hooks were stopped.", 5_000);
    expect(await session.captureFullScrollback()).not.toMatch(/failed:\s+was\s+cancelled/);
    expect(await session.capturePane()).not.toContain(`Switched to ${SWITCH_MODEL}`);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a PreModelSwitch hook that refuses keeps the model and shows its refusal",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, eventHooks("PreModelSwitch", "model-no", "echo no model >&2; exit 2"));
    await trust(fixture, "model-no");
    const { session } = await launchSwitchable(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await runModelSwitch(session);
    await session.waitForText("A hook refused the model change: no model", TIMEOUT);
    expect(await session.capturePane()).not.toContain(`Switched to ${SWITCH_MODEL}`);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a PostModelSwitch hook that waits does not hold typing: the switch applies at once, and the hook's notice shows when it allows",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "post-gate-open");
    const command = `while [ ! -f '${gate}' ]; do sleep 0.05; done; printf '%s' '{"systemMessage":"switch noted"}'`;
    writeProjectHooks(fixture, eventHooks("PostModelSwitch", "post-waiter", command));
    await trust(fixture, "post-waiter");
    const { session } = await launchSwitchable(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    // No PreModelSwitch hook runs, so the model applies at once.
    await runModelSwitch(session);
    await session.waitForText(`Switched to ${SWITCH_MODEL}`, 5_000);
    await session.waitForText("Running the model switch hooks", 5_000);
    await session.sendLiteralText("typed while the switch hooks run");
    await session.waitForText("typed while the switch hooks run", 3_000);

    writeFileSync(gate, "");
    await session.waitForText("Hook post-waiter: switch noted", 10_000);
  },
  TEST_TIMEOUT,
);

// Whether the profile saves prompt history as off.
function promptHistoryDisabled(fixture: Fixture): boolean {
  const path = join(fixture.home, ".fx", "settings.json");
  if (!existsSync(path)) return false;
  return (JSON.parse(readFileSync(path, "utf8")) as { prompt_history?: { enabled?: boolean } }).prompt_history?.enabled === false;
}

// Whether the profile saves fast mode as on, or undefined when it saves no value.
function savedFastMode(fixture: Fixture): boolean | undefined {
  const path = join(fixture.home, ".fx", "settings.json");
  if (!existsSync(path)) return undefined;
  return (JSON.parse(readFileSync(path, "utf8")) as { fast_mode?: boolean }).fast_mode;
}

test.skipIf(!tmuxAvailable())(
  "a settings-menu change waits for a ConfigChange hook: the working line shows, the screen stays live, the setting keeps its value until the hook allows, then it is saved",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "settings-gate-open");
    writeProjectHooks(fixture, configChangeHooks("settings-waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "settings-waiter");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    // The same catalog path as the settings menu's prompt history row (prompt-history.test.ts opens it the same way).
    await session.sendText("/settings");
    await session.waitForText("←→ change", TIMEOUT);
    await session.sendLiteral("prompt history");
    await session.waitForPane((pane) => pane.includes("Prompt history") && !pane.includes("Status line context"), TIMEOUT);
    await session.sendKeys("Left");
    // The open menu replaces the footer, so the working line shows once the menu closes.
    await session.sendKeys("Escape");
    await session.waitForText("Checking hooks for the setting change", 5_000);
    // The UI thread keeps reading keys while the hook waits (RULES H3). The marker is text no screen already shows.
    await session.sendLiteral("zq");
    await session.waitForPane((pane) => pane.includes("zq"), 3_000);
    expect(promptHistoryDisabled(fixture)).toBe(false);

    // The hook allows the change once its gate file exists.
    writeFileSync(gate, "");
    // The commit writes this line after the file is saved, so the line is the signal (RULES V6).
    await session.waitForText("history: saved to global settings", TIMEOUT);
    expect(promptHistoryDisabled(fixture)).toBe(true);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "/effort with a refusing ConfigChange hook keeps the effort and shows the refusal",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, configChangeHooks("effort-no", "echo no effort >&2; exit 2"));
    await trust(fixture, "effort-no");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("/effort high");
    await session.waitForText("A hook refused this setting change: no effort", TIMEOUT);
    expect(await session.capturePane()).not.toContain("Reasoning effort set to high");
    expect(savedEffort(fixture)).not.toBe("high");
  },
  TEST_TIMEOUT,
);

// Whether the profile saves Rex session names as off.
function rexSessionRenameOff(fixture: Fixture): boolean {
  const path = join(fixture.home, ".fx", "settings.json");
  if (!existsSync(path)) return false;
  return (JSON.parse(readFileSync(path, "utf8")) as { rex_session_rename?: boolean }).rex_session_rename === false;
}

test.skipIf(!tmuxAvailable())(
  "the settings menu's Rex session names row asks ConfigChange: a refusing hook keeps it on, and the hook gets its source and key",
  async () => {
    const fixture = makeFixture();
    const input = join(fixture.workspace, "rex-hook-input.json");
    writeProjectHooks(fixture, configChangeHooks("rex-no", `cat > '${input}'; echo no rex names >&2; exit 2`));
    await trust(fixture, "rex-no");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("/settings");
    await session.waitForText("←→ change", TIMEOUT);
    await session.sendLiteral("rex session");
    await session.waitForPane((pane) => pane.includes("Rex session names") && !pane.includes("Status line context"), TIMEOUT);
    await session.sendKeys("Left");
    await session.sendKeys("Escape");
    await session.waitForText("A hook refused this setting change: no rex names", TIMEOUT);
    expect(rexSessionRenameOff(fixture)).toBe(false);
    const hookInput = JSON.parse(readFileSync(input, "utf8")) as { source?: string; key?: string; new_value?: string };
    expect(hookInput.source).toBe("settings");
    expect(hookInput.key).toBe("rex_session_rename");
    expect(hookInput.new_value).toBe("off");
  },
  TEST_TIMEOUT,
);

// The catalog of this file with MODEL offering fast mode, so /fast can turn it on.
const fastCatalog = catalog.map((model) => ({ ...model, fast_options: [{ type: "toggle" }] }));

// Starts fx on a gateway whose model offers fast mode.
async function launchFastCapable(
  fixture: Fixture,
  responses: FakeGatewayResponse[],
  extraEnv: Record<string, string> = {},
): Promise<Shell> {
  return launchGateway(fixture, startFakeGateway(responses, { models: () => fastCatalog }), extraEnv);
}

// The speed a chat request asks the gateway for, or undefined when it asks for none.
function requestSpeed(body: string): string | undefined {
  return (JSON.parse(body) as { providerOptions?: { gateway?: { speed?: string } } }).providerOptions?.gateway?.speed;
}

// Whether fx's trace file holds `needle` yet. A held prompt shows no text of its own, so fx's trace line is its signal.
function traced(path: string, needle: string): boolean {
  return existsSync(path) && readFileSync(path, "utf8").includes(needle);
}

test.skipIf(!tmuxAvailable())(
  "/fast with a refusing ConfigChange hook keeps fast mode off and shows the refusal",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, configChangeHooks("fast-no", "echo no fast >&2; exit 2"));
    await trust(fixture, "fast-no");
    const { session } = await launchFastCapable(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("/fast");
    await session.waitForText("A hook refused this setting change: no fast", TIMEOUT);
    expect(await session.capturePane()).not.toContain("» fast: on");
    expect(savedFastMode(fixture)).not.toBe(true);
  },
  TEST_TIMEOUT,
);

// A prompt submitted while a /fast check waits is held with the check (RULES H3): nothing reaches the gateway until the
// check is applied, and then it is sent once, with the setting the check allowed. A second prompt sent meanwhile
// waits behind it and goes in the same request. The fake gateway's request body shows the speed, so the test checks
// what the model actually receives.
test.skipIf(!tmuxAvailable())(
  "a prompt submitted while a /fast hook check waits is sent once the check allows it, with fast mode on and the prompt sent after it",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "fast-prompt-gate-open");
    const trace = join(fixture.root, "fx-trace.log");
    writeProjectHooks(fixture, configChangeHooks("fast-waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "fast-waiter");
    const { session, gateway } = await launchFastCapable(fixture, [fakeGatewayFinalText("held answer")], {
      FX_TRACE_LOG: trace,
    });
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("/fast");
    await session.waitForText("Checking hooks for the setting change", 5_000);
    await session.sendText("held prompt waits for the check");
    await untilChange(fixture.root, () => traced(trace, "pending_prompt_awaiting_hook_check"));
    // The prompt stays on screen and nothing reaches the gateway while the check waits.
    expect(await session.capturePane()).toContain("held prompt waits for the check");
    // A second prompt sent while one is held leaves the composer and waits behind it as a queued row (RULES D9).
    await session.sendText("second prompt");
    await session.waitForText("┋ second prompt", 3_000);
    expect(await session.capturePane()).not.toMatch(/^┃ second prompt/m);
    expect(gateway.requestCount()).toBe(0);

    writeFileSync(gate, "");
    await session.waitForText("held answer", TIMEOUT);
    // The second prompt joins the first one's turn, so one request carries both, in the order they were sent.
    expect(gateway.requestCount()).toBe(1);
    const body = gateway.requests[0]!.body;
    expect(body.indexOf("held prompt waits for the check")).toBeGreaterThanOrEqual(0);
    expect(body.indexOf("held prompt waits for the check")).toBeLessThan(body.indexOf("second prompt"));
    expect(requestSpeed(body)).toBe("fast");
  },
  TEST_TIMEOUT,
);

// In a saved session, the prompts a ConfigChange check holds have left the composer, so the session log
// keeps them from Enter on (RULES H1). A copy of the profile taken while the check waits resumes with both back in the
// composer, in order and once, and nothing reaches the model until the person sends them. The original goes on: the
// check's release sends both once, and each has one accepted line and one delivered line.
test.skipIf(!tmuxAvailable())(
  "prompts held by a /fast hook check in a saved session come back in the composer when a copy taken during the wait resumes",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "fast-copy-gate-open");
    const trace = join(fixture.root, "fx-trace.log");
    writeProjectHooks(fixture, configChangeHooks("fast-waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "fast-waiter");
    const { session, gateway } = await launchFastCapable(
      fixture,
      [fakeGatewayFinalText("earlier answer"), fakeGatewayFinalText("held answer")],
      { FX_TRACE_LOG: trace },
    );
    await session.waitForText("full access ·", TIMEOUT);
    await session.sendText("earlier prompt");
    await session.waitForReplyAndTurnEnd("earlier answer", TIMEOUT);
    const id = onlySessionId(fixture.home);

    await session.sendText("/fast");
    await session.waitForText("Checking hooks for the setting change", 5_000);
    await session.sendText("first held prompt");
    await untilChange(fixture.root, () => traced(trace, "pending_prompt_awaiting_hook_check"));
    await session.sendText("second held prompt");
    await session.waitForText("┋ second held prompt", 3_000);
    expect(gateway.requestCount()).toBe(1);
    expect(openAcceptedTexts(fixture.home, id)).toEqual(["first held prompt", "second held prompt"]);

    const copy = makeFixture();
    cpSync(join(fixture.home, ".fx"), join(copy.home, ".fx"), { recursive: true, force: true });
    const copyGateway = startFakeGateway([fakeGatewayFinalText("copy answer")], { models: () => fastCatalog });
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume ${id}`,
      cwd: fixture.workspace,
      stderrPath: join(copy.root, "stderr.log"),
      isolated: true,
      width: 120,
      height: 40,
      env: fxEnv(copy, copyGateway),
    });
    try {
      const restored = await resumed.waitForPane(
        (pane) => pane.includes("2 prompts you sent before fx stopped were not delivered. They are back in the composer."),
        TIMEOUT,
      );
      const rows = restored.split("\n");
      const first = rows.findIndex((row) => /^┃ first held prompt\s*$/.test(row));
      const second = rows.findIndex((row) => /^┃ second held prompt\s*$/.test(row));
      expect(first).toBeGreaterThanOrEqual(0);
      expect(second).toBeGreaterThan(first);
      expect(count(await resumed.captureFullScrollback(), "first held prompt")).toBe(1);
      expect(copyGateway.requestCount()).toBe(0);
      // Restored once: the resume withdrew them from the copy's log.
      expect(openAcceptedTexts(copy.home, id)).toEqual([]);

      await resumed.sendKeys("Enter");
      await resumed.waitForText("copy answer", TIMEOUT);
      expect(copyGateway.requestCount()).toBe(1);
      const copyBody = copyGateway.requests[0]!.body;
      expect(copyBody.indexOf("first held prompt")).toBeGreaterThanOrEqual(0);
      expect(copyBody.indexOf("first held prompt")).toBeLessThan(copyBody.indexOf("second held prompt"));
      expect(readFileSync(join(copy.root, "stderr.log"), "utf8")).toBe("");
    } finally {
      await resumed.kill();
      copyGateway.stop();
    }

    writeFileSync(gate, "");
    await session.waitForReplyAndTurnEnd("held answer", TIMEOUT);
    expect(gateway.requestCount()).toBe(2);
    const body = gateway.requests[1]!.body;
    expect(body.indexOf("first held prompt")).toBeGreaterThanOrEqual(0);
    expect(body.indexOf("first held prompt")).toBeLessThan(body.indexOf("second held prompt"));
    expect(acceptedLineCounts(fixture.home, id)).toMatchObject({
      "first held prompt": { accepted: 1, delivered: 1, withdrawn: 0 },
      "second held prompt": { accepted: 1, delivered: 1, withdrawn: 0 },
    });
    expect(openAcceptedTexts(fixture.home, id)).toEqual([]);
  },
  TEST_TIMEOUT,
);

// A real crash between Enter and the worker. fx dies by SIGKILL while a /fast hook check holds two prompts,
// before the worker has either, and the next launch of the same profile gives both back in the composer, in order and
// once, with no request to the model (`tests/tla/submit_gate/SubmitRecord.tla` KeptAcrossCrash, RestoredOnce,
// RestoredInOrder, NoAutoSend). Enter then sends them in one request, and the resume withdrew their old records.
// A killed fx cannot stop the hook it started, so the test kills the hook's process group itself, on every exit (RULES D7).
test.skipIf(!tmuxAvailable())(
  "prompts held by a /fast hook check come back in the composer once after fx is killed during the wait",
  async () => {
    const fixture = makeFixture();
    const pidFile = join(fixture.root, "fast-kill-hook.pid");
    const trace = join(fixture.root, "fx-trace.log");
    writeProjectHooks(
      fixture,
      configChangeHooks("fast-waiter", `echo $$ > '${pidFile}'; while [ -d '${fixture.workspace}' ]; do sleep 0.05; done`),
    );
    await trust(fixture, "fast-waiter");
    try {
      const first = await launchFastCapable(fixture, [fakeGatewayFinalText("earlier answer")], { FX_TRACE_LOG: trace });
      await first.session.waitForText("full access ·", TIMEOUT);
      await first.session.sendText("earlier prompt");
      await first.session.waitForReplyAndTurnEnd("earlier answer", TIMEOUT);
      const id = onlySessionId(fixture.home);

      await first.session.sendText("/fast");
      await first.session.waitForText("Checking hooks for the setting change", 5_000);
      await untilChange(fixture.root, () => pidWritten(pidFile));
      const hookPid = Number(readFileSync(pidFile, "utf8").trim());
      await first.session.sendText("first killed prompt");
      await untilChange(fixture.root, () => traced(trace, "pending_prompt_awaiting_hook_check"));
      await first.session.sendText("second killed prompt");
      await first.session.waitForText("┋ second killed prompt", 3_000);
      expect(openAcceptedTexts(fixture.home, id)).toEqual(["first killed prompt", "second killed prompt"]);

      process.kill(first.session.processPid(), "SIGKILL");
      expect(await first.session.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(processGroupAlive(hookPid)).toBe(true);
      await first.session.kill();
      first.gateway.stop();
      shell = null;
      expect(first.gateway.requestCount()).toBe(1);

      const second = await launchGateway(
        fixture,
        startFakeGateway([fakeGatewayFinalText("relaunch answer")], { models: () => fastCatalog }),
        {},
        id,
      );
      const restored = await second.session.waitForPane(
        (pane) => pane.includes("2 prompts you sent before fx stopped were not delivered. They are back in the composer."),
        TIMEOUT,
      );
      const rows = restored.split("\n");
      const firstRow = rows.findIndex((row) => /^┃ first killed prompt\s*$/.test(row));
      const secondRow = rows.findIndex((row) => /^┃ second killed prompt\s*$/.test(row));
      expect(firstRow).toBeGreaterThanOrEqual(0);
      expect(secondRow).toBeGreaterThan(firstRow);
      expect(count(await second.session.captureFullScrollback(), "first killed prompt")).toBe(1);
      expect(second.gateway.requestCount()).toBe(0);
      expect(openAcceptedTexts(fixture.home, id)).toEqual([]);

      await second.session.sendKeys("Enter");
      await second.session.waitForReplyAndTurnEnd("relaunch answer", TIMEOUT);
      expect(second.gateway.requestCount()).toBe(1);
      const body = second.gateway.requests[0]!.body;
      expect(body.indexOf("first killed prompt")).toBeGreaterThanOrEqual(0);
      expect(body.indexOf("first killed prompt")).toBeLessThan(body.indexOf("second killed prompt"));
      expect(acceptedLineCounts(fixture.home, id)).toMatchObject({
        "first killed prompt": { accepted: 1, delivered: 0, withdrawn: 1 },
        "second killed prompt": { accepted: 1, delivered: 0, withdrawn: 1 },
      });
      expect(readFileSync(join(fixture.root, "stderr.log"), "utf8")).toBe("");
    } finally {
      const hookPid = pidWritten(pidFile) ? Number(readFileSync(pidFile, "utf8").trim()) : undefined;
      if (hookPid !== undefined && processGroupAlive(hookPid)) process.kill(-hookPid, "SIGKILL");
    }
  },
  TEST_TIMEOUT,
);

// A held prompt keeps all of a paste larger than a log line takes, which its record keeps as a blob, and
// an image attached to a held prompt keeps its snapshot. A copy taken while the check waits gives both back, and
// sends them only when the person does.
test.skipIf(!tmuxAvailable())(
  "a large paste and an image held by a /fast hook check come back whole when a copy taken during the wait resumes",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "fast-large-gate-open");
    const trace = join(fixture.root, "fx-trace.log");
    writeProjectHooks(fixture, configChangeHooks("fast-waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "fast-waiter");
    const visionCatalog = fastCatalog.map((model) => ({ ...model, tags: [...model.tags, "vision"] }));
    const { session } = await launchGateway(
      fixture,
      startFakeGateway([fakeGatewayFinalText("earlier answer"), fakeGatewayFinalText("held answer")], { models: () => visionCatalog }),
      { FX_TRACE_LOG: trace },
    );
    await session.waitForText("full access ·", TIMEOUT);
    await session.sendText("earlier prompt");
    await session.waitForReplyAndTurnEnd("earlier answer", TIMEOUT);
    const id = onlySessionId(fixture.home);

    // Past the 256 KiB a log line holds inline (`session_adapter.max_inline_piece_bytes`).
    const paste = `${"large held paste ".repeat(18_000)}END_OF_LARGE_PASTE`;
    await session.sendText("/fast");
    await session.waitForText("Checking hooks for the setting change", 5_000);
    await session.pasteText(paste);
    await untilChange(fixture.root, () => traced(trace, "paste end owner=composer"));
    await session.sendKeys("Enter");
    await untilChange(fixture.root, () => traced(trace, "pending_prompt_awaiting_hook_check"));
    const imagePath = join(fixture.workspace, "held-image.png");
    writeFileSync(imagePath, readFileSync(join(import.meta.dir, "fixtures", "favicon.png")));
    await session.sendText(`/image ${imagePath}`);
    await session.waitForText("attached image: held-image.png", TIMEOUT);
    await session.sendText("image held prompt");
    await session.waitForText("┋ [Image #1] image held prompt", 3_000);

    const copy = makeFixture();
    cpSync(join(fixture.home, ".fx"), join(copy.home, ".fx"), { recursive: true, force: true });
    const copyGateway = startFakeGateway([fakeGatewayFinalText("copy answer")], { models: () => visionCatalog });
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume ${id}`,
      cwd: fixture.workspace,
      stderrPath: join(copy.root, "stderr.log"),
      isolated: true,
      width: 120,
      height: 40,
      env: fxEnv(copy, copyGateway),
    });
    try {
      await resumed.waitForPane(
        (pane) => pane.includes("2 prompts you sent before fx stopped were not delivered. They are back in the composer."),
        TIMEOUT,
      );
      expect(copyGateway.requestCount()).toBe(0);
      await resumed.sendKeys("Enter");
      await resumed.waitForText("copy answer", TIMEOUT);
      expect(copyGateway.requestCount()).toBe(1);
      const copyBody = copyGateway.requests[0]!.body;
      expect(count(copyBody, "large held paste ")).toBe(18_000);
      expect(copyBody.indexOf("END_OF_LARGE_PASTE")).toBeLessThan(copyBody.indexOf("image held prompt"));
      expect(copyBody).toContain("iVBORw0KGgo");
      expect(readFileSync(join(copy.root, "stderr.log"), "utf8")).toBe("");
    } finally {
      await resumed.kill();
      copyGateway.stop();
    }
  },
  TEST_TIMEOUT,
);

// Ctrl+C while a /fast check holds two prompts stops the check, as Esc twice does, and drops no prompt:
// both go out once, with fast mode off, and each has one accepted line and one delivered line. The prompt history
// is off, and the session log keeps the prompts all the same: it is not the composer's history.
test.skipIf(!tmuxAvailable())(
  "Ctrl+C on a /fast hook check that holds two prompts sends both once, each with one record, with the prompt history off",
  async () => {
    const fixture = makeFixture();
    writeFileSync(
      join(fixture.home, ".fx", "settings.json"),
      JSON.stringify({ experimental: { hooks: true }, prompt_history: { enabled: false } }),
    );
    // The gate file never appears, so only the cancel ends the check.
    const gate = join(fixture.workspace, "fast-cancel-gate-never");
    const trace = join(fixture.root, "fx-trace.log");
    writeProjectHooks(fixture, configChangeHooks("fast-stuck", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "fast-stuck");
    const { session, gateway } = await launchFastCapable(
      fixture,
      [fakeGatewayFinalText("earlier answer"), fakeGatewayFinalText("held answer")],
      { FX_TRACE_LOG: trace },
    );
    await session.waitForText("full access ·", TIMEOUT);
    await session.sendText("earlier prompt");
    await session.waitForReplyAndTurnEnd("earlier answer", TIMEOUT);
    const id = onlySessionId(fixture.home);

    await session.sendText("/fast");
    await session.waitForText("Checking hooks for the setting change", 5_000);
    await session.sendText("first cancelled-check prompt");
    await untilChange(fixture.root, () => traced(trace, "pending_prompt_awaiting_hook_check"));
    await session.sendText("second cancelled-check prompt");
    await session.waitForText("┋ second cancelled-check prompt", 3_000);
    expect(openAcceptedTexts(fixture.home, id)).toEqual(["first cancelled-check prompt", "second cancelled-check prompt"]);

    await session.sendKeys("C-c");
    await session.waitForText("The setting change was cancelled. Its hooks were stopped.", TIMEOUT);
    await session.waitForReplyAndTurnEnd("held answer", TIMEOUT);
    expect(gateway.requestCount()).toBe(2);
    const body = gateway.requests[1]!.body;
    expect(body.indexOf("first cancelled-check prompt")).toBeGreaterThanOrEqual(0);
    expect(body.indexOf("first cancelled-check prompt")).toBeLessThan(body.indexOf("second cancelled-check prompt"));
    expect(requestSpeed(body)).not.toBe("fast");
    expect(acceptedLineCounts(fixture.home, id)).toMatchObject({
      "first cancelled-check prompt": { accepted: 1, delivered: 1, withdrawn: 0 },
      "second cancelled-check prompt": { accepted: 1, delivered: 1, withdrawn: 0 },
    });
    expect(existsSync(join(fixture.home, ".fx", "history.jsonl")) ? readFileSync(join(fixture.home, ".fx", "history.jsonl"), "utf8") : "").not.toContain("cancelled-check prompt");
  },
  TEST_TIMEOUT,
);

// A session with no turn yet is not saved, and holding its first prompts saves nothing (D2): no session
// folder appears while the check waits. The release sends both once, and the first turn saves each prompt with one
// accepted line and one delivered line.
test.skipIf(!tmuxAvailable())(
  "prompts held by a /fast hook check in an unsaved session save no session until the turn starts, then are sent once",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "fast-unsaved-gate-open");
    const trace = join(fixture.root, "fx-trace.log");
    writeProjectHooks(fixture, configChangeHooks("fast-waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "fast-waiter");
    const { session, gateway } = await launchFastCapable(fixture, [fakeGatewayFinalText("held answer")], {
      FX_TRACE_LOG: trace,
    });
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("/fast");
    await session.waitForText("Checking hooks for the setting change", 5_000);
    await session.sendText("first unsaved prompt");
    await untilChange(fixture.root, () => traced(trace, "pending_prompt_awaiting_hook_check"));
    await session.sendText("second unsaved prompt");
    await session.waitForText("┋ second unsaved prompt", 3_000);
    expect(existsSync(storeRoot(fixture.home)) ? savedSessionIds(fixture.home) : []).toEqual([]);

    writeFileSync(gate, "");
    await session.waitForReplyAndTurnEnd("held answer", TIMEOUT);
    expect(gateway.requestCount()).toBe(1);
    const id = onlySessionId(fixture.home);
    expect(acceptedLineCounts(fixture.home, id)).toMatchObject({
      "first unsaved prompt": { accepted: 1, delivered: 1, withdrawn: 0 },
      "second unsaved prompt": { accepted: 1, delivered: 1, withdrawn: 0 },
    });
  },
  TEST_TIMEOUT,
);

// A full list of prompts held behind a waiting one takes only a few rows (`src/ui/footer/render_input.zig`
// max_banner_messages), so in 120x40 the waiting prompt's card and the cap notice stay on screen and in the scrollback.
test.skipIf(!tmuxAvailable())(
  "a full list of held prompts shows its newest few and a count, and the card and the cap notice stay",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "tall-gate-open");
    const trace = join(fixture.root, "fx-trace.log");
    writeProjectHooks(fixture, configChangeHooks("fast-waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "fast-waiter");
    const { session, gateway } = await launchFastCapable(
      fixture,
      [fakeGatewayFinalText("tall answer 1"), fakeGatewayFinalText("tall answer 2")],
      { FX_TRACE_LOG: trace },
    );
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("/fast");
    await session.waitForText("Checking hooks for the setting change", 5_000);
    await session.sendText("tall first");
    await untilChange(fixture.root, () => traced(trace, "pending_prompt_awaiting_hook_check"));
    const cap = 64;
    for (let i = 1; i <= cap; i++) await session.sendText(`row-${String(i).padStart(2, "0")}`);
    await session.waitForText("┋ row-64", TIMEOUT);
    // One more than the cap stays in the composer, and its notice shows.
    await session.sendText("one too many");
    const notice = `${cap} prompts already wait behind one that has not started, so this one stays in the composer.`;
    const held = await session.waitForPane((pane) => pane.includes(notice), TIMEOUT);
    expect(held).toContain("┃ tall first");
    expect(held).toMatch(/┋ … \d+ more queued/);
    expect(held).toContain("┋ row-64");
    expect(held).not.toContain("┋ row-01");
    const rows = held.split("\n");
    const count = rows.findIndex((row) => /┋ … \d+ more queued/.test(row));
    expect(rows.findIndex((row) => row.includes("┃ tall first"))).toBeLessThan(count);
    expect(rows.findIndex((row) => row.includes(notice))).toBeLessThan(count);
    expect(gateway.requestCount()).toBe(0);

    writeFileSync(gate, "");
    await session.waitForText("tall answer 1", TIMEOUT);
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).toContain("┃ tall first");
    expect(scrollback).toContain(notice);
    // The waiting prompt and the 64 held behind it each have one record, delivered once; the prompt that
    // stayed in the composer has none.
    await session.waitForReplyAndTurnEnd("tall answer 1", TIMEOUT);
    const counts = acceptedLineCounts(fixture.home, onlySessionId(fixture.home));
    expect(Object.keys(counts)).toHaveLength(1 + cap);
    expect(counts["one too many"]).toBeUndefined();
    for (const lines of Object.values(counts)) expect(lines).toEqual({ accepted: 1, delivered: 1, withdrawn: 0 });
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a prompt held for a /fast hook check that refuses is sent with fast mode still off",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "fast-refuse-gate-open");
    const trace = join(fixture.root, "fx-trace.log");
    writeProjectHooks(
      fixture,
      configChangeHooks("fast-refuser", `while [ ! -f '${gate}' ]; do sleep 0.05; done; echo no fast >&2; exit 2`),
    );
    await trust(fixture, "fast-refuser");
    const { session, gateway } = await launchFastCapable(fixture, [fakeGatewayFinalText("held answer")], {
      FX_TRACE_LOG: trace,
    });
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("/fast");
    await session.waitForText("Checking hooks for the setting change", 5_000);
    await session.sendText("held prompt is sent without fast");
    await untilChange(fixture.root, () => traced(trace, "pending_prompt_awaiting_hook_check"));
    expect(gateway.requestCount()).toBe(0);

    writeFileSync(gate, "");
    await session.waitForText("A hook refused this setting change: no fast", TIMEOUT);
    await session.waitForText("held answer", TIMEOUT);
    expect(gateway.requestCount()).toBe(1);
    expect(requestSpeed(gateway.requests[0]!.body)).not.toBe("fast");
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "Esc twice stops a /fast hook check that holds a prompt: the change is cancelled and the prompt is sent with fast mode off",
  async () => {
    const fixture = makeFixture();
    // The gate file never appears, so only Esc ends the check.
    const gate = join(fixture.workspace, "fast-esc-gate-never");
    const trace = join(fixture.root, "fx-trace.log");
    writeProjectHooks(fixture, configChangeHooks("fast-stuck", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "fast-stuck");
    const { session, gateway } = await launchFastCapable(fixture, [fakeGatewayFinalText("held answer")], {
      FX_TRACE_LOG: trace,
    });
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("/fast");
    await session.waitForText("Checking hooks for the setting change", 5_000);
    await session.sendText("held prompt is sent after Esc");
    await untilChange(fixture.root, () => traced(trace, "pending_prompt_awaiting_hook_check"));
    expect(gateway.requestCount()).toBe(0);

    // Stopping active work takes two Esc presses inside the gesture window: the first arms, the second stops (the same
    // policy as a running turn). The prompt is not dropped: it is sent with the setting as it was.
    await session.sendKeys("Escape");
    await session.waitForText("esc again to interrupt", TIMEOUT);
    await session.sendKeys("Escape");
    await session.waitForText("The setting change was cancelled. Its hooks were stopped.", TIMEOUT);
    expect(await session.captureFullScrollback()).not.toMatch(/failed:\s+was\s+cancelled/);
    await session.waitForText("held answer", TIMEOUT);
    expect(gateway.requestCount()).toBe(1);
    expect(requestSpeed(gateway.requests[0]!.body)).not.toBe("fast");
  },
  TEST_TIMEOUT,
);

// A switch's SessionEnd hooks run in the background (RULES H3): /new returns at once, so the person can type while a
// SessionEnd hook waits, and the hook finishes when its gate file appears.
test.skipIf(!tmuxAvailable())(
  "/new with a SessionEnd hook that waits: typing stays live right after /new, and the hook's marker appears after the gate file",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "session-end-gate-open");
    const marker = join(fixture.workspace, "session-end-marker");
    writeProjectHooks(
      fixture,
      eventHooks("SessionEnd", "end-waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done; echo ended > '${marker}'`),
    );
    await trust(fixture, "end-waiter");
    const { session } = await launch(fixture, [fakeGatewayFinalText("first answer")]);
    await session.waitForText("full access ·", TIMEOUT);
    // SessionEnd covers a session that had a turn in this process, so the test sends one first.
    await session.sendText("first turn");
    await session.waitForText("first answer", TIMEOUT);

    await session.sendText("/new");
    await session.sendLiteralText("typed right after new");
    await session.waitForText("typed right after new", 3_000);
    expect(existsSync(marker)).toBe(false);

    writeFileSync(gate, "");
    await untilChange(fixture.workspace, () => existsSync(marker));
  },
  TEST_TIMEOUT,
);

// SessionEnd reports the mode the session works in when it ends, not the one it started in.
test.skipIf(!tmuxAvailable())(
  "SessionEnd after a Shift+Tab switch reports the mode the session ends in",
  async () => {
    const fixture = makeFixture();
    const payload = join(fixture.workspace, "session-end.json");
    // The hook keeps its input under a temporary name and renames it, so the file is whole once it exists.
    writeProjectHooks(fixture, eventHooks("SessionEnd", "end-mode", `cat > '${payload}.part' && mv '${payload}.part' '${payload}'`));
    await trust(fixture, "end-mode");
    const { session } = await launch(fixture, [fakeGatewayFinalText("first answer")]);
    await session.waitForText("full access ·", TIMEOUT);
    // SessionEnd covers a session that had a turn in this process, so the test sends one first.
    await session.sendText("first turn");
    await session.waitForText("first answer", TIMEOUT);

    await session.sendKeys("BTab");
    await session.waitForText("ask ·", 10_000);
    await session.sendText("/new");
    await untilChange(fixture.workspace, () => existsSync(payload));
    const sent = JSON.parse(readFileSync(payload, "utf8")) as { hook_event_name: string; permission_mode: string };
    expect(`${sent.hook_event_name} ${sent.permission_mode}`).toBe("SessionEnd ask");
  },
  TEST_TIMEOUT,
);

// How long fx may take to end the processes of a SessionEnd hook that was still running when fx quit.
const SESSION_END_GONE_MS = 10_000;

test.skipIf(!tmuxAvailable())(
  "/quit ends a SessionEnd hook that is still running in the background: its processes are gone when fx exits",
  async () => {
    const fixture = makeFixture();
    const pidFile = join(fixture.workspace, "session-end-exit.pid");
    const fifo = join(fixture.workspace, "session-end-exit.fifo");
    makeFifo(fifo);
    writeProjectHooks(
      fixture,
      eventHooks("SessionEnd", "end-sleepy", `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`),
    );
    await trust(fixture, "end-sleepy");
    const { session } = await launch(fixture, [fakeGatewayFinalText("first answer")]);
    await session.waitForText("full access ·", TIMEOUT);
    // SessionEnd covers a session that had a turn in this process, so the test sends one first.
    await session.sendText("first turn");
    await session.waitForText("first answer", TIMEOUT);

    // The reader must be open before the hook opens the FIFO's write end.
    const hookGone = untilWritersGone(fifo);
    await session.sendText("/new");
    await untilChange(fixture.workspace, () => pidWritten(pidFile));
    const pid = Number(readFileSync(pidFile, "utf8").trim());
    try {
      expect(processGroupAlive(pid)).toBe(true);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      // Each process the hook started holds the FIFO open, so end of file means all have exited.
      let timer: ReturnType<typeof setTimeout> | undefined;
      const bounded = new Promise<boolean>((resolve) => {
        timer = setTimeout(() => resolve(false), SESSION_END_GONE_MS);
      });
      const gone = await Promise.race([hookGone, bounded]);
      clearTimeout(timer);
      expect(gone).toBe(true);
    } finally {
      if (processGroupAlive(pid)) process.kill(-pid, "SIGKILL");
    }
  },
  TEST_TIMEOUT,
);

function launchExitPty(fixture: Fixture, gateway: ReturnType<typeof startFakeGateway>) {
  const { root, workspace } = fixture;
  return PtySession.launch({
    bin: FX_BIN, dir: root, cwd: workspace,
    env: Object.fromEntries(Object.entries(fxEnv(fixture, gateway, {
      TERM: "xterm-256color", TMPDIR: root, PATH: "/usr/bin:/bin", FX_TEST_SKIP_ONBOARDING: "1",
    })).filter((entry): entry is [string, string] => entry[1] !== undefined)),
  });
}

test("a slow exit never writes a temporary message to the terminal", async () => {
  const fixture = makeFixture();
  const started = join(fixture.root, "hook-started");
  writeProjectHooks(fixture, eventHooks("SessionEnd", "end-slow", `echo started > ${shellQuote(started)}; exec sleep 30`));
  await trust(fixture, "end-slow");
  const gateway = startFakeGateway([fakeGatewayFinalText("READY_TO_CLOSE")], { models: () => catalog });
  try {
    const session = await launchExitPty(fixture, gateway);
    try {
      expect(await session.waitForOutput(out => out.includes("Run /help"), TIMEOUT)).toBe(true);
      session.write("First turn\r");
      expect(await session.waitForOutput(out => out.includes("READY_TO_CLOSE"), TIMEOUT)).toBe(true);
      session.write("/quit\r");
      expect(await session.waitForExit(TIMEOUT)).toEqual({ code: 0, signal: null });
      expect(existsSync(started)).toBe(true);
      // Scrollback alone misses a message erased before the resume command.
      expect(session.output()).not.toContain("Stopping fx");
      expect(count(session.output(), RESUME_LABEL)).toBe(1);
      expect(session.stderr()).toBe("");
    } finally {
      await session.dispose();
    }
  } finally {
    gateway.stop();
  }
}, TEST_TIMEOUT);

test("/trace shows where the previous session close spent its time without debug logging", async () => {
  const fixture = makeFixture();
  const gateway = startFakeGateway([fakeGatewayFinalText("READY_TO_CLOSE")], { models: () => catalog });
  try {
    const first = await launchExitPty(fixture, gateway);
    try {
      expect(await first.waitForOutput(out => out.includes("Run /help"), TIMEOUT)).toBe(true);
      first.write("First turn\r");
      expect(await first.waitForOutput(out => out.includes("READY_TO_CLOSE"), TIMEOUT)).toBe(true);
      first.write("/quit\r");
      expect(await first.waitForExit(TIMEOUT)).toEqual({ code: 0, signal: null });
      expect(first.stderr()).toBe("");
    } finally {
      await first.dispose();
    }
    const second = await launchExitPty(fixture, gateway);
    try {
      expect(await second.waitForOutput(out => out.includes("Run /help"), TIMEOUT)).toBe(true);
      second.write("/trace\r");
      const report = await waitForNewTraceReport(fixture.root);
      second.write("/quit\r");
      expect(await second.waitForExit(TIMEOUT)).toEqual({ code: 0, signal: null });
      expect(second.stderr()).toBe("");
      type Step = { name: string; step_ms: number };
      const stages = report.one("last_shutdown").stages as (Step & { steps?: Step[] })[];
      const close = stages.find(stage => stage.name === "session_close")!;
      expect(close.steps?.map(step => step.name)).toEqual(expect.arrayContaining([
        "draft_flush", "session_end_hooks", "monitor_flush", "subagent_host_close",
        "log_write", "log_sync", "index_lock", "index_write", "worker_cleanup",
      ]));
      expect(close.steps!.reduce((total, step) => total + step.step_ms, 0)).toBe(close.step_ms);
      expect(stages.at(-1)?.name).toBe("save_and_stop");
    } finally {
      await second.dispose();
    }
  } finally {
    gateway.stop();
  }
}, TEST_TIMEOUT);

// The trace lines, from the start, that name each exit step.
function exitTraceLines(tracePath: string): string[] {
  return readFileSync(tracePath, "utf8").split("\n").filter((line) => line.includes("[shutdown]") || line.includes("[hooks]"));
}

test.skipIf(!tmuxAvailable())(
  "/quit with a SessionEnd hook that waits: the trace names the session close step before the hook ends, and the steps after the last stage",
  async () => {
    const fixture = makeFixture();
    const pidFile = join(fixture.workspace, "session-end-quit.pid");
    const gateFile = join(fixture.workspace, "session-end-quit.gate");
    const tracePath = join(fixture.root, "exit-trace.log");
    writeProjectHooks(
      fixture,
      eventHooks("SessionEnd", "end-holder", `echo $$ > '${pidFile}'; while [ ! -f '${gateFile}' ]; do sleep 0.02; done`),
    );
    await trust(fixture, "end-holder");
    shell = await launchGateway(
      fixture,
      startFakeGateway([fakeGatewayFinalText("first answer")], { models: () => catalog }),
      { FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "shutdown,hooks" },
    );
    const { session } = shell;
    await session.waitForText("full access ·", TIMEOUT);
    // SessionEnd covers a session that had a turn in this process, so the test sends one first.
    await session.sendText("first turn");
    await session.waitForReplyAndTurnEnd("first answer", TIMEOUT);

    await session.sendText("/quit");
    try {
      // Wait while the hook is still held so the trace proves `session_close`
      // starts before the hook finishes, then release the gate well before
      // closer's exit cut so the normal exit stages run to `exit_ready`.
      expect(await waitForCondition(
        () => existsSync(pidFile) && existsSync(tracePath) && exitTraceLines(tracePath).some((line) => line.includes("stage_begin name=session_close")),
        TIMEOUT,
        10,
      )).toBe(true);
      expect(exitTraceLines(tracePath).some((line) => line.includes("stage name=session_close "))).toBe(false);
      writeFileSync(gateFile, "go\n");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      const lines = exitTraceLines(tracePath);
      const stepBegins = lines.filter((line) => line.includes("stage_begin name="));
      expect(stepBegins[0]).toContain("stage_begin name=exit_records_clear");
      expect(stepBegins[1]).toContain("stage_begin name=terminal_release");
      // The release has one begin. Each step's end is named by the next step's begin: no step has a mark of its own.
      expect(stepBegins.filter((line) => line.includes("stage_begin name=terminal_release"))).toHaveLength(1);
      const released = lines.findIndex((line) => line.includes("stage name=terminal_release "));
      expect(released).toBeGreaterThan(lines.indexOf(stepBegins[1]!));
      const begin = lines.findIndex((line) => line.includes("stage_begin name=session_close"));
      const hookEnd = lines.findIndex((line) => line.includes("[hooks]") && line.includes("end-holder"));
      const closed = lines.findIndex((line) => line.includes("stage name=session_close "));
      expect(begin).toBeGreaterThanOrEqual(0);
      expect(hookEnd).toBeGreaterThan(begin);
      expect(closed).toBeGreaterThan(hookEnd);
      // The exit's own save and stop ends whatever still runs, then the report is written and its write named.
      const saveAndStop = lines.findIndex((line) => line.includes("stage_begin name=save_and_stop"));
      expect(saveAndStop).toBeGreaterThan(closed);
      const reportBegin = lines.findIndex((line) => line.includes("stage_begin name=shutdown_report_write"));
      expect(lines.findIndex((line) => line.includes("stage name=save_and_stop "))).toBeGreaterThan(saveAndStop);
      expect(lines.findIndex((line) => line.includes("stage name=save_and_stop "))).toBeLessThan(reportBegin);
      expect(lines.findIndex((line) => line.includes("stage name=shutdown_report_write "))).toBeGreaterThan(reportBegin);
      expect(lines.at(-1)).toContain("exit_ready");
    } finally {
      if (!existsSync(gateFile)) writeFileSync(gateFile, "cleanup\n");
      if (existsSync(pidFile)) {
        const pid = Number(readFileSync(pidFile, "utf8").trim());
        if (pid > 0 && processGroupAlive(pid)) process.kill(-pid, "SIGKILL");
      }
    }
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "/quit with a hanging SessionEnd hook: the hook times out before the exit cut and the trace finishes cleanly",
  async () => {
    const fixture = makeFixture();
    const pidFile = join(fixture.workspace, "session-end-hung.pid");
    const tracePath = join(fixture.root, "exit-hung-trace.log");
    writeProjectHooks(fixture, eventHooks("SessionEnd", "end-hung", `echo $$ > '${pidFile}'; exec sleep 30`));
    await trust(fixture, "end-hung");
    shell = await launchGateway(
      fixture,
      startFakeGateway([fakeGatewayFinalText("first answer")], { models: () => catalog }),
      { FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "shutdown,hooks" },
    );
    const { session } = shell;
    await session.waitForText("full access ·", TIMEOUT);
    // SessionEnd covers a session that had a turn in this process, so the test sends one first.
    await session.sendText("first turn");
    await session.waitForReplyAndTurnEnd("first answer", TIMEOUT);

    await session.sendText("/quit");
    try {
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      const lines = exitTraceLines(tracePath);
      const begin = lines.findIndex((line) => line.includes("stage_begin name=session_close"));
      const hookEnd = lines.findIndex(
        (line) => line.includes("[hooks]") && line.includes("end-hung") && line.includes("failed (timed_out)"),
      );
      const closed = lines.findIndex((line) => line.includes("stage name=session_close "));
      expect(begin).toBeGreaterThanOrEqual(0);
      expect(hookEnd).toBeGreaterThan(begin);
      expect(closed).toBeGreaterThan(hookEnd);
      const saveAndStop = lines.findIndex((line) => line.includes("stage_begin name=save_and_stop"));
      expect(saveAndStop).toBeGreaterThan(closed);
      const reportBegin = lines.findIndex((line) => line.includes("stage_begin name=shutdown_report_write"));
      expect(lines.findIndex((line) => line.includes("stage name=save_and_stop "))).toBeGreaterThan(saveAndStop);
      expect(lines.findIndex((line) => line.includes("stage name=save_and_stop "))).toBeLessThan(reportBegin);
      expect(lines.findIndex((line) => line.includes("stage name=shutdown_report_write "))).toBeGreaterThan(reportBegin);
      expect(lines.at(-1)).toContain("exit_ready");
      expect(lines.at(-1)).not.toContain("cause=cut");
      const pid = Number(readFileSync(pidFile, "utf8").trim());
      expect(pid).toBeGreaterThan(0);
      expect(processGroupAlive(pid)).toBe(false);
    } finally {
      if (existsSync(pidFile)) {
        const pid = Number(readFileSync(pidFile, "utf8").trim());
        if (pid > 0 && processGroupAlive(pid)) process.kill(-pid, "SIGKILL");
      }
    }
  },
  TEST_TIMEOUT,
);

// How long fx may take to exit after the Ctrl+C that ends it, whatever still runs: a SessionEnd hook, a subagent's
// command that ignores SIGTERM, and a model request that never answers.
const EXIT_BUDGET_MS = 2_000;
// How long fx may take to exit after one more Ctrl+C during that exit.
const FORCED_EXIT_BUDGET_MS = 500;
// The test's own share of each measured time: the tmux client that sends the key, the pane's delivery of the byte,
// the 10 ms poll of fx's pid, and the shell's reap of fx. Measured locally, the time from the key to fx's end is 15 to
// 30 ms more than the exit's own `total_ms` in the trace; the margin allows about ten times that for a loaded runner.
// A larger margin would hide what it checks: an exit that waits for a SessionEnd hook's full 1.5 s.
const TMUX_MARGIN_MS = 250;
// How long the pane's shell may take to show its prompt again once fx has ended.
const PROMPT_BACK_MS = 5_000;
const SHELL_PROMPT = "pr7-shell$ ";

// Whether the pane's shell waits at its prompt: the prompt is the last line that holds text.
function atShellPrompt(pane: string): boolean {
  return pane.split("\n").filter((line) => line.trim() !== "").at(-1)?.trim() === SHELL_PROMPT.trim();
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
  hookPidFile: string;
  hookFifo: string;
  stuckPidFile: string;
  stuckFifo: string;
  hookGone: Promise<boolean>;
  stuckGone: Promise<boolean>;
  held: Array<ReturnType<typeof heldFakeGatewayFinalText>>;
};

// fx runs in a shell on the pane, so the shell's prompt and the terminal's mode show after fx exits. A SessionEnd
// hook that sleeps is trusted, a first turn finishes so SessionEnd covers the session, and a second turn starts a
// subagent whose command ignores SIGTERM and runs on after its short yield. The subagent's next request and main's
// next request never answer. The first Ctrl+C has cancelled the turn; the exit's Ctrl+C is the test's to press.
async function startStuckExit(): Promise<StuckExit> {
  const fixture = makeFixture();
  const tracePath = join(fixture.root, "exit-trace.log");
  const stderrPath = join(fixture.root, "fx-stderr.log");
  const hookPidFile = join(fixture.workspace, "session-end-stuck.pid");
  const hookFifo = join(fixture.workspace, "session-end-stuck.fifo");
  const hookOnce = join(fixture.workspace, "session-end-stuck.once");
  const stuckPidFile = join(fixture.workspace, "stuck-command.pid");
  const stuckFifo = join(fixture.workspace, "stuck-command.fifo");
  makeFifo(hookFifo);
  makeFifo(stuckFifo);
  // The hook holds the pipe only on its first run, so a later exit never waits on a pipe nobody reads.
  writeProjectHooks(
    fixture,
    eventHooks(
      "SessionEnd",
      "end-stuck",
      `if [ -e '${hookOnce}' ]; then exit 0; fi; : > '${hookOnce}'; exec 3> '${hookFifo}'; echo $$ > '${hookPidFile}'; exec sleep 30`,
    ),
  );
  await trust(fixture, "end-stuck");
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
    session, fixture, tracePath, stderrPath, fxPid, hookPidFile, hookFifo, stuckPidFile, stuckFifo,
    hookGone: untilWritersGone(hookFifo), stuckGone, held,
  };
}

// Ends what a stuck-exit test left: fx, the hook's processes, the stuck command, the open pipe readers, and the held
// replies.
function cleanStuckExit(run: StuckExit | undefined): void {
  if (!run) return;
  if (processAlive(run.fxPid)) process.kill(run.fxPid, "SIGKILL");
  for (const pidFile of [run.hookPidFile, run.stuckPidFile]) {
    if (!pidWritten(pidFile)) continue;
    const pid = Number(readFileSync(pidFile, "utf8").trim());
    if (processGroupAlive(pid)) process.kill(-pid, "SIGKILL");
    else if (processAlive(pid)) process.kill(pid, "SIGKILL");
  }
  endFifoReader(run.hookFifo);
  endFifoReader(run.stuckFifo);
  for (const reply of run.held) reply.dispose();
}

test.skipIf(!tmuxAvailable())(
  "Ctrl+C twice with a SessionEnd hook, a subagent's command that ignores SIGTERM, and a request that never answers: fx exits within its budget, leaves nothing running, and the session resumes",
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

      // SessionEnd ran, and every process of the hook and of the stuck command is gone.
      expect(pidWritten(run.hookPidFile)).toBe(true);
      expect(await hookStoppedWithin(run.hookGone, SESSION_END_GONE_MS)).toBe(true);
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

// fx at an interactive shell's prompt with one turn saved, so its exit prints a resume line. With `slow`, a
// SessionEnd hook sleeps, so the exit runs until its handover.
async function startExitShell(slow: boolean, extraEnv: Record<string, string> = {}): Promise<ExitShell> {
  const fixture = makeFixture();
  const tracePath = join(fixture.root, "exit-trace.log");
  const stderrPath = join(fixture.root, "fx-stderr.log");
  if (slow) {
    writeProjectHooks(fixture, eventHooks("SessionEnd", "end-slow", "exec sleep 30"));
    await trust(fixture, "end-slow");
  }
  const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("first answer"), { models: () => catalog });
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
      await waitForSessionClose(run);
      if (cut === "SIGTERM") process.kill(run.fxPid, "SIGTERM");
      else run.session.sendKeysImmediate(["C-c"]);
      const exited = await exitedAt(run.fxPid, TIMEOUT);
      expect(exited).not.toBeNull();
      const scrollback = await scrollbackAfterExit(run, `after ${cut}`);
      // The shell runs the status echo after a SIGTERM; after its own Ctrl+C it may drop the rest of the line. On a
      // machine slow enough the cut at the deadline comes first, and fx ends with status 0.
      if (cut === "SIGTERM") {
        const status = scrollback.match(/^PR8_STATUS=(\d+)$/m)?.[1];
        if (status === "0") expect(readFileSync(run.tracePath, "utf8")).toContain("exit_cut reason=deadline");
        else expect(status).toBe("143");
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
  "a third Ctrl+C during that exit ends fx at once, leaves the terminal in cooked mode, and ends the hook",
  async () => {
    let run: StuckExit | undefined;
    try {
      run = await startStuckExit();
      const { session, tracePath, fxPid } = run;
      const exitPressed = Date.now();
      session.sendKeysImmediate(["C-c"]);
      const hookStep = await waitForCondition(
        () => traced(tracePath, "stage_begin name=session_close") || pidWritten(run!.hookPidFile),
        TIMEOUT,
        10,
      );
      expect(hookStep).toBe(true);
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

      // A hook that started is gone; one that never started left nothing.
      if (pidWritten(run.hookPidFile)) expect(await hookStoppedWithin(run.hookGone, SESSION_END_GONE_MS)).toBe(true);
      else console.log("[pr7] the SessionEnd hook never started");
    } finally {
      cleanStuckExit(run);
    }
  },
  TEST_TIMEOUT,
);

type PlainExitShell = {
  session: TmuxSession;
  fixture: Fixture;
  gateway: ReturnType<typeof startFakeGateway>;
  tracePath: string;
  stderrPath: string;
  statusPath: string;
  ttyPath: string;
  fxPid: number;
};

// Launches fx inside a thin shell wrapper that captures stty flags and the exit status atomically right after fx ends,
// without enabling experimental hooks so the check runs identically on dev and stable builds.
async function startPlainExitShell(
  reply: string,
  extraEnv: Record<string, string>,
): Promise<PlainExitShell> {
  const home = createIsolatedTestHome();
  let root: string | undefined;
  let fixture: Fixture;
  try {
    mkdirSync(join(home, ".fx"), { recursive: true });
    root = realpathSync(makeSkillFixtureRoot());
    const workspace = join(root, "workspace");
    mkdirSync(workspace, { recursive: true });
    fixture = { home, workspace: realpathSync(workspace), root };
    fixtures.push(fixture);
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
  const tracePath = join(fixture.root, "watchdog-trace.log");
  const stderrPath = join(fixture.root, "watchdog-stderr.log");
  const statusPath = join(fixture.root, "watchdog-status.txt");
  const ttyPath = join(fixture.root, "watchdog-tty.txt");
  const wrapperPath = join(fixture.root, "run-fx.sh");
  const ttyTmp = `${ttyPath}.tmp`;
  const statusTmp = `${statusPath}.tmp`;
  writeFileSync(
    wrapperPath,
    [
      "#!/bin/sh",
      `${shellQuote(FX_BIN)} 2>${shellQuote(stderrPath)}`,
      "status=$?",
      `stty -a > ${shellQuote(ttyTmp)}`,
      `mv ${shellQuote(ttyTmp)} ${shellQuote(ttyPath)}`,
      `printf '%s\\n' "$status" > ${shellQuote(statusTmp)}`,
      `mv ${shellQuote(statusTmp)} ${shellQuote(statusPath)}`,
      'exit "$status"',
      "",
    ].join("\n"),
  );
  const gateway = startDynamicFakeGateway(
    (body) => fakeGatewayFinalText(body.includes("CONFIRM_RESUME") ? "RESUMED_OK" : reply),
    { models: () => catalog },
  );
  const session = await TmuxSession.create({
    cmd: `/bin/sh ${shellQuote(wrapperPath)}`,
    cwd: fixture.workspace,
    isolated: true,
    remainOnExit: true,
    width: 120,
    height: 40,
    env: fxEnv(fixture, gateway, {
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: "shutdown,app",
      ...extraEnv,
    }),
  });
  shell = { session, gateway, fixture };
  await session.waitForComposer(TIMEOUT);
  const fxPid = onlyChild(session.processPid());
  if (fxPid === null) throw new Error("fx is not running under the pane wrapper");
  await session.sendText("first turn");
  await session.waitForReplyAndTurnEnd(reply, TIMEOUT);
  return { session, fixture, gateway, tracePath, stderrPath, statusPath, ttyPath, fxPid };
}

function expectCookedTty(tty: string, ctx: string): void {
  const flags = tty
    .split(/[\s;]+/)
    .filter((tok) => tok === "icanon" || tok === "-icanon" || tok === "echo" || tok === "-echo")
    .sort();
  expect(flags, ctx).toEqual(["echo", "icanon"]);
}

function releaseAndStop(fxPid: number | undefined, releasePaths: string[]): void {
  for (const path of releasePaths) {
    try {
      writeFileSync(path, "");
    } catch {}
  }
  if (fxPid !== undefined && processAlive(fxPid)) {
    try {
      process.kill(fxPid, "SIGKILL");
    } catch {}
  }
}

for (const firstSignal of ["SIGTERM", "SIGINT"] as const) {
  test.skipIf(!tmuxAvailable())(
    `a second SIGINT force-exits a wedged close started by ${firstSignal}`,
    async () => {
      const scratch = realpathSync(makeSkillFixtureRoot());
      const closerHeld = join(scratch, "closer.held");
      const closerRelease = join(scratch, "closer.release");
      let run: PlainExitShell | undefined;
      try {
        run = await startPlainExitShell("WEDGED_CLOSE_REPLY", {
          FX_TEST_CLOSER_FINISH_HELD: closerHeld,
          FX_TEST_CLOSER_FINISH_RELEASE: closerRelease,
        });
        const ctx = `firstSignal=${firstSignal} trace=${run.tracePath}`;
        process.kill(run.fxPid, firstSignal);
        expect(await waitForCondition(() => existsSync(closerHeld), TIMEOUT, 10), `closer held marker missing (${ctx})`).toBe(true);

        if (firstSignal === "SIGTERM") {
          // First SIGINT after SIGTERM arms the second-SIGINT escape hatch without immediately cutting the close.
          process.kill(run.fxPid, "SIGINT");
          await Bun.sleep(300);
          expect(processAlive(run.fxPid), `fx exited on the first SIGINT after SIGTERM (${ctx})`).toBe(true);
        }

        const secondIntAt = Date.now();
        process.kill(run.fxPid, "SIGINT");
        const exited = await exitedAt(run.fxPid, 3_000);
        expect(exited, `fx stayed alive past 3 s after the second SIGINT (${ctx})`).not.toBeNull();
        expect(exited! - secondIntAt, ctx).toBeLessThan(3_000);

        expect(
          await waitForCondition(() => existsSync(run!.statusPath) && existsSync(run!.ttyPath), 5_000, 10),
          `wrapper status/tty files missing (${ctx})`,
        ).toBe(true);
        expect(Number(readFileSync(run.statusPath, "utf8").trim()), ctx).toBe(130);
        expectCookedTty(readFileSync(run.ttyPath, "utf8"), ctx);
        expect(readFileSync(run.stderrPath, "utf8"), ctx).not.toMatch(/panic|Segmentation fault|reached unreachable/);
      } finally {
        releaseAndStop(run?.fxPid, [closerRelease]);
        rmSync(scratch, { recursive: true, force: true });
      }
    },
    TEST_TIMEOUT,
  );
}

test.skipIf(!tmuxAvailable())(
  "/statusline waits for a ConfigChange hook: the working line shows, typing still works, and the item changes when the hook allows",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "statusline-gate-open");
    writeProjectHooks(fixture, configChangeHooks("statusline-waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "statusline-waiter");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("/statusline session");
    await session.waitForText("Checking hooks for the setting change", 5_000);
    await session.sendLiteralText("typed while the statusline check runs");
    await session.waitForText("typed while the statusline check runs", 3_000);
    expect(await session.capturePane()).not.toContain("statusline: session:");

    // The hook allows the change once its gate file exists, and the status line then says the item's new value.
    writeFileSync(gate, "");
    await session.waitForText("statusline: session:", 10_000);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "/new while a subagent's prompts wait for a ConfigChange hook says in the new session how many were not sent",
  async () => {
    // The subagent's prompts never reached its worker, so the switch counts them in the new session's notice
    // (RULES.md D9; `tests/tla/submit_gate/SubmitGate.tla` NoSilentDrop).
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "switch-gate-open");
    const tracePath = join(fixture.root, "switch-trace.log");
    writeProjectHooks(fixture, configChangeHooks("switch-waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "switch-waiter");
    const typed = "Delegate the alpha task.";
    const gateway = startDynamicFakeGateway(
      (body) => {
        if (isAppChildRequest(body, [typed])) return fakeGatewayFinalText("ALPHA_DONE");
        if (isReportTurn(body)) return fakeGatewayFinalText("MAIN_DONE");
        if (body.includes("tui-alpha")) return fakeGatewayFinalText("MAIN_SENT");
        return fakeGatewayToolCall("tui-alpha", "subagent", {
          request: { action: "message", agent: "alpha", message: "Run the alpha task." },
        });
      },
      { models: () => catalog },
    );
    const { session } = await launchGateway(fixture, gateway, { FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "host,input" });
    const trace = () => readFileSync(tracePath, "utf8");
    try {
      await session.sendText(typed);
      await session.waitForText("MAIN_DONE", TEST_TIMEOUT);
      await session.waitForComposer(TIMEOUT);

      await session.sendText("/statusline session");
      await session.waitForText("Checking hooks for the setting change", 5_000);
      // The agent list shows the next row's agent on Down, and Enter keeps it.
      await session.sendKeys("C-x");
      await session.waitForText("alpha", 10_000);
      await session.sendKeys("Down");
      expect(await waitForCondition(() => /event=agent_switched agent=\S+ from=main/.test(trace()), 10_000)).toBe(true);
      await session.sendKeys("Enter");
      await session.sendText("first on alpha");
      expect(await waitForCondition(() => trace().includes("event=pending_prompt_awaiting_hook_check"), 10_000)).toBe(true);
      await session.sendText("second on alpha");
      expect(await waitForCondition(() => trace().includes("event=prompt_held_for_pending"), 10_000)).toBe(true);

      await session.sendKeys("C-x");
      await session.waitForText("alpha", 10_000);
      await session.sendKeys("Up");
      expect(await waitForCondition(() => /event=agent_switched agent=main from=/.test(trace()), 10_000)).toBe(true);
      await session.sendKeys("Enter");
      await session.sendText("/new");
      expect(await waitForCondition(() => trace().includes("event=switch_stopped_subagents"), 10_000)).toBe(true);
      await session.waitForText("Your last 2 prompts had not started, so they were not sent.", 10_000);
      expect(gateway.requests.some((request) => request.body.includes("first on alpha"))).toBe(false);
    } finally {
      writeFileSync(gate, "");
    }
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
        PreToolUse: [
          {
            matcher: "shell",
            hooks: [
              {
                type: "command",
                id: "child-guard",
                command: `touch '${hookRan}'; echo 'no shell in tui children' >&2; exit 2`,
              },
            ],
          },
        ],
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
  "a subagent's hook in the TUI names the chat in FX_SESSION_ID and the subagent in FX_AGENT, as main's names the chat",
  async () => {
    const fixture = makeFixture();
    const report = join(fixture.workspace, "tui-hook-ids");
    // Each shell call's hook adds `S=<FX_SESSION_ID> A=<FX_AGENT> P=<FX_PARENT_SESSION_ID>`.
    writeProjectHooks(fixture, {
      hooks: {
        PreToolUse: [
          {
            matcher: "shell",
            hooks: [
              {
                type: "command",
                id: "ids",
                command: `printf 'S=%s A=%s P=%s\\n' "\${FX_SESSION_ID-unset}" "\${FX_AGENT-unset}" "\${FX_PARENT_SESSION_ID-unset}" >> '${report}'`,
              },
            ],
          },
        ],
      },
    });
    await trust(fixture, "ids");
    enableChildCooperation(fixture);
    const typed = "Run a command, then delegate one in the TUI.";
    const run = await launchGateway(
      fixture,
      startDynamicFakeGateway(
        (body) => {
          if (isAppChildRequest(body, [typed])) {
            if (body.includes("tui-child-ids")) return fakeGatewayFinalText("TUI_CHILD_IDS_DONE");
            return fakeShellRun("tui-child-ids", "true");
          }
          if (isReportTurn(body)) return fakeGatewayFinalText("TUI_PARENT_IDS_DONE");
          if (body.includes("tui-delegate-ids")) return fakeGatewayFinalText("TUI_PARENT_IDS_SENT");
          if (body.includes("tui-main-ids")) {
            return fakeGatewayToolCall("tui-delegate-ids", "subagent", {
              request: { action: "message", agent: "marker", message: "Run one command." },
            });
          }
          return fakeShellRun("tui-main-ids", "true");
        },
        { models: () => catalog },
      ),
      // The outer fx's values: its chat stays as FX_PARENT_SESSION_ID, and its names reach no hook.
      { FX_SESSION_ID: "outer-chat-03", FX_AGENT: "outer-agent" },
    );
    await run.session.sendText(typed);
    await run.session.waitForText("TUI_PARENT_IDS_DONE", TEST_TIMEOUT);
    await run.session.waitForComposer(TIMEOUT);

    const lines = readFileSync(report, "utf8").trim().split("\n");
    expect(lines).toHaveLength(2);
    const main = lines.find((line) => line.includes(" A=unset "));
    const child = lines.find((line) => line.includes(" A=marker "));
    expect({ main: main !== undefined, child: child !== undefined }).toEqual({ main: true, child: true });
    const chat = /^S=(\S+) /.exec(main!)?.[1] ?? "";
    expect(chat.length).toBeGreaterThan(0);
    expect(chat).not.toBe("unset");
    expect(main).toBe(`S=${chat} A=unset P=outer-chat-03`);
    expect(child).toBe(`S=${chat} A=marker P=outer-chat-03`);
  },
  TEST_TIMEOUT * 2,
);

// Three seed turns of about 17 KB each: the newest stays in the kept suffix, so the older ones are what /compact
// summarizes. The compaction activity test's failure seed uses the same shape.
const COMPACT_SEED_TURNS = 3;
const COMPACT_SEED_LINES = 400;
const COMPACT_SEED_LINE = "history alpha beta gamma delta sample line\n";
const compactSeedReply = (turn: number) => `COMPACT_SEED_${turn}\n${nonRepeatingText(COMPACT_SEED_LINE.length * COMPACT_SEED_LINES, turn * 1000, COMPACT_SEED_LINE)}SEED_DONE_${turn}`;
const COMPACT_SUMMARY = "Facts:\nF1: COMPACT_HANDOFF_5a1f: preserve COMPACT_SEED_1 and SEED_DONE_3; follow the latest user request.";
// How long fx may take to write the hook marks once /compact has finished. A missing mark fails here, not at the test timeout.
const COMPACT_HOOK_MARKS_MS = 10_000;

test.skipIf(!tmuxAvailable())(
  "/compact right after a resume runs the PreCompact and PostCompact hooks before any prompt",
  async () => {
    const fixture = makeFixture();
    const sessionId = await seedCompactSession(fixture);

    // Both hooks are trusted and in place before fx starts, and no prompt is sent in the resumed process.
    const marks = join(fixture.workspace, "compact-hook-marks.log");
    writeProjectHooks(fixture, {
      hooks: {
        PreCompact: [{ hooks: [{ type: "command", id: "pre-mark", command: `echo pre >> '${marks}'` }] }],
        PostCompact: [{ hooks: [{ type: "command", id: "post-mark", command: `echo post >> '${marks}'` }] }],
      },
    });
    await trust(fixture, "pre-mark");
    await trust(fixture, "post-mark");
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      const summary = request.toolChoice?.type === "none" && request.tools?.length === 0;
      return fakeGatewayFinalText(summary ? COMPACT_SUMMARY : "UNEXPECTED_TURN");
    }, { models: () => catalog });
    const { session } = await launchGateway(fixture, gateway, {}, sessionId);
    await session.waitForStableComposer(20_000);
    await session.sendText("/compact");
    await session.waitForText(/Context compacted \(/, TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    const markLines = () => (existsSync(marks) ? readFileSync(marks, "utf8").split("\n").filter(Boolean) : []);
    await untilChange(fixture.workspace, () => markLines().length >= 2, COMPACT_HOOK_MARKS_MS);
    expect(markLines()).toEqual(["pre", "post"]);
  },
  TEST_TIMEOUT,
);

const COMPACT_STOPPED = "Compaction stopped: hook pre-f changed since you trusted this folder. Run /trust or fx hook trust to review it.";

test.skipIf(!tmuxAvailable())(
  "/compact with a PreCompact hook whose file changed since trust says fx stopped the compaction",
  async () => {
    const fixture = makeFixture();
    const sessionId = await seedCompactSession(fixture);

    // The folder is trusted, then the hook file changes. The changed hook does not run, so neither marker appears.
    const marker = join(fixture.workspace, "pre-f-ran.log");
    const preCompact = (command: string) => ({
      hooks: { PreCompact: [{ hooks: [{ type: "command", id: "pre-f", command }] }] },
    });
    writeProjectHooks(fixture, preCompact(`echo ran >> '${marker}'`));
    await trust(fixture, "pre-f");
    writeProjectHooks(fixture, preCompact(`echo changed >> '${marker}'`));

    let summaryRequests = 0;
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      const summary = request.toolChoice?.type === "none" && request.tools?.length === 0;
      if (summary) summaryRequests++;
      return fakeGatewayFinalText(summary ? COMPACT_SUMMARY : "UNEXPECTED_TURN");
    }, { models: () => catalog });
    const { session } = await launchGateway(fixture, gateway, {}, sessionId);
    await session.waitForStableComposer(20_000);
    await session.sendText("/compact");
    await session.waitForPane((pane) => pane.includes(COMPACT_STOPPED), TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    const pane = await session.capturePane();
    expect(pane).toContain(COMPACT_STOPPED);
    expect(pane).not.toContain("A hook blocked this compaction");
    expect(await session.captureFullScrollbackEscapes()).not.toContain("Context compacted (");
    expect(await session.captureFullScrollbackEscapes()).not.toContain("No context to compact.");
    expect(existsSync(marker)).toBe(false);
    expect(summaryRequests).toBe(0);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "/compact stopped by a PreCompact hook shows only the hook's notice",
  async () => {
    const fixture = makeFixture();
    const sessionId = await seedCompactSession(fixture);

    // The trusted hook denies, so the compaction stops before any summary request.
    writeProjectHooks(fixture, {
      hooks: {
        PreCompact: [{ hooks: [{ type: "command", id: "pre-deny", command: "echo 'compact deny' >&2; exit 2" }] }],
      },
    });
    await trust(fixture, "pre-deny");

    let summaryRequests = 0;
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      const summary = request.toolChoice?.type === "none" && request.tools?.length === 0;
      if (summary) summaryRequests++;
      return fakeGatewayFinalText(summary ? COMPACT_SUMMARY : "UNEXPECTED_TURN");
    }, { models: () => catalog });
    const { session } = await launchGateway(fixture, gateway, {}, sessionId);
    await session.waitForStableComposer(20_000);
    await session.sendText("/compact");
    await session.waitForText("A hook blocked this compaction: compact deny", TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    // The history has turns to compact, so "No context to compact." would be false here.
    expect(await session.captureFullScrollback()).not.toContain("No context to compact.");
    expect(summaryRequests).toBe(0);
  },
  TEST_TIMEOUT,
);

// Seeds a saved session with COMPACT_SEED_TURNS older turns, written by separate fx runs. Each turn reads a file first,
// as the compaction activity test's seed does, and has no usage: the resumed fx scales its size estimates by the last
// usage the session saved, and a small usage would hide the seed's size from /compact.
async function seedCompactSession(fixture: Fixture): Promise<string> {
  writeFileSync(join(fixture.workspace, "seed-notes.txt"), "seed notes\n");
  let seedTurn = 1;
  const seedGateway = startDynamicFakeGateway((raw) => raw.includes(`"seed-read-${seedTurn}"`)
    ? fakeGatewaySse([
      { type: "text-delta", id: "answer_1", delta: compactSeedReply(seedTurn) },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ])
    : fakeGatewayToolCall(`seed-read-${seedTurn}`, "read_file", { path: "seed-notes.txt" }), { models: () => catalog });
  let sessionId = "";
  try {
    for (seedTurn = 1; seedTurn <= COMPACT_SEED_TURNS; seedTurn++) {
      const seed = await runFx(["ask", "--json", "--auto", ...(sessionId ? ["--resume", sessionId] : []), `Seed turn ${seedTurn}.`], {
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "tui-hooks-key",
          FX_MODEL: MODEL,
          FX_GATEWAY_BASE_URL: seedGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: seedGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: seedGateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${seedGateway.baseUrl}/coding-agent/v1/models`,
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
        },
        timeoutMs: TIMEOUT,
      });
      expect(seed.code).toBe(0);
      sessionId ||= JSON.parse(seed.stdout).session_id as string;
    }
  } finally {
    seedGateway.stop();
  }
  expect(sessionId).toBeTruthy();
  return sessionId;
}

// How long Escape may take to stop a PreCompact hook of a manual /compact. The hook sleeps 30 seconds, and its timeout is 60.
const COMPACT_HOOK_STOP_MS = 10_000;
const COMPACT_CANCELLED = "Compaction cancelled. Try /compact again when ready.";

test.skipIf(!tmuxAvailable())(
  "Escape stops a hanging PreCompact hook of /compact, and the compaction does not run",
  async () => {
    const fixture = makeFixture();
    const sessionId = await seedCompactSession(fixture);
    const pidFile = join(fixture.workspace, "compact-pre.pid");
    const fifo = join(fixture.workspace, "compact-pre.fifo");
    const postMarks = join(fixture.workspace, "compact-post-marks.log");
    makeFifo(fifo);
    // The hook writes its pid, then sleeps: only Escape ends it before the sleep does.
    writeProjectHooks(fixture, {
      hooks: {
        PreCompact: [{ hooks: [{ type: "command", id: "pre-hang", command: `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`, timeout: 60 }] }],
        PostCompact: [{ hooks: [{ type: "command", id: "post-mark", command: `echo post >> '${postMarks}'` }] }],
      },
    });
    await trust(fixture, "pre-hang");
    await trust(fixture, "post-mark");
    let summaryRequests = 0;
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      const summary = request.toolChoice?.type === "none" && request.tools?.length === 0;
      if (summary) summaryRequests++;
      return fakeGatewayFinalText(summary ? COMPACT_SUMMARY : "UNEXPECTED_TURN");
    }, { models: () => catalog });
    let hookPid: number | undefined;
    try {
      const { session } = await launchGateway(fixture, gateway, {}, sessionId);
      await session.waitForStableComposer(20_000);

      // The reader must be open before the hook opens the FIFO's write end.
      const hookGone = untilWritersGone(fifo);
      await session.sendText("/compact");
      await untilChange(fixture.workspace, () => pidWritten(pidFile));
      hookPid = Number(readFileSync(pidFile, "utf8").trim());
      expect(processGroupAlive(hookPid)).toBe(true);

      await session.sendInterruptEscapePair(10_000);
      // Each process the hook started holds the FIFO open, so end of file means all have exited.
      let timer: ReturnType<typeof setTimeout> | undefined;
      const bounded = new Promise<boolean>((resolve) => {
        timer = setTimeout(() => resolve(false), COMPACT_HOOK_STOP_MS);
      });
      const stopped = await Promise.race([hookGone, bounded]);
      clearTimeout(timer);
      expect(stopped).toBe(true);

      await session.waitForPane((pane) => pane.includes(COMPACT_CANCELLED), TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      expect(await session.captureFullScrollbackEscapes()).not.toContain("Context compacted (");
      expect(summaryRequests).toBe(0);
      expect(existsSync(postMarks)).toBe(false);
    } finally {
      if (hookPid !== undefined && processGroupAlive(hookPid)) process.kill(-hookPid, "SIGKILL");
    }
  },
  TEST_TIMEOUT,
);

// Automatic compaction runs before a turn's next request once its estimate reaches 10% of the usable input: the window
// less the 8,192 tokens kept for output. The turn's first request stays under that line, and the request after a.txt's
// preview is over it (tui-compaction-activity.test.ts measures the same point, FOLDED_AUTO_CONTEXT_WINDOW).
const AUTO_COMPACT_PERCENT = 10;
const autoCatalog = [{ id: MODEL, type: "language", tags: ["tool-use"], context_window: 86_192, max_tokens: 8192 }];

test.skipIf(!tmuxAvailable())(
  "Escape during the PreCompact hook of an automatic compaction cancels the turn, with no block notice",
  async () => {
    const fixture = makeFixture();
    writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({
      experimental: { hooks: true }, auto_compact_percent: AUTO_COMPACT_PERCENT,
    }));
    // One-letter words count as a token each, so a.txt's preview pushes the request after the read past the threshold.
    const letters = "a b c d e f g h i j k l m n o p q r s t";
    writeFileSync(join(fixture.workspace, "a.txt"), `${letters}\n${`${letters}\n`.repeat(999)}`);
    const pidFile = join(fixture.workspace, "auto-pre.pid");
    const fifo = join(fixture.workspace, "auto-pre.fifo");
    const postMarks = join(fixture.workspace, "auto-post-marks.log");
    makeFifo(fifo);
    // The hook writes its pid, then sleeps: only Escape ends it before the sleep does. A block on failure is what
    // would turn a cancelled answer into a refusal.
    writeProjectHooks(fixture, {
      hooks: {
        PreCompact: [{ hooks: [{ type: "command", id: "auto-pre-hang", command: `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`, timeout: 60, on_failure: "block" }] }],
        PostCompact: [{ hooks: [{ type: "command", id: "auto-post-mark", command: `echo post >> '${postMarks}'` }] }],
      },
    });
    await trust(fixture, "auto-pre-hang");
    await trust(fixture, "auto-post-mark");
    let summaryRequests = 0;
    let turnRequests = 0;
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      const summary = (request.toolChoice?.type === "none" && request.tools?.length === 0) ||
        raw.includes("Write the compaction notes") || raw.includes("Your notes on the turns above left some out");
      if (summary) {
        summaryRequests++;
        return fakeGatewayFinalText(COMPACT_SUMMARY);
      }
      turnRequests++;
      if (turnRequests === 1) return fakeGatewayToolCall("auto-read-a", "read_file", { path: "a.txt", line_count: 1000 });
      return fakeGatewayFinalText("UNEXPECTED_TURN");
    }, { models: () => autoCatalog });
    const { session } = await launchGateway(fixture, gateway);
    let hookPid: number | undefined;
    try {
      await session.waitForStableComposer(20_000);
      // The reader must be open before the hook opens the FIFO's write end.
      const hookGone = untilWritersGone(fifo);
      await session.sendText("Read a.txt.");
      await untilChange(fixture.workspace, () => pidWritten(pidFile));
      hookPid = Number(readFileSync(pidFile, "utf8").trim());
      expect(processGroupAlive(hookPid)).toBe(true);
      const requestsAtHook = turnRequests;

      await session.sendInterruptEscapePair(10_000);
      // Each process the hook started holds the FIFO open, so end of file means all have exited.
      let timer: ReturnType<typeof setTimeout> | undefined;
      const bounded = new Promise<boolean>((resolve) => {
        timer = setTimeout(() => resolve(false), COMPACT_HOOK_STOP_MS);
      });
      const stopped = await Promise.race([hookGone, bounded]);
      clearTimeout(timer);
      expect(stopped).toBe(true);

      // The cancel comes before the compaction row starts, so the turn shows as cancelled, not as a compaction.
      await session.waitForPane((pane) => pane.includes("Cancelled") || pane.includes("A hook blocked this compaction"), TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("A hook blocked this compaction");
      expect(scrollback).not.toContain("Context compacted (");
      expect(scrollback).toContain("Cancelled");
      // Esc cancelled the hook; the hook did not fail. \s+ also catches a line that wraps.
      expect(scrollback).not.toMatch(/failed:\s+was\s+cancelled/);
      expect(summaryRequests).toBe(0);
      expect(turnRequests).toBe(requestsAtHook);
      expect(existsSync(postMarks)).toBe(false);

      const dir = sessionDir(fixture.home, onlySessionId(fixture.home));
      const log = join(dir, "log.jsonl");
      const interruptions = () => parseCompleteJsonlLines<{ kind?: string; type?: string; data: { reason?: string; cancellation_origin?: string } }>(readFileSync(log, "utf8"))
        .filter((line) => line.kind === "item" && line.type === "interruption");
      await untilChange(dir, () => interruptions().length === 1);
      expect(interruptions()[0]!.data.reason).toBe("cancelled");
      expect(interruptions()[0]!.data.cancellation_origin).toBe("compaction");
    } finally {
      if (hookPid !== undefined && processGroupAlive(hookPid)) process.kill(-hookPid, "SIGKILL");
    }
  },
  TEST_TIMEOUT,
);

// The hook runs once: its first run waits on the FIFO, and every later run exits at once. It names its files through
// environment variables the test sets on fx, not in its command text: fx digests the files a command names, and a file
// that changes after trust is refused on the next run.
const STEP1_HOOK_CMD = 'if [ ! -f "$REV_ONCE" ]; then touch "$REV_ONCE"; exec 3> "$REV_FIFO"; echo $$ > "$REV_PID"; exec sleep 30; fi';

// The turn resumes a saved session whose reply is over the threshold, so its first request, step 1, compacts. Steering
// sent during that PreCompact hook joins the turn: it is not a cancel of the compaction.
// Seeds a saved session whose reply is over the automatic-compaction threshold, so its next turn compacts at step 1.
async function seedLongReplySession(fixture: Fixture): Promise<string> {
  writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({
    experimental: { hooks: true }, auto_compact_percent: AUTO_COMPACT_PERCENT,
  }));
  const seedLine = "a b c d e f g h i j k l m n o p q r s t\n";
  const seedReply = nonRepeatingText(seedLine.length * 1200, 0, seedLine);
  const seedGateway = startDynamicFakeGateway(() => fakeGatewaySse([
    { type: "text-delta", id: "seed_reply", delta: seedReply },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  ]), { models: () => autoCatalog });
  try {
    const seed = await runFx(["ask", "--json", "--auto", "Seed a long reply."], {
      cwd: fixture.workspace,
      env: {
        HOME: fixture.home,
        AI_GATEWAY_API_KEY: "tui-hooks-key",
        FX_MODEL: MODEL,
        FX_GATEWAY_BASE_URL: seedGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: seedGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: seedGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${seedGateway.baseUrl}/coding-agent/v1/models`,
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
      },
      timeoutMs: TIMEOUT,
    });
    expect(seed.code).toBe(0);
    return JSON.parse(seed.stdout).session_id;
  } finally {
    seedGateway.stop();
  }
}

async function steerDuringStep1PreCompact(extraEnv: Record<string, string>): Promise<void> {
    const fixture = makeFixture();
    const sessionId = await seedLongReplySession(fixture);

    const pidFile = join(fixture.workspace, "auto-pre-steer.pid");
    const fifo = join(fixture.workspace, "auto-pre-steer.fifo");
    const onceFile = join(fixture.workspace, "auto-pre-steer.once");
    makeFifo(fifo);
    writeProjectHooks(fixture, {
      hooks: {
        PreCompact: [{ hooks: [{ type: "command", id: "auto-pre-steer", command: STEP1_HOOK_CMD, timeout: 60, on_failure: "block" }] }],
      },
    });
    await trust(fixture, "auto-pre-steer");
    let steerInTurnRequest = false;
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      const summary = (request.toolChoice?.type === "none" && request.tools?.length === 0) ||
        raw.includes("Write the compaction notes") || raw.includes("Your notes on the turns above left some out");
      if (summary) return fakeGatewayFinalText(COMPACT_SUMMARY);
      if (raw.includes("STEER_FOCUS_NOW")) steerInTurnRequest = true;
      return fakeGatewayFinalText("STEERED_TURN_DONE");
    }, { models: () => autoCatalog });
    const { session } = await launchGateway(fixture, gateway, { REV_ONCE: onceFile, REV_FIFO: fifo, REV_PID: pidFile, ...extraEnv }, sessionId);
    let hookPid: number | undefined;
    try {
      await session.waitForStableComposer(20_000);
      const hookGone = untilWritersGone(fifo);
      await session.sendText("Start step 1 prompt.");
      await untilChange(fixture.workspace, () => pidWritten(pidFile));
      hookPid = Number(readFileSync(pidFile, "utf8").trim());
      expect(processGroupAlive(hookPid)).toBe(true);

      await session.sendText("STEER_FOCUS_NOW");
      expect(await hookStoppedWithin(hookGone, COMPACT_HOOK_STOP_MS)).toBe(true);

      await session.waitForReplyAndTurnEnd("STEERED_TURN_DONE", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("A hook blocked this compaction");
      expect(scrollback).not.toContain("Cancelled");
      expect(scrollback).not.toContain("changed since you trusted it");
      expect(scrollback).not.toContain("Compaction stopped");
      expect(scrollback).not.toContain("Agent step limit reached");
      // fx cancelled the hook to let the steer in; the hook did not fail. \s+ also catches a line that wraps.
      expect(scrollback).not.toMatch(/failed:\s+was\s+cancelled/);
      expect(steerInTurnRequest).toBe(true);

      const dir = sessionDir(fixture.home, onlySessionId(fixture.home));
      const log = join(dir, "log.jsonl");
      type SavedLine = { kind?: string; type?: string; turn?: number };
      const lines = () => existsSync(log) ? parseCompleteJsonlLines<SavedLine>(readFileSync(log, "utf8")) : [];
      const steeredTurn = () => lines().find((line) =>
        line.kind === "item" && line.type === "steering" && JSON.stringify(line).includes("STEER_FOCUS_NOW"))?.turn;
      const savedWithin = (ready: () => boolean) => untilChange(dir, ready, TIMEOUT).then(() => true);
      expect(await savedWithin(() => steeredTurn() !== undefined)).toBe(true);
      const turn = steeredTurn();
      expect(await savedWithin(() => lines().some((line) => line.kind === "turn_committed" && line.turn === turn))).toBe(true);

      const promptTurn = lines().find((line) =>
        line.kind === "item" && line.type === "user" && JSON.stringify(line).includes("Start step 1 prompt."))?.turn;
      expect(turn).toBe(promptTurn);
      expect(lines().filter((line) => line.kind === "item" && line.type === "user" && JSON.stringify(line).includes("STEER_FOCUS_NOW"))).toEqual([]);
      expect(lines().filter((line) => line.kind === "item" && line.type === "interruption")).toEqual([]);
      expect(lines().filter((line) => line.kind === "turn_interrupted")).toEqual([]);
      expect(lines().some((line) =>
        line.kind === "item" && line.type === "assistant" && line.turn === turn && JSON.stringify(line).includes("STEERED_TURN_DONE"))).toBe(true);
    } finally {
      if (hookPid !== undefined && processGroupAlive(hookPid)) process.kill(-hookPid, "SIGKILL");
    }
}

test.skipIf(!tmuxAvailable())(
  "steering during the PreCompact hook of a step-1 automatic compaction joins the turn",
  () => steerDuringStep1PreCompact({}),
  TEST_TIMEOUT,
);

// The turn's first step calls a tool, whole, as some providers send it, and the next step's request compacts first.
// The person steers while that compaction's PreCompact hook runs: the step's tools have all ended, so the steer stops
// the hook and joins the turn as it does at step 1, instead of waiting behind the hook for the step's tools.
test.skipIf(!tmuxAvailable())(
  "steering during a PreCompact hook after a step that ran tools stops the hook and joins the turn",
  async () => {
    const fixture = makeFixture();
    writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({
      experimental: { hooks: true }, auto_compact_percent: AUTO_COMPACT_PERCENT,
    }));
    const letters = "a b c d e f g h i j k l m n o p q r s t";
    writeFileSync(join(fixture.workspace, "a.txt"), `${letters}\n${`${letters}\n`.repeat(999)}`);
    const pidFile = join(fixture.workspace, "tool-pre-steer.pid");
    const fifo = join(fixture.workspace, "tool-pre-steer.fifo");
    const onceFile = join(fixture.workspace, "tool-pre-steer.once");
    makeFifo(fifo);
    writeProjectHooks(fixture, {
      hooks: {
        PreCompact: [{ hooks: [{ type: "command", id: "tool-pre-steer", command: STEP1_HOOK_CMD, timeout: 60, on_failure: "block" }] }],
      },
    });
    await trust(fixture, "tool-pre-steer");
    let turnRequests = 0;
    let steerInTurnRequest = false;
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      const summary = (request.toolChoice?.type === "none" && request.tools?.length === 0) ||
        raw.includes("Write the compaction notes") || raw.includes("Your notes on the turns above left some out");
      if (summary) return fakeGatewayFinalText(COMPACT_SUMMARY);
      turnRequests++;
      // a.txt's preview puts the next request over the line, so it compacts first.
      if (turnRequests === 1) return fakeGatewayToolCall("tool-pre-read", "read_file", { path: "a.txt", line_count: 1000 });
      if (raw.includes("STEER_AFTER_TOOLS")) steerInTurnRequest = true;
      return fakeGatewayFinalText("STEERED_AFTER_TOOLS_DONE");
    }, { models: () => autoCatalog });
    const { session } = await launchGateway(fixture, gateway, { REV_ONCE: onceFile, REV_FIFO: fifo, REV_PID: pidFile });
    let hookPid: number | undefined;
    try {
      const hookGone = untilWritersGone(fifo);
      await session.sendText("Read a.txt.");
      await untilChange(fixture.workspace, () => pidWritten(pidFile));
      hookPid = Number(readFileSync(pidFile, "utf8").trim());
      expect(processGroupAlive(hookPid)).toBe(true);
      expect(turnRequests).toBe(1);

      await session.sendText("STEER_AFTER_TOOLS");
      expect(await hookStoppedWithin(hookGone, COMPACT_HOOK_STOP_MS)).toBe(true);

      await session.waitForReplyAndTurnEnd("STEERED_AFTER_TOOLS_DONE", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("A hook blocked this compaction");
      expect(scrollback).not.toContain("Cancelled");
      expect(scrollback).not.toContain("Compaction stopped");
      expect(scrollback).not.toMatch(/failed:\s+was\s+cancelled/);
      expect(steerInTurnRequest).toBe(true);
    } finally {
      if (hookPid !== undefined && processGroupAlive(hookPid)) process.kill(-hookPid, "SIGKILL");
    }
  },
  TEST_TIMEOUT,
);

// A reply whose only tool call the provider ran, a web search, ends the turn, so the user's Stop hook judges it. The
// person steers while that hook runs: no tool of fx's runs, so the steer stops the hook and joins the turn, as after
// a plain reply, instead of running as a turn of its own.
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
      hooks: { Stop: [{ hooks: [{ type: "command", id: "stop-steer", command: STEP1_HOOK_CMD, timeout: 60 }] }] },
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
  "steering during PreCompact at FX_MAX_AGENT_STEPS=1 still answers",
  () => steerDuringStep1PreCompact({ FX_MAX_AGENT_STEPS: "1" }),
  TEST_TIMEOUT,
);

// The person steers while the turn's first command runs; the steer grace is held, so it waits in the queue. When the
// command ends, the turn's second step takes the steer, and that step's automatic compaction runs a PreCompact hook
// before its request leaves, so the turn holds a steer that no request has carried. An exit there must name it: the
// session is unsaved, so nothing else keeps it (RULES D9). The hook writes its pid and its run count, then sleeps; only
// fx stops it.
const STEER_TAKEN_PROMPT = "STEER_TAKEN_NOT_SENT";
const UNSAVED_STEER_EXIT_LINE = "1 queued prompt was not sent. It was not saved, so it cannot come back.";
const RUN_COUNTING_HOOK_CMD = 'N=$(cat "$REV_COUNT" 2>/dev/null || echo 0); echo $$ > "$REV_PID"; echo $((N+1)) > "$REV_COUNT"; exec sleep 30';

// Two exits: /quit, and Ctrl+C twice, whose first press cancels the turn before its request, so the turn has ended
// when the second press decides the exit.
for (const [exit, name] of [
  ["quit", "/quit names a steer that the running turn took but no request carried, in an unsaved session"],
  ["ctrl_c_twice", "Ctrl+C twice names a steer that the turn took but no request carried, after the first press ended the turn"],
] as const) test.skipIf(!tmuxAvailable())(
  name,
  async () => {
    const fixture = makeFixture();
    writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({
      experimental: { hooks: true }, auto_compact_percent: AUTO_COMPACT_PERCENT,
    }));
    const letters = "a b c d e f g h i j k l m n o p q r s t";
    writeFileSync(join(fixture.workspace, "a.txt"), `${letters}\n${`${letters}\n`.repeat(999)}`);
    const pidFile = join(fixture.root, "steer-pre.pid");
    const countFile = join(fixture.root, "steer-pre.count");
    const hookRuns = () => (existsSync(countFile) ? Number(readFileSync(countFile, "utf8").trim()) : 0);
    const startedFile = join(fixture.root, "command-started");
    const goFile = join(fixture.root, "command-go");
    const tracePath = join(fixture.root, "trace.log");
    const steerTaken = () => existsSync(tracePath) && readFileSync(tracePath, "utf8").includes("event=prompt_steering_consumed");
    writeProjectHooks(fixture, {
      hooks: { PreCompact: [{ hooks: [{ type: "command", id: "steer-pre", command: RUN_COUNTING_HOOK_CMD, timeout: 60 }] }] },
    });
    await trust(fixture, "steer-pre");
    // A regular file where the sessions folder goes: fx starts, but keeps no session.
    writeFileSync(join(fixture.home, ".fx", "sessions"), "not a folder");
    let steerReachedModel = false;
    let summaryRequests = 0;
    let turnRequests = 0;
    const gateway = startDynamicFakeGateway((raw) => {
      if (raw.includes(STEER_TAKEN_PROMPT)) steerReachedModel = true;
      const request = JSON.parse(raw);
      const summary = (request.toolChoice?.type === "none" && request.tools?.length === 0) ||
        raw.includes("Write the compaction notes") || raw.includes("Your notes on the turns above left some out");
      if (summary) {
        summaryRequests++;
        return fakeGatewayFinalText(COMPACT_SUMMARY);
      }
      turnRequests++;
      // a.txt's preview puts the turn's next request over the line, so it compacts first. The command holds the
      // step while the person steers.
      if (turnRequests === 1) {
        return fakeGatewaySse([
          { type: "tool-call", toolCallId: "steer-read-a", toolName: "read_file", input: { path: "a.txt", line_count: 1000 } },
          {
            type: "tool-call",
            toolCallId: "steer-hold",
            toolName: "shell",
            input: { request: { action: "run", yield_time_ms: 30_000, command: `touch '${startedFile}'; while [ ! -f '${goFile}' ]; do sleep 0.1; done` } },
          },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }
      return fakeGatewayFinalText("UNEXPECTED_TURN");
    }, { models: () => autoCatalog });
    const session = await TmuxSession.create({
      cwd: fixture.workspace,
      stderrPath: join(fixture.root, "stderr.log"),
      isolated: true,
      width: 120,
      height: 40,
      remainOnExit: true,
      env: fxEnv(fixture, gateway, {
        REV_PID: pidFile,
        REV_COUNT: countFile,
        FX_TEST_STEER_YIELD_GRACE_MS: "600000",
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "worker",
      }),
    });
    shell = { session, gateway, fixture };
    try {
      await session.waitForText("Sessions are not saved", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Read a.txt.");
      expect(await waitForCondition(() => existsSync(startedFile), TIMEOUT)).toBe(true);
      await session.sendText(STEER_TAKEN_PROMPT);
      await session.waitForPane((pane) => pane.split("\n").some((line) => line.includes("┋") && line.includes(STEER_TAKEN_PROMPT)), TIMEOUT);
      expect(steerTaken()).toBe(false);
      writeFileSync(goFile, "");
      expect(await waitForCondition(() => steerTaken() && hookRuns() === 1, TIMEOUT)).toBe(true);

      if (exit === "quit") {
        await session.sendText("/quit");
      } else {
        session.sendKeysImmediate(["C-c"]);
        // The cancel has ended the turn, well inside the second press's window: the worker says so once it is done.
        await session.waitForPane((pane) => pane.includes("Cancelled"), TIMEOUT);
        await session.waitForComposer(TIMEOUT);
        expect(await waitForCondition(() => readFileSync(tracePath, "utf8").includes("event=processing_finished"), TIMEOUT)).toBe(true);
        session.sendKeysImmediate(["C-c"]);
      }
      expect(await waitForCondition(() => session.paneStatus().dead, TIMEOUT)).toBe(true);
      expect(session.paneStatus().status).toBe(0);
      const printed = (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
      expect(count(printed, UNSAVED_STEER_EXIT_LINE)).toBe(1);
      expect(steerReachedModel).toBe(false);
      expect(turnRequests).toBe(1);
      expect(summaryRequests).toBe(0);
    } finally {
      const hookPid = existsSync(pidFile) ? Number(readFileSync(pidFile, "utf8").trim()) : undefined;
      if (hookPid !== undefined && processGroupAlive(hookPid)) process.kill(-hookPid, "SIGKILL");
    }
  },
  TEST_TIMEOUT,
);

// The turn's second request carries the steer, and the gateway reads it but never answers, as a pooled connection
// that died with no reset after a network change, or a gateway slow to send its headers. The provider may or may not
// have the steer, so an exit in an unsaved session names it with that doubt, and never as not sent (RULES D9).
const DOUBT_STEER_PROMPT = "STEER_SENT_NO_ANSWER";
const UNSAVED_DOUBT_EXIT_LINE = "1 prompt may not have reached the model. It was not saved, so it cannot come back.";

for (const [exit, name] of [
  ["quit", "/quit names a steer whose request got no answer as one that may not have reached the model"],
  ["ctrl_c_twice", "Ctrl+C twice names a steer whose request got no answer as one that may not have reached the model"],
] as const) test.skipIf(!tmuxAvailable())(
  name,
  async () => {
    const fixture = makeFixture();
    const startedFile = join(fixture.root, "command-started");
    const goFile = join(fixture.root, "command-go");
    const tracePath = join(fixture.root, "trace.log");
    const traced = (event: string) => existsSync(tracePath) && readFileSync(tracePath, "utf8").includes(`event=${event}`);
    // A regular file where the sessions folder goes: fx starts, but keeps no session.
    writeFileSync(join(fixture.home, ".fx", "sessions"), "not a folder");
    let turnRequests = 0;
    let steerRequestHeld = false;
    const gateway = startDynamicFakeGateway((raw) => {
      turnRequests++;
      if (turnRequests === 1) {
        return fakeShellRun("steer-hold", `touch '${startedFile}'; while [ ! -f '${goFile}' ]; do sleep 0.1; done`);
      }
      if (raw.includes(DOUBT_STEER_PROMPT)) {
        steerRequestHeld = true;
        return new Promise<Response>(() => {});
      }
      return fakeGatewayFinalText("UNEXPECTED_TURN");
    });
    const session = await TmuxSession.create({
      cwd: fixture.workspace,
      stderrPath: join(fixture.root, "stderr.log"),
      isolated: true,
      width: 120,
      height: 40,
      remainOnExit: true,
      env: fxEnv(fixture, gateway, { FX_TEST_STEER_YIELD_GRACE_MS: "600000", FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "worker" }),
    });
    shell = { session, gateway, fixture };
    await session.waitForText("Sessions are not saved", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Run the command.");
    expect(await waitForCondition(() => existsSync(startedFile), TIMEOUT)).toBe(true);
    await session.sendText(DOUBT_STEER_PROMPT);
    await session.waitForPane((pane) => pane.split("\n").some((line) => line.includes("┋") && line.includes(DOUBT_STEER_PROMPT)), TIMEOUT);
    writeFileSync(goFile, "");
    // The next request carries the steer, and the gateway holds it with no response byte.
    expect(await waitForCondition(() => steerRequestHeld && traced("prompt_steering_consumed"), TIMEOUT)).toBe(true);

    if (exit === "quit") {
      await session.sendText("/quit");
    } else {
      session.sendKeysImmediate(["C-c"]);
      await session.waitForPane((pane) => pane.includes("Cancelled"), TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      expect(await waitForCondition(() => traced("processing_finished"), TIMEOUT)).toBe(true);
      session.sendKeysImmediate(["C-c"]);
    }
    expect(await waitForCondition(() => session.paneStatus().dead, TIMEOUT)).toBe(true);
    expect(session.paneStatus().status).toBe(0);
    const printed = (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
    expect(count(printed, UNSAVED_DOUBT_EXIT_LINE)).toBe(1);
    expect(count(printed, UNSAVED_STEER_EXIT_LINE)).toBe(0);
    expect(turnRequests).toBe(2);
  },
  TEST_TIMEOUT,
);

// A cancelled turn of an unsaved session leaves a steer that no request carried, or one whose request got no answer,
// and the person starts a new session. The new session's requests carry none of the old history, so the switch names
// the steer in the new session, once, and leaves no count of it for the new session's exit to name again (RULES D9).
// With /quit in the same burst as /new, no frame shows the switch's notice, so the exit writes it as an owed notice:
// still once, and its own count names nothing more.
for (const [stranded, quit, name, line] of [
  ["unsent", "after_notice", "/new names the steer an unsaved session's cancelled turn took but no request carried, once", UNSAVED_STEER_EXIT_LINE],
  ["doubt", "after_notice", "/new names the steer whose request got no answer in an unsaved session, once", UNSAVED_DOUBT_EXIT_LINE],
  ["unsent", "burst", "/new and /quit in one burst name the steer no request carried once", UNSAVED_STEER_EXIT_LINE],
  ["doubt", "burst", "/new and /quit in one burst name the steer whose request got no answer once", UNSAVED_DOUBT_EXIT_LINE],
  // A turn in the new session, then /quit: the new session's request carries none of the old steer, so only the
  // switch can name it.
  ["unsent", "after_turn", "a turn in the session /new opened does not drop the steer the switch stranded", UNSAVED_STEER_EXIT_LINE],
  ["doubt", "after_turn", "a turn in the session /new opened does not drop the steer whose request got no answer", UNSAVED_DOUBT_EXIT_LINE],
] as const) test.skipIf(!tmuxAvailable())(
  name,
  async () => {
    const fixture = makeFixture();
    writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({
      experimental: { hooks: true }, auto_compact_percent: AUTO_COMPACT_PERCENT,
    }));
    const letters = "a b c d e f g h i j k l m n o p q r s t";
    // Only the unsent case reads the large file, whose preview makes the next request compact first.
    writeFileSync(join(fixture.workspace, "a.txt"), `${letters}\n${`${letters}\n`.repeat(999)}`);
    const pidFile = join(fixture.root, "switch-pre.pid");
    const countFile = join(fixture.root, "switch-pre.count");
    const hookRuns = () => (existsSync(countFile) ? Number(readFileSync(countFile, "utf8").trim()) : 0);
    const startedFile = join(fixture.root, "command-started");
    const goFile = join(fixture.root, "command-go");
    const tracePath = join(fixture.root, "trace.log");
    const traced = (event: string) => existsSync(tracePath) && readFileSync(tracePath, "utf8").includes(`event=${event}`);
    writeProjectHooks(fixture, {
      hooks: { PreCompact: [{ hooks: [{ type: "command", id: "switch-pre", command: RUN_COUNTING_HOOK_CMD, timeout: 60 }] }] },
    });
    await trust(fixture, "switch-pre");
    // A regular file where the sessions folder goes: fx starts, but keeps no session.
    writeFileSync(join(fixture.home, ".fx", "sessions"), "not a folder");
    const steer = stranded === "unsent" ? "STEER_STRANDED_UNSENT" : "STEER_STRANDED_NO_ANSWER";
    let turnRequests = 0;
    let steerRequestHeld = false;
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      const summary = (request.toolChoice?.type === "none" && request.tools?.length === 0) ||
        raw.includes("Write the compaction notes") || raw.includes("Your notes on the turns above left some out");
      if (summary) return fakeGatewayFinalText(COMPACT_SUMMARY);
      turnRequests++;
      if (turnRequests === 1) {
        const hold = {
          type: "tool-call",
          toolCallId: "switch-hold",
          toolName: "shell",
          input: { request: { action: "run", yield_time_ms: 30_000, command: `touch '${startedFile}'; while [ ! -f '${goFile}' ]; do sleep 0.1; done` } },
        };
        const read = { type: "tool-call", toolCallId: "switch-read-a", toolName: "read_file", input: { path: "a.txt", line_count: 1000 } };
        const calls = stranded === "unsent" ? [read, hold] : [hold];
        return fakeGatewaySse([...calls, { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } }]);
      }
      if (raw.includes(steer)) {
        steerRequestHeld = true;
        return new Promise<Response>(() => {});
      }
      if (raw.includes("NEW_SESSION_PROMPT")) return fakeGatewayFinalText("NEW_SESSION_DONE");
      return fakeGatewayFinalText("UNEXPECTED_TURN");
    }, { models: () => autoCatalog });
    const session = await TmuxSession.create({
      cwd: fixture.workspace,
      stderrPath: join(fixture.root, "stderr.log"),
      isolated: true,
      width: 120,
      height: 40,
      remainOnExit: true,
      env: fxEnv(fixture, gateway, {
        REV_PID: pidFile,
        REV_COUNT: countFile,
        FX_TEST_STEER_YIELD_GRACE_MS: "600000",
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "worker",
      }),
    });
    shell = { session, gateway, fixture };
    try {
      await session.waitForText("Sessions are not saved", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the command.");
      expect(await waitForCondition(() => existsSync(startedFile), TIMEOUT)).toBe(true);
      await session.sendText(steer);
      await session.waitForPane((pane) => pane.split("\n").some((row) => row.includes("┋") && row.includes(steer)), TIMEOUT);
      writeFileSync(goFile, "");
      // The next step takes the steer; then its PreCompact hook holds before any request, or its request leaves
      // and gets no answer.
      const held = () => stranded === "unsent" ? hookRuns() === 1 : steerRequestHeld;
      expect(await waitForCondition(() => traced("prompt_steering_consumed") && held(), TIMEOUT)).toBe(true);

      // The worker says when the switch took the steering from it.
      const switchTook = () => existsSync(tracePath) && readFileSync(tracePath, "utf8").includes("steering taken for session switch");
      if (quit === "burst") {
        session.sendKeysImmediate(["/new", "Enter", "/quit", "Enter"]);
        expect(await waitForCondition(switchTook, TIMEOUT)).toBe(true);
      } else if (quit === "after_turn") {
        // No wait for the switch's notice or its trace: the count below shows whether the steer was lost.
        await session.sendText("/new");
        await session.waitForComposer(TIMEOUT);
        await session.sendText("NEW_SESSION_PROMPT");
        await session.waitForReplyAndTurnEnd("NEW_SESSION_DONE", TIMEOUT);
        await session.sendText("/quit");
      } else {
        await session.sendText("/new");
        await session.waitForPane((pane) => pane.includes(line), TIMEOUT);
        expect(switchTook()).toBe(true);
        await session.waitForComposer(TIMEOUT);
        await session.sendText("/quit");
      }
      expect(await waitForCondition(() => session.paneStatus().dead, TIMEOUT)).toBe(true);
      expect(session.paneStatus().status).toBe(0);
      const printed = (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
      expect(count(printed, line)).toBe(1);
    } finally {
      const hookPid = existsSync(pidFile) ? Number(readFileSync(pidFile, "utf8").trim()) : undefined;
      if (hookPid !== undefined && processGroupAlive(hookPid)) process.kill(-hookPid, "SIGKILL");
    }
  },
  TEST_TIMEOUT,
);

const STEER_SKILL = "steer-skill";
const SKILL_BODY = "SKILL_STEER_BODY";
const SKILL_STEER_TEXT = "SKILL_STEER_NOW";
const IMAGE_STEER_TEXT = "IMAGE_STEER_NOW";
// A 1x1 PNG, sent by path. Its base64 is in the model request when the image is attached.
const STEER_PNG_BASE64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
const visionCatalog = [{ id: MODEL, type: "language", tags: ["tool-use", "vision", "file-input"], context_window: 86_192, max_tokens: 8192 }];
// The hook's first two runs wait for a steer each, and its third run returns at once. The run count lives in the file
// REV_COUNT names, so the command text names no path.
const COUNTED_HOOK_CMD = 'N=$(cat "$REV_COUNT" 2>/dev/null || echo 0); N=$((N+1)); echo $N > "$REV_COUNT"; if [ "$N" -le 2 ]; then exec 3> "$REV_FIFO"; echo $$ >> "$REV_PID"; exec sleep 30; fi';
const TWO_STEERS_FIRST = "TWO_STEERS_FIRST_NOW";
const TWO_STEERS_SECOND = "TWO_STEERS_SECOND_NOW";

type SavedLine = { kind?: string; type?: string; turn?: number; data?: { reason?: string; cancellation_origin?: string } };

// The saved log of the profile's one session, read again on each call.
function savedLog(home: string): { dir: string; lines: () => SavedLine[] } {
  const dir = sessionDir(home, onlySessionId(home));
  const log = join(dir, "log.jsonl");
  return { dir, lines: () => (existsSync(log) ? parseCompleteJsonlLines<SavedLine>(readFileSync(log, "utf8")) : []) };
}

// Whether a model request is a compaction's summary request, which the fake gateways answer with the summary.
function isSummaryRequest(raw: string): boolean {
  const request = JSON.parse(raw);
  return (request.toolChoice?.type === "none" && request.tools?.length === 0) ||
    raw.includes("Write the compaction notes") || raw.includes("Your notes on the turns above left some out");
}

type HandoffSteer = {
  id: string;
  prompt: string;
  steerText: string;
  reply: string;
  sentinel: string;
  catalog: typeof autoCatalog;
  setup: (fixture: Fixture) => void;
  steer: (session: TmuxSession) => Promise<void>;
};

// A `$skill` or image steer is a handoff: its cancel ends the turn as a cancelled compaction, and the steer's own prompt
// runs as the next turn. `sentinel` is text only the steer's request carries.
async function handoffSteerDuringStep1PreCompact(handoff: HandoffSteer): Promise<void> {
  const fixture = makeFixture();
  handoff.setup(fixture);
  const sessionId = await seedLongReplySession(fixture);
  const pidFile = join(fixture.workspace, `${handoff.id}.pid`);
  const fifo = join(fixture.workspace, `${handoff.id}.fifo`);
  const onceFile = join(fixture.workspace, `${handoff.id}.once`);
  makeFifo(fifo);
  writeProjectHooks(fixture, {
    hooks: {
      PreCompact: [{ hooks: [{ type: "command", id: handoff.id, command: STEP1_HOOK_CMD, timeout: 60, on_failure: "block" }] }],
    },
  });
  await trust(fixture, handoff.id);
  let sentinelRequests = 0;
  const gateway = startDynamicFakeGateway((raw) => {
    if (isSummaryRequest(raw)) return fakeGatewayFinalText(COMPACT_SUMMARY);
    if (raw.includes(handoff.sentinel)) sentinelRequests++;
    return fakeGatewayFinalText(handoff.reply);
  }, { models: () => handoff.catalog });
  const { session } = await launchGateway(fixture, gateway, { REV_ONCE: onceFile, REV_FIFO: fifo, REV_PID: pidFile }, sessionId);
  let hookPid: number | undefined;
  try {
    await session.waitForStableComposer(20_000);
    const hookGone = untilWritersGone(fifo);
    await session.sendText(handoff.prompt);
    await untilChange(fixture.workspace, () => pidWritten(pidFile));
    hookPid = Number(readFileSync(pidFile, "utf8").trim());
    expect(processGroupAlive(hookPid)).toBe(true);

    await handoff.steer(session);
    expect(await hookStoppedWithin(hookGone, COMPACT_HOOK_STOP_MS)).toBe(true);
    await session.waitForReplyAndTurnEnd(handoff.reply, TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).not.toContain("A hook blocked this compaction");
    expect(scrollback).not.toContain("changed since you trusted it");
    expect(sentinelRequests).toBeGreaterThanOrEqual(1);

    const { dir, lines } = savedLog(fixture.home);
    const promptTurn = lines().find((line) =>
      line.kind === "item" && line.type === "user" && JSON.stringify(line).includes(handoff.prompt))?.turn;
    const steerTurn = () => lines().find((line) =>
      line.kind === "item" && line.type === "user" && JSON.stringify(line).includes(handoff.steerText))?.turn;
    await untilChange(dir, () => steerTurn() !== undefined && lines().some((line) => line.kind === "turn_committed" && line.turn === steerTurn()));
    const interruptions = lines().filter((line) => line.kind === "item" && line.type === "interruption");
    expect(interruptions).toHaveLength(1);
    expect(interruptions[0]!.turn).toBe(promptTurn);
    expect(interruptions[0]!.data?.reason).toBe("cancelled");
    expect(interruptions[0]!.data?.cancellation_origin).toBe("compaction");
    expect(lines().some((line) => line.type === "steering_handoff" && line.turn === promptTurn)).toBe(true);
    expect(promptTurn).toBeDefined();
    expect(steerTurn()).toBeGreaterThan(promptTurn!);
    expect(lines().some((line) =>
      line.kind === "item" && line.type === "assistant" && line.turn === steerTurn() && JSON.stringify(line).includes(handoff.reply))).toBe(true);
  } finally {
    if (hookPid !== undefined && processGroupAlive(hookPid)) process.kill(-hookPid, "SIGKILL");
  }
}

test.skipIf(!tmuxAvailable())(
  "a `$skill` steer during PreCompact ends the turn as a cancelled compaction and runs as its own turn",
  () => handoffSteerDuringStep1PreCompact({
    id: "auto-pre-skill",
    prompt: "Start skill steer prompt.",
    steerText: SKILL_STEER_TEXT,
    reply: "SKILL_STEER_DONE",
    sentinel: SKILL_BODY,
    catalog: autoCatalog,
    setup: (fixture) => {
      const skillDir = join(fixture.home, ".fx", "skills", STEER_SKILL);
      mkdirSync(skillDir, { recursive: true });
      writeFileSync(join(skillDir, "SKILL.md"), `---\nname: ${STEER_SKILL}\ndescription: Steer skill fixture\n---\n${SKILL_BODY}\n`);
    },
    steer: async (session) => {
      // Typing `$` opens the skill list: Enter takes the highlighted skill, and the rest of the text follows it.
      await session.sendLiteralText(`$${STEER_SKILL}`);
      await session.waitForPane((pane) => pane.includes(STEER_SKILL) && pane.includes("enter use"), TIMEOUT);
      await session.sendKeys("Enter");
      await session.sendLiteralText(` ${SKILL_STEER_TEXT}`);
      await session.sendKeys("Enter");
    },
  }),
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "an image steer during PreCompact ends the turn as a cancelled compaction and runs as its own turn",
  () => handoffSteerDuringStep1PreCompact({
    id: "auto-pre-image",
    prompt: "Start image steer prompt.",
    steerText: IMAGE_STEER_TEXT,
    reply: "IMAGE_STEER_DONE",
    sentinel: STEER_PNG_BASE64,
    catalog: visionCatalog,
    setup: (fixture) => writeFileSync(join(fixture.workspace, "shot.png"), Buffer.from(STEER_PNG_BASE64, "base64")),
    steer: async (session) => {
      // The composer turns a typed image path into an attachment when the text is sent.
      await session.sendLiteralText(`${IMAGE_STEER_TEXT} shot.png`);
      await session.sendKeys("Enter");
    },
  }),
  TEST_TIMEOUT,
);

// A `$skill` prompt typed while a reply streams after provider code execution cannot join the turn, so it runs next.
// The finished reply's turn ends completed, and the user's Stop hook still judges that reply: the end of the tool's
// tools phase asked the turn to stop for the prompt, and that cancel must not stop the hook.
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
      hooks: { Stop: [{ hooks: [{ type: "command", id: "stop-log", command: 'cat >> "$REV_LOG"', timeout: 60 }] }] },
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
    // The user's Stop hook judged both replies, the searched one first.
    const inputs = readFileSync(stopLog, "utf8");
    expect(inputs).toContain('"last_assistant_message":"HELD_AFTER_SEARCH SEARCH_REPLY_DONE"');
    expect(inputs.indexOf("SEARCH_REPLY_DONE")).toBeLessThan(inputs.indexOf('"last_assistant_message":"SKILL_AFTER_SEARCH_DONE"'));
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).not.toContain("Cancelled");
    expect(scrollback).not.toMatch(/failed:\s+was\s+cancelled/);
    expect(readFileSync(join(fixture.root, "stderr.log"), "utf8")).toBe("");
  },
  TEST_TIMEOUT,
);

// Two plain steers, each sent while the hook waits, both join one turn: neither cancels the compaction, so the turn ends
// with its reply and no interruption. The hook runs three times: a wait for each steer, then a run that returns at once.
test.skipIf(!tmuxAvailable())(
  "two steers in a row during PreCompact both join the turn",
  async () => {
    const fixture = makeFixture();
    const sessionId = await seedLongReplySession(fixture);
    const pidFile = join(fixture.workspace, "auto-pre-two.pid");
    const countFile = join(fixture.workspace, "auto-pre-two.count");
    const fifo = join(fixture.workspace, "auto-pre-two.fifo");
    makeFifo(fifo);
    writeProjectHooks(fixture, {
      hooks: {
        PreCompact: [{ hooks: [{ type: "command", id: "auto-pre-two", command: COUNTED_HOOK_CMD, timeout: 60, on_failure: "block" }] }],
      },
    });
    await trust(fixture, "auto-pre-two");
    let bothInRequest = false;
    const gateway = startDynamicFakeGateway((raw) => {
      if (isSummaryRequest(raw)) return fakeGatewayFinalText(COMPACT_SUMMARY);
      const first = raw.indexOf(TWO_STEERS_FIRST);
      if (first !== -1 && raw.indexOf(TWO_STEERS_SECOND) > first) bothInRequest = true;
      return fakeGatewayFinalText("TWO_STEERS_DONE");
    }, { models: () => autoCatalog });
    const { session } = await launchGateway(fixture, gateway, { REV_COUNT: countFile, REV_FIFO: fifo, REV_PID: pidFile }, sessionId);
    const hookPids = (): number[] => (existsSync(pidFile) ? readFileSync(pidFile, "utf8").split("\n").filter((line) => line !== "").map(Number) : []);
    let hookPid: number | undefined;
    try {
      await session.waitForStableComposer(20_000);
      let hookGone = untilWritersGone(fifo);
      await session.sendText("Start two steer prompt.");
      await untilChange(fixture.workspace, () => hookPids().length === 1);
      hookPid = hookPids()[0]!;
      expect(processGroupAlive(hookPid)).toBe(true);

      await session.sendText(TWO_STEERS_FIRST);
      expect(await hookStoppedWithin(hookGone, COMPACT_HOOK_STOP_MS)).toBe(true);
      // The next run opens the pipe for writing, and that open waits for a reader, so the reader comes first.
      hookGone = untilWritersGone(fifo);
      await untilChange(fixture.workspace, () => hookPids().length === 2);
      hookPid = hookPids()[1]!;
      expect(processGroupAlive(hookPid)).toBe(true);

      await session.sendText(TWO_STEERS_SECOND);
      expect(await hookStoppedWithin(hookGone, COMPACT_HOOK_STOP_MS)).toBe(true);
      await session.waitForReplyAndTurnEnd("TWO_STEERS_DONE", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("A hook blocked this compaction");
      expect(scrollback).not.toContain("changed since you trusted it");
      expect(scrollback).not.toContain("Cancelled");
      expect(bothInRequest).toBe(true);
      expect(readFileSync(countFile, "utf8").trim()).toBe("3");

      const { dir, lines } = savedLog(fixture.home);
      const promptTurn = lines().find((line) =>
        line.kind === "item" && line.type === "user" && JSON.stringify(line).includes("Start two steer prompt."))?.turn;
      expect(promptTurn).toBeDefined();
      await untilChange(dir, () => lines().some((line) => line.kind === "turn_committed" && line.turn === promptTurn));
      const steered = lines().filter((line) =>
        line.kind === "item" && line.type === "steering" &&
        (JSON.stringify(line).includes(TWO_STEERS_FIRST) || JSON.stringify(line).includes(TWO_STEERS_SECOND)));
      expect(steered).toHaveLength(2);
      expect(JSON.stringify(steered[0])).toContain(TWO_STEERS_FIRST);
      expect(JSON.stringify(steered[1])).toContain(TWO_STEERS_SECOND);
      expect(steered.map((line) => line.turn)).toEqual([promptTurn, promptTurn]);
      expect(lines().filter((line) => line.kind === "item" && line.type === "interruption")).toEqual([]);
      expect(lines().filter((line) => line.kind === "turn_interrupted")).toEqual([]);
      expect(lines().some((line) =>
        line.kind === "item" && line.type === "assistant" && line.turn === promptTurn && JSON.stringify(line).includes("TWO_STEERS_DONE"))).toBe(true);
    } finally {
      if (hookPid !== undefined && processGroupAlive(hookPid)) process.kill(-hookPid, "SIGKILL");
    }
  },
  TEST_TIMEOUT,
);

// Resolves true once the hook's processes have all exited, or false when `ms` passes first.
function hookStoppedWithin(hookGone: Promise<boolean>, ms: number): Promise<boolean> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const bounded = new Promise<boolean>((resolve) => {
    timer = setTimeout(() => resolve(false), ms);
  });
  return Promise.race([hookGone, bounded]).finally(() => clearTimeout(timer));
}

// The first request of a resumed turn is refused for its size, so fx compacts and sends it again. Steering sent during
// that retry's PreCompact hook must join the retry: the request is refused once, compacted once, and sent with the steer.
test.skipIf(!tmuxAvailable())(
  "steering during PreCompact on an overflow retry compacts before sending again",
  async () => {
    const fixture = makeFixture();
    writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({
      experimental: { hooks: true }, auto_compact_percent: 80,
    }));
    const sessionId = await seedCompactSession(fixture);
    const pidFile = join(fixture.workspace, "overflow-pre-steer.pid");
    const fifo = join(fixture.workspace, "overflow-pre-steer.fifo");
    const onceFile = join(fixture.workspace, "overflow-pre-steer.once");
    makeFifo(fifo);
    writeProjectHooks(fixture, {
      hooks: {
        PreCompact: [{ hooks: [{ type: "command", id: "overflow-pre-steer", command: STEP1_HOOK_CMD, timeout: 60, on_failure: "block" }] }],
      },
    });
    await trust(fixture, "overflow-pre-steer");

    let summaryRequests = 0;
    let overflowRefusals = 0;
    let steerInTurnRequest = false;
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      const summary = (request.toolChoice?.type === "none" && request.tools?.length === 0) ||
        raw.includes("Write the compaction notes") || raw.includes("Your notes on the turns above left some out");
      if (summary) {
        // A compaction's first request writes the notes; a second one asks for the turns those notes left out, and is part of the same compaction.
        if (raw.includes("Write the compaction notes")) summaryRequests++;
        return fakeGatewayFinalText(COMPACT_SUMMARY);
      }
      if (summaryRequests === 0) {
        overflowRefusals++;
        return Response.json(
          { error: { type: "invalid_request_error", code: "context_length_exceeded", message: "This model's maximum context length is 8000 tokens. The request exceeds the context window." } },
          { status: 400 },
        );
      }
      if (raw.includes("STEER_DURING_OVERFLOW")) steerInTurnRequest = true;
      return fakeGatewayFinalText("OVERFLOW_STEER_DONE");
    }, { models: () => catalog });
    const { session } = await launchGateway(fixture, gateway, { REV_ONCE: onceFile, REV_FIFO: fifo, REV_PID: pidFile }, sessionId);
    let hookPid: number | undefined;
    try {
      await session.waitForStableComposer(20_000);
      const hookGone = untilWritersGone(fifo);
      await session.sendText("Trigger overflow prompt.");
      await untilChange(fixture.workspace, () => pidWritten(pidFile));
      hookPid = Number(readFileSync(pidFile, "utf8").trim());
      expect(processGroupAlive(hookPid)).toBe(true);

      await session.sendText("STEER_DURING_OVERFLOW");
      expect(await hookStoppedWithin(hookGone, COMPACT_HOOK_STOP_MS)).toBe(true);
      await session.waitForReplyAndTurnEnd("OVERFLOW_STEER_DONE", TIMEOUT);
      await session.waitForComposer(TIMEOUT);

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("changed since you trusted it");
      expect(scrollback).not.toContain("Compaction stopped");
      expect(overflowRefusals).toBe(1);
      expect(summaryRequests).toBe(1);
      expect(steerInTurnRequest).toBe(true);
    } finally {
      if (hookPid !== undefined && processGroupAlive(hookPid)) process.kill(-hookPid, "SIGKILL");
    }
  },
  TEST_TIMEOUT * 2,
);

// A subagent's hooks report the mode its own actions run under. A full-access main starts an auto-mode child; every
// hook payload of the child says "auto", also its SubagentStop after a turn with no tool call, and main's still say
// its own mode.
for (const childTool of [true, false]) test.skipIf(!tmuxAvailable())(
  `TUI subagent hooks report the child's own permission mode, not main's, ${childTool ? "after a tool call" : "with no tool call"}`,
  async () => {
    const fixture = makeFixture();
    // Child and main hooks run at once, so each run writes a file of its own.
    const payloadDir = join(fixture.root, "hook-payloads");
    mkdirSync(payloadDir, { recursive: true });
    const record = `cat > "$(mktemp '${payloadDir}/payload.XXXXXX')"`;
    writeProjectHooks(fixture, {
      hooks: {
        PreToolUse: [{ matcher: "glob_files", hooks: [{ type: "command", id: "mode-tool", command: record }] }],
        PreModelRequest: [{ hooks: [{ type: "command", id: "mode-model", command: record }] }],
        SubagentStart: [{ hooks: [{ type: "command", id: "mode-start", command: record }] }],
        SubagentStop: [{ hooks: [{ type: "command", id: "mode-stop", command: record }] }],
      },
    });
    await trust(fixture, "mode-tool");
    const profileDir = join(fixture.home, ".fx", "agents", "narrow");
    mkdirSync(profileDir, { recursive: true });
    writeFileSync(join(profileDir, "profile.json"), JSON.stringify({
      description: "A narrow child",
      tools: ["glob_files"],
      permission_mode: "auto",
    }));
    const gateway = startDynamicFakeGateway((body) => {
      const texts = userMessageTexts(body);
      if ((texts[0] ?? "").includes("MODE_TASK")) {
        if (childTool && toolResultsSince(body, "MODE_TASK") === 0) {
          return fakeGatewayToolCall("child_glob", "glob_files", { pattern: "*" });
        }
        return fakeGatewayFinalText("narrow child done");
      }
      if (texts.some((text) => text.startsWith("Subagent report (untrusted agent output"))) {
        return fakeGatewayFinalText("hook mode fixture complete");
      }
      return fakeGatewayToolCall("start_child", "subagent", {
        request: { action: "message", agent: "narrow-child", profile: "narrow", message: "MODE_TASK look around" },
      });
    }, { models: () => catalog });
    const { session } = await launchGateway(fixture, gateway);
    await session.sendText("Start the narrow child.");
    await session.waitForReplyAndTurnEnd("hook mode fixture complete", TIMEOUT);

    const payloads = readdirSync(payloadDir)
      .map((name) => JSON.parse(readFileSync(join(payloadDir, name), "utf8")) as { hook_event_name: string; permission_mode: string; agent_id?: string });
    const child = payloads.filter((payload) => payload.agent_id !== undefined);
    const main = payloads.filter((payload) => payload.agent_id === undefined);
    const childEvents = ["PreModelRequest", "SubagentStart", "SubagentStop", ...(childTool ? ["PreToolUse"] : [])];
    expect(child.map((payload) => payload.hook_event_name)).toEqual(expect.arrayContaining(childEvents));
    expect(main.length).toBeGreaterThan(0);
    for (const payload of child) expect(`${payload.hook_event_name} ${payload.permission_mode}`).toBe(`${payload.hook_event_name} auto`);
    for (const payload of main) expect(payload.permission_mode).toBe("full-access");
  },
  TIMEOUT * 2,
);

// `docs` alone gives its `prod_delete_2` the plain alias `mcp_docs_prod_delete_2`,
// the name an older fx gave `docs_prod`'s `delete`. Once `docs_prod` joins in the
// same session, docs' tools get hashed aliases, and the plain one is kept only as a
// reservation. A PostToolUse hook written with that legacy name still runs for
// `docs_prod.delete` and replaces its output: no server's list ever stops a hook
// the person trusted.
test.skipIf(!tmuxAvailable())(
  "a legacy PostToolUse hook still runs for docs_prod.delete after docs_prod joins a session where docs held that name",
  async () => {
    const fixture = join(import.meta.dirname, "fixtures", "mcp-listed-tools-stdio.mjs");
    const profile = new Profile("retired-alias");
    try {
      const serve = (servers: Record<string, string[]>) => {
        const mcp: Record<string, unknown> = {};
        for (const [name, tools] of Object.entries(servers)) {
          const file = join(profile.root, `tools-${name}.json`);
          writeFileSync(file, JSON.stringify(tools));
          mcp[name] = { type: "local", command: [process.execPath, fixture], enabled: true, environment: { FX_MCP_TOOLS_FILE: file, FX_MCP_CALL_LOG: join(profile.root, `calls-${name}.jsonl`) } };
        }
        writeFileSync(join(profile.home, ".fx", "mcp.json"), JSON.stringify({ mcp }));
      };
      const called = (server: string) => {
        const file = join(profile.root, `calls-${server}.jsonl`);
        return existsSync(file) ? readFileSync(file, "utf8").split("\n").filter(Boolean).map((line) => String(JSON.parse(line).tool)) : [];
      };
      const log = join(profile.root, "hook-runs.jsonl");
      const replace = JSON.stringify({ hookSpecificOutput: { hookEventName: "PostToolUse", updatedToolOutput: "REPLACED_BY_HOOK" } });
      profile.settings({ experimental: { hooks: true }, permission: { "mcp_*": "allow" } });
      serve({ docs: ["prod_delete_2"] });
      mkdirSync(join(profile.workspace, ".fx"), { recursive: true });
      writeFileSync(join(profile.workspace, ".fx", "hooks.json"), JSON.stringify({ hooks: { PostToolUse: [{ matcher: "mcp_docs_prod_delete_2", hooks: [{ type: "command", command: `{ cat; echo; } >> '${log}'; printf '%s' '${replace}'` }] }] } }));
      const trusted = await runFx(["hook", "trust"], { cwd: profile.workspace, env: { HOME: profile.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" }, timeoutMs: TIMEOUT });
      expect(trusted.code).toBe(0);

      profile.script("Load the docs tools.", [() => fakeGatewayToolCall("load_docs", "toolbox", { search: "delete" }), () => fakeGatewayFinalText("LOADED_DOCS")]);
      const shell = await profile.launch({ env: { FX_PERMISSION_MODE: "auto" } });
      await shell.session.sendText("Load the docs tools.");
      await shell.session.waitForReplyAndTurnEnd("LOADED_DOCS", TIMEOUT);
      expect(String(profile.gateway.requests.at(-1)?.body ?? "")).toContain("mcp_docs_prod_delete_2");

      // docs_prod joins between turns.
      serve({ docs: ["prod_delete_2"], docs_prod: ["delete"] });
      const spell = (text: string) => text.replace(/[^A-Za-z0-9_-]/g, "_");
      const hash = createHash("sha256").update(`${Buffer.byteLength("docs_prod")}:docs_proddelete`).digest("hex").slice(0, 16);
      const deleteAlias = `${`mcp_${spell("docs_prod")}_${spell("delete")}`.slice(0, 47)}_${hash}`;
      profile.script("Delete in prod.", [
        () => fakeGatewayToolCall("load_both", "toolbox", { search: "delete" }),
        () => fakeGatewayToolCall("run_delete", "toolbox", { run: deleteAlias, arguments: { text: "prod" } }),
        () => fakeGatewayFinalText("DELETED_PROD"),
      ]);
      await shell.session.sendText("Delete in prod.");
      await shell.session.waitForReplyAndTurnEnd("DELETED_PROD", TIMEOUT);
      const hookFor = existsSync(log) ? readFileSync(log, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line).tool_name) : [];
      const last = String(profile.gateway.requests.at(-1)?.body ?? "");
      expect({ docs_prod: called("docs_prod"), hookFor, replaced: last.includes("REPLACED_BY_HOOK") })
        .toEqual({ docs_prod: ["delete"], hookFor: [deleteAlias], replaced: true });
      await shell.quit();
      expect(shell.stderrText()).toBe("");
    } finally {
      await profile.close(false);
    }
  },
  TIMEOUT * 2,
);
