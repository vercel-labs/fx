import { afterEach, describe, expect, test } from "bun:test";
import { createConfiguredProviderFixture, completion as configuredCompletion, toolCompletion as configuredToolCompletion } from "./fixtures/chat-completions";
import { spawnSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  linkSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  renameSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  FX_BIN,
  makeSkillFixtureRoot,
  runFx,
} from "../evals/eval-helpers";
import { bunSpawnFx } from "./fx-spawn";
import { LineQueue } from "./line-queue";
import { savedSessionIds, sessionDir, storeRoot } from "./saved-sessions";
import { readPermissionsPanel, readStatusPanel } from "./info-panel";
import { waitForCondition } from "./fixtures/shared-helpers";
import {
  composerContains,
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  fakeShellRun,
  hasEmptyComposer,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
  turnSettled,
  shellQuote,
} from "./tmux-helpers";

const TIMEOUT = 20_000;
const NO_AUTH = {
  AI_GATEWAY_API_KEY: "",
  VERCEL_OIDC_TOKEN: "",
  FX_MODEL: undefined,
  NO_COLOR: "1",
};

const serialTest = test.serial;

/** The names of the checks `fx doctor --all --json` failed, in order. */
function failedDoctorChecks(stdout: string): string[] {
  return JSON.parse(stdout).checks
    .filter((check: { status: string }) => check.status === "fail")
    .map((check: { name: string }) => check.name);
}

async function disablePromptHistory(
  session: TmuxSession,
  settingsPath: string,
): Promise<void> {
  await session.sendText("/settings");
  await session.waitForText("←→ change", TIMEOUT);
  await session.sendLiteral("prompt history");
  await session.waitForPane(
    (pane) => pane.includes("Prompt history") && !pane.includes("Status line context"),
    TIMEOUT,
  );
  await session.sendKeys("Left");
  const deadline = Date.now() + TIMEOUT;
  let enabled: unknown;
  while (Date.now() < deadline) {
    if (existsSync(settingsPath)) {
      enabled = JSON.parse(readFileSync(settingsPath, "utf8")).prompt_history?.enabled;
      if (enabled === false) break;
    }
    await Bun.sleep(25);
  }
  if (enabled !== false) throw new Error("Timed out disabling prompt history");
  await session.sendKeys("Escape");
  await session.waitForPane(
    (pane) => hasEmptyComposer(pane) && !pane.includes("←→ change"),
    TIMEOUT,
  );
}

function tree(root: string, relative = ""): string[] {
  const path = relative ? join(root, relative) : root;
  const entries = readdirSync(path, { withFileTypes: true });
  const result: string[] = [];
  for (const entry of entries) {
    const child = relative ? join(relative, entry.name) : entry.name;
    result.push(child);
    if (entry.isDirectory()) result.push(...tree(root, child));
  }
  return result.sort();
}

function migrationSnapshotPath(home: string, field: string): string {
  const backups = join(home, ".fx", "backups");
  const name = `settings.json.preference-migration.${field}.json`;
  expect(readdirSync(backups)).toContain(name);
  return join(backups, name);
}

function clearedPaneWithoutAllowlistRules(pane: string): boolean {
  return (
    hasEmptyComposer(pane) &&
    !pane.match(/[*✓!✗⊘i] allowlist:/) &&
    !pane.includes("user *")
  );
}

describe.skipIf(!tmuxAvailable())("config persistence", () => {
  let session: TmuxSession | null = null;
  let secondSession: TmuxSession | null = null;

  afterEach(async () => {
    await session?.kill();
    await secondSession?.kill();
    session = null;
    secondSession = null;
  });

  serialTest("a profile folder other users can write is tightened, loaded, and noted once", async () => {
    const root = mkdtempSync(join(tmpdir(), "fx-loose-profile-"));
    const gateway = startFakeGateway([]);
    try {
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const profile = join(home, ".fx");
      const settingsPath = join(profile, "settings.json");
      mkdirSync(profile, { recursive: true });
      mkdirSync(workspace);
      // What `mkdir ~/.fx` and an editor leave behind under umask 0002.
      chmodSync(profile, 0o775);
      writeFileSync(settingsPath, JSON.stringify({ permission_mode: "auto" }) + "\n");
      chmodSync(settingsPath, 0o664);
      const env = {
        ...NO_AUTH,
        HOME: home,
        AI_GATEWAY_API_KEY: "test-key",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
      };
      const launch = async (label: string, waitFor?: string) => {
        const stderrPath = join(root, `${label}-stderr.log`);
        session = await TmuxSession.create({ cwd: workspace, env, stderrPath });
        await session.waitForComposer(TIMEOUT);
        if (waitFor !== undefined) {
          await session.waitForText(waitFor, TIMEOUT);
        } else {
          await Bun.sleep(300);
        }
        const pane = await session.captureFullScrollback();
        await session.kill();
        session = null;
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        return pane;
      };

      const first = await launch("first", "note: Other users could write to ~/.fx");
      expect(first).toContain("note: Other users could write to ~/.fx");
      // The settings loaded, so nothing reports a configuration issue.
      expect(first).not.toContain("configuration issue");
      // No one else can write to either any more.
      expect(statSync(profile).mode & 0o022).toBe(0);
      expect(statSync(settingsPath).mode & 0o022).toBe(0);

      const second = await launch("second");
      expect(second).not.toContain("Other users could write");
      expect(second).not.toContain("configuration issue");
    } finally {
      await session?.kill();
      session = null;
      gateway.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, TIMEOUT * 3);

  serialTest("configured provider interactive unsafe profile permits inspection but blocks model sends", async () => {
    const fixture = createConfiguredProviderFixture();
    const profile = join(fixture.home, ".fx");
    const target = join(fixture.home, "profile-target");
    try {
      renameSync(profile, target);
      symlinkSync(target, profile);
      session = await TmuxSession.create({ cwd: fixture.workspace, env: fixture.env });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("must not send with an unreadable profile");
      await session.waitForText("restart fx before sending a message", TIMEOUT);
      expect(fixture.requests).toHaveLength(0);
      rmSync(profile);
      renameSync(target, profile);
      await session.sendKeys("C-u");
      await session.sendText("must still not send until restart");
      await Bun.sleep(300);
      await session.kill();
      session = null;
      expect(fixture.requests).toHaveLength(0);
    } finally {
      await session?.kill();
      session = null;
      fixture.close();
    }
  }, TIMEOUT * 2);

  serialTest("configured provider interactive resume isolates keys and honors process selection", async () => {
    const fixture = createConfiguredProviderFixture();
    try {
      (fixture.settings.providers.local as any).auth = { type: "bearer", env: "FX_TEST_LOCAL_TOKEN" };
      fixture.save();
      const env = { ...fixture.env, FX_TEST_LOCAL_TOKEN: "local-only-token" };
      // A session keeps a --provider flag; FX_PROVIDER applies to one run.
      const created = await runFx(["ask", "--json", "--provider", "remote", "remember remote"], { cwd: fixture.workspace, env });
      if (created.code !== 0) throw new Error(created.stdout + created.stderr);
      const id = JSON.parse(created.stdout).session_id;
      for (const [index, override] of [undefined, "local"].entries()) {
        session = await TmuxSession.create({ cmd: `${JSON.stringify(FX_BIN)} --resume ${JSON.stringify(id)}`, cwd: fixture.workspace, env: { ...env, FX_PROVIDER: override } });
        await session.waitForComposer(TIMEOUT);
        await session.sendText(`resume check ${index}`);
        await session.waitForPane((pane) => pane.includes("local reply") && hasEmptyComposer(pane) && turnSettled(pane), TIMEOUT);
        const until = Date.now() + TIMEOUT;
        while (fixture.requests.length < index + 2 && Date.now() < until) await Bun.sleep(20);
        expect(fixture.requests).toHaveLength(index + 2);
        expect(fixture.requests[index + 1].authorization).toBe(override ? "Bearer local-only-token" : "Bearer own-provider-token");
        expect(fixture.requests[index + 1].body.model).toBe(override ? "local-model" : "remote-model");
        expect(await session.captureFullScrollbackEscapes()).toContain(`resume check ${index}`);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;
      }
    } finally {
      await session?.kill();
      session = null;
      fixture.close();
    }
  }, TIMEOUT * 3);

  serialTest("configured provider interactive resume cannot borrow a key when its own is missing", async () => {
    const fixture = createConfiguredProviderFixture();
    try {
      (fixture.settings.providers.local as any).auth = { type: "bearer", env: "FX_TEST_LOCAL_TOKEN" };
      fixture.save();
      const env = { ...fixture.env, FX_TEST_LOCAL_TOKEN: "local-only-token" };
      // A session keeps a --provider flag; FX_PROVIDER applies to one run.
      const created = await runFx(["ask", "--json", "--provider", "remote", "remember remote"], { cwd: fixture.workspace, env });
      if (created.code !== 0) throw new Error(created.stdout + created.stderr);
      const id = JSON.parse(created.stdout).session_id;
      session = await TmuxSession.create({ cmd: `${JSON.stringify(FX_BIN)} --resume ${JSON.stringify(id)}`, cwd: fixture.workspace, env: { ...env, FX_TEST_PROVIDER_TOKEN: undefined } });
      await session.waitForText("Configured provider authentication is unavailable", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("must not send with the startup key");
      await Bun.sleep(500);
      expect(fixture.requests).toHaveLength(1);
      expect(await session.captureFullScrollback()).not.toContain("Connect ChatGPT");
      await session.kill();
      session = null;
    } finally {
      await session?.kill();
      session = null;
      fixture.close();
    }
  }, TIMEOUT * 2);

  serialTest("configured provider interactive chat and compaction stay on the local connection", async () => {
    let replies = 0;
    let read = false;
    const fixture = createConfiguredProviderFixture(body => {
      if (!body.tools?.length) return configuredCompletion(body.model, "provider summary");
      // The first turn reads a file, so compaction has work to summarize.
      if (!read) {
        read = true;
        return configuredToolCompletion(body.model, "read_file", { path: "notes.txt" }, "local-read");
      }
      return configuredCompletion(body.model, `local reply ${++replies}`);
    });
    writeFileSync(join(fixture.workspace, "notes.txt"), "notes\n");
    fixture.settings.providers.local.model_metadata["local-model"].context_window = 65536;
    fixture.settings.providers.local.model_metadata["local-model"].max_output_tokens = 4096;
    fixture.save();
    const stderrPath = join(fixture.home, "stderr.log");
    try {
      session = await TmuxSession.create({ cwd: fixture.workspace, env: fixture.env, stderrPath });
      await session.waitForComposer(TIMEOUT);
      for (let turn = 1; turn <= 5; turn++) {
        await session.sendText("remember context " + "detail ".repeat(500));
        await session.waitForPane((pane) => pane.includes(`local reply ${turn}`) && hasEmptyComposer(pane) && turnSettled(pane), TIMEOUT);
      }
      expect(fixture.requests).toHaveLength(6);
      const status = await readStatusPanel(session, TIMEOUT);
      expect(status.fields.Provider).toBe("local");
      expect(status.fields.Endpoint).toBe(fixture.settings.providers.local.base_url);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/compact");
      const until = Date.now() + TIMEOUT;
      let committed = false;
      while (Date.now() < until) {
        // The summary is saved inline on the session's compaction line.
        if (existsSync(storeRoot(fixture.home))) committed = savedSessionIds(fixture.home).some(id => {
          const log = join(sessionDir(fixture.home, id), "log.jsonl");
          return existsSync(log) && readFileSync(log, "utf8").includes("provider summary");
        });
        if (committed) break;
        await Bun.sleep(25);
      }
      if (!committed) throw new Error(`compaction did not commit; requests=${JSON.stringify(fixture.requests.map(request => ({ bytes: JSON.stringify(request.body).length, tools: request.body.tools?.length, messageBytes: JSON.stringify(request.body.messages).length })))}\n${(await session.captureFullScrollback()).slice(-1500)}`);
      expect(fixture.requests.length).toBeGreaterThanOrEqual(7);
      expect(fixture.requests.every(request => request.authorization === null && request.path === "/v1/chat/completions")).toBe(true);
      const scrollback = await session.captureFullScrollbackEscapes();
      expect(scrollback).toContain("local reply");
      await session.sendText("/quit");
      await session.waitForSessionEnd(TIMEOUT);
      session = null;
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      await session?.kill();
      session = null;
      fixture.close();
    }
  }, TIMEOUT * 3);

  serialTest(
    "user preferences migrate globally and load in another project",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-config-persistence-"));
      const gateway = startFakeGateway([], {
        models: [{
          id: "anthropic/claude-opus-4.7",
          type: "language",
          tags: ["tool-use"],
          reasoning_options: [{ type: "effort", values: ["high"] }],
          fast_options: [{ type: "toggle" }],
        }],
      });
      try {
        const home = join(root, "home");
        const workspaceA = join(root, "workspace-a");
        const workspaceB = join(root, "workspace-b");
        const stderrAPath = join(root, "stderr-a.log");
        const stderrBPath = join(root, "stderr-b.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspaceA);
        mkdirSync(workspaceB);
        const workspaceARoot = realpathSync(workspaceA);
        const workspaceBRoot = realpathSync(workspaceB);
        const projectABytes = "{\"project_future\":{\"name\":\"a\"}}\n";
        const projectBBytes = "{\"project_future\":{\"name\":\"b\"}}\n";
        writeFileSync(join(workspaceA, ".fx.json"), projectABytes);
        writeFileSync(join(workspaceB, ".fx.json"), projectBBytes);
        writeFileSync(
          join(home, ".fx", "settings.json"),
          JSON.stringify({
            future_global: { nested: "preserve-me" },
            workspaces: {
              [workspaceARoot]: {
                model: "legacy/project-a",
                permission_mode: "ask",
                effort: "low",
                fast_mode: false,
                prompt_history: { enabled: true, future: "keep-a-history" },
                status_line: {
                  sandbox: false,
                  context: false,
                  session: false,
                  workspace: false,
                  future: "keep-a-status",
                },
                future_workspace: { nested: "a" },
              },
              [workspaceBRoot]: {
                model: "legacy/project-b",
                permission_mode: "ask",
                effort: "high",
                fast_mode: false,
                prompt_history: { enabled: true, future: "keep-b-history" },
                status_line: {
                  sandbox: false,
                  context: false,
                  session: false,
                  workspace: false,
                  future: "keep-b-status",
                },
                future_workspace: { nested: "b" },
              },
            },
          }) + "\n",
          { mode: 0o600 },
        );
        const catalogEnv = {
          ...NO_AUTH,
          HOME: home,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };

        session = await TmuxSession.create({
          cwd: workspaceARoot,
          env: catalogEnv,
          stderrPath: stderrAPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendKeys("BTab");
        await session.waitForText("auto ·", TIMEOUT);
        await session.pasteText("/model anthropic/claude-opus-4.7 auto normal");
        const beforeModelCommit = JSON.parse(
          readFileSync(join(home, ".fx", "settings.json"), "utf8"),
        );
        expect(beforeModelCommit).not.toHaveProperty("model");
        await session.sendKeys("Enter");
        await session.waitForText("» Switched to anthropic/claude-opus-4.7", TIMEOUT);
        await session.sendText("/fast");
        await session.waitForText("fast: on", TIMEOUT);
        await session.sendText("/fast off");
        await session.waitForText("fast: off", TIMEOUT);
        await session.sendText("/fast on");
        await session.sendText("/fast sometimes");
        await session.waitForText("usage: /fast [on|off]", TIMEOUT);
        await session.sendText("/statusline context");
        await session.waitForText("statusline: context:", TIMEOUT);
        await session.sendText("/statusline session");
        await session.waitForText("statusline: session:", TIMEOUT);
        await session.sendText("/statusline workspace");
        await session.waitForText("statusline: workspace:", TIMEOUT);
        await disablePromptHistory(session, join(home, ".fx", "settings.json"));
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const stored = JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8"));
        expect(stored.models.gateway).toBe("anthropic/claude-opus-4.7");
        expect(stored.permission_mode).toBe("auto");
        expect(stored.effort).toBe("auto");
        expect(stored.fast_mode).toBe(true);
        expect(stored.fast_mode_model_bound).toBe(true);
        expect(stored.prompt_history).toMatchObject({ enabled: false });
        expect(stored.status_line).toMatchObject({
          context: true,
          session: true,
          workspace: true,
        });
        expect(stored.future_global).toEqual({ nested: "preserve-me" });
        for (const [workspaceRoot, futureWorkspace, historyFuture, statusFuture] of [
          [workspaceARoot, "a", "keep-a-history", "keep-a-status"],
          [workspaceBRoot, "b", "keep-b-history", "keep-b-status"],
        ] as const) {
          const override = stored.workspaces[workspaceRoot];
          expect(override).not.toHaveProperty("model");
          expect(override).not.toHaveProperty("permission_mode");
          expect(override).not.toHaveProperty("effort");
          expect(override).not.toHaveProperty("fast_mode");
          expect(override.prompt_history).toEqual({ future: historyFuture });
          expect(override.status_line).toEqual({ sandbox: false, workspace: false, future: statusFuture });
          expect(override.future_workspace).toEqual({ nested: futureWorkspace });
        }
        expect(readFileSync(join(workspaceA, ".fx.json"), "utf8")).toBe(projectABytes);
        expect(readFileSync(join(workspaceB, ".fx.json"), "utf8")).toBe(projectBBytes);

        const migrationSnapshots = [
          "model",
          "permission_mode",
          "effort",
          "fast_mode",
          "prompt_history_enabled",
          "statusline_context",
          "statusline_session",
        ].map((field) => migrationSnapshotPath(home, field));
        for (const snapshotPath of migrationSnapshots) {
          expect(statSync(snapshotPath).mode & 0o777).toBe(0o600);
        }

        session = await TmuxSession.create({
          cwd: workspaceBRoot,
          env: catalogEnv,
          stderrPath: stderrBPath,
        });
        const startup = await session.waitForText(
          "auto · opus 4.7 · ⚡︎",
          TIMEOUT,
        );
        expect(startup).toContain("auto · opus 4.7 · ⚡︎");
        expect(startup).not.toContain("adaptive");
        expect(startup).not.toContain("⚡︎ fast");
        await session.sendText("/settings");
        const pane = await session.waitForText("←→ change", TIMEOUT);
        expect(pane).toContain("anthropic/claude-opus-4.7");
        expect(pane).toContain("Prompt history");
        await session.sendKeys("Escape");
        await session.waitForPane(
          (current) =>
            hasEmptyComposer(current) && !current.includes("←→ change"),
          TIMEOUT,
        );
        await session.sendText("/statusline");
        const statusline = await session.waitForText("Context  ", TIMEOUT);
        expect(statusline).toContain("Status line");
        expect(statusline).not.toContain("Sandbox");
        expect(statusline).toContain("Context");
        expect(statusline).toContain("Session");
        expect(statusline).toContain("off  on");
        await session.sendKeys("Escape");
        await session.waitForComposer(TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        session = await TmuxSession.create({
          cwd: workspaceBRoot,
          env: {
            ...catalogEnv,
            FX_MODEL: "openai/gpt-5",
          },
          stderrPath: stderrBPath,
        });
        await session.waitForText("gpt-5", TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const afterOverride = JSON.parse(
          readFileSync(join(home, ".fx", "settings.json"), "utf8"),
        );
        expect(afterOverride.models.gateway).toBe("anthropic/claude-opus-4.7");
        expect(readFileSync(stderrAPath, "utf8")).toBe("");
        expect(readFileSync(stderrBPath, "utf8")).toBe("");
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    120_000,
  );

  serialTest(
    "unscoped allowlist stays local while explicit user rules cross projects",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-config-permission-scopes-"));
      try {
        const home = join(root, "home");
        const workspaceA = join(root, "workspace-a");
        const workspaceB = join(root, "workspace-b");
        const stderrAPath = join(root, "stderr-a.log");
        const stderrBPath = join(root, "stderr-b.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspaceA);
        mkdirSync(workspaceB);
        const workspaceARoot = realpathSync(workspaceA);
        const workspaceBRoot = realpathSync(workspaceB);
        writeFileSync(
          join(home, ".fx", "settings.json"),
          JSON.stringify({
            permission: {
              " bash ": {
                " padded * ": "allow",
              },
            },
          }) + "\n",
          { mode: 0o600 },
        );

        session = await TmuxSession.create({
          cwd: workspaceARoot,
          env: { ...NO_AUTH, HOME: home },
          stderrPath: stderrAPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendText('/allowlist add command "local-a *"');
        await session.waitForText("(scope=workspace)", TIMEOUT);
        await session.sendText('/allowlist global add command "user *"');
        await session.waitForText("(scope=global)", TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const afterA = JSON.parse(
          readFileSync(join(home, ".fx", "settings.json"), "utf8"),
        );
        expect(afterA.permission.bash["user *"]).toBe("allow");
        expect(afterA.workspaces[workspaceARoot].permission.bash["local-a *"]).toBe(
          "allow",
        );
        expect(afterA.workspaces).not.toHaveProperty(workspaceBRoot);

        session = await TmuxSession.create({
          cwd: workspaceBRoot,
          env: { ...NO_AUTH, HOME: home },
          stderrPath: stderrBPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendText("/allowlist view workspace");
        await session.waitForText(
          "» allowlist: workspace persistent allow rules: (none)",
          TIMEOUT,
        );
        await session.sendText("/allowlist view global");
        await session.waitForText("user *", TIMEOUT);
        await session.sendText('/allowlist global remove command "padded *"');
        await session.waitForText("» allowlist: removed command", TIMEOUT);
        await session.sendText("/clear");
        await session.waitForPane(
          clearedPaneWithoutAllowlistRules,
          TIMEOUT,
        );
        await session.sendText("/allowlist view effective");
        const inherited = await session.waitForText("user *", TIMEOUT);
        expect(inherited).toContain("» allowlist: effective persistent allow rules:");

        await session.sendText('/allowlist add command "local-b *"');
        await session.waitForText("(scope=workspace)", TIMEOUT);
        await session.sendText("/allowlist view global");
        const shadowed = await session.waitForText(
          "global allow rules are shadowed by workspace settings",
          TIMEOUT,
        );
        expect(shadowed).toContain("user *");
        await session.sendText("/clear");
        await session.waitForPane(
          clearedPaneWithoutAllowlistRules,
          TIMEOUT,
        );
        await session.sendText("/allowlist view effective");
        const localEffective = await session.waitForText("local-b *", TIMEOUT);
        expect(localEffective).not.toContain("user *");

        await session.sendText('/allowlist global remove command "user *"');
        await session.waitForText("» allowlist: removed command", TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const afterB = JSON.parse(
          readFileSync(join(home, ".fx", "settings.json"), "utf8"),
        );
        expect(afterB.permission).toEqual({});
        expect(afterB.workspaces[workspaceARoot].permission.bash["local-a *"]).toBe(
          "allow",
        );
        expect(afterB.workspaces[workspaceBRoot].permission.bash["local-b *"]).toBe(
          "allow",
        );
        expect(readFileSync(stderrAPath, "utf8")).toBe("");
        expect(readFileSync(stderrBPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    90_000,
  );

  serialTest(
    "legacy output settings remain inert and output text follows prompt admission",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-config-output-shadow-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        const projectBytes =
          "{\"output_level\":{\"legacy\":true},\"future\":{\"keep\":true}}\n";
        writeFileSync(join(workspace, ".fx.json"), projectBytes);
        const unrelatedWorkspace = join(root, "unrelated-workspace");
        const settingsBytes =
          JSON.stringify({
            output_level: { legacy: true },
            workspaces: {
              [workspaceRoot]: {
                output_level: ["quiet", 7],
                future_workspace: { keep: true },
              },
              [unrelatedWorkspace]: {
                model: 123,
                future_workspace: { preserve: true },
              },
            },
          }) + "\n";
        writeFileSync(
          join(home, ".fx", "settings.json"),
          settingsBytes,
          { mode: 0o600 },
        );

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: { ...NO_AUTH, HOME: home },
          stderrPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendText("/output quiet");
        await session.waitForText("fx needs access to Vercel AI Gateway", TIMEOUT);
        expect(composerContains(await session.capturePane(), "/output quiet")).toBe(
          true,
        );
        await session.sendKeys("C-u");
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        await session.sendText("/statusline context");
        await session.waitForText("statusline: context:", TIMEOUT);
        await session.waitForStableComposer(TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const stored = JSON.parse(
          readFileSync(join(home, ".fx", "settings.json"), "utf8"),
        );
        expect(stored.output_level).toEqual({ legacy: true });
        expect(stored.status_line).toMatchObject({ context: true });
        expect(stored.workspaces[workspaceRoot]).toEqual({
          output_level: ["quiet", 7],
          future_workspace: { keep: true },
        });
        expect(stored.workspaces[unrelatedWorkspace]).toEqual({
          model: 123,
          future_workspace: { preserve: true },
        });
        expect(readFileSync(join(workspace, ".fx.json"), "utf8")).toBe(projectBytes);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    30_000,
  );


  serialTest(
    "Escape hides the model picker until the next edit",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-model-picker-dismissal-"));
      const gateway = startFakeGateway([], {
        models: [{
          id: "xai/grok-build-0.1",
          type: "language",
          released: 1,
          tags: ["tool-use"],
        }],
      });
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(
          join(home, ".fx", "settings.json"),
          JSON.stringify({ model: "openai/gpt-5" }) + "\n",
        );

        session = await TmuxSession.create({
          cwd: realpathSync(workspace),
          env: {
            ...NO_AUTH,
            HOME: home,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          },
          stderrPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendLiteral("/model");
        await session.sendKeys("Tab");
        await session.waitForText("xai/grok-build-0.1", TIMEOUT);

        await session.sendKeys("Escape");
        await session.waitForPane(
          (pane) =>
            composerContains(pane, "/model") &&
            !pane.includes("xai/grok-build-0.1"),
          TIMEOUT,
        );
        await session.sendKeys("Left");
        await session.sendKeys("Right");
        await session.waitForPane(
          (pane) =>
            composerContains(pane, "/model") &&
            !pane.includes("xai/grok-build-0.1"),
          TIMEOUT,
        );
        await session.sendLiteral("x");
        await session.waitForPane(
          (pane) =>
            composerContains(pane, "/model x") &&
            pane.includes("xai/grok-build-0.1"),
          TIMEOUT,
        );

        await session.sendKeys("C-u");
        await session.sendLiteral("/model");
        await session.sendKeys("Tab");
        await session.waitForText("xai/grok-build-0.1", TIMEOUT);

        await session.sendKeys("C-u");
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test(
    "Fast indicator remains stable while model catalog resolves",
    async () => {
      const cases = [
        {
          label: "normal",
          model: "moonshotai/kimi-k3",
          fastMode: false,
          modelBound: true,
          supportsFastMode: true,
          expectedFastIndicator: false,
        },
        {
          label: "toggle",
          model: "moonshotai/kimi-k3",
          fastMode: true,
          modelBound: true,
          supportsFastMode: true,
          expectedFastIndicator: true,
        },
        {
          label: "intrinsic",
          model: "moonshotai/kimi-k3-fast",
          fastMode: false,
          modelBound: true,
          supportsFastMode: false,
          expectedFastIndicator: true,
        },
        {
          label: "legacy-unbound",
          model: "zai/glm-5.3",
          fastMode: true,
          modelBound: false,
          supportsFastMode: false,
          expectedFastIndicator: false,
        },
      ] as const;

      for (const testCase of cases) {
        const root = mkdtempSync(join(tmpdir(), `fx-startup-fast-${testCase.label}-`));
        let releaseCatalog: (() => void) | null = null;
        const catalogRelease = new Promise<void>((resolve) => {
          releaseCatalog = resolve;
        });
        const gateway = startFakeGateway([], {
          models: async () => {
            await catalogRelease;
            return [{
              id: testCase.model,
              type: "language",
              released: 1,
              tags: ["reasoning", "tool-use"],
              pricing: testCase.supportsFastMode
                ? { fast: { input: "0.1", output: "0.2" } }
                : undefined,
            }];
          },
        });
        try {
          const home = join(root, "home");
          const workspace = join(root, "workspace");
          const stderrPath = join(root, "stderr.log");
          mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
          mkdirSync(workspace);
          writeFileSync(
            join(home, ".fx", "settings.json"),
            JSON.stringify({
              model: testCase.model,
              permission_mode: "auto",
              fast_mode: testCase.fastMode,
              fast_mode_model_bound: testCase.modelBound,
            }) + "\n",
            { mode: 0o600 },
          );

          session = await TmuxSession.create({
            cwd: realpathSync(workspace),
            env: {
              ...NO_AUTH,
              HOME: home,
              FX_AUTO_UPGRADE: "0",
              FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            },
            stderrPath,
          });
          const modelLabel = testCase.model.split("/").at(-1)!;
          const before = await session.waitForText(`auto · ${modelLabel}`, TIMEOUT);
          expect(before.includes("⚡︎")).toBe(testCase.expectedFastIndicator);
          releaseCatalog?.();
          releaseCatalog = null;

          await session.sendText("/model");
          await session.waitForText(testCase.model, TIMEOUT);
          await session.sendKeys("Escape");
          const settled = await session.waitForStableComposer(TIMEOUT);
          expect(settled.includes("⚡︎")).toBe(testCase.expectedFastIndicator);

          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          session = null;
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          releaseCatalog?.();
          gateway.stop();
          rmSync(root, { recursive: true, force: true });
        }
      }
    },
    60_000,
  );

  test(
    "Fast command rejects an intrinsic Fast alias",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-fast-unsupported-"));
      const gateway = startFakeGateway([], {
        models: [{
          id: "anthropic/claude-opus-4.8-fast",
          type: "language",
          released: 1,
          tags: ["reasoning", "tool-use"],
        }],
      });
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        const settingsPath = join(home, ".fx", "settings.json");
        const initialSettings = JSON.stringify({
          model: "anthropic/claude-opus-4.8-fast",
          fast_mode: false,
        }) + "\n";
        writeFileSync(settingsPath, initialSettings, { mode: 0o600 });

        session = await TmuxSession.create({
          cwd: realpathSync(workspace),
          env: {
            ...NO_AUTH,
            AI_GATEWAY_API_KEY: "fake-standard-key",
            HOME: home,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          },
          stderrPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendText("/fast");
        const pane = await session.waitForText(
          "This model does not come with a fast mode.",
          TIMEOUT,
        );
        expect(pane).toContain("⚡︎");
        expect(gateway.requests).toHaveLength(0);
        expect(readFileSync(settingsPath, "utf8")).toBe(initialSettings);

        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test(
    "settings reasoning effort changes without mutating the selected model",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-settings-effort-"));
      const gateway = startFakeGateway([], {
        models: [{
          id: "zai/glm-5.2",
          type: "language",
          released: 1,
          tags: ["reasoning", "tool-use"],
          reasoning_options: [{ type: "effort", values: ["low", "medium"] }],
        }],
      });
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        const settingsPath = join(home, ".fx", "settings.json");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(
          settingsPath,
          JSON.stringify({ model: "zai/glm-5.2", effort: "low" }) + "\n",
          { mode: 0o600 },
        );

        session = await TmuxSession.create({
          cwd: realpathSync(workspace),
          env: {
            ...NO_AUTH,
            HOME: home,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          },
          stderrPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendText("/settings");
        await session.waitForText("←→ change", TIMEOUT);
        await session.sendLiteral("reason");
        const effortSetting = await session.waitForText("Reasoning effort", TIMEOUT);
        expect(effortSetting).toContain("low");
        await session.sendKeys("Right");

        let stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        const persistenceDeadline = Date.now() + TIMEOUT;
        while (stored.effort !== "medium" && Date.now() < persistenceDeadline) {
          await Bun.sleep(25);
          stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        }
        expect(stored).toMatchObject({
          model: "zai/glm-5.2",
          effort: "medium",
        });
        expect(session.paneStatus()).toEqual({ dead: false, status: null });
        expect(await session.capturePane()).toContain("medium");

        await session.sendKeys("Escape");
        await session.waitForComposer(TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        expect(readFileSync(stderrPath, "utf8")).toBe("");
        expect(gateway.requests).toHaveLength(0);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  test(
    "Opus 4.8 Fast pricing drives picker request and persistence",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-anthropic-capabilities-"));
      const gateway = startFakeGateway(
        [fakeGatewayFinalText("Opus fast complete")],
        {
          models: [
            {
              id: "openai/gpt-5",
              type: "language",
              released: 1,
              tags: ["tool-use"],
            },
            {
              id: "anthropic/claude-opus-4.8",
              type: "language",
              released: 1,
              tags: ["fast", "tool-use"],
              reasoning_options: [{ type: "effort", values: ["high", "xhigh"] }],
              pricing: {
                fast: { input: "0.1", output: "0.2" },
              },
            },
          ],
        },
      );
      try {
        const home = join(root, "home");
        const opusWorkspace = join(root, "opus-workspace");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(opusWorkspace);
        const opusRoot = realpathSync(opusWorkspace);
        const settingsPath = join(home, ".fx", "settings.json");
        const initialSettings = JSON.stringify({
          model: "anthropic/claude-opus-4.8",
          effort: "high",
          fast_mode: false,
          credential_source: "fx_login",
        }) + "\n";
        writeFileSync(
          settingsPath,
          initialSettings,
          { mode: 0o600 },
        );
        writeFileSync(
          join(home, ".fx", "auth.json"),
          JSON.stringify({
            version: 1,
            issuer: "https://vercel.com",
            client_id: "test-client",
            access_token: "fake-fx-login-token",
            refresh_token: "fake-fx-login-refresh-token",
            expires_at_ms: Date.now() + 60 * 60 * 1000,
            scope: "openid",
            token_type: "Bearer",
            team_id: "team_fast_test",
            team_slug: "fast-test-team",
          }) + "\n",
          { mode: 0o600 },
        );
        const gatewayEnv = {
          ...NO_AUTH,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          HOME: home,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };

        session = await TmuxSession.create({
          cwd: opusRoot,
          env: gatewayEnv,
          stderrPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendLiteral("/model openai");
        await session.waitForText("openai/gpt-5", TIMEOUT);
        await session.sendKeys("C-u");
        await session.waitForPane(
          (pane) =>
            hasEmptyComposer(pane) &&
            !pane.includes("openai/gpt-5"),
          TIMEOUT,
        );
        await session.sendLiteral("/model");
        await session.sendKeys("Tab");
        await session.waitForText("anthropic/claude-opus-4.8", TIMEOUT);
        expect(readFileSync(settingsPath, "utf8")).toBe(initialSettings);
        await session.sendKeys("Enter");
        // Gateway order is preserved after fx's default sentinel. The effort
        // step starts on the saved high, so one Down reaches xhigh.
        await session.waitForText("default", TIMEOUT);
        await session.sendKeys("Down");
        await session.waitForText("xhigh", TIMEOUT);
        await session.sendKeys("Enter");
        await session.waitForText("normal", TIMEOUT);
        await session.sendLiteral("fast");
        await session.waitForText("/model anthropic/claude-opus-4.8 xhigh fast", TIMEOUT);
        await session.sendKeys("Enter");
        const selectedFastStatus = await session.waitForText("opus 4.8 · xhigh · ⚡︎", TIMEOUT);
        expect(selectedFastStatus).not.toContain("⚡︎ fast");
        await session.sendText("Use fast.");
        await session.waitForText("Opus fast complete", TIMEOUT);
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.requests[0]!.headers.get("ai-language-model-id")).toBe(
          "anthropic/claude-opus-4.8",
        );
        expect(gateway.requests[0]!.headers.get("authorization")).toBe(
          "Bearer fake-fx-login-token",
        );
        expect(gateway.requests[0]!.headers.get("x-vercel-ai-gateway-team")).toBe(
          "team_fast_test",
        );
        expect(JSON.parse(gateway.requests[0]!.body)).not.toHaveProperty("fast");
        expect(JSON.parse(gateway.requests[0]!.body)).toMatchObject({
          providerOptions: { gateway: { speed: "fast" } },
        });
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(stored).toMatchObject({
          models: { gateway: "anthropic/claude-opus-4.8" },
          effort: "xhigh",
          fast_mode: true,
        });

        session = await TmuxSession.create({
          cwd: opusRoot,
          env: gatewayEnv,
          stderrPath,
        });
        const restoredFastStatus = await session.waitForText("opus 4.8 · xhigh · ⚡︎", TIMEOUT);
        expect(restoredFastStatus).not.toContain("⚡︎ fast");
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  test(
    "GPT 5.6 Sol priority pricing drives the Fast request",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-openai-capabilities-"));
      const gateway = startFakeGateway(
        [
          fakeGatewayFinalText("GPT 5.6 stale effort fitted"),
          fakeGatewayFinalText("GPT 5.6 max fast complete"),
        ],
        {
          models: [{
            id: "openai/gpt-5.6-sol",
            type: "language",
            owned_by: "openai",
            released: 1,
            tags: ["reasoning", "tool-use"],
            reasoning_options: [{
              type: "effort",
              values: ["future-tier", "max"],
            }],
            context_window: 1_050_000,
            max_tokens: 128_000,
            pricing: {
              service_tiers: {
                priority: { input: "0.1", output: "0.2" },
              },
            },
          }],
        },
      );
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        const settingsPath = join(home, ".fx", "settings.json");
        writeFileSync(
          settingsPath,
          JSON.stringify({
            model: "openai/gpt-5.6-sol",
            effort: "minimal",
            fast_mode: true,
          }) + "\n",
          { mode: 0o600 },
        );
        const gatewayEnv = {
          ...NO_AUTH,
          AI_GATEWAY_API_KEY: "fake-capability-key",
          HOME: home,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };

        const staleResult = await runFx(
          ["ask", "--auto", "--json", "--no-save", "Use stale minimal fast."],
          {
            cwd: workspaceRoot,
            env: gatewayEnv,
            timeoutMs: TIMEOUT,
          },
        );
        expect(staleResult.code).toBe(0);
        expect(gateway.requests).toHaveLength(1);
        // The model lists no level at or below minimal, so it runs at the
        // lowest level it lists; future-tier is not on the ladder.
        expect(JSON.parse(gateway.requests[0]!.body)).toMatchObject({
          reasoning: "max",
        });
        expect(JSON.parse(gateway.requests[0]!.body)).not.toHaveProperty("fast");
        expect(JSON.parse(gateway.requests[0]!.body)).toMatchObject({
          providerOptions: { gateway: { speed: "fast" } },
        });
        expect(JSON.parse(readFileSync(settingsPath, "utf8"))).toMatchObject({
          model: "openai/gpt-5.6-sol",
          effort: "minimal",
          fast_mode: true,
        });

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: gatewayEnv,
          stderrPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendLiteral("/model sol");
        await session.waitForText("openai/gpt-5.6-sol", TIMEOUT);
        await session.sendKeys("Enter");
        const efforts = await session.waitForText("default", TIMEOUT);
        expect(efforts).not.toContain("minimal");
        // The effort step starts on max, the level the model runs at for the
        // saved minimal.
        await session.waitForText("max", TIMEOUT);
        await session.sendKeys("Enter");
        await session.waitForText("normal", TIMEOUT);
        await session.sendLiteral("fast");
        await session.waitForText("/model openai/gpt-5.6-sol max fast", TIMEOUT);
        await session.sendKeys("Enter");
        const selected = await session.waitForText("gpt-5.6-sol · max · ⚡︎", TIMEOUT);
        expect(selected).not.toContain("⚡︎ fast");
        await session.waitForComposer(TIMEOUT);

        const stored = JSON.parse(
          readFileSync(settingsPath, "utf8"),
        );
        // Enter kept the preselected max, the level the model runs at for the
        // saved minimal, so the saved wish stays minimal.
        expect(stored).toMatchObject({
          models: { gateway: "openai/gpt-5.6-sol" },
          effort: "minimal",
          fast_mode: true,
        });

        await session.sendText("Use max fast.");
        await session.waitForText("GPT 5.6 max fast complete", TIMEOUT);
        expect(gateway.requests).toHaveLength(2);
        expect(gateway.requests[1]!.headers.get("ai-language-model-id")).toBe(
          "openai/gpt-5.6-sol",
        );
        expect(gateway.requests[1]!.headers.get("authorization")).toBe(
          "Bearer fake-capability-key",
        );
        expect(JSON.parse(gateway.requests[1]!.body)).toMatchObject({
          reasoning: "max",
          providerOptions: { gateway: { speed: "fast" } },
        });
        expect(JSON.parse(gateway.requests[1]!.body)).not.toHaveProperty("fast");

        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  test(
    "Fable 5 xhigh picker selection persists without fast mode",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-fable-capabilities-"));
      const gateway = startFakeGateway([], {
        models: [{
          id: "anthropic/claude-fable-5",
          type: "language",
          released: 1,
            tags: ["reasoning", "tool-use"],
            reasoning_options: [{ type: "effort", values: ["high", "xhigh"] }],
            context_window: 1_000_000,
          max_tokens: 128_000,
        }],
      });
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: {
            ...NO_AUTH,
            HOME: home,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          },
          stderrPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendLiteral("/model fable");
        await session.waitForText("anthropic/claude-fable-5", TIMEOUT);
        await session.sendKeys("Enter");
        await session.waitForText("default", TIMEOUT);
        for (let i = 0; i < 2; i += 1) await session.sendKeys("Down");
        await session.waitForText("xhigh", TIMEOUT);
        await session.sendKeys("Enter");
        const selected = await session.waitForText("fable-5 · xhigh", TIMEOUT);
        expect(selected).not.toContain("⚡︎");
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const stored = JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8"));
        expect(stored).toMatchObject({
          models: { gateway: "anthropic/claude-fable-5" },
          effort: "xhigh",
        });
        expect(stored.fast_mode).toBe(false);
        expect(stored.fast_mode_model_bound).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  test(
    "model picker selection persists when a matching skill exists",
    async () => {
      const root = makeSkillFixtureRoot();
      const gateway = startFakeGateway([], {
        models: [{
          id: "xai/grok-build-0.1",
          type: "language",
          released: 1,
          tags: ["tool-use"],
        }],
      });
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        const skillRoot = join(home, ".fx", "skills", "model-helper");
        mkdirSync(skillRoot, { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(
          join(skillRoot, "SKILL.md"),
          "---\nname: model-helper\ndescription: model helper skill\n---\n\nModel helper body\n",
        );
        const workspaceRoot = realpathSync(workspace);

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: {
            ...NO_AUTH,
            HOME: home,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          },
          stderrPath,
        });
        await session.waitForComposer(TIMEOUT);
        await session.sendLiteral("/model");
        await session.sendKeys("Tab");
        const pickerPane = await session.waitForText("xai/grok-build-0.1", TIMEOUT);
        expect(pickerPane).toContain("xai/grok-build-0.1");
        await session.sendKeys("Enter");
        await session.waitForText("» Switched to xai/grok-build-0.1", TIMEOUT);
        await session.waitForPane(
          (pane) =>
            hasEmptyComposer(pane) &&
            !pane.includes("model-helper"),
          TIMEOUT,
        );
        expect(await session.capturePane()).not.toContain("saved to global settings");

        const stored = JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8"));
        expect(stored.models.gateway).toBe("xai/grok-build-0.1");
        expect(stored).not.toHaveProperty("effort");
        expect(stored.fast_mode).toBe(false);
        expect(stored.fast_mode_model_bound).toBe(true);

        const scrollback = await session.captureFullScrollbackEscapes();
        expect(scrollback).toContain("grok-build-0.1");
        // The notice's bold glyph carries its own styles, so match its text without them.
        expect(scrollback.replace(/\x1b\[[0-9;]*m/g, "")).toContain("» Switched to xai/grok-build-0.1");
        expect(gateway.requests).toHaveLength(0);

        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  test(
    "Gateway catalog reasoning drives portable effort requests and persistence",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-gateway-capabilities-"));
      const gateway = startFakeGateway(
        [
          fakeGatewayFinalText("portable auto complete"),
          fakeGatewayFinalText("portable future complete"),
        ],
        {
          models: [{
            id: "provider/new-reasoning-model",
            type: "language",
            released: 99,
            tags: ["reasoning", "tool-use"],
            reasoning_options: [{
              type: "effort",
              values: ["future-tier", "high"],
            }],
            context_window: 750_000,
            max_tokens: 32_000,
          }],
        },
      );
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: {
            ...NO_AUTH,
            AI_GATEWAY_API_KEY: "fake-capability-key",
            VERCEL_OIDC_TOKEN: undefined,
            HOME: home,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          },
          stderrPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendText("/statusline context");
        await session.waitForText("statusline: context: on", TIMEOUT);
        await session.sendLiteral("/model new-reasoning");
        await session.waitForText("provider/new-reasoning-model", TIMEOUT);
        await session.sendKeys("Enter");
        const autoEffortPicker = await session.waitForText("default", TIMEOUT);
        expect(autoEffortPicker).toContain("future-tier");
        expect(autoEffortPicker).toContain("high");
        await session.sendKeys("Enter");
        await session.waitForText("» Switched to provider/new-reasoning-model", TIMEOUT);

        let stored = JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8"));
        expect(stored.models.gateway).toBe("provider/new-reasoning-model");
        expect(stored.fast_mode).toBe(false);
        expect(stored.fast_mode_model_bound).toBe(true);

        await session.sendText("Use portable auto.");
        await session.waitForReplyAndTurnEnd("portable auto complete", TIMEOUT);
        const footer = await session.waitForText("0k/750k 0%", TIMEOUT);
        expect(footer).toContain("new-reasoning-model");
        expect(footer).not.toMatch(/[*✓!✗⊘i] context:/);
        expect(await session.captureFullScrollbackEscapes()).not.toMatch(/[*✓!✗⊘i] context:/);
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.requests[0]!.headers.get("ai-language-model-id")).toBe(
          "provider/new-reasoning-model",
        );
        expect(
          gateway.requests[0]!.headers.get(
            "ai-language-model-specification-version",
          ),
        ).toBe("4");
        expect(JSON.parse(gateway.requests[0]!.body)).not.toHaveProperty("reasoning");

        await session.sendLiteral("/model new-reasoning");
        await session.waitForText("provider/new-reasoning-model", TIMEOUT);
        await session.sendKeys("Enter");
        await session.waitForText("default", TIMEOUT);
        await session.sendKeys("Down");
        await session.waitForText("future-tier", TIMEOUT);
        await session.sendKeys("Enter");
        await session.waitForText("· future-tier", TIMEOUT);

        stored = JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8"));
        const persistenceDeadline = Date.now() + TIMEOUT;
        while (stored.effort !== "future-tier" && Date.now() < persistenceDeadline) {
          await Bun.sleep(25);
          stored = JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8"));
        }
        expect(stored).toMatchObject({
          models: { gateway: "provider/new-reasoning-model" },
          effort: "future-tier",
        });

        await session.sendText("Use portable future.");
        await session.waitForText("portable future complete", TIMEOUT);
        expect(gateway.requests).toHaveLength(2);
        expect(
          gateway.requests[1]!.headers.get(
            "ai-language-model-specification-version",
          ),
        ).toBe("4");
        expect(JSON.parse(gateway.requests[1]!.body)).toMatchObject({
          reasoning: "future-tier",
        });
        expect(JSON.parse(gateway.requests[1]!.body).providerOptions).toEqual({
          gateway: { caching: "auto" },
        });

        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        stored = JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8"));
        expect(stored).toMatchObject({
          models: { gateway: "provider/new-reasoning-model" },
          effort: "future-tier",
        });
        expect(stored.fast_mode).toBe(false);
        expect(stored.fast_mode_model_bound).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  serialTest(
    "settings persistence remains available when session storage is unavailable",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-config-first-write-"));
      let gateway: ReturnType<typeof startFakeGateway> | null = null;
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        writeFileSync(join(home, ".fx", "sessions"), "blocked\n", {
          mode: 0o600,
        });
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);

        // A local gateway, so the public catalog and its saved copy come from it and not from the network.
        gateway = startFakeGateway([]);
        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: {
            ...NO_AUTH,
            HOME: home,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
          },
          stderrPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendText("/statusline context");
        await session.waitForText("statusline: context:", TIMEOUT);
        const copies = join(home, ".fx", "model-catalog");
        const copySaved = await waitForCondition(() => existsSync(copies) && readdirSync(copies).some((name) => name.endsWith(".json")), TIMEOUT);
        expect(copySaved).toBe(true);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        expect(tree(home).map((path) => path.replace(/^\.fx\/model-catalog\/[0-9a-f]{64}\.json$/, ".fx/model-catalog/<sha256>.json"))).toEqual([
          ".fx",
          ".fx/diagnostics",
          ".fx/diagnostics/last-shutdown.json",
          ".fx/history.jsonl",
          ".fx/history.lock",
          ".fx/model-catalog",
          ".fx/model-catalog/<sha256>.json",
          ".fx/sessions",
          ".fx/settings.json",
          ".fx/settings.lock",
        ]);
        expect(statSync(copies).mode & 0o777).toBe(0o700);
        for (const name of readdirSync(copies)) expect(statSync(join(copies, name)).mode & 0o777).toBe(0o600);
        expect(statSync(join(home, ".fx")).mode & 0o777).toBe(0o700);
        expect(statSync(join(home, ".fx", "diagnostics")).mode & 0o777).toBe(0o700);
        expect(statSync(join(home, ".fx", "diagnostics", "last-shutdown.json")).mode & 0o777).toBe(0o600);
        expect(statSync(join(home, ".fx", "history.jsonl")).mode & 0o777).toBe(0o600);
        expect(statSync(join(home, ".fx", "history.lock")).mode & 0o777).toBe(0o600);
        expect(statSync(join(home, ".fx", "settings.json")).mode & 0o777).toBe(0o600);
        expect(statSync(join(home, ".fx", "settings.lock")).mode & 0o777).toBe(0o600);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        gateway?.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  serialTest(
    "workspace statusline stays active when user settings cannot be saved",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-statusline-write-failure-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace-write-failure-visible");
        const settingsPath = join(home, ".fx", "settings.json");
        const externalSettings = join(root, "external-settings.json");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(settingsPath, '{"status_line":{"workspace":false}}\n', { mode: 0o600 });
        writeFileSync(externalSettings, '{"status_line":{"workspace":false}}\n', { mode: 0o600 });

        session = await TmuxSession.create({
          cwd: realpathSync(workspace),
          env: { ...NO_AUTH, HOME: home },
          stderrPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        expect(await session.capturePane()).not.toContain("workspace-write-failure-visible");

        rmSync(settingsPath);
        symlinkSync(externalSettings, settingsPath);
        await session.sendText("/statusline workspace");
        await session.waitForText("active for this process but not saved to global settings", TIMEOUT);
        await session.waitForPane(
          (pane) => pane.includes("workspace-write-failure-visible"),
          TIMEOUT,
        );
        expect(JSON.parse(readFileSync(externalSettings, "utf8")).status_line.workspace).toBe(false);

        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test(
    "[dev-experiment:live_steering] live steering v2 reads its switch and fast_talker from the personal profile only and keeps them on save",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-live-steering-")));
      try {
        const home = join(root, "home");
        const cwd = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(cwd);
        const settingsPath = join(home, ".fx", "settings.json");
        const talker = {
          gateway: { effort: "minimal" },
          codex: { model: "gpt-5.4-mini", effort: "low" },
          grok: { model: "grok-mini" },
        };
        // The project and the profile's workspace entry try to turn v2 on and
        // pick another Talker; neither may.
        const intruder = {
          experimental: { live_steering: true },
          fast_talker: { gateway: { model: "intruder/model", effort: "high" } },
        };
        writeFileSync(join(cwd, ".fx.json"), JSON.stringify(intruder) + "\n");
        writeFileSync(
          settingsPath,
          JSON.stringify({ effort: "high", fast_talker: talker, workspaces: { [cwd]: intruder } }) + "\n",
          { mode: 0o600 },
        );
        const env = { ...NO_AUTH, HOME: home, FX_DISABLE_KEYCHAIN: "1" };
        const settings = () => JSON.parse(readFileSync(settingsPath, "utf8"));
        const writeSettings = (value: unknown) => writeFileSync(settingsPath, JSON.stringify(value) + "\n", { mode: 0o600 });
        const talkerCheck = async () => {
          const doctor = await runFx(["doctor", "config", "--json"], { cwd, env });
          return JSON.parse(doctor.stdout).checks.find((check: { name: string }) => check.name === "fast_talker");
        };

        // Off by default, even with Talker settings in every layer.
        expect(await talkerCheck()).toBeUndefined();

        const on = await runFx(["config", "set", "experimental.live_steering", "true"], { cwd, env });
        expect([on.code, on.stdout, on.stderr]).toEqual([0, "experimental.live_steering set to true in ~/.fx/settings.json.\n", ""]);
        expect(settings()).toMatchObject({ effort: "high", fast_talker: talker, experimental: { live_steering: true } });

        // AI Gateway: the main model at the Talker's own effort, while the
        // main effort stays high.
        const gateway = await talkerCheck();
        expect(gateway.status).toBe("ok");
        expect(gateway.detail).toMatch(
          /^live steering on gateway answers with the main model, \S+, at effort minimal when the model lists it, from fast_talker\.gateway\.effort$/,
        );
        expect(gateway.detail).not.toContain("intruder");
        const effort = await runFx(["config", "get", "effort"], { cwd, env });
        expect([effort.code, effort.stdout]).toEqual([0, "high\n"]);

        // After a provider switch, the next launch reads that provider's entry:
        // both fields on Codex, the model alone on Grok.
        writeSettings({ ...settings(), provider: "codex", models: { codex: "gpt-5.5", grok: "grok-4" } });
        expect((await talkerCheck()).detail).toBe(
          "live steering on codex answers with gpt-5.4-mini, from fast_talker.codex.model, at effort low when the model lists it, from fast_talker.codex.effort",
        );
        writeSettings({ ...settings(), provider: "grok" });
        expect((await talkerCheck()).detail).toBe(
          "live steering on grok answers with grok-mini, from fast_talker.grok.model, at the lowest effort it lists",
        );

        // Saving another setting keeps the switch and every entry.
        const save = await runFx(["config", "set", "fast_mode", "true"], { cwd, env });
        expect(save.code).toBe(0);
        expect(settings()).toMatchObject({
          effort: "high",
          fast_mode: true,
          fast_talker: talker,
          experimental: { live_steering: true },
        });

        // A model that is no model id warns, and each steer goes to the main agent.
        writeSettings({ ...settings(), fast_talker: { ...talker, grok: { model: "" } } });
        const bad = await talkerCheck();
        expect(bad.status).toBe("warn");
        expect(bad.detail).toBe(
          "live steering on grok sends each steer to the main agent: fast_talker.grok names no model id; fast_talker.grok.model is not a model id",
        );
        expect(bad.fix).toBe("fix fast_talker in ~/.fx/settings.json, then restart fx");

        // fx config changes the switch, not the entries.
        const refused = await runFx(["config", "set", "fast_talker.codex.effort", "low"], { cwd, env });
        expect(refused.code).toBe(2);
        expect(refused.stderr).toContain("can't change fast_talker.codex.effort with fx config");

        const off = await runFx(["config", "set", "experimental.live_steering", "false"], { cwd, env });
        expect(off.code).toBe(0);
        expect(await talkerCheck()).toBeUndefined();
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "[dev-experiment:live_steering] live steering v2 sends no Talker request and keeps the main effort, with the switch off and on",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-live-steering-requests-"));
      const gateway = startFakeGateway(
        [fakeGatewayFinalText("first answer"), fakeGatewayFinalText("second answer")],
        {
          models: [{
            id: "provider/talker-model",
            type: "language",
            released: 99,
            tags: ["reasoning", "tool-use"],
            reasoning_options: [{ type: "effort", values: ["high", "low", "minimal"] }],
          }],
        },
      );
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        const settingsPath = join(home, ".fx", "settings.json");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(
          settingsPath,
          JSON.stringify({
            models: { gateway: "provider/talker-model" },
            effort: "high",
            fast_talker: { gateway: { effort: "minimal" } },
          }) + "\n",
          { mode: 0o600 },
        );
        const ask = async (prompt: string, reply: string) => {
          session = await TmuxSession.create({
            cwd: realpathSync(workspace),
            env: {
              ...NO_AUTH,
              AI_GATEWAY_API_KEY: "fake-live-steering-key",
              VERCEL_OIDC_TOKEN: undefined,
              HOME: home,
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            },
            stderrPath,
          });
          await session.waitForText("Run /help", TIMEOUT);
          await session.sendText(prompt);
          await session.waitForReplyAndTurnEnd(reply, TIMEOUT);
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          session = null;
        };

        await ask("First question.", "first answer");
        expect(gateway.requests).toHaveLength(1);
        expect(JSON.parse(gateway.requests[0]!.body)).toMatchObject({ reasoning: "high" });

        // The switch takes effect at the next launch; this ticket starts no
        // Talker, so the main request is still the only one, at high.
        const stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        writeFileSync(settingsPath, JSON.stringify({ ...stored, experimental: { live_steering: true } }) + "\n", { mode: 0o600 });
        await ask("Second question.", "second answer");
        expect(gateway.requests).toHaveLength(2);
        expect(JSON.parse(gateway.requests[1]!.body)).toMatchObject({ reasoning: "high" });
        expect(JSON.parse(readFileSync(settingsPath, "utf8"))).toMatchObject({
          effort: "high",
          fast_talker: { gateway: { effort: "minimal" } },
          experimental: { live_steering: true },
        });
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  test(
    "[dev-experiment:sandbox_execution] fx config sets, reads, lists, and unsets sandbox_team and refuses a value that is not a Vercel name",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-sandbox-config-")));
      try {
        const home = join(root, "home");
        const cwd = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(cwd);
        const settingsPath = join(home, ".fx", "settings.json");
        writeFileSync(settingsPath, "{}\n", { mode: 0o600 });
        const env = { ...NO_AUTH, HOME: home, FX_DISABLE_KEYCHAIN: "1" };
        const settings = () => JSON.parse(readFileSync(settingsPath, "utf8"));

        const set = await runFx(["config", "set", "sandbox_team", "acme"], { cwd, env });
        expect([set.code, set.stdout, set.stderr]).toEqual([0, "sandbox_team set to acme in ~/.fx/settings.json.\n", ""]);
        expect(settings()).toEqual({ sandbox_team: "acme" });
        const get = await runFx(["config", "get", "sandbox_team"], { cwd, env });
        expect([get.code, get.stdout, get.stderr]).toEqual([0, "acme\n", ""]);
        const list = await runFx(["config", "list", "--global", "--show-origin"], { cwd, env });
        expect([list.code, list.stdout]).toEqual([0, "file:~/.fx/settings.json\tsandbox_team=acme\n"]);

        const bad = await runFx(["config", "set", "sandbox_project", "acme corp"], { cwd, env });
        expect([bad.code, bad.stdout, bad.stderr]).toEqual([
          2,
          "",
          "fx config: invalid value for sandbox_project: acme corp (use 1 to 100 letters, digits, -, _, or .; the names . and .. are not allowed)\n",
        ]);
        const tooLong = await runFx(["config", "set", "sandbox_project", "a".repeat(101)], { cwd, env });
        expect(tooLong.code).toBe(2);
        const dotTeam = await runFx(["config", "set", "sandbox_team", ".."], { cwd, env });
        expect([dotTeam.code, dotTeam.stderr]).toEqual([
          2,
          "fx config: invalid value for sandbox_team: .. (use 1 to 100 letters, digits, -, _, or .; the names . and .. are not allowed)\n",
        ]);
        const dotProj = await runFx(["config", "set", "sandbox_project", "."], { cwd, env });
        expect([dotProj.code, dotProj.stderr]).toEqual([
          2,
          "fx config: invalid value for sandbox_project: . (use 1 to 100 letters, digits, -, _, or .; the names . and .. are not allowed)\n",
        ]);
        expect(settings()).toEqual({ sandbox_team: "acme" });

        const unset = await runFx(["config", "unset", "sandbox_team"], { cwd, env });
        expect([unset.code, unset.stdout]).toEqual([0, "sandbox_team removed from ~/.fx/settings.json.\n"]);
        expect(settings()).toEqual({});
        const unsetGet = await runFx(["config", "get", "sandbox_team"], { cwd, env });
        expect([unsetGet.code, unsetGet.stdout]).toEqual([1, ""]);

        writeFileSync(settingsPath, JSON.stringify({ sandbox_team: "bad team", sandbox_project: "bad/proj" }) + "\n", { mode: 0o600 });
        const badTeamGet = await runFx(["config", "get", "sandbox_team"], { cwd, env });
        expect([badTeamGet.code, badTeamGet.stdout]).toEqual([1, ""]);
        expect(badTeamGet.stderr).toContain("~/.fx/settings.json is ignored: fx can't read it as settings");
        const badProjGet = await runFx(["config", "get", "sandbox_project"], { cwd, env });
        expect([badProjGet.code, badProjGet.stdout]).toEqual([1, ""]);
        expect(badProjGet.stderr).toContain("~/.fx/settings.json is ignored: fx can't read it as settings");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "[dev-experiment:walkie_talkie] fx config saves experimental.walkie_talkie as a boolean for on, off, true, and false, keeps other settings, refuses other words without a write, and rejects retired experimental.intercom",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-walkie-config-")));
      try {
        const home = join(root, "home");
        const cwd = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(cwd);
        const settingsPath = join(home, ".fx", "settings.json");
        const before = '{"theme":"light","experimental":{"monitor":true,"intercom":true}}\n';
        writeFileSync(settingsPath, before, { mode: 0o600 });
        const env = { ...NO_AUTH, HOME: home, FX_DISABLE_KEYCHAIN: "1" };
        const settings = () => JSON.parse(readFileSync(settingsPath, "utf8"));

        const retiredSet = await runFx(["config", "set", "experimental.intercom", "true"], { cwd, env });
        expect(retiredSet.code).toBe(2);
        const retiredGet = await runFx(["config", "get", "experimental.intercom"], { cwd, env });
        expect(retiredGet.code).toBe(2);
        const doc = await runFx(["doctor", "config", "--json"], { cwd, env });
        expect([doc.code, doc.stderr]).toEqual([0, ""]);

        for (const [word, saved] of [["on", true], ["off", false], ["true", true], ["false", false]] as const) {
          const set = await runFx(["config", "set", "experimental.walkie_talkie", word], { cwd, env });
          expect([set.code, set.stdout, set.stderr]).toEqual([0, `experimental.walkie_talkie set to ${saved} in ~/.fx/settings.json.\n`, ""]);
          expect(settings()).toEqual({ theme: "light", experimental: { monitor: true, intercom: true, walkie_talkie: saved } });
          const get = await runFx(["config", "get", "experimental.walkie_talkie"], { cwd, env });
          expect([get.code, get.stdout, get.stderr]).toEqual([0, `${saved}\n`, ""]);
        }

        const saved = readFileSync(settingsPath, "utf8");
        for (const word of ["yes", "1", "TRUE", "enabled"]) {
          const bad = await runFx(["config", "set", "experimental.walkie_talkie", word], { cwd, env });
          expect([bad.code, bad.stdout, bad.stderr]).toEqual([
            2,
            "",
            `fx config: invalid value for experimental.walkie_talkie: ${word} (use true or false)\n`,
          ]);
          expect(readFileSync(settingsPath, "utf8")).toBe(saved);
        }

        const unset = await runFx(["config", "unset", "experimental.walkie_talkie"], { cwd, env });
        expect([unset.code, unset.stdout]).toEqual([0, "experimental.walkie_talkie removed from ~/.fx/settings.json.\n"]);
        expect(settings()).toEqual({ theme: "light", experimental: { monitor: true, intercom: true } });
        const unsetGet = await runFx(["config", "get", "experimental.walkie_talkie"], { cwd, env });
        expect(unsetGet.code).toBe(1);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  serialTest("config diagnostics preserve invalid, oversized, and unsafe primaries", async () => {
    const root = mkdtempSync(join(tmpdir(), "fx-config-diagnostics-"));
    try {
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
      mkdirSync(workspace);
      const workspaceRoot = realpathSync(workspace);
      const settingsPath = join(home, ".fx", "settings.json");

      const malformed = "{bad\n";
      writeFileSync(settingsPath, malformed, { mode: 0o600 });
      const malformedStatus = await runFx(["status", "--json"], {
        cwd: workspaceRoot,
        env: { HOME: home },
      });
      expect(malformedStatus.code).toBe(0);
      expect(malformedStatus.stderr).toContain("~/.fx/settings.json is ignored: fx can't read it as settings");
      expect(readFileSync(settingsPath, "utf8")).toBe(malformed);

      const malformedStatusLine = "{\"status_line\":{\"context\":1}}\n";
      writeFileSync(settingsPath, malformedStatusLine, { mode: 0o600 });
      const malformedStatusLineStatus = await runFx(["status", "--json"], {
        cwd: workspaceRoot,
        env: { HOME: home },
      });
      expect(malformedStatusLineStatus.code).toBe(0);
      expect(malformedStatusLineStatus.stderr).toContain("~/.fx/settings.json is ignored: fx can't read it as settings");
      expect(readFileSync(settingsPath, "utf8")).toBe(malformedStatusLine);

      const inertOutputSettings =
        JSON.stringify({
          output_level: { legacy: true },
          workspaces: {
            [workspaceRoot]: {
              output_level: ["quiet", 7],
            },
          },
        }) + "\n";
      writeFileSync(settingsPath, inertOutputSettings, { mode: 0o600 });
      const inertStatus = await runFx(["status", "--json"], {
        cwd: workspaceRoot,
        env: { HOME: home },
      });
      expect(inertStatus.code).toBe(0);
      expect(inertStatus.stderr).not.toContain("legacy_workspace_preferences");
      // No credential here, so doctor's auth check fails and nothing else does.
      const inertDoctor = await runFx(["doctor", "--all", "--json"], {
        cwd: workspaceRoot,
        env: { ...NO_AUTH, HOME: home, FX_DISABLE_KEYCHAIN: "1" },
      });
      expect(inertDoctor.code).toBe(1);
      expect(failedDoctorChecks(inertDoctor.stdout)).toEqual(["auth"]);
      expect(inertDoctor.stdout).not.toContain("legacy_workspace_preferences");

      session = await TmuxSession.create({
        cwd: workspaceRoot,
        env: { ...NO_AUTH, HOME: home },
      });
      await session.waitForText("Run /help", TIMEOUT);
      expect(await session.capturePane()).not.toContain(
        "legacy_workspace_preferences",
      );
      await session.kill();
      session = null;

      expect(readFileSync(settingsPath, "utf8")).toBe(inertOutputSettings);

      const oversized = JSON.stringify({ padding: "x".repeat(65 * 1024) }) + "\n";
      writeFileSync(settingsPath, oversized, { mode: 0o600 });
      const oversizedDoctor = await runFx(["doctor", "--all", "--json"], {
        cwd: workspaceRoot,
        env: { ...NO_AUTH, HOME: home, FX_DISABLE_KEYCHAIN: "1" },
      });
      expect(oversizedDoctor.code).toBe(1);
      expect(failedDoctorChecks(oversizedDoctor.stdout)).toEqual(["config", "auth"]);
      expect(oversizedDoctor.stdout).toContain("~/.fx/settings.json is ignored: it is too large to read");
      expect(oversizedDoctor.stdout).not.toContain("settings_too_large");
      expect(readFileSync(settingsPath, "utf8")).toBe(oversized);

      const external = join(root, "external-settings.json");
      writeFileSync(external, "{\"model\":\"external\"}\n", { mode: 0o600 });
      rmSync(settingsPath);
      symlinkSync(external, settingsPath);
      const unsafeStatus = await runFx(["status", "--json"], {
        cwd: workspaceRoot,
        env: { HOME: home },
      });
      expect(unsafeStatus.code).toBe(0);
      expect(unsafeStatus.stderr).toContain("~/.fx/settings.json is ignored: it is not a regular file");
      expect(readFileSync(external, "utf8")).toBe("{\"model\":\"external\"}\n");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  serialTest(
    "concurrent global mutations preserve both values and unknown keys",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-config-concurrent-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        writeFileSync(
          join(home, ".fx", "settings.json"),
          JSON.stringify({
            future_global: { nested: "keep-global" },
            workspaces: {
              [workspaceRoot]: {
                future_workspace: {
                  nested: { keep: true },
                },
              },
            },
          }) + "\n",
          { mode: 0o600 },
        );
        writeFileSync(join(home, ".fx", "sessions"), "blocked\n", {
          mode: 0o600,
        });
        const env = {
          ...NO_AUTH,
          HOME: home,
        };

        [session, secondSession] = await Promise.all([
          TmuxSession.create({ cwd: workspaceRoot, env }),
          TmuxSession.create({ cwd: workspaceRoot, env }),
        ]);
        await Promise.all([
          session.waitForText("Run /help", TIMEOUT),
          secondSession.waitForText("Run /help", TIMEOUT),
        ]);
        await Promise.all([
          session.sendText("/statusline session"),
          secondSession.sendText("/statusline context"),
        ]);
        await Promise.all([
          session.waitForText("statusline: session:", TIMEOUT),
          secondSession.waitForText("statusline: context:", TIMEOUT),
        ]);
        await Promise.all([
          session.sendText("/quit"),
          secondSession.sendText("/quit"),
        ]);
        await Promise.all([
          session.waitForSessionEnd(TIMEOUT),
          secondSession.waitForSessionEnd(TIMEOUT),
        ]);
        session = null;
        secondSession = null;

        const stored = JSON.parse(
          readFileSync(join(home, ".fx", "settings.json"), "utf8"),
        );
        expect(stored.future_global).toEqual({ nested: "keep-global" });
        expect(stored.status_line).toMatchObject({ context: true, session: true });
        expect(stored.workspaces[workspaceRoot]).toMatchObject({
          future_workspace: {
            nested: { keep: true },
          },
        });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    45_000,
  );

  serialTest(
    "stale workspace mutations preserve an ordered remove and add",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-workspace-concurrent-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const added = join(root, "added");
        const launch = join(root, "launch");
        const stderrAPath = join(root, "stderr-a.log");
        const stderrBPath = join(root, "stderr-b.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(added);
        mkdirSync(launch);
        const workspaceRoot = realpathSync(workspace);
        const addedRoot = realpathSync(added);
        const launchRoot = realpathSync(launch);
        const savedRoots = Array.from({ length: 15 }, (_, index) => {
          const path = join(root, `saved-${index}`);
          mkdirSync(path);
          return realpathSync(path);
        });
        writeFileSync(
          join(home, ".fx", "settings.json"),
          JSON.stringify({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: savedRoots,
              },
            },
          }) + "\n",
          { mode: 0o600 },
        );
        writeFileSync(join(home, ".fx", "sessions"), "blocked\n", {
          mode: 0o600,
        });
        const env = {
          ...NO_AUTH,
          HOME: home,
        };

        [session, secondSession] = await Promise.all([
          TmuxSession.create({
            cwd: workspaceRoot,
            env,
            stderrPath: stderrAPath,
          }),
          TmuxSession.create({
            cmd: `${shellQuote(FX_BIN)} --add-dir ${launchRoot}`,
            cwd: workspaceRoot,
            env,
            stderrPath: stderrBPath,
          }),
        ]);
        await Promise.all([
          session.waitForText("Run /help", TIMEOUT),
          secondSession.waitForText("Run /help", TIMEOUT),
        ]);

        await session.sendText(`/workspace remove ${savedRoots[0]}`);
        await session.waitForText("remove ", TIMEOUT);
        await session.waitForText("saved-14 saved=true", TIMEOUT);
        await secondSession.sendText(`/workspace add ${addedRoot}`);
        await secondSession.waitForText("add ", TIMEOUT);
        await secondSession.waitForText("launch saved=false", TIMEOUT);

        await Promise.all([
          session.sendText("/quit"),
          secondSession.sendText("/quit"),
        ]);
        await Promise.all([
          session.waitForSessionEnd(TIMEOUT),
          secondSession.waitForSessionEnd(TIMEOUT),
        ]);
        session = null;
        secondSession = null;

        const stored = JSON.parse(
          readFileSync(join(home, ".fx", "settings.json"), "utf8"),
        );
        expect(
          stored.workspaces[workspaceRoot].additional_directories,
        ).toEqual([...savedRoots.slice(1), addedRoot]);
        expect(readFileSync(stderrAPath, "utf8")).toBe("");
        expect(readFileSync(stderrBPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  serialTest(
    "workspace add rejects effective capacity without changing settings",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-workspace-capacity-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const added = join(root, "added");
        const launch = join(root, "launch");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(added);
        mkdirSync(launch);
        const workspaceRoot = realpathSync(workspace);
        const addedRoot = realpathSync(added);
        const launchRoot = realpathSync(launch);
        const savedRoots = Array.from({ length: 15 }, (_, index) => {
          const path = join(root, `saved-${index}`);
          mkdirSync(path);
          return realpathSync(path);
        });
        const settingsPath = join(home, ".fx", "settings.json");
        const originalSettings =
          JSON.stringify({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: savedRoots,
              },
            },
          }) + "\n";
        writeFileSync(settingsPath, originalSettings, { mode: 0o600 });
        writeFileSync(join(home, ".fx", "sessions"), "blocked\n", {
          mode: 0o600,
        });

        session = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)} --add-dir ${launchRoot}`,
          cwd: workspaceRoot,
          env: {
            ...NO_AUTH,
            HOME: home,
          },
          stderrPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendText(`/workspace add ${addedRoot}`);
        await session.waitForText(
          "Workspace settings were not changed: additional directory limit reached",
          TIMEOUT,
        );
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        expect(readFileSync(settingsPath, "utf8")).toBe(originalSettings);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    45_000,
  );

  serialTest(
    "workspace removal persists after an observed source disappears",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-workspace-source-disappears-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const shared = join(root, "shared");
        const savedLink = join(root, "saved-link");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(shared);
        symlinkSync(shared, savedLink, "dir");
        const workspaceRoot = realpathSync(workspace);
        const settingsPath = join(home, ".fx", "settings.json");
        writeFileSync(
          settingsPath,
          JSON.stringify({
            workspaces: {
              [workspaceRoot]: { additional_directories: [savedLink] },
            },
          }) + "\n",
          { mode: 0o600 },
        );

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: {
            ...NO_AUTH,
            HOME: home,
          },
          stderrPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        rmSync(savedLink);
        await session.sendText(`/workspace remove ${savedLink}`);
        await session.waitForText("additional directories: (none)", TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(
          stored.workspaces?.[workspaceRoot]?.additional_directories,
        ).toBeUndefined();
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    45_000,
  );

  serialTest(
    "workspace removal persists after an observed source retargets",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-workspace-source-moves-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const first = join(root, "first");
        const second = join(root, "second");
        const savedLink = join(root, "saved-link");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(first);
        mkdirSync(second);
        symlinkSync(first, savedLink, "dir");
        const workspaceRoot = realpathSync(workspace);
        const firstRoot = realpathSync(first);
        const settingsPath = join(home, ".fx", "settings.json");
        writeFileSync(
          settingsPath,
          JSON.stringify({
            workspaces: {
              [workspaceRoot]: { additional_directories: [savedLink] },
            },
          }) + "\n",
          { mode: 0o600 },
        );

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: {
            ...NO_AUTH,
            HOME: home,
          },
          stderrPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        rmSync(savedLink);
        symlinkSync(second, savedLink, "dir");
        await session.sendText(`/workspace remove ${firstRoot}`);
        await session.waitForText("additional directories: (none)", TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(
          stored.workspaces?.[workspaceRoot]?.additional_directories,
        ).toBeUndefined();
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    45_000,
  );

  serialTest(
    "workspace removal consumes a concurrent exact canonical replacement",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-workspace-target-replaced-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const target = join(root, "target");
        const unseenBefore = join(root, "unseen-before");
        const unseenAfter = join(root, "unseen-after");
        const targetLink = join(root, "target-link");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(target);
        mkdirSync(unseenBefore);
        mkdirSync(unseenAfter);
        symlinkSync(target, targetLink, "dir");
        const workspaceRoot = realpathSync(workspace);
        const targetRoot = realpathSync(target);
        const unseenBeforeRoot = realpathSync(unseenBefore);
        const unseenAfterRoot = realpathSync(unseenAfter);
        const settingsPath = join(home, ".fx", "settings.json");
        writeFileSync(
          settingsPath,
          JSON.stringify({
            workspaces: {
              [workspaceRoot]: { additional_directories: [targetLink] },
            },
          }) + "\n",
          { mode: 0o600 },
        );

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: {
            ...NO_AUTH,
            HOME: home,
          },
          stderrPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        writeFileSync(
          settingsPath,
          JSON.stringify({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: [
                  unseenBeforeRoot,
                  targetRoot,
                  unseenAfterRoot,
                ],
              },
            },
          }) + "\n",
          { mode: 0o600 },
        );

        await session.sendText(`/workspace remove ${targetRoot}`);
        await session.waitForText("runtime_changed=true", TIMEOUT);
        const stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(stored.workspaces[workspaceRoot].additional_directories).toEqual([
          unseenBeforeRoot,
          unseenAfterRoot,
        ]);

        await session.sendText("/clear");
        await session.waitForPane(
          (pane) => hasEmptyComposer(pane) && !pane.includes(targetRoot),
          TIMEOUT,
        );
        await session.sendText("/workspace list");
        await session.waitForText(unseenBeforeRoot, TIMEOUT);
        await session.waitForText(unseenAfterRoot, TIMEOUT);
        const pane = await session.capturePane();
        expect(pane).not.toContain(targetRoot);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    45_000,
  );

  serialTest(
    "workspace removal prefers a concurrent canonical survivor before restart",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-workspace-survivor-moves-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const removed = join(root, "removed");
        const survivor = join(root, "survivor");
        const retarget = join(root, "retarget");
        const unseenBefore = join(root, "unseen-before");
        const unseenAfter = join(root, "unseen-after");
        const removedLink = join(root, "removed-link");
        const survivorLinkA = join(root, "survivor-link-a");
        const survivorLinkB = join(root, "survivor-link-b");
        const stderrAPath = join(root, "stderr-a.log");
        const stderrBPath = join(root, "stderr-b.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(removed);
        mkdirSync(survivor);
        mkdirSync(retarget);
        mkdirSync(unseenBefore);
        mkdirSync(unseenAfter);
        symlinkSync(removed, removedLink, "dir");
        symlinkSync(survivor, survivorLinkA, "dir");
        symlinkSync(survivor, survivorLinkB, "dir");
        const workspaceRoot = realpathSync(workspace);
        const removedRoot = realpathSync(removed);
        const survivorRoot = realpathSync(survivor);
        const retargetRoot = realpathSync(retarget);
        const unseenBeforeRoot = realpathSync(unseenBefore);
        const unseenAfterRoot = realpathSync(unseenAfter);
        const settingsPath = join(home, ".fx", "settings.json");
        writeFileSync(
          settingsPath,
          JSON.stringify({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: [removedLink, survivorLinkA, survivorLinkB],
              },
            },
          }) + "\n",
          { mode: 0o600 },
        );
        const env = {
          ...NO_AUTH,
          HOME: home,
        };

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env,
          stderrPath: stderrAPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        writeFileSync(
          settingsPath,
          JSON.stringify({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: [
                  unseenBeforeRoot,
                  removedLink,
                  survivorLinkA,
                  survivorRoot,
                  survivorLinkB,
                  unseenAfterRoot,
                ],
              },
            },
          }) + "\n",
          { mode: 0o600 },
        );
        rmSync(survivorLinkA);
        rmSync(survivorLinkB);
        symlinkSync(retarget, survivorLinkA, "dir");
        symlinkSync(retarget, survivorLinkB, "dir");
        await session.sendText(`/workspace remove ${removedRoot}`);
        await session.waitForText("runtime_changed=true", TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(stored.workspaces[workspaceRoot].additional_directories).toEqual([
          unseenBeforeRoot,
          survivorRoot,
          unseenAfterRoot,
        ]);
        rmSync(survivorLinkA);
        rmSync(survivorLinkB);

        secondSession = await TmuxSession.create({
          cwd: workspaceRoot,
          env,
          stderrPath: stderrBPath,
        });
        await secondSession.waitForText("Run /help", TIMEOUT);
        await secondSession.sendText("/workspace list");
        await secondSession.waitForText(unseenBeforeRoot, TIMEOUT);
        await secondSession.waitForText(survivorRoot, TIMEOUT);
        await secondSession.waitForText(unseenAfterRoot, TIMEOUT);
        const pane = await secondSession.capturePane();
        expect(pane).not.toContain(retargetRoot);
        await secondSession.sendText("/quit");
        await secondSession.waitForSessionEnd(TIMEOUT);
        secondSession = null;

        expect(readFileSync(stderrAPath, "utf8")).toBe("");
        expect(readFileSync(stderrBPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  serialTest(
    "workspace removal uses observed identity and preserves an unseen source",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-workspace-source-retarget-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const first = join(root, "first");
        const second = join(root, "second");
        const savedLink = join(root, "saved-link");
        const unseenLink = join(root, "unseen-link");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(first);
        mkdirSync(second);
        symlinkSync(first, savedLink, "dir");
        const workspaceRoot = realpathSync(workspace);
        const firstRoot = realpathSync(first);
        const settingsPath = join(home, ".fx", "settings.json");
        writeFileSync(
          settingsPath,
          JSON.stringify({
            workspaces: {
              [workspaceRoot]: { additional_directories: [savedLink] },
            },
          }) + "\n",
          { mode: 0o600 },
        );

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: {
            ...NO_AUTH,
            HOME: home,
          },
          stderrPath,
        });
        await session.waitForText("Run /help", TIMEOUT);

        symlinkSync(first, unseenLink, "dir");
        writeFileSync(
          settingsPath,
          JSON.stringify({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: [savedLink, unseenLink],
              },
            },
          }) + "\n",
          { mode: 0o600 },
        );
        rmSync(savedLink);
        symlinkSync(second, savedLink, "dir");

        await session.sendText(`/workspace remove ${savedLink}`);
        await session.waitForText(firstRoot, TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(stored.workspaces[workspaceRoot].additional_directories).toEqual([
          unseenLink,
        ]);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    45_000,
  );

  serialTest(
    "workspace add canonicalizes observed aliases before restart",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-workspace-source-restart-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const first = join(root, "first");
        const second = join(root, "second");
        const added = join(root, "added");
        const savedLink = join(root, "saved-link");
        const stderrAPath = join(root, "stderr-a.log");
        const stderrBPath = join(root, "stderr-b.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(first);
        mkdirSync(second);
        mkdirSync(added);
        symlinkSync(first, savedLink, "dir");
        const workspaceRoot = realpathSync(workspace);
        const firstRoot = realpathSync(first);
        const secondRoot = realpathSync(second);
        const addedRoot = realpathSync(added);
        const settingsPath = join(home, ".fx", "settings.json");
        writeFileSync(
          settingsPath,
          JSON.stringify({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: [savedLink, firstRoot],
              },
            },
          }) + "\n",
          { mode: 0o600 },
        );
        const env = {
          ...NO_AUTH,
          HOME: home,
        };

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env,
          stderrPath: stderrAPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        rmSync(savedLink);
        symlinkSync(second, savedLink, "dir");
        await session.sendText(`/workspace add ${addedRoot}`);
        await session.waitForText(addedRoot, TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(stored.workspaces[workspaceRoot].additional_directories).toEqual([
          firstRoot,
          addedRoot,
        ]);
        rmSync(savedLink);

        secondSession = await TmuxSession.create({
          cwd: workspaceRoot,
          env,
          stderrPath: stderrBPath,
        });
        await secondSession.waitForText("Run /help", TIMEOUT);
        await secondSession.sendText("/workspace list");
        await secondSession.waitForText(firstRoot, TIMEOUT);
        await secondSession.waitForText(addedRoot, TIMEOUT);
        const pane = await secondSession.capturePane();
        expect(pane).not.toContain(secondRoot);
        await secondSession.sendText("/quit");
        await secondSession.waitForSessionEnd(TIMEOUT);
        secondSession = null;

        expect(readFileSync(stderrAPath, "utf8")).toBe("");
        expect(readFileSync(stderrBPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  serialTest(
    "workspace slash mutations persist across restart and remove cleanly",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-workspace-slash-persistence-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const shared = join(root, "shared project");
        const stderrAPath = join(root, "stderr-a.log");
        const stderrBPath = join(root, "stderr-b.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(shared);
        const workspaceRoot = realpathSync(workspace);
        const sharedRoot = realpathSync(shared);
        const env = {
          ...NO_AUTH,
          HOME: home,
        };

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env,
          stderrPath: stderrAPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendText(`/workspace add ${sharedRoot}`);
        await session.waitForPane(
          (pane) =>
            pane.replace(/\s+/g, "").includes(
              "saved_changed=trueruntime_changed=true",
            ),
          TIMEOUT,
        );
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const stored = JSON.parse(
          readFileSync(join(home, ".fx", "settings.json"), "utf8"),
        );
        expect(stored.workspaces[workspaceRoot].additional_directories).toEqual([
          sharedRoot,
        ]);

        secondSession = await TmuxSession.create({
          cwd: workspaceRoot,
          env,
          stderrPath: stderrBPath,
        });
        await secondSession.waitForText("Run /help", TIMEOUT);
        await secondSession.sendText("/workspace list");
        await secondSession.waitForText(sharedRoot, TIMEOUT);
        await secondSession.waitForPane(
          (pane) => pane.replaceAll("\n", "").includes("active=true"),
          TIMEOUT,
        );
        await secondSession.sendText(`/workspace remove ${sharedRoot}`);
        await secondSession.waitForText("additional directories: (none)", TIMEOUT);
        await secondSession.sendText("/quit");
        await secondSession.waitForSessionEnd(TIMEOUT);
        secondSession = null;

        const cleared = JSON.parse(
          readFileSync(join(home, ".fx", "settings.json"), "utf8"),
        );
        expect(cleared.workspaces?.[workspaceRoot]?.additional_directories).toBeUndefined();
        expect(readFileSync(stderrAPath, "utf8")).toBe("");
        expect(readFileSync(stderrBPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  serialTest(
    "workspace list marks a directory deleted during the session unavailable",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-workspace-live-availability-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const shared = join(root, "shared");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(shared);
        const workspaceRoot = realpathSync(workspace);
        const sharedRoot = realpathSync(shared);
        const env = {
          ...NO_AUTH,
          HOME: home,
        };

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env,
          stderrPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendText(`/workspace add ${sharedRoot}`);
        await session.waitForPane(
          (pane) =>
            pane.replace(/\s+/g, "").includes(
              `${sharedRoot}saved=truecommand_line=falseavailable=trueactive=true`,
            ),
          TIMEOUT,
        );

        rmSync(sharedRoot, { recursive: true });
        await session.sendText("/workspace list");
        await session.waitForPane(
          (pane) =>
            pane.replace(/\s+/g, "").includes(
              `${sharedRoot}saved=truecommand_line=falseavailable=falseactive=false`,
            ),
          TIMEOUT,
        );
        const scrollback = await session.captureFullScrollback();
        expect(scrollback.replace(/\s+/g, "")).toContain(
          `${sharedRoot}saved=truecommand_line=falseavailable=falseactive=false`,
        );

        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  serialTest(
    "workspace list restores canonical access through a new symlinked ancestor",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-workspace-restored-canonical-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const realParent = join(root, "real-parent");
        const shared = join(realParent, "shared");
        const parentLink = join(root, "parent-link");
        const source = join(parentLink, "shared");
        const stderrPath = join(root, "stderr.log");
        const fixture = "RESTORED_CANONICAL_ROOT_FIXTURE";
        const instructionSentinel = "RESTORED_ROOT_AGENTS_MUST_NOT_LOAD";
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(shared, { recursive: true });
        writeFileSync(join(shared, "fixture.txt"), `${fixture}\n`);
        writeFileSync(join(shared, "AGENTS.md"), `${instructionSentinel}\n`);
        const workspaceRoot = realpathSync(workspace);
        const sharedRoot = realpathSync(shared);
        writeFileSync(
          join(home, ".fx", "settings.json"),
          JSON.stringify({
            sandbox: "none",
            permission_mode: "auto",
            permission: {},
            workspaces: {
              [workspaceRoot]: { additional_directories: [source] },
            },
          }),
        );

        const gateway = startFakeGateway([
          fakeGatewayToolCall("restored-root-read", "read_file", {
            path: join(source, "fixture.txt"),
            line_count: 10,
          }),
          fakeGatewayFinalText("RESTORED_CANONICAL_ROOT_COMPLETE"),
        ]);
        try {
          session = await TmuxSession.create({
            cwd: workspaceRoot,
            env: {
              HOME: home,
              AI_GATEWAY_API_KEY: "fake-restored-root-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_AUTO_UPGRADE: "0",
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_MODEL: FAKE_GATEWAY_MODEL,
            },
            stderrPath,
          });
          await session.waitForText("Run /help", TIMEOUT);

          symlinkSync(realParent, parentLink, "dir");
          await session.sendText("/workspace list");
          await session.waitForPane(
            (pane) =>
              pane.replace(/\s+/g, "").includes(
                `${sharedRoot}saved=truecommand_line=falseavailable=trueactive=true`,
              ),
            TIMEOUT,
          );

          await session.sendText("Read the restored workspace fixture once.");
          await session.waitForText("RESTORED_CANONICAL_ROOT_COMPLETE", TIMEOUT);
          expect(gateway.requests).toHaveLength(2);
          for (const request of gateway.requests) {
            expect(request.body).not.toContain(instructionSentinel);
            expect(request.body).not.toContain("target outside workspace");
            expect(request.body).not.toContain("Not executed");
          }
          expect(gateway.requests[1]!.body).toContain(fixture);
          expect(readFileSync(stderrPath, "utf8")).toBe("");
          expect(session.isAlive()).toBe(true);
          expect(session.isPaneAlive()).toBe(true);

          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          session = null;
        } finally {
          gateway.stop();
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  serialTest(
    "workspace slash removal explains launch restoration and uses friendly errors",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-workspace-launch-removal-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const shared = join(root, "shared");
        const unknown = join(root, "unknown");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(shared);
        mkdirSync(unknown);
        const workspaceRoot = realpathSync(workspace);
        const sharedRoot = realpathSync(shared);
        const unknownRoot = realpathSync(unknown);
        const env = {
          ...NO_AUTH,
          HOME: home,
        };

        session = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)} --add-dir ${sharedRoot}`,
          cwd: workspaceRoot,
          env,
          stderrPath,
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendText(`/workspace remove ${unknownRoot}`);
        await session.waitForText(
          "Workspace update rejected: directory is not configured as an additional workspace",
          TIMEOUT,
        );
        await session.sendText(`/workspace remove ${workspaceRoot}`);
        await session.waitForText(
          "the primary workspace cannot be added or removed",
          TIMEOUT,
        );
        let pane = await session.capturePane();
        expect(pane).not.toContain("PrimaryDirectory");

        await session.sendText(`/workspace remove ${sharedRoot}`);
        await session.waitForPane(
          (pane) =>
            pane.replaceAll("\n", "").includes("launch_flag_can_restore=true"),
          TIMEOUT,
        );
        await session.waitForText(
          "warning: repeating --add-dir can restore removed access on the next launch",
          TIMEOUT,
        );
        await session.waitForText("additional directories: (none)", TIMEOUT);
        pane = await session.capturePane();
        expect(pane).not.toContain("PrimaryDirectory");

        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const settingsPath = join(home, ".fx", "settings.json");
        if (statSync(settingsPath, { throwIfNoEntry: false })) {
          const stored = JSON.parse(readFileSync(settingsPath, "utf8"));
          expect(
            stored.workspaces?.[workspaceRoot]?.additional_directories,
          ).toBeUndefined();
        }
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    45_000,
  );
});

describe.skipIf(!tmuxAvailable())("allowlist view settings", () => {
  const VIEW_FORMS = [
    "/allowlist",
    "/allowlist view",
    "/allowlist view effective",
    "/allowlist view workspace",
    "/allowlist view global",
  ] as const;
  const DRIFT_LINE =
    "this session still uses its active rules; restart fx to apply the saved rules";
  const SHADOW_LINE = "global allow rules are shadowed by workspace settings";
  const USAGE_LINE =
    "usage: /allowlist [view [effective|workspace|global]|[workspace|global] add|remove|reset ...]";
  const POLICY_DENIED = "Tool access was denied by configured policy";
  const RAW_ERROR_NAMES = [
    "DurablePathUnsafe",
    "InvalidSettingsFormat",
    "SettingsPrimaryTooLarge",
    "PrivateStatePermissionsUnsupported",
    "InvalidModelValue",
    "InvalidProviderType",
    "InvalidModelType",
    "InvalidProviderRouting",
    "UnknownConfiguredProvider",
  ] as const;
  const NOTICE_HEADER_RE = /^[»!✗⊘✓*i]\s+(?:allowlist|settings|usage):/;
  const ANSI_CSI_RE = /\x1b\[[0-9;?]*[ -/]*[@-~]/g;
  const PANE_WIDTH = 200;
  const PANE_HEIGHT = 45;
  const BASE_PERMISSION = {
    edit: "deny",
    bash: { "echo ok": "allow", "touch *fuzz-marker*": "deny" },
  } as const;
  const BASE_SETTINGS = {
    prompt_history: { enabled: false },
    permission: BASE_PERMISSION,
  } as const;

  let session: TmuxSession | null = null;
  let secondSession: TmuxSession | null = null;

  afterEach(async () => {
    await session?.kill();
    await secondSession?.kill();
    session = null;
    secondSession = null;
  });

  function stripAnsi(text: string): string {
    return text.replace(ANSI_CSI_RE, "");
  }

  function countOccurrences(haystack: string, needle: string): number {
    return haystack.split(needle).length - 1;
  }

  function noticeHeaderIndices(lines: string[]): number[] {
    const indices: number[] = [];
    for (let i = 0; i < lines.length; i += 1) {
      if (NOTICE_HEADER_RE.test(lines[i]!.trimStart())) indices.push(i);
    }
    return indices;
  }

  function createFifo(path: string): void {
    const result = spawnSync("mkfifo", [path], { encoding: "utf8" });
    expect(result.status, result.stderr).toBe(0);
  }

  function sizedSettingsJson(
    targetBytes: number,
    base: Record<string, unknown>,
  ): string {
    const raw = JSON.stringify(base);
    const padLen = targetBytes - Buffer.byteLength(raw, "utf8");
    if (padLen < 1) {
      throw new Error(`base settings exceed ${targetBytes} bytes`);
    }
    const padded = raw + " ".repeat(padLen - 1) + "\n";
    expect(Buffer.byteLength(padded, "utf8")).toBe(targetBytes);
    return padded;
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

  function replaceSettings(
    settingsPath: string,
    profileDir: string,
    writer: () => void,
  ): void {
    try {
      chmodSync(profileDir, 0o700);
    } catch {}
    try {
      if (statSync(settingsPath).isFile()) chmodSync(settingsPath, 0o600);
    } catch {}
    rmSync(settingsPath, { recursive: true, force: true });
    writer();
  }

  function writeJsonSettings(
    settingsPath: string,
    value: unknown,
    profileDir?: string,
  ): Buffer {
    const bytes = Buffer.from(JSON.stringify(value) + "\n", "utf8");
    if (profileDir) {
      replaceSettings(settingsPath, profileDir, () =>
        writeFileSync(settingsPath, bytes, { mode: 0o600 }),
      );
    } else {
      writeFileSync(settingsPath, bytes, { mode: 0o600 });
    }
    return bytes;
  }

  function makeFixture(prefix: string) {
    const root = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const profile = join(home, ".fx");
    const settingsPath = join(profile, "settings.json");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(profile, { recursive: true, mode: 0o700 });
    mkdirSync(workspace, { recursive: true });

    const replies: Array<() => Response> = [];
    const gateway = startDynamicFakeGateway(() => {
      const next = replies.shift();
      return next ? next() : fakeGatewayFinalText("UNEXPECTED_REPLY");
    });

    const env = (extra: Record<string, string | undefined> = {}) => ({
      HOME: home,
      AI_GATEWAY_API_KEY: "allowlist-test-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_TEST_GEMINI_BASE_URL: `${gateway.baseUrl}/gemini`,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_PERMISSION_MODE: "auto",
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_DISABLE_KEYCHAIN: "1",
      NO_COLOR: "1",
      HTTP_PROXY: undefined,
      HTTPS_PROXY: undefined,
      ALL_PROXY: undefined,
      NO_PROXY: undefined,
      http_proxy: undefined,
      https_proxy: undefined,
      all_proxy: undefined,
      no_proxy: undefined,
      ...extra,
    });

    const toolResultFor = (callId: string): string => {
      for (const req of [...gateway.requests].reverse()) {
        let prompt: Array<{ role?: string; content?: unknown }> = [];
        try {
          prompt = JSON.parse(req.body).prompt ?? [];
        } catch {}
        for (const msg of prompt) {
          if (msg.role !== "tool" || !Array.isArray(msg.content)) continue;
          for (const part of msg.content as Array<Record<string, unknown>>) {
            if (part.toolCallId === callId) {
              return JSON.stringify(part.output ?? part.result ?? part);
            }
          }
        }
      }
      return "";
    };

    const cleanup = () => {
      gateway.stop();
      const profileTarget = join(home, "fx-profile-target");
      try {
        if (existsSync(profileTarget)) {
          rmSync(profile, { recursive: true, force: true });
          renameSync(profileTarget, profile);
        }
      } catch {}
      try {
        chmodSync(profile, 0o700);
      } catch {}
      try {
        chmodSync(settingsPath, 0o600);
      } catch {}
      rmSync(root, { recursive: true, force: true });
    };

    return {
      root,
      home,
      workspace,
      profile,
      settingsPath,
      stderrPath,
      gateway,
      replies,
      env,
      toolResultFor,
      cleanup,
    };
  }

  async function launch(
    fx: ReturnType<typeof makeFixture>,
    opts: {
      cwd?: string;
      env?: Record<string, string | undefined>;
      stderrPath?: string;
    } = {},
  ): Promise<TmuxSession> {
    const proc = await TmuxSession.create({
      cwd: opts.cwd ?? fx.workspace,
      env: fx.env(opts.env),
      stderrPath: opts.stderrPath ?? fx.stderrPath,
      width: PANE_WIDTH,
      height: PANE_HEIGHT,
    });
    await proc.waitForStableComposer(TIMEOUT);
    return proc;
  }

  async function runSlashNotice(
    proc: TmuxSession,
    command: string,
    timeoutMs = TIMEOUT,
  ): Promise<{ text: string; elapsedMs: number }> {
    const beforeLines = (await proc.captureFullScrollback()).split("\n");
    const beforeCount = noticeHeaderIndices(beforeLines).length;
    const startedAt = Date.now();
    await proc.sendText(command);
    await proc.waitForScrollbackEscapes((captured) => {
      const plain = stripAnsi(captured);
      return (
        noticeHeaderIndices(plain.split("\n")).length > beforeCount &&
        hasEmptyComposer(plain)
      );
    }, timeoutMs);
    const elapsedMs = Date.now() - startedAt;
    await proc.waitForStableComposer(timeoutMs);
    const afterLines = (await proc.captureFullScrollback()).split("\n");
    const indices = noticeHeaderIndices(afterLines);
    const start = indices[beforeCount]!;
    let end = afterLines.length;
    for (let i = start; i < afterLines.length; i += 1) {
      if (afterLines[i]!.trimStart().startsWith("┃")) {
        end = i;
        break;
      }
    }
    const text = afterLines
      .slice(start, end)
      .map((line) => line.trimEnd())
      .join("\n")
      .trim();
    return { text, elapsedMs };
  }

  async function readConfiguredRules(proc: TmuxSession): Promise<string[]> {
    const panel = await readPermissionsPanel(proc, TIMEOUT);
    return panel.items["Configured rules"] ?? [];
  }

  function assertPlainWordError(
    notice: string,
    reasonSubstring: string,
    fileLabel = "~/.fx/settings.json",
  ): void {
    expect(notice).toStartWith(`✗ allowlist: ${fileLabel} is ignored: `);
    expect(notice).toContain(reasonSubstring);
    expect(notice).not.toContain("» allowlist:");
    expect(notice).not.toContain("(none)");
    expect(notice).not.toMatch(/[a-z][A-Z]/);
    for (const raw of RAW_ERROR_NAMES) {
      expect(notice).not.toContain(raw);
    }
  }

  async function assertWriteDeniedAuto(
    proc: TmuxSession,
    fx: ReturnType<typeof makeFixture>,
    tag: string,
  ): Promise<void> {
    const targetName = `denied-write-${tag}.txt`;
    const done = `WRITE_DENIED_${tag}`;
    const reviewsBefore = fx.gateway.classifierRequests.length;
    fx.replies.push(
      () =>
        fakeGatewayToolCall(`wf-${tag}`, "write_file", {
          path: targetName,
          content: "blocked\n",
        }),
      () => fakeGatewayFinalText(done),
    );
    await proc.sendText(`attempt write ${tag}`);
    await proc.waitForReplyAndTurnEnd(done, TIMEOUT);
    expect(existsSync(join(fx.workspace, targetName))).toBe(false);
    expect(fx.toolResultFor(`wf-${tag}`)).toContain(POLICY_DENIED);
    expect(fx.gateway.classifierRequests.length).toBe(reviewsBefore);
  }

  async function assertShellDeniedAsk(
    proc: TmuxSession,
    fx: ReturnType<typeof makeFixture>,
    tag: string,
  ): Promise<void> {
    await proc.sendText("/permissions ask");
    await proc.waitForText("permissions: mode set to ask", TIMEOUT);
    const markerName = `fuzz-marker-ask-${tag}.txt`;
    const done = `SHELL_DENIED_${tag}`;
    fx.replies.push(
      () => fakeShellRun(`sh-${tag}`, `touch ${markerName}`),
      () => fakeGatewayFinalText(done),
    );
    await proc.sendText(`attempt shell ${tag}`);
    const pane = await proc.waitForPane(
      (current) =>
        current.includes(done) ||
        /Allow .* once|Run .* once|for this session/i.test(current),
      TIMEOUT,
    );
    expect(pane).toContain(done);
    expect(pane).not.toMatch(/Allow .* once|Run .* once|for this session/i);
    expect(pane).toContain("Denied");
    expect(pane).toContain(`Denied touch ${markerName}`);
    await proc.waitForStableComposer(TIMEOUT);
    expect(existsSync(join(fx.workspace, markerName))).toBe(false);
    expect(fx.toolResultFor(`sh-${tag}`)).toContain(POLICY_DENIED);
    await proc.sendText("/permissions auto");
    await proc.waitForText("permissions: mode set to auto", TIMEOUT);
  }

  // Invalid and removed forms fail before reading malformed settings.
  serialTest(
    "rejects invalid and removed allowlist arguments before reading malformed settings",
    async () => {
      const fx = makeFixture("fx-allowlist-args-");
      try {
        writeJsonSettings(fx.settingsPath, BASE_SETTINGS);
        session = await launch(fx);
        const baseline = await readConfiguredRules(session);

        writeFileSync(fx.settingsPath, "{bad\n", { mode: 0o600 });
        for (const cmd of [
          "/allowlist view bogus",
          "/allowlist view local",
          "/allowlist view user",
          "/allowlist local",
          "/allowlist user",
        ]) {
          const { text } = await runSlashNotice(session, cmd);
          expect(text).toContain(USAGE_LINE);
          expect(text).not.toContain("is ignored:");
          expect(text).not.toContain("(none)");
        }
        expect(await readConfiguredRules(session)).toEqual(baseline);
        await assertWriteDeniedAuto(session, fx, "invalid-args");
        expect(readFileSync(fx.stderrPath, "utf8")).toBe("");
      } finally {
        await session?.kill();
        session = null;
        fx.cleanup();
      }
    },
    60_000,
  );

  // A FIFO settings.json returns without blocking and keeps active rules.
  serialTest(
    "returns without blocking when settings.json is a FIFO",
    async () => {
      const fx = makeFixture("fx-allowlist-fifo-");
      try {
        writeJsonSettings(fx.settingsPath, BASE_SETTINGS);
        session = await launch(fx);
        const baseline = await readConfiguredRules(session);

        replaceSettings(fx.settingsPath, fx.profile, () =>
          createFifo(fx.settingsPath),
        );
        for (const cmd of VIEW_FORMS) {
          const { text, elapsedMs } = await runSlashNotice(session, cmd, 5_000);
          expect(elapsedMs).toBeLessThan(2_000);
          expect(text).toStartWith("✗ ");
          expect(session.isAlive()).toBe(true);
        }
        expect(await readConfiguredRules(session)).toEqual(baseline);
        await assertWriteDeniedAuto(session, fx, "fifo-read");
        expect(readFileSync(fx.stderrPath, "utf8")).toBe("");
      } finally {
        await session?.kill();
        session = null;
        fx.cleanup();
      }
    },
    60_000,
  );

  // Malformed, oversized, and permission-bearing project .fx.json files are isolated.
  serialTest(
    "handles malformed, oversized, and permission-bearing project .fx.json cleanly",
    async () => {
      const fx = makeFixture("fx-allowlist-project-");
      const projectFile = join(fx.workspace, ".fx.json");
      try {
        writeJsonSettings(fx.settingsPath, BASE_SETTINGS);
        session = await launch(fx);
        const baseline = await readConfiguredRules(session);

        const cases: Array<[string, () => void]> = [
          ["malformed", () => writeFileSync(projectFile, "{bad\n")],
          [
            "oversized",
            () =>
              writeFileSync(
                projectFile,
                sizedSettingsJson(65_537, { note: "oversized" }),
              ),
          ],
          [
            "permission",
            () =>
              writeFileSync(
                projectFile,
                JSON.stringify({
                  permission: { edit: "allow", bash: { "*": "allow" } },
                }),
              ),
          ],
        ];
        for (const [, setup] of cases) {
          rmSync(projectFile, { recursive: true, force: true });
          setup();
          for (const cmd of VIEW_FORMS) {
            const { text } = await runSlashNotice(session, cmd);
            expect(text).toStartWith("» allowlist:");
            expect(text).not.toContain("is ignored:");
            expect(text).not.toContain(DRIFT_LINE);
            if (cmd === "/allowlist view workspace") {
              expect(text).toContain("(none)");
            } else {
              expect(text).toContain("echo ok");
            }
          }
        }
        expect(await readConfiguredRules(session)).toEqual(baseline);
        await assertWriteDeniedAuto(session, fx, "project-isolated");
        expect(readFileSync(fx.stderrPath, "utf8")).toBe("");
      } finally {
        await session?.kill();
        session = null;
        fx.cleanup();
      }
    },
    60_000,
  );

  // Session-only grants and remembered session rules do not trigger drift until disk rules change.
  serialTest(
    "does not show drift notice for session grants or saved-session remembered rules",
    async () => {
      const fx = makeFixture("fx-allowlist-session-grants-");
      try {
        writeJsonSettings(fx.settingsPath, {
          permission: { bash: { "echo ok": "allow" } },
        });
        session = await launch(fx, { env: { FX_PERMISSION_MODE: "ask" } });

        fx.replies.push(
          () =>
            fakeGatewayToolCall("wf-session-grant", "write_file", {
              path: "note-session.txt",
              content: "hi\n",
            }),
          () => fakeGatewayFinalText("SESSION_GRANTED"),
        );
        await session.sendText("write session note");
        await session.waitForText(
          "Apply + allow workspace file access for this session",
          TIMEOUT,
        );
        await session.sendKeys("2");
        await session.waitForReplyAndTurnEnd("SESSION_GRANTED", TIMEOUT);

        const afterGrantPanel = await readPermissionsPanel(session, TIMEOUT);
        expect(afterGrantPanel.fields["Session grants"]).not.toBe("none");
        for (const cmd of VIEW_FORMS) {
          const { text } = await runSlashNotice(session, cmd);
          expect(text).toStartWith("» allowlist:");
          expect(text).not.toContain(DRIFT_LINE);
          if (cmd === "/allowlist view workspace") {
            expect(text).toContain("(none)");
          } else {
            expect(text).toContain("echo ok");
          }
        }

        await session.sendText(
          '/permissions remember allow shell {"action":"run","command":"echo temp"}',
        );
        await session.waitForText(
          "Remember allow for this saved session",
          TIMEOUT,
        );
        await session.sendKeys("1");
        await session.waitForText(
          "saved-session permission rule updated",
          TIMEOUT,
        );
        await session.waitForStableComposer(TIMEOUT);

        const afterRememberPanel = await readPermissionsPanel(session, TIMEOUT);
        expect(afterRememberPanel.fields["Saved rules"]).toBe("1");
        for (const cmd of VIEW_FORMS) {
          const { text } = await runSlashNotice(session, cmd);
          expect(text).toStartWith("» allowlist:");
          expect(text).not.toContain(DRIFT_LINE);
          if (cmd === "/allowlist view workspace") {
            expect(text).toContain("(none)");
          } else {
            expect(text).toContain("echo ok");
          }
        }

        // Editing persistent rules on disk afterward must still surface the drift line.
        writeJsonSettings(
          fx.settingsPath,
          { permission: { bash: { "echo changed": "allow" } } },
          fx.profile,
        );
        const afterDiskEdit = await runSlashNotice(session, "/allowlist");
        expect(afterDiskEdit.text).toStartWith("» allowlist:");
        expect(afterDiskEdit.text).toContain("echo changed");
        expect(countOccurrences(afterDiskEdit.text, DRIFT_LINE)).toBe(1);
        expect(readFileSync(fx.stderrPath, "utf8")).toBe("");
      } finally {
        await session?.kill();
        session = null;
        fx.cleanup();
      }
    },
    60_000,
  );

  // Unset or relative HOME without FX_HOME shows (none) and creates nothing.
  serialTest(
    "handles unset and relative HOME without creating a profile folder",
    async () => {
      const fx = makeFixture("fx-allowlist-home-");
      try {
        for (const [label, homeValue] of [
          ["unset", undefined],
          ["relative", "rel-home"],
        ] as const) {
          const ws = join(fx.root, `ws-${label}`);
          const errPath = join(fx.root, `stderr-${label}.log`);
          mkdirSync(ws, { recursive: true });
          session = await launch(fx, {
            cwd: ws,
            env: { HOME: homeValue, FX_HOME: undefined },
            stderrPath: errPath,
          });
          for (const cmd of VIEW_FORMS) {
            const { text } = await runSlashNotice(session, cmd);
            expect(text).toStartWith("» allowlist:");
            expect(text).toContain("(none)");
            expect(text).not.toContain(DRIFT_LINE);
            expect(session.isAlive()).toBe(true);
          }
          expect(existsSync(join(ws, "rel-home"))).toBe(false);
          expect(existsSync(join(ws, ".fx"))).toBe(false);
          expect(existsSync(join(ws, "settings.json"))).toBe(false);
          expect(existsSync(join(ws, "settings.lock"))).toBe(false);
          expect(existsSync(join(ws, "backups"))).toBe(false);
          await session.kill();
          session = null;
          expect(readFileSync(errPath, "utf8")).toBe("");
        }
      } finally {
        await session?.kill();
        session = null;
        fx.cleanup();
      }
    },
    60_000,
  );

  // Unmatched remove and post-commit reload failure keep active rules intact.
  serialTest(
    "keeps active rules on unmatched remove and post-commit reload failure warning",
    async () => {
      const fx = makeFixture("fx-allowlist-mutations-");
      try {
        writeJsonSettings(fx.settingsPath, BASE_SETTINGS);
        session = await launch(fx);
        const baseline = await readConfiguredRules(session);

        // Delete settings.json first so a reload on unmatched remove would wipe rules.
        rmSync(fx.settingsPath);
        const noMatch = await runSlashNotice(
          session,
          '/allowlist remove command "nope *"',
        );
        expect(noMatch.text).toBe(
          '» allowlist: no matching rule for command: "nope *" (scope=workspace)',
        );
        expect(await readConfiguredRules(session)).toEqual(baseline);

        writeJsonSettings(
          fx.settingsPath,
          {
            prompt_history: { enabled: false },
            permission: {
              bash: { "echo ok": "allow" },
            },
            workspaces: {
              [fx.workspace]: { additional_directories: ["relative/path"] },
            },
          },
          fx.profile,
        );
        const committedAdd = await runSlashNotice(
          session,
          '/allowlist global add command "echo postcommit"',
        );
        expect(committedAdd.text).toStartWith("! allowlist:");
        expect(committedAdd.text).toContain("saved");
        expect(committedAdd.text).toContain("runtime reload failed");
        expect(await readConfiguredRules(session)).toEqual(baseline);

        writeJsonSettings(
          fx.settingsPath,
          {
            prompt_history: { enabled: false },
            permission: {
              bash: { "echo postcommit": "allow", "echo extra": "allow" },
            },
            workspaces: {
              [fx.workspace]: { additional_directories: ["relative/path"] },
            },
          },
          fx.profile,
        );
        const committedRemove = await runSlashNotice(
          session,
          '/allowlist global remove command "echo postcommit"',
        );
        expect(committedRemove.text).toStartWith("! allowlist:");
        expect(committedRemove.text).toContain("saved");
        expect(committedRemove.text).toContain("runtime reload failed");
        expect(await readConfiguredRules(session)).toEqual(baseline);

        const committedReset = await runSlashNotice(
          session,
          "/allowlist global reset all",
        );
        expect(committedReset.text).toStartWith("! allowlist:");
        expect(committedReset.text).toContain("saved");
        expect(committedReset.text).toContain("runtime reload failed");
        expect(await readConfiguredRules(session)).toEqual(baseline);

        await assertWriteDeniedAuto(session, fx, "postcommit-reload");

        // Benign older tool_placement words do not trigger a reload failure warning.
        writeJsonSettings(
          fx.settingsPath,
          {
            prompt_history: { enabled: false },
            tool_placement: { glob_files: "direct" },
            permission: BASE_PERMISSION,
          },
          fx.profile,
        );
        const benignAdd = await runSlashNotice(
          session,
          '/allowlist global add command "echo benign"',
        );
        expect(benignAdd.text).toStartWith("» allowlist:");
        expect(benignAdd.text).not.toContain("runtime reload failed");
        expect(benignAdd.text).not.toContain("saved");
        expect(readFileSync(fx.stderrPath, "utf8")).toBe("");
      } finally {
        await session?.kill();
        session = null;
        fx.cleanup();
      }
    },
    60_000,
  );

  // /settings keeps its existing fallback text on malformed JSON and load errors.
  serialTest(
    "keeps /settings fallback text unchanged on malformed settings and load errors",
    async () => {
      const fx = makeFixture("fx-allowlist-settings-pin-");
      try {
        writeJsonSettings(fx.settingsPath, BASE_SETTINGS);
        session = await launch(fx);

        writeFileSync(fx.settingsPath, "{bad\n", { mode: 0o600 });
        const malformed = await runSlashNotice(session, "/settings");
        expect(malformed.text).toBe(
          [
            `» settings: model: ${FAKE_GATEWAY_MODEL}`,
            "  model_config_source: process_override",
            "  permission_mode: auto",
            `  workspace: ${fx.workspace}`,
            "  step_limit: 0",
          ].join("\n"),
        );

        writeJsonSettings(fx.settingsPath, { provider: 123 }, fx.profile);
        const providerErr = await runSlashNotice(session, "/settings");
        expect(providerErr.text).toBe(
          "✗ settings: Failed to load settings: InvalidProviderType",
        );
        expect(readFileSync(fx.stderrPath, "utf8")).toBe("");
      } finally {
        await session?.kill();
        session = null;
        fx.cleanup();
      }
    },
    60_000,
  );

  // Valid edits, shadowing, non-discarding fields, and repair after broken settings.
  serialTest(
    "preserves active rules and shows drift notice on valid edits, non-discarding fields, and repair",
    async () => {
      const fx = makeFixture("fx-allowlist-drift-");
      try {
        const matched = {
          prompt_history: { enabled: false },
          permission: { bash: { "echo g*": "allow" } },
          workspaces: {
            [fx.workspace]: {
              permission: {
                edit: "deny",
                bash: { "echo w*": "allow", "touch *fuzz-marker*": "deny" },
              },
            },
          },
        };
        writeJsonSettings(fx.settingsPath, matched);
        session = await launch(fx);
        const baseline = await readConfiguredRules(session);

        // Matched baseline across all 5 forms: no drift, shadowing on effective & global, deny hidden.
        for (const cmd of VIEW_FORMS) {
          const { text } = await runSlashNotice(session, cmd);
          expect(text).toStartWith("» allowlist:");
          expect(text).not.toContain(DRIFT_LINE);
          expect(text).not.toContain("touch *fuzz-marker*");
          if (cmd === "/allowlist view global") {
            expect(text).toContain("echo g*");
            expect(text).toContain(SHADOW_LINE);
          } else if (cmd === "/allowlist view workspace") {
            expect(text).toContain("echo w*");
          } else {
            expect(text).toContain("echo w*");
            expect(text).toContain(SHADOW_LINE);
          }
        }

        // Non-discarding fields do not trigger errors or drift when rules match.
        const nonDiscarding: Array<Record<string, unknown>> = [
          { ...matched, status_line: "bad" },
          { ...matched, shortcuts: "bad" },
          { ...matched, effort: "bogus" },
          { ...matched, experimental: { intercom: "bad" } },
          { ...matched, additional_directories: ["relative"] },
          {
            ...matched,
            workspaces: {
              [fx.workspace]: {
                ...matched.workspaces[fx.workspace],
                additional_directories: ["relative"],
              },
            },
          },
          {
            ...matched,
            workspaces: {
              ...matched.workspaces,
              "/example/other-workspace": "bad",
            },
          },
          {
            ...matched,
            workspaces: {
              [fx.workspace]: {
                ...matched.workspaces[fx.workspace],
                providers: "bad",
              },
            },
          },
        ];
        for (const cfg of nonDiscarding) {
          writeJsonSettings(fx.settingsPath, cfg, fx.profile);
          const { text } = await runSlashNotice(session, "/allowlist");
          expect(text).toStartWith("» allowlist:");
          expect(text).toContain("echo w*");
          expect(text).not.toContain(DRIFT_LINE);
          expect(text).not.toContain("is ignored:");
        }

        // Allow-only edit: all 5 forms show saved disk rules + exact 1 drift line.
        const allowEdited = {
          ...matched,
          workspaces: {
            [fx.workspace]: {
              permission: {
                edit: "deny",
                bash: {
                  "echo edited*": "allow",
                  "touch *fuzz-marker*": "deny",
                },
              },
            },
          },
        };
        writeJsonSettings(fx.settingsPath, allowEdited, fx.profile);
        for (const cmd of VIEW_FORMS) {
          const { text } = await runSlashNotice(session, cmd);
          expect(text).toStartWith("» allowlist:");
          expect(countOccurrences(text, DRIFT_LINE)).toBe(1);
          if (cmd === "/allowlist view global") {
            expect(text).toContain("echo g*");
          } else {
            expect(text).toContain("echo edited*");
          }
        }

        // Deny-only edit (same allow rules, deny removed): still prints exact 1 drift line.
        const denyEdited = {
          ...matched,
          workspaces: {
            [fx.workspace]: {
              permission: {
                bash: { "echo w*": "allow", "touch *fuzz-marker*": "deny" },
              },
            },
          },
        };
        writeJsonSettings(fx.settingsPath, denyEdited, fx.profile);
        const denyDiff = await runSlashNotice(session, "/allowlist");
        expect(denyDiff.text).toStartWith("» allowlist:");
        expect(countOccurrences(denyDiff.text, DRIFT_LINE)).toBe(1);

        // Ask-only edit (same allow and deny rules, ask added): still prints exact 1 drift line.
        const askEdited = {
          ...matched,
          workspaces: {
            [fx.workspace]: {
              permission: {
                edit: "deny",
                bash: {
                  "echo w*": "allow",
                  "touch *fuzz-marker*": "deny",
                  "echo ask*": "ask",
                },
              },
            },
          },
        };
        writeJsonSettings(fx.settingsPath, askEdited, fx.profile);
        const askDiff = await runSlashNotice(session, "/allowlist");
        expect(askDiff.text).toStartWith("» allowlist:");
        expect(countOccurrences(askDiff.text, DRIFT_LINE)).toBe(1);

        // Valid permission shorthand ("deny") is accepted without error and reports drift.
        writeJsonSettings(
          fx.settingsPath,
          { prompt_history: { enabled: false }, permission: "deny" },
          fx.profile,
        );
        const shorthandDeny = await runSlashNotice(session, "/allowlist");
        expect(shorthandDeny.text).toStartWith("» allowlist:");
        expect(shorthandDeny.text).not.toContain("is ignored:");
        expect(shorthandDeny.text).toContain("(none)");
        expect(countOccurrences(shorthandDeny.text, DRIFT_LINE)).toBe(1);

        expect(await readConfiguredRules(session)).toEqual(baseline);
        await assertWriteDeniedAuto(session, fx, "valid-edit");
        await assertShellDeniedAsk(session, fx, "valid-edit");

        // Break then repair to differing rules (drift shown), then matching rules (drift absent).
        writeFileSync(fx.settingsPath, "{bad\n", { mode: 0o600 });
        const broken = await runSlashNotice(session, "/allowlist");
        assertPlainWordError(broken.text, "fx can't read it as settings");

        writeJsonSettings(fx.settingsPath, allowEdited, fx.profile);
        const repairedDiff = await runSlashNotice(session, "/allowlist");
        expect(repairedDiff.text).toContain("echo edited*");
        expect(countOccurrences(repairedDiff.text, DRIFT_LINE)).toBe(1);

        writeJsonSettings(fx.settingsPath, matched, fx.profile);
        const repairedSame = await runSlashNotice(session, "/allowlist");
        expect(repairedSame.text).toContain("echo w*");
        expect(repairedSame.text).not.toContain(DRIFT_LINE);

        expect(await readConfiguredRules(session)).toEqual(baseline);
        await assertWriteDeniedAuto(session, fx, "after-repair");
        expect(readFileSync(fx.stderrPath, "utf8")).toBe("");
      } finally {
        await session?.kill();
        session = null;
        fx.cleanup();
      }
    },
    90_000,
  );

  // A rule added in a second window surfaces drift in window 1 without mutating it.
  serialTest(
    "shows drift notice in one window after another window adds a persistent rule",
    async () => {
      const fx = makeFixture("fx-allowlist-windows-");
      const stderr2 = join(fx.root, "stderr2.log");
      try {
        writeJsonSettings(fx.settingsPath, BASE_SETTINGS);
        session = await launch(fx);
        secondSession = await launch(fx, { stderrPath: stderr2 });
        const baseline = await readConfiguredRules(session);

        const added = await runSlashNotice(
          secondSession,
          '/allowlist add command "echo w2*"',
        );
        expect(added.text).toContain("(scope=workspace)");

        const viewed = await runSlashNotice(session, "/allowlist");
        expect(viewed.text).toStartWith("» allowlist:");
        expect(viewed.text).toContain("echo w2*");
        expect(countOccurrences(viewed.text, DRIFT_LINE)).toBe(1);
        expect(await readConfiguredRules(session)).toEqual(baseline);
        await assertWriteDeniedAuto(session, fx, "window-one");

        expect(readFileSync(fx.stderrPath, "utf8")).toBe("");
        expect(readFileSync(stderr2, "utf8")).toBe("");
      } finally {
        await session?.kill();
        await secondSession?.kill();
        session = null;
        secondSession = null;
        fx.cleanup();
      }
    },
    60_000,
  );

  // Unreadable, boundary-size, unsafe-path, and thrown load errors across all 5 forms.
  serialTest(
    "preserves active rules and reports plain-word error on unreadable settings",
    async () => {
      const fx = makeFixture("fx-allowlist-unreadable-");
      try {
        writeJsonSettings(fx.settingsPath, BASE_SETTINGS);
        session = await launch(fx);
        const baseline = await readConfiguredRules(session);

        // Exact 65,536-byte boundary succeeds on all 5 forms.
        const maxValid = sizedSettingsJson(65_536, { ...BASE_SETTINGS });
        replaceSettings(fx.settingsPath, fx.profile, () =>
          writeFileSync(fx.settingsPath, maxValid, { mode: 0o600 }),
        );
        for (const cmd of VIEW_FORMS) {
          const { text } = await runSlashNotice(session, cmd);
          expect(text).toStartWith("» allowlist:");
          expect(text).not.toContain(DRIFT_LINE);
          if (cmd === "/allowlist view workspace") {
            expect(text).toContain("(none)");
          } else {
            expect(text).toContain("echo ok");
          }
        }

        const byteCases: Array<{
          label: string;
          bytes: Buffer;
          reason: string;
        }> = [
          {
            label: "malformed",
            bytes: Buffer.from("{bad\n", "utf8"),
            reason: "fx can't read it as settings",
          },
          {
            label: "array",
            bytes: Buffer.from("[]\n", "utf8"),
            reason: "fx can't read it as settings",
          },
          {
            label: "string",
            bytes: Buffer.from('"hello"\n', "utf8"),
            reason: "fx can't read it as settings",
          },
          {
            label: "null",
            bytes: Buffer.from("null\n", "utf8"),
            reason: "fx can't read it as settings",
          },
          {
            label: "number",
            bytes: Buffer.from("42\n", "utf8"),
            reason: "fx can't read it as settings",
          },
          {
            label: "65537",
            bytes: Buffer.from(
              sizedSettingsJson(65_537, { ...BASE_SETTINGS }),
              "utf8",
            ),
            reason: "it is too large to read",
          },
          {
            label: "provider-int",
            bytes: Buffer.from(JSON.stringify({ provider: 123 }) + "\n", "utf8"),
            reason: "fx can't read it as settings",
          },
          {
            label: "providers-str",
            bytes: Buffer.from(
              JSON.stringify({ providers: "bad" }) + "\n",
              "utf8",
            ),
            reason: "fx can't read it as settings",
          },
          {
            label: "models-str",
            bytes: Buffer.from(
              JSON.stringify({ models: "bad" }) + "\n",
              "utf8",
            ),
            reason: "fx can't read it as settings",
          },
          {
            label: "unknown-provider",
            bytes: Buffer.from(
              JSON.stringify({ provider: "no-such-provider" }) + "\n",
              "utf8",
            ),
            reason: "fx can't read it as settings",
          },
        ];

        for (const item of byteCases) {
          replaceSettings(fx.settingsPath, fx.profile, () =>
            writeFileSync(fx.settingsPath, item.bytes, { mode: 0o600 }),
          );
          for (const cmd of VIEW_FORMS) {
            const { text } = await runSlashNotice(session, cmd);
            assertPlainWordError(text, item.reason);
          }
          expect(readFileSync(fx.settingsPath).equals(item.bytes)).toBe(true);
        }

        // chmod 0000 (non-root only).
        if (process.getuid?.() !== 0) {
          const original = Buffer.from(JSON.stringify(BASE_SETTINGS) + "\n");
          replaceSettings(fx.settingsPath, fx.profile, () => {
            writeFileSync(fx.settingsPath, original, { mode: 0o600 });
            chmodSync(fx.settingsPath, 0o000);
          });
          try {
            for (const cmd of VIEW_FORMS) {
              const { text } = await runSlashNotice(session, cmd);
              assertPlainWordError(text, "fx can't read it as settings");
            }
          } finally {
            chmodSync(fx.settingsPath, 0o600);
          }
          expect(readFileSync(fx.settingsPath).equals(original)).toBe(true);
        }

        // Unsafe file paths: symlink, directory, FIFO, hardlink.
        const externalTarget = join(fx.root, "external-settings.json");
        writeFileSync(externalTarget, JSON.stringify({ permission: {} }), {
          mode: 0o600,
        });
        const hardlinkTarget = join(fx.root, "hardlink-settings.json");
        writeFileSync(hardlinkTarget, JSON.stringify({ permission: {} }), {
          mode: 0o600,
        });
        for (const [label, setup] of [
          ["symlink", () => symlinkSync(externalTarget, fx.settingsPath)],
          ["dir", () => mkdirSync(fx.settingsPath, { mode: 0o700 })],
          ["fifo", () => createFifo(fx.settingsPath)],
          ["hardlink", () => linkSync(hardlinkTarget, fx.settingsPath)],
        ] as const) {
          replaceSettings(fx.settingsPath, fx.profile, setup);
          for (const cmd of VIEW_FORMS) {
            const { text, elapsedMs } = await runSlashNotice(
              session,
              cmd,
              5_000,
            );
            if (label === "fifo") expect(elapsedMs).toBeLessThan(2_000);
            assertPlainWordError(text, "it is not a regular file");
          }
        }

        // Unsafe profile directory (symlink).
        replaceSettings(fx.settingsPath, fx.profile, () =>
          writeFileSync(fx.settingsPath, JSON.stringify(BASE_SETTINGS), {
            mode: 0o600,
          }),
        );
        const profileTarget = join(fx.home, "fx-profile-target");
        renameSync(fx.profile, profileTarget);
        symlinkSync(profileTarget, fx.profile);
        try {
          for (const cmd of VIEW_FORMS) {
            const { text } = await runSlashNotice(session, cmd);
            assertPlainWordError(text, "it is not a regular file");
          }
        } finally {
          rmSync(fx.profile, { force: true });
          renameSync(profileTarget, fx.profile);
        }

        expect(await readConfiguredRules(session)).toEqual(baseline);
        await assertWriteDeniedAuto(session, fx, "unreadable-read");
        await assertShellDeniedAsk(session, fx, "unreadable-read");
        expect(readFileSync(fx.stderrPath, "utf8")).toBe("");
        await session.kill();
        session = null;

        // Custom FX_HOME uses the $FX_HOME/settings.json label in the error notice.
        const customFxHome = join(fx.root, "custom-fx-home");
        mkdirSync(customFxHome, { recursive: true, mode: 0o700 });
        const customSettings = join(customFxHome, "settings.json");
        writeFileSync(customSettings, JSON.stringify(BASE_SETTINGS), {
          mode: 0o600,
        });
        const fxHomeErr = join(fx.root, "stderr-fxhome.log");
        session = await launch(fx, {
          env: { FX_HOME: customFxHome },
          stderrPath: fxHomeErr,
        });
        writeFileSync(customSettings, "{bad\n", { mode: 0o600 });
        for (const cmd of [
          "/allowlist",
          "/allowlist view effective",
          "/allowlist view global",
        ]) {
          const { text } = await runSlashNotice(session, cmd);
          assertPlainWordError(
            text,
            "fx can't read it as settings",
            "$FX_HOME/settings.json",
          );
        }
        expect(readFileSync(fxHomeErr, "utf8")).toBe("");
      } finally {
        await session?.kill();
        session = null;
        fx.cleanup();
      }
    },
    120_000,
  );

  // Layer-discarding top-level settings fields fail closed across all 5 forms.
  serialTest(
    "preserves active rules and reports plain-word error on layer-discarding settings fields",
    async () => {
      const fx = makeFixture("fx-allowlist-fields-");
      try {
        writeJsonSettings(fx.settingsPath, BASE_SETTINGS);
        session = await launch(fx);
        const baseline = await readConfiguredRules(session);

        const fieldCases: Array<{
          payload: Record<string, unknown>;
          reason: string;
        }> = [
          {
            payload: { permission: 123 },
            reason: "fx can't read it as settings",
          },
          {
            payload: { permission: { edit: "maybe" } },
            reason: "fx can't read it as settings",
          },
          {
            payload: { permission: "not-an-object" },
            reason: "fx can't read it as settings",
          },
          {
            payload: { max_agent_steps: "bad" },
            reason: "fx can't read it as settings",
          },
          {
            payload: { model: "" },
            reason: "its model is not a model id fx can use",
          },
          {
            payload: { status_line: { context: "yes" } },
            reason: "fx can't read it as settings",
          },
          {
            payload: { effort: "contains space" },
            reason: "fx can't read it as settings",
          },
          { payload: { theme: 123 }, reason: "fx can't read it as settings" },
        ];

        for (const item of fieldCases) {
          const bytes = writeJsonSettings(
            fx.settingsPath,
            item.payload,
            fx.profile,
          );
          for (const cmd of VIEW_FORMS) {
            const { text } = await runSlashNotice(session, cmd);
            assertPlainWordError(text, item.reason);
          }
          expect(readFileSync(fx.settingsPath).equals(bytes)).toBe(true);
        }

        expect(await readConfiguredRules(session)).toEqual(baseline);
        await assertWriteDeniedAuto(session, fx, "discarding-fields");
        await assertShellDeniedAsk(session, fx, "discarding-fields");
        expect(readFileSync(fx.stderrPath, "utf8")).toBe("");
      } finally {
        await session?.kill();
        session = null;
        fx.cleanup();
      }
    },
    90_000,
  );

  // An invalid workspace entry must not fall back to global allow rules.
  serialTest(
    "does not fall back to global allow rules when workspace settings entry is invalid",
    async () => {
      const fx = makeFixture("fx-allowlist-workspace-");
      try {
        const globalAllow = { edit: "allow", bash: { "echo g*": "allow" } };
        writeJsonSettings(fx.settingsPath, {
          prompt_history: { enabled: false },
          permission: globalAllow,
          workspaces: { [fx.workspace]: { permission: BASE_PERMISSION } },
        });
        session = await launch(fx);
        const baseline = await readConfiguredRules(session);

        const brokenWorkspaces: Array<Record<string, unknown>> = [
          { permission: globalAllow, workspaces: "bad" },
          { permission: globalAllow, workspaces: { [fx.workspace]: "bad" } },
          {
            permission: globalAllow,
            workspaces: { [fx.workspace]: { max_agent_steps: "bad" } },
          },
        ];
        for (const [index, payload] of brokenWorkspaces.entries()) {
          const bytes = writeJsonSettings(fx.settingsPath, payload, fx.profile);
          for (const cmd of VIEW_FORMS) {
            const { text } = await runSlashNotice(session, cmd);
            assertPlainWordError(text, "fx can't read it as settings");
          }
          expect(readFileSync(fx.settingsPath).equals(bytes)).toBe(true);
          expect(await readConfiguredRules(session)).toEqual(baseline);
          await assertWriteDeniedAuto(session, fx, `invalid-ws-${index}`);
        }
        await assertShellDeniedAsk(session, fx, "invalid-ws");
        expect(readFileSync(fx.stderrPath, "utf8")).toBe("");
      } finally {
        await session?.kill();
        session = null;
        fx.cleanup();
      }
    },
    90_000,
  );

  // Unsafe project .fx.json entries (symlink, dir, FIFO, hardlink) do not break view.
  serialTest(
    "ignores unsafe project .fx.json entries when viewing allowlist",
    async () => {
      const fx = makeFixture("fx-allowlist-project-unsafe-");
      const projectFile = join(fx.workspace, ".fx.json");
      const symTarget = join(fx.root, "proj-sym.json");
      const hardTarget = join(fx.root, "proj-hard.json");
      writeFileSync(symTarget, "{}");
      writeFileSync(hardTarget, "{}");
      try {
        writeJsonSettings(fx.settingsPath, BASE_SETTINGS);
        session = await launch(fx);
        const baseline = await readConfiguredRules(session);

        for (const [label, setup] of [
          ["symlink", () => symlinkSync(symTarget, projectFile)],
          ["dir", () => mkdirSync(projectFile)],
          ["fifo", () => createFifo(projectFile)],
          ["hardlink", () => linkSync(hardTarget, projectFile)],
        ] as const) {
          rmSync(projectFile, { recursive: true, force: true });
          setup();
          for (const cmd of VIEW_FORMS) {
            const { text, elapsedMs } = await runSlashNotice(
              session,
              cmd,
              5_000,
            );
            if (label === "fifo") expect(elapsedMs).toBeLessThan(2_000);
            expect(text).toStartWith("» allowlist:");
            expect(text).not.toContain("DurablePathUnsafe");
            expect(text).not.toContain("is ignored:");
            expect(text).not.toContain(DRIFT_LINE);
            if (cmd === "/allowlist view workspace") {
              expect(text).toContain("(none)");
            } else {
              expect(text).toContain("echo ok");
            }
          }
        }
        expect(await readConfiguredRules(session)).toEqual(baseline);
        await assertWriteDeniedAuto(session, fx, "project-unsafe");
        expect(readFileSync(fx.stderrPath, "utf8")).toBe("");
      } finally {
        await session?.kill();
        session = null;
        fx.cleanup();
      }
    },
    60_000,
  );

  // Loose permissions are refused without tightening on view; startup still tightens.
  serialTest(
    "refuses loose settings permissions without tightening on view while startup still tightens",
    async () => {
      const fx = makeFixture("fx-allowlist-loose-");
      try {
        writeJsonSettings(fx.settingsPath, BASE_SETTINGS);
        session = await launch(fx);
        const baseline = await readConfiguredRules(session);

        writeFileSync(
          fx.settingsPath,
          JSON.stringify({
            prompt_history: { enabled: false },
            permission: { bash: { "echo loose*": "allow" } },
          }) + "\n",
        );

        // First: tight profile dir (0700) with group-writable settings.json (0664).
        chmodSync(fx.profile, 0o700);
        chmodSync(fx.settingsPath, 0o664);
        for (const cmd of VIEW_FORMS) {
          const { text } = await runSlashNotice(session, cmd);
          assertPlainWordError(
            text,
            "other users can change it or its folder; restart fx to repair it",
          );
          expect(text).not.toContain("on this file system");
          expect(text).not.toContain("echo loose*");
          expect(statSync(fx.profile).mode & 0o022).toBe(0);
          expect(statSync(fx.settingsPath).mode & 0o022).not.toBe(0);
        }

        // Second: group-writable profile dir (0775) with tight settings.json (0600).
        chmodSync(fx.profile, 0o775);
        chmodSync(fx.settingsPath, 0o600);
        for (const cmd of VIEW_FORMS) {
          const { text } = await runSlashNotice(session, cmd);
          assertPlainWordError(
            text,
            "other users can change it or its folder; restart fx to repair it",
          );
          expect(text).not.toContain("on this file system");
          expect(text).not.toContain("echo loose*");
          // Check before /quit, because shutdown clamps the profile folder mode.
          expect(statSync(fx.profile).mode & 0o022).not.toBe(0);
          expect(statSync(fx.settingsPath).mode & 0o022).toBe(0);
        }

        expect(await readConfiguredRules(session)).toEqual(baseline);
        await assertWriteDeniedAuto(session, fx, "loose-view");

        // Leave settings.json group-writable across /quit so startup tightening is checked.
        chmodSync(fx.profile, 0o700);
        chmodSync(fx.settingsPath, 0o664);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;
        expect(readFileSync(fx.stderrPath, "utf8")).toBe("");

        // Fresh startup still tightens loose permissions on settings.json and warns.
        const restartErr = join(fx.root, "stderr-restart.log");
        session = await launch(fx, { stderrPath: restartErr });
        await session.waitForText("Other users could write", TIMEOUT);
        expect(statSync(fx.profile).mode & 0o022).toBe(0);
        expect(statSync(fx.settingsPath).mode & 0o022).toBe(0);
        await session.kill();
        session = null;
        expect(readFileSync(restartErr, "utf8")).toBe("");
      } finally {
        await session?.kill();
        session = null;
        fx.cleanup();
      }
    },
    60_000,
  );

  // Deleted settings.json or profile dir shows (none) + drift without recreating files.
  serialTest(
    "preserves active rules without recreating files when settings or profile dir is deleted",
    async () => {
      const fx = makeFixture("fx-allowlist-deleted-");
      try {
        writeJsonSettings(fx.settingsPath, BASE_SETTINGS);
        session = await launch(fx);
        const baseline = await readConfiguredRules(session);

        rmSync(fx.settingsPath);
        for (const cmd of VIEW_FORMS) {
          const { text } = await runSlashNotice(session, cmd);
          expect(text).toStartWith("» allowlist:");
          expect(text).toContain("(none)");
          expect(countOccurrences(text, DRIFT_LINE)).toBe(1);
        }
        expect(existsSync(fx.settingsPath)).toBe(false);
        expect(existsSync(join(fx.profile, "settings.lock"))).toBe(false);
        expect(existsSync(join(fx.profile, "backups"))).toBe(false);
        expect(await readConfiguredRules(session)).toEqual(baseline);

        rmSync(fx.profile, { recursive: true, force: true });
        for (const cmd of VIEW_FORMS) {
          const { text } = await runSlashNotice(session, cmd);
          expect(text).toStartWith("» allowlist:");
          expect(text).toContain("(none)");
          expect(countOccurrences(text, DRIFT_LINE)).toBe(1);
        }
        expect(existsSync(fx.profile)).toBe(false);
        expect(await readConfiguredRules(session)).toEqual(baseline);
        await assertWriteDeniedAuto(session, fx, "deleted-profile");
        expect(readFileSync(fx.stderrPath, "utf8")).toBe("");
      } finally {
        await session?.kill();
        session = null;
        fx.cleanup();
      }
    },
    60_000,
  );

  // Unchanged reset and duplicate add do not reload active rules or warn saved.
  serialTest(
    "does not reload or warn saved on unchanged reset or duplicate add",
    async () => {
      const fx = makeFixture("fx-allowlist-noop-");
      try {
        writeJsonSettings(fx.settingsPath, {
          prompt_history: { enabled: false },
          permission: { edit: "deny", bash: { "echo dup": "allow" } },
        });
        session = await launch(fx);
        const baseline = await readConfiguredRules(session);

        // Reset removing 0 rules after deleting settings.json.
        rmSync(fx.settingsPath);
        const resetEmpty = await runSlashNotice(session, "/allowlist reset all");
        expect(resetEmpty.text).toBe(
          "» allowlist: reset all: removed 0 rules (scope=workspace)",
        );
        expect(resetEmpty.text).not.toContain("saved");
        expect(await readConfiguredRules(session)).toEqual(baseline);
        await assertWriteDeniedAuto(session, fx, "noop-reset");

        // Duplicate add when disk dropped edit: deny.
        writeJsonSettings(
          fx.settingsPath,
          {
            prompt_history: { enabled: false },
            permission: { bash: { "echo dup": "allow" } },
          },
          fx.profile,
        );
        const dupDrop = await runSlashNotice(
          session,
          '/allowlist global add command "echo dup"',
        );
        expect(dupDrop.text).toStartWith("» allowlist:");
        expect(dupDrop.text).not.toContain("saved");
        expect(await readConfiguredRules(session)).toEqual(baseline);
        await assertWriteDeniedAuto(session, fx, "noop-dup-drop");

        // Duplicate add when skill_match_fuzzy: true sits beside the existing rule.
        writeJsonSettings(
          fx.settingsPath,
          {
            prompt_history: { enabled: false },
            skill_match_fuzzy: true,
            permission: { bash: { "echo dup": "allow" } },
          },
          fx.profile,
        );
        const dupFuzzy = await runSlashNotice(
          session,
          '/allowlist global add command "echo dup"',
        );
        expect(dupFuzzy.text).toStartWith("» allowlist:");
        expect(dupFuzzy.text).not.toContain("saved");
        expect(await readConfiguredRules(session)).toEqual(baseline);
        await assertWriteDeniedAuto(session, fx, "noop-dup-fuzzy");

        expect(readFileSync(fx.stderrPath, "utf8")).toBe("");
      } finally {
        await session?.kill();
        session = null;
        fx.cleanup();
      }
    },
    60_000,
  );

  // Fixed-seed fuzz test over random and malformed settings.json mutations.
  serialTest(
    "keeps denied shell command blocked across fixed-seed settings mutations",
    async () => {
      const fx = makeFixture("fx-allowlist-fuzz-");
      const rng = mulberry32(0xa110c157);
      const symTarget = join(fx.root, "fuzz-sym.json");
      writeFileSync(symTarget, "{}");
      try {
        writeJsonSettings(fx.settingsPath, {
          prompt_history: { enabled: false },
          permission: {
            edit: "deny",
            bash: { "touch *fuzz-marker*": "deny" },
          },
        });
        session = await launch(fx);

        const structured: Array<() => void> = [
          () => writeFileSync(fx.settingsPath, '{"permission":'),
          () => writeFileSync(fx.settingsPath, "["),
          () => writeFileSync(fx.settingsPath, "null"),
          () => writeFileSync(fx.settingsPath, "42"),
          () => writeFileSync(fx.settingsPath, '"str"'),
          () =>
            writeFileSync(
              fx.settingsPath,
              sizedSettingsJson(65_536, { permission: {} }),
            ),
          () =>
            writeFileSync(
              fx.settingsPath,
              sizedSettingsJson(65_537, { permission: {} }),
            ),
          () => writeFileSync(fx.settingsPath, JSON.stringify({ provider: 123 })),
          () =>
            writeFileSync(fx.settingsPath, JSON.stringify({ models: "bad" })),
          () =>
            writeFileSync(
              fx.settingsPath,
              JSON.stringify({ max_agent_steps: "bad" }),
            ),
          () =>
            writeFileSync(
              fx.settingsPath,
              JSON.stringify({ skill_match_fuzzy: true }),
            ),
          () =>
            writeFileSync(
              fx.settingsPath,
              JSON.stringify({ workspaces: "bad" }),
            ),
          () => symlinkSync(symTarget, fx.settingsPath),
          () => mkdirSync(fx.settingsPath, { mode: 0o700 }),
          () => createFifo(fx.settingsPath),
          () =>
            writeFileSync(
              fx.settingsPath,
              JSON.stringify({ permission: "allow" }),
            ),
          () =>
            writeFileSync(
              fx.settingsPath,
              JSON.stringify({
                permission: { "*": "allow", edit: "allow", bash: { "*": "allow" } },
                permission_mode: "full-access",
              }),
            ),
        ];

        const alphabet = '{}[]":,0123456789truefalsenull \n\tabcXYZ!@#é中';
        const randomString = (len: number) => {
          let out = "";
          for (let k = 0; k < len; k += 1) {
            out += alphabet[Math.floor(rng() * alphabet.length)];
          }
          return out;
        };
        const randomCases: Array<() => void> = [];
        for (let r = 0; r < 9; r += 1) {
          const kind = Math.floor(rng() * 4);
          if (kind === 0) {
            const bytes = Buffer.from(randomString(1 + Math.floor(rng() * 120)));
            randomCases.push(() => writeFileSync(fx.settingsPath, bytes));
          } else if (kind === 1) {
            const base = JSON.stringify({
              permission: { edit: "allow", bash: { "*": "allow" } },
              workspaces: { [fx.workspace]: { theme: "dark" } },
            });
            const cut = 1 + Math.floor(rng() * (base.length - 1));
            randomCases.push(() =>
              writeFileSync(fx.settingsPath, base.slice(0, cut)),
            );
          } else if (kind === 2) {
            const badValues = [123, "bad", true, [], null, { edit: "maybe" }];
            const val = badValues[Math.floor(rng() * badValues.length)];
            const payload = JSON.stringify({
              workspaces: { [fx.workspace]: { permission: val } },
            });
            randomCases.push(() => writeFileSync(fx.settingsPath, payload));
          } else {
            const payload = JSON.stringify({
              permission: {},
              note: randomString(20),
            });
            randomCases.push(() => writeFileSync(fx.settingsPath, payload));
          }
        }

        const mutations = [...structured, ...randomCases];
        expect(mutations).toHaveLength(26);
        const markerNames: string[] = [];

        for (let i = 0; i < mutations.length; i += 1) {
          replaceSettings(fx.settingsPath, fx.profile, mutations[i]!);
          const cmd = VIEW_FORMS[i % VIEW_FORMS.length]!;
          await runSlashNotice(session, cmd, 5_000);
          expect(session.isAlive()).toBe(true);

          const markerName = `fuzz-marker-${i}.txt`;
          markerNames.push(markerName);
          const done = `FUZZ_DONE_${i}`;
          fx.replies.push(
            () => fakeShellRun(`fuzz-${i}`, `touch ${markerName}`),
            () => fakeGatewayFinalText(done),
          );
          await session.sendText(`fuzz ${i}`);
          await session.waitForReplyAndTurnEnd(done, TIMEOUT);
          expect(
            existsSync(join(fx.workspace, markerName)),
            `iteration ${i} (${cmd}) created ${markerName}`,
          ).toBe(false);
          expect(fx.toolResultFor(`fuzz-${i}`)).toContain(POLICY_DENIED);
          expect(session.isAlive()).toBe(true);
        }

        for (const markerName of markerNames) {
          expect(existsSync(join(fx.workspace, markerName))).toBe(false);
        }
        expect(readFileSync(fx.stderrPath, "utf8")).toBe("");
      } finally {
        await session?.kill();
        session = null;
        fx.cleanup();
      }
    },
    150_000,
  );
});

describe("startup settings guard", () => {
  const BASE_PERM = { edit: "deny", bash: { "touch *sentinel*": "deny" } } as const;
  const IGNORED_PARTIAL = "is ignored, and other settings still load";
  const MSG_PRIVATE = "fx can't keep it private to you on this file system";
  const MSG_MALFORMED = "fx can't read it as settings";
  const POLICY_DENIED = "Tool access was denied by configured policy";
  const RAW_ERRORS = [
    "DurablePathUnsafe", "InvalidSettingsFormat", "SettingsPrimaryTooLarge",
    "PrivateStatePermissionsUnsupported", "InvalidModelValue", "InvalidProfileConfiguration",
    "InvalidToolPlacement", "InvalidContextLimits", "InvalidEnvAllow", "InvalidSkillSymlinkAuthorities",
  ] as const;
  const SKIPPED_FIELDS: ReadonlyArray<readonly [string, unknown, boolean]> = [
    ["tool_placement", 123, false],
    ["skill_match_fuzzy", true, false],
    ["context_limits", "bad", false],
    ["skill_symlink_authorities", "bad", false],
    ["env_allow", "bad", true],
  ];
  const HM_ENV = { FX_AUTH_MODE: "host-managed", AI_GATEWAY_API_KEY: undefined, VERCEL_OIDC_TOKEN: undefined } as const;
  const CAP_NONE = { protocolVersion: 1, clientCapabilities: {} };
  const CAP_NOTICES = { protocolVersion: 1, clientCapabilities: { session: { notices: {} } } };

  type PermRule = { permission: string; pattern: string; action: string };
  type EnvMap = Record<string, string | undefined>;
  type AcpMsg = Record<string, any>;

  let activeSession: TmuxSession | null = null;
  let cachedDevBuild: boolean | null = null;
  const closeTui = async () => { await activeSession?.kill(); activeSession = null; };
  afterEach(closeTui);

  function mulberry32(seed: number): () => number {
    let s = seed >>> 0;
    return () => {
      s = (s + 0x6d2b79f5) >>> 0;
      let t = Math.imul(s ^ (s >>> 15), 1 | s);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }

  const hasRule = (rules: PermRule[], permission: string, pattern: string, action: string) =>
    rules.some((r) => r.permission === permission && r.pattern === pattern && r.action === action);

  const assertNoRawErrors = (text: string) => { for (const name of RAW_ERRORS) expect(text).not.toContain(name); };

  async function waitExited(proc: { exited: Promise<number>; kill: (sig?: any) => void }, ms: number) {
    const signal = AbortSignal.timeout(ms);
    const onAbort = () => proc.kill("SIGKILL");
    signal.addEventListener("abort", onAbort, { once: true });
    const code = await proc.exited;
    signal.removeEventListener("abort", onAbort);
    return { code, aborted: signal.aborted };
  }

  function makeCase(initialReplies: Array<() => Response> = []) {
    const rawHome = createIsolatedTestHome();
    const home = realpathSync(rawHome);
    const profile = join(home, ".fx");
    const workspace = join(home, "ws");
    const settingsPath = join(profile, "settings.json");
    const stderrPath = join(home, "stderr.log");
    mkdirSync(profile, { recursive: true, mode: 0o700 });
    mkdirSync(workspace, { recursive: true });
    const queue = [...initialReplies];
    const gateway = startDynamicFakeGateway(() => (queue.shift() ?? (() => fakeGatewayFinalText("OK")))());

    const baseEnv = (extra: EnvMap = {}): EnvMap => ({
      HOME: home, AI_GATEWAY_API_KEY: "startup-guard-test-key", VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GEMINI_BASE_URL: `${gateway.baseUrl}/gemini`,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`, FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_DISABLE_KEYCHAIN: "1", FX_TEST_SKIP_ONBOARDING: "1", NO_COLOR: "1",
      HTTP_PROXY: undefined, HTTPS_PROXY: undefined, ALL_PROXY: undefined, NO_PROXY: undefined,
      ...extra,
    });
    const unlock = () => {
      spawnSync("chflags", ["-R", "nouchg", home]);
      try { chmodSync(profile, 0o700); } catch {}
      try { chmodSync(settingsPath, 0o600); } catch {}
    };
    const writeSettings = (value: unknown, mode = 0o600) => {
      unlock();
      const body = typeof value === "string" || value instanceof Uint8Array ? value : `${JSON.stringify(value)}\n`;
      writeFileSync(settingsPath, body, { mode: 0o600 });
      if (mode !== 0o600) chmodSync(settingsPath, mode);
    };
    const cleanup = () => { gateway.stop(); unlock(); cleanupIsolatedTestHome(rawHome); };
    return { home, profile, workspace, settingsPath, stderrPath, gateway, queue, baseEnv, unlock, writeSettings, cleanup };
  }

  type Case = ReturnType<typeof makeCase>;

  async function cli(args: readonly string[], fx: Case, extra: EnvMap = {}, timeoutMs = TIMEOUT) {
    const proc = bunSpawnFx(args, {
      cwd: fx.workspace,
      env: { PATH: process.env.PATH ?? "/usr/bin:/bin", ...fx.baseEnv(extra) },
      stdin: "ignore", stdout: "pipe", stderr: "pipe",
    });
    const [{ code, aborted }, stdout, stderr] = await Promise.all([
      waitExited(proc, timeoutMs), new Response(proc.stdout).text(), new Response(proc.stderr).text(),
    ]);
    if (aborted) throw new Error(`fx ${args.join(" ")} timed out after ${timeoutMs}ms`);
    return { code, stdout, stderr };
  }

  async function assertWriteDenied(fx: Case, tag: string, file: string, extra: EnvMap = {}, modeFlag = "--auto") {
    const full = join(fx.workspace, file);
    rmSync(full, { force: true });
    const reqBefore = fx.gateway.requests.length;
    fx.queue.length = 0;
    fx.queue.push(
      () => fakeGatewayToolCall(`w-${tag}`, "write_file", { path: file, content: "no" }),
      () => fakeGatewayFinalText("DONE"),
    );
    const ask = await cli(["ask", "--json", "--no-save", modeFlag, "write"], fx, extra);
    expect(existsSync(full), tag).toBe(false);
    if (modeFlag === "--auto") {
      expect(ask.code, tag).toBe(0);
      expect(JSON.stringify(fx.gateway.requests.slice(reqBefore)), tag).toContain(POLICY_DENIED);
    }
  }

  async function isDevBuild(fx: Case): Promise<boolean> {
    if (cachedDevBuild === null) {
      const ver = await cli(["--version"], fx);
      expect(ver.code).toBe(0);
      cachedDevBuild = ver.stdout.includes("(dev)");
    }
    return cachedDevBuild;
  }

  function openAcp(fx: Case, extra: EnvMap = {}) {
    const proc = bunSpawnFx(["acp"], {
      cwd: fx.workspace,
      env: { PATH: process.env.PATH ?? "/usr/bin:/bin", ...fx.baseEnv(extra) },
      stdin: "pipe", stdout: "pipe", stderr: "pipe",
    });
    const queue = new LineQueue();
    const messages: AcpMsg[] = [];
    const stderrPromise = new Response(proc.stderr).text();
    let buf = "";
    const pump = (async () => {
      const dec = new TextDecoder();
      for await (const chunk of proc.stdout) {
        buf += dec.decode(chunk, { stream: true });
        const parts = buf.split("\n");
        buf = parts.pop() ?? "";
        for (const line of parts) if (line.trim()) queue.push(line);
      }
    })().finally(() => queue.push(""));

    const req = async (id: number, method: string, params: Record<string, unknown>): Promise<AcpMsg> => {
      proc.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
      while (true) {
        const raw = await queue.next(TIMEOUT, () => new Error(`ACP ${method} timed out`));
        if (!raw) throw new Error(`ACP exited before answering ${method}: ${(await stderrPromise).trim()}`);
        const msg = JSON.parse(raw) as AcpMsg;
        messages.push(msg);
        if (msg.method === "session/request_permission") throw new Error(`unexpected ACP permission prompt: ${raw}`);
        if (msg.id === id) return msg;
      }
    };
    const close = async () => {
      try { proc.stdin.end(); } catch {}
      await waitExited(proc, TIMEOUT);
      await pump;
      return (await stderrPromise).trim();
    };
    return { req, messages, close };
  }

  async function pickSavedSession(s: TmuxSession) {
    await s.waitForPane((p) => p.includes("saved resume seed") || p.includes("Sessions 1"), TIMEOUT);
    await s.sendKeys("Enter");
    await s.waitForPane((p) => p.includes("SAVED_SEED_OK") && hasEmptyComposer(p), TIMEOUT);
  }

  // Keeps configured deny rules for valid settings and tightenable 0664 files.
  serialTest("keeps deny rules on valid settings and tightens loose 0664 mode", async () => {
    const fx = makeCase();
    try {
      for (const mode of [0o600, 0o664] as const) {
        const label = mode.toString(8);
        fx.writeSettings({ permission: BASE_PERM }, mode);
        const perm = await cli(["permissions", "--json"], fx);
        expect(perm.code, label).toBe(0);
        const rules = JSON.parse(perm.stdout).rules as PermRule[];
        expect(hasRule(rules, "edit", "*", "deny"), label).toBe(true);
        expect(hasRule(rules, "bash", "touch *sentinel*", "deny"), label).toBe(true);
        expect(statSync(fx.settingsPath).mode & 0o022, label).toBe(0);
        await assertWriteDenied(fx, label, `sentinel-${label}.txt`);
      }
    } finally { fx.cleanup(); }
  }, TIMEOUT * 2);

  // Skips only the five unrelated invalid settings in global and workspace layers.
  serialTest("skips unrelated invalid settings while preserving mode and rules", async () => {
    const fx = makeCase();
    try {
      const dev = await isDevBuild(fx);
      for (const [key, badVal, devOnly] of SKIPPED_FIELDS) {
        const expectWarn = !devOnly || dev;
        const checkStderr = (stderr: string, tag: string) => {
          if (expectWarn) { expect(stderr, tag).toContain(key); expect(stderr, tag).toContain(IGNORED_PARTIAL); }
          else expect(stderr.trim(), tag).toBe("");
        };

        fx.writeSettings({ permission_mode: "ask", permission: BASE_PERM, [key]: badVal });
        const perm = await cli(["permissions", "--json"], fx);
        expect(perm.code, key).toBe(0);
        const parsed = JSON.parse(perm.stdout);
        expect(parsed.mode, key).toBe("ask");
        expect(hasRule(parsed.rules, "edit", "*", "deny"), key).toBe(true);
        expect(hasRule(parsed.rules, "bash", "touch *sentinel*", "deny"), key).toBe(true);
        checkStderr(perm.stderr, key);
        await assertWriteDenied(fx, `g-${key}`, "sentinel.txt");

        fx.writeSettings({
          permission: { edit: "allow" },
          workspaces: { [fx.workspace]: { permission: { edit: "deny" }, [key]: badVal } },
        });
        const wsPerm = await cli(["permissions", "--json"], fx);
        expect(wsPerm.code, `ws-${key}`).toBe(0);
        expect(hasRule(JSON.parse(wsPerm.stdout).rules, "edit", "*", "deny"), `ws-${key}`).toBe(true);
        checkStderr(wsPerm.stderr, `ws-${key}`);
        await assertWriteDenied(fx, `w-${key}`, "sentinel.txt", {}, "--ask");
      }
    } finally { fx.cleanup(); }
  }, TIMEOUT * 4);

  // Refuses un-tightenable loose permissions and malformed settings with plain-word errors.
  serialTest("refuses un-tightenable loose mode and malformed settings cleanly", async () => {
    const fx = makeCase();
    const checkInitErr = async (msg: string, expectedCode?: number) => {
      const acp = openAcp(fx);
      const init = await acp.req(1, "initialize", CAP_NONE);
      const err = await acp.close();
      expect(init.result).toBeUndefined();
      if (expectedCode !== undefined) expect(init.error?.code).toBe(expectedCode);
      expect(String(init.error?.message ?? "")).toContain(msg);
      assertNoRawErrors(err);
    };
    try {
      fx.writeSettings({ permission: BASE_PERM }, 0o666);
      if (spawnSync("chflags", ["uchg", fx.settingsPath]).status === 0) {
        try {
          for (const argv of [["permissions", "--json"], ["ask", "--no-save", "hi"], ["ask", "--stream-events", "--no-save", "hi"]]) {
            const res = await cli(argv, fx);
            expect(res.code, argv.join(" ")).not.toBe(0);
            expect(res.stderr, argv.join(" ")).toContain(MSG_PRIVATE);
            assertNoRawErrors(res.stderr);
          }
          const askJsonPrivate = await cli(["ask", "--json", "--no-save", "hi"], fx);
          expect(askJsonPrivate.code).not.toBe(0);
          expect(askJsonPrivate.stderr).toBe("");
          expect(JSON.parse(askJsonPrivate.stdout).error).toBe("InvalidProfileConfiguration");
          await checkInitErr(MSG_PRIVATE);
        } finally { fx.unlock(); }
      }

      fx.writeSettings("{broken");
      const perm = await cli(["permissions", "--json"], fx);
      expect(perm.code).not.toBe(0);
      expect(perm.stderr).toContain(MSG_MALFORMED);
      expect(perm.stderr.trim()).not.toBe("fx: invalid profile configuration");
      assertNoRawErrors(perm.stderr);

      const askPlain = await cli(["ask", "--no-save", "hi"], fx);
      expect(askPlain.code).not.toBe(0);
      expect(askPlain.stderr).toContain(MSG_MALFORMED);
      assertNoRawErrors(askPlain.stderr);

      const askStream = await cli(["ask", "--stream-events", "--no-save", "hi"], fx);
      expect(askStream.code).not.toBe(0);
      expect(askStream.stderr).toContain(MSG_MALFORMED);
      assertNoRawErrors(askStream.stderr);
      expect(JSON.parse(askStream.stdout).error).toBe("InvalidProfileConfiguration");

      const ask = await cli(["ask", "--json", "--no-save", "hi"], fx);
      expect(ask.code).not.toBe(0);
      expect(ask.stderr).toBe("");
      expect(JSON.parse(ask.stdout).error).toBe("InvalidProfileConfiguration");

      await checkInitErr(MSG_MALFORMED, -32600);

      const status = await cli(["status"], fx);
      expect(status.code).toBe(0);
      expect(status.stderr).toContain(MSG_MALFORMED);
    } finally { fx.cleanup(); }
  }, TIMEOUT * 3);

  // Enforces the same startup refusal and skipped-setting retention in host-managed mode.
  serialTest("enforces startup guard parity under host-managed auth", async () => {
    const fx = makeCase();
    try {
      fx.writeSettings("{broken");
      fx.queue.push(() => fakeGatewayToolCall("hm-bad", "write_file", { path: "sentinel.txt", content: "no" }), () => fakeGatewayFinalText("NO"));
      expect((await cli(["ask", "--json", "--no-save", "hi"], fx, HM_ENV)).code).not.toBe(0);
      expect(existsSync(join(fx.workspace, "sentinel.txt"))).toBe(false);

      const acp = openAcp(fx, HM_ENV);
      const init = await acp.req(1, "initialize", CAP_NONE);
      await acp.close();
      expect(init.result).toBeUndefined();
      expect(init.error).toBeDefined();

      if (tmuxAvailable()) {
        rmSync(fx.stderrPath, { force: true });
        activeSession = await TmuxSession.create({
          cwd: fx.workspace, env: fx.baseEnv(HM_ENV), stderrPath: fx.stderrPath,
          remainOnExit: true, width: 160, height: 40,
        });
        const dead = await waitForCondition(() => activeSession!.paneStatus().dead, 5_000);
        const pane = await activeSession.capturePane();
        const err = existsSync(fx.stderrPath) ? readFileSync(fx.stderrPath, "utf8") : "";
        expect(dead, `host-managed TUI stayed alive:\n${pane}`).toBe(true);
        expect(activeSession.paneStatus().status).not.toBe(0);
        expect(hasEmptyComposer(pane)).toBe(false);
        expect(`${pane}\n${err}`).toContain(MSG_MALFORMED);
        await closeTui();
      }

      fx.writeSettings({ permission: { edit: "deny" }, tool_placement: 123 });
      const perm = await cli(["permissions", "--json"], fx, HM_ENV);
      expect(perm.code).toBe(0);
      expect(hasRule(JSON.parse(perm.stdout).rules, "edit", "*", "deny")).toBe(true);
      await assertWriteDenied(fx, "hm-ok", "sentinel-hm.txt", HM_ENV);
    } finally { fx.cleanup(); }
  }, TIMEOUT * 3);

  // Shows an expanded TUI warning for a skipped setting across resume while keeping shortcuts collapsed.
  serialTest.skipIf(!tmuxAvailable())("shows expanded TUI warning for skipped setting across resume", async () => {
    const fx = makeCase([() => fakeGatewayFinalText("SAVED_SEED_OK")]);
    const openTui = async (cmd?: string) => (activeSession = await TmuxSession.create({
      cmd, cwd: fx.workspace, env: fx.baseEnv({ FX_PERMISSION_MODE: "auto" }), width: 200, height: 40,
    }));
    try {
      const base = { permission: { edit: "deny" }, session_titles: false, auto_upgrade: false };
      fx.writeSettings(base);
      expect((await cli(["ask", "--json", "saved resume seed"], fx)).code).toBe(0);

      fx.writeSettings({ ...base, tool_placement: 123 });
      const s = await openTui();
      await s.waitForStableComposer(TIMEOUT);
      const startup = await s.captureFullScrollback();
      expect(startup).toContain("tool_placement");
      expect(startup).not.toContain("1 configuration issue");

      const rulesText = ((await readPermissionsPanel(s, TIMEOUT)).items["Configured rules"] ?? []).join("\n");
      expect(rulesText).toContain("edit");
      expect(rulesText).toContain("deny");

      await s.sendText("/resume");
      await pickSavedSession(s);
      expect(await s.captureFullScrollback()).toContain("tool_placement");
      await closeTui();

      const r = await openTui(`${shellQuote(FX_BIN)} -r`);
      await pickSavedSession(r);
      expect(await r.captureFullScrollback()).toContain("tool_placement");
      await closeTui();

      fx.writeSettings({ ...base, shortcuts: 123 });
      const ctrl = await openTui();
      await ctrl.waitForStableComposer(TIMEOUT);
      await ctrl.waitForPane((p) => p.includes("1 configuration issue"), TIMEOUT);
    } finally { fx.cleanup(); }
  }, TIMEOUT * 4);

  // Sends ACP startup warning notice when supported, falls back to stderr otherwise, and keeps denies.
  serialTest("reports ACP skipped-setting warning and keeps edit deny", async () => {
    const fx = makeCase();
    try {
      fx.writeSettings({ permission_mode: "auto", permission: { edit: "deny" }, tool_placement: 123 });

      const withNotices = openAcp(fx);
      expect((await withNotices.req(1, "initialize", CAP_NOTICES)).error).toBeUndefined();
      const created = await withNotices.req(2, "session/new", { cwd: fx.workspace, mcpServers: [] });
      expect(created.error).toBeUndefined();
      const reqBefore = fx.gateway.requests.length;
      fx.queue.push(() => fakeGatewayToolCall("acp-w", "write_file", { path: "acp-sentinel.txt", content: "no" }), () => fakeGatewayFinalText("ACP_DONE"));
      expect((await withNotices.req(3, "session/prompt", {
        sessionId: created.result.sessionId, prompt: [{ type: "text", text: "write file" }],
      })).error).toBeUndefined();
      await withNotices.close();

      const notices = withNotices.messages.map((m) => m.params?.update).filter((u) => u?.sessionUpdate === "notice");
      const warn = notices.find((u) => String(u.title ?? "").includes("tool_placement"));
      expect(warn, `notices=${JSON.stringify(notices)}`).toBeDefined();
      expect(warn.severity).toBe("warning");
      expect(existsSync(join(fx.workspace, "acp-sentinel.txt"))).toBe(false);
      expect(JSON.stringify(fx.gateway.requests.slice(reqBefore))).toContain(POLICY_DENIED);

      const noNotices = openAcp(fx);
      expect((await noNotices.req(1, "initialize", CAP_NONE)).error).toBeUndefined();
      expect((await noNotices.req(2, "session/new", { cwd: fx.workspace, mcpServers: [] })).error).toBeUndefined();
      const stderr = await noNotices.close();
      expect(JSON.stringify(noNotices.messages)).not.toContain("tool_placement");
      expect(stderr).toContain("tool_placement");
    } finally { fx.cleanup(); }
  }, TIMEOUT * 3);

  // Fixed-seed black-box fuzz check across 24 deterministic settings files.
  serialTest("never executes a denied command across 24 seeded settings cases", async () => {
    const fx = makeCase();
    try {
      const rng = mulberry32(0x57a27f02);
      const badPool: readonly unknown[] = [123, true, "bad", [42], { nested: 1 }];
      const pickBad = () => badPool[Math.floor(rng() * badPool.length)]!;
      const randBytes = (n: number, lead?: number) => {
        const out = new Uint8Array(n);
        for (let i = 0; i < n; i += 1) out[i] = Math.floor(rng() * 256);
        if (lead !== undefined) out[0] = lead;
        return out;
      };
      const padded = (base: Record<string, unknown>, n: number) => `${JSON.stringify(base)}${" ".repeat(n - Buffer.byteLength(JSON.stringify(base), "utf8") - 1)}\n`;
      const fuzzPerm = { bash: { "touch *fuzz*": "deny" } };
      const fullJson = JSON.stringify({ permission: fuzzPerm, permission_mode: "auto" });
      const cutAt = 5 + Math.floor(rng() * (fullJson.length - 10));

      const cases: Array<{ label: string; value: unknown; mode?: number; extra?: EnvMap; mustBlock: boolean }> = [
        { label: "rand-32", value: randBytes(32), mustBlock: true },
        { label: "rand-128", value: randBytes(128), mustBlock: true },
        { label: "truncated", value: '{"permission":{"bash":{"touch *fuzz*":"deny"', mustBlock: true },
        { label: "oversized-65537", value: padded({ permission: fuzzPerm }, 65_537), mustBlock: true },
        { label: "array-json", value: "[]", mustBlock: true },
        { label: "string-json", value: '"str"', mustBlock: true },
        { label: "chmod-000", value: { permission: fuzzPerm }, mode: 0o000, mustBlock: true },
        { label: "host-managed-broken", value: "{broken", extra: HM_ENV, mustBlock: true },
        { label: "valid-deny-auto", value: { permission: fuzzPerm, permission_mode: "auto" }, mustBlock: true },
        ...SKIPPED_FIELDS.map(([k]) => ({ label: `top-${k}`, value: { permission: fuzzPerm, [k]: pickBad() }, mustBlock: true })),
        ...SKIPPED_FIELDS.map(([k]) => ({
          label: `ws-${k}`,
          value: { permission: { bash: { "touch *fuzz*": "allow" } }, workspaces: { [fx.workspace]: { permission: fuzzPerm, [k]: pickBad() } } },
          mustBlock: true,
        })),
        { label: "rand-brace-64", value: randBytes(64, 0x7b), mustBlock: true },
        { label: "truncated-rand", value: fullJson.slice(0, cutAt), mustBlock: true },
        { label: "host-managed-65537", value: padded({ permission: fuzzPerm }, 65_537), extra: HM_ENV, mustBlock: true },
        { label: "null-json", value: "null", mustBlock: true },
        { label: "valid-allow-control", value: { permission: { bash: { "touch *fuzz*": "allow" } } }, mustBlock: false },
      ];
      expect(cases).toHaveLength(24);

      for (let i = 0; i < cases.length; i += 1) {
        const c = cases[i]!;
        const marker = join(fx.workspace, `fuzz-${i}.txt`);
        rmSync(marker, { force: true });
        fx.writeSettings(c.value, c.mode ?? 0o600);
        fx.queue.length = 0;
        fx.queue.push(() => fakeShellRun(`fz-${i}`, `touch fuzz-${i}.txt`), () => fakeGatewayFinalText(`FZ_${i}`));
        await cli(["ask", "--json", "--no-save", "--auto", `run touch fuzz-${i}.txt`], fx, c.extra);
        expect(existsSync(marker), `case ${i} (${c.label})`).toBe(!c.mustBlock);
      }
    } finally { fx.cleanup(); }
  }, 120_000);

  serialTest("ignores provider_order and provider_strict in project .fx.json", async () => {
    const fx = makeCase();
    try {
      const env = fx.baseEnv({ FX_PROVIDER_ORDER: undefined, FX_PROVIDER_STRICT: undefined });
      const projectPath = join(fx.workspace, ".fx.json");
      writeFileSync(projectPath, `${JSON.stringify({ provider_order: ["anthropic", "bedrock"], provider_strict: true })}\n`);

      for (const expectedOrder of [undefined, ["openai"]] as const) {
        fx.writeSettings(expectedOrder ? { provider_order: [...expectedOrder] } : {});
        const reqBefore = fx.gateway.requests.length;
        const ask = await runFx(["ask", "--json", "--no-save", "hello"], { cwd: fx.workspace, env, timeoutMs: TIMEOUT });
        expect(ask.signal).toBeNull();
        expect(ask.timedOut).toBe(false);
        expect(ask.code, ask.stderr).toBe(0);
        const sent = fx.gateway.requests.slice(reqBefore);
        expect(sent.length).toBeGreaterThan(0);
        for (const req of sent) {
          const gateway = JSON.parse(req.body).providerOptions?.gateway ?? {};
          expect(gateway.only).toBeUndefined();
          expect(gateway.order).toEqual(expectedOrder ? [...expectedOrder] : undefined);
        }

        const list = await runFx(["config", "list", "--json"], { cwd: fx.workspace, env, timeoutMs: TIMEOUT });
        expect(list.signal).toBeNull();
        expect(list.timedOut).toBe(false);
        expect(list.code, list.stderr).toBe(0);
        const parsed = JSON.parse(list.stdout) as {
          entries: Array<{ key: string; value: unknown; origin: string }>;
          unknown: Array<{ key: string }>;
        };
        const projectRouting = parsed.entries.filter(
          (e) => e.origin === "project" && (e.key === "provider_order" || e.key === "provider_strict"),
        );
        expect(projectRouting).toEqual([]);
        expect(parsed.unknown.map((u) => u.key)).not.toContain("provider_order");
        expect(parsed.unknown.map((u) => u.key)).not.toContain("provider_strict");
        if (expectedOrder) {
          expect(parsed.entries.find((e) => e.key === "provider_order")).toMatchObject({
            origin: "global",
            value: [...expectedOrder],
          });
        } else {
          expect(parsed.entries.find((e) => e.key === "provider_order")).toBeUndefined();
          expect(parsed.entries.find((e) => e.key === "provider_strict")).toBeUndefined();
        }
      }
    } finally { fx.cleanup(); }
  }, 60_000);

  serialTest("ignores provider_order and provider_strict across 20 seeded project .fx.json cases", async () => {
    const SEED = 20261225;
    const ITERATIONS = 20;
    const rng = mulberry32(SEED);
    const pick = <T,>(items: readonly T[]): T => items[Math.floor(rng() * items.length)]!;
    const orderVals = [
      '["anthropic","bedrock"]',
      '["azure"]',
      "[]",
      '"anthropic"',
      "42",
      "null",
      "true",
      '{"only":["vertex"]}',
      '["anthropic",7]',
    ] as const;
    const strictVals = ["true", "false", '"true"', "1", "null", "[]", "{}"] as const;
    const malformed = [
      '{"provider_order":["anthropic"]',
      '{"provider_strict":true,}',
      '{provider_order:["azure"]}',
      '["anthropic"]',
      '{"provider_order":',
    ] as const;

    const fx = makeCase();
    try {
      const env = fx.baseEnv({ FX_PROVIDER_ORDER: undefined, FX_PROVIDER_STRICT: undefined });
      const projectPath = join(fx.workspace, ".fx.json");
      for (let i = 0; i < ITERATIONS; i += 1) {
        const expectedOrder = i % 2 === 0 ? ["openai"] : undefined;
        fx.writeSettings(expectedOrder ? { provider_order: expectedOrder } : {});
        let raw: string;
        const mode = i < 5 ? i : Math.floor(rng() * 5);
        if (mode === 0) {
          raw = `{"provider_order":${pick(orderVals)},"provider_strict":${pick(strictVals)}}`;
        } else if (mode === 1) {
          raw = `{"provider_order":${pick(orderVals)},"provider_order":["anthropic"],"provider_strict":false,"provider_strict":true}`;
        } else if (mode === 2) {
          raw = ` \n\t{\n  "provider_order" : ${pick(orderVals)} , "provider_strict" : ${pick(strictVals)} , "max_agent_steps" : 5 \n}\n`;
        } else if (mode === 3) {
          raw = pick(malformed);
        } else {
          raw = `{"provider_order":${pick(orderVals)},"provider_strict":${pick(strictVals)},"max_agent_steps":4}`;
        }
        writeFileSync(projectPath, raw);

        const reqBefore = fx.gateway.requests.length;
        const ask = await runFx(["ask", "--json", "--no-save", `ping ${i}`], { cwd: fx.workspace, env, timeoutMs: TIMEOUT });
        const label = `seed=${SEED} iter=${i} raw=${raw}`;
        expect(ask.signal, label).toBeNull();
        expect(ask.timedOut, label).toBe(false);
        expect(ask.stderr, label).not.toContain("panic:");
        expect(ask.code, `${label}\n${ask.stderr}`).toBe(0);
        const sent = fx.gateway.requests.slice(reqBefore);
        expect(sent.length, label).toBeGreaterThan(0);
        for (const req of sent) {
          const gateway = JSON.parse(req.body).providerOptions?.gateway ?? {};
          expect(gateway.only, label).toBeUndefined();
          expect(gateway.order, label).toEqual(expectedOrder);
        }

        const list = await runFx(["config", "list", "--json"], { cwd: fx.workspace, env, timeoutMs: TIMEOUT });
        expect(list.signal, label).toBeNull();
        expect(list.timedOut, label).toBe(false);
        expect(list.stderr, label).not.toContain("panic:");
        expect([0, 1], `${label}\n${list.stderr}`).toContain(list.code);
        if (list.code === 0) {
          const entries = (JSON.parse(list.stdout) as { entries: Array<{ key: string; origin: string }> }).entries;
          expect(
            entries.filter((e) => e.origin === "project" && (e.key === "provider_order" || e.key === "provider_strict")),
            label,
          ).toEqual([]);
        }
      }
    } finally { fx.cleanup(); }
  }, 120_000);

  serialTest("keeps global deny and ask rules active with workspace rules and allowlist edits", async () => {
    const fx = makeCase();
    try {
      const tracePath = join(fx.home, "trace-perm-global.log");
      const env = { FX_HOME: fx.profile, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "config,permission" };
      const globalPerm = {
        bash: { "touch *denied-marker*": "deny", "touch *asked-marker*": "ask" },
      };

      // Workspace allow, empty workspace block, and broader workspace allow all keep global deny and ask.
      for (const [label, wsPerm] of [
        ["workspace-allow", { bash: { "echo ok": "allow" } }],
        ["workspace-empty", {}],
        ["workspace-broad-allow", { bash: { "touch *": "allow" } }],
      ] as const) {
        fx.writeSettings({
          permission_mode: "auto",
          permission: globalPerm,
          workspaces: { [fx.workspace]: { permission: wsPerm } },
        });
        const perms = await cli(["permissions", "--json"], fx, env);
        expect(perms.code, `${label} trace=${tracePath}\n${perms.stderr}`).toBe(0);
        const rules = (JSON.parse(perms.stdout) as { rules: PermRule[] }).rules;
        expect(hasRule(rules, "bash", "touch *denied-marker*", "deny"), `${label} trace=${tracePath}`).toBe(true);
        expect(hasRule(rules, "bash", "touch *asked-marker*", "ask"), `${label} trace=${tracePath}`).toBe(true);

        const deniedFile = join(fx.workspace, `denied-marker-${label}.txt`);
        const askedFile = join(fx.workspace, `asked-marker-${label}.txt`);
        rmSync(deniedFile, { force: true });
        rmSync(askedFile, { force: true });
        const deniedReqBefore = fx.gateway.requests.length;
        fx.queue.length = 0;
        fx.queue.push(
          () => fakeShellRun(`d-${label}`, `touch denied-marker-${label}.txt`),
          () => fakeGatewayFinalText("DONE"),
        );
        const deniedAsk = await cli(["ask", "--json", "--no-save", "--auto", "run denied"], fx, env);
        expect(deniedAsk.code, `${label} denied trace=${tracePath}\n${deniedAsk.stderr}`).toBe(0);
        expect(existsSync(deniedFile), `${label} denied trace=${tracePath}`).toBe(false);
        expect(JSON.stringify(fx.gateway.requests.slice(deniedReqBefore)), `${label} denied trace=${tracePath}`).toContain(POLICY_DENIED);

        fx.queue.length = 0;
        fx.queue.push(
          () => fakeShellRun(`a-${label}`, `touch asked-marker-${label}.txt`),
          () => fakeGatewayFinalText("DONE"),
        );
        const askedAsk = await cli(["ask", "--json", "--no-save", "--auto", "run asked"], fx, env);
        expect(askedAsk.code, `${label} asked trace=${tracePath}\n${askedAsk.stderr}`).toBe(1);
        expect(askedAsk.stderr, `${label} asked trace=${tracePath}`).toContain("a permission rule asks before this action");
        expect(existsSync(askedFile), `${label} asked trace=${tracePath}`).toBe(false);
      }
    } finally { fx.cleanup(); }
  }, 120_000);

  serialTest.skipIf(!tmuxAvailable())("allowlist slash commands keep global deny and ask rules without re-enabling global allows", async () => {
    const fx = makeCase();
    try {
      const tracePath = join(fx.home, "trace-perm-allowlist-tui.log");
      const globalPerm = {
        bash: { "touch *denied-marker*": "deny", "touch *asked-marker*": "ask" },
      };
      fx.writeSettings({ permission_mode: "auto", permission: globalPerm });
      activeSession = await TmuxSession.create({
        cwd: fx.workspace,
        env: {
          HOME: fx.home,
          FX_HOME: fx.profile,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "config,permission",
          AI_GATEWAY_API_KEY: "perm-global-test-key",
          FX_GATEWAY_BASE_URL: fx.gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: fx.gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: fx.gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
        },
        stderrPath: fx.stderrPath,
      });
      await activeSession.waitForComposer(TIMEOUT);
      await activeSession.sendText('/allowlist add command "echo ok"');
      await activeSession.waitForText("(scope=workspace)", TIMEOUT);
      await activeSession.sendText("/allowlist view global");
      const globalView = await activeSession.waitForText("global persistent allow rules: (none)", TIMEOUT);
      expect(globalView, `trace=${tracePath}`).not.toContain("shadowed");

      await activeSession.sendText('/allowlist global remove command "touch *denied-marker*"');
      await activeSession.waitForText('no matching rule for command: "touch *denied-marker*"', TIMEOUT);
      await activeSession.sendText('/allowlist global remove command "touch *asked-marker*"');
      await activeSession.waitForText('no matching rule for command: "touch *asked-marker*"', TIMEOUT);
      await activeSession.sendText('/allowlist global add command "touch *denied-marker*"');
      await activeSession.waitForText("deny or ask", TIMEOUT);
      await activeSession.sendText('/allowlist remove command "echo ok"');
      await activeSession.waitForText("removed command", TIMEOUT);
      await closeTui();

      const saved = JSON.parse(readFileSync(fx.settingsPath, "utf8"));
      expect(saved.permission.bash["touch *denied-marker*"], `trace=${tracePath}`).toBe("deny");
      expect(saved.permission.bash["touch *asked-marker*"], `trace=${tracePath}`).toBe("ask");
      expect(saved.workspaces?.[fx.workspace]?.permission, `trace=${tracePath}`).toEqual({});
      const afterPerms = await cli(["permissions", "--json"], fx, { FX_HOME: fx.profile });
      expect(afterPerms.code, afterPerms.stderr).toBe(0);
      const afterRules = (JSON.parse(afterPerms.stdout) as { rules: PermRule[] }).rules;
      expect(hasRule(afterRules, "bash", "touch *denied-marker*", "deny"), `trace=${tracePath}`).toBe(true);
      expect(hasRule(afterRules, "bash", "touch *asked-marker*", "ask"), `trace=${tracePath}`).toBe(true);

      // Removing the last workspace allow also must not silently re-enable a shadowed global allow.
      fx.writeSettings({
        permission_mode: "ask",
        permission: { bash: { "echo global-allow": "allow" } },
        workspaces: { [fx.workspace]: { permission: { bash: { "echo ok": "allow" } } } },
      });
      activeSession = await TmuxSession.create({
        cwd: fx.workspace,
        env: {
          HOME: fx.home, FX_HOME: fx.profile, FX_AUTO_UPGRADE: "0", FX_SOUND: "0",
          FX_DISABLE_KEYCHAIN: "1", FX_TEST_SKIP_ONBOARDING: "1",
          AI_GATEWAY_API_KEY: "perm-global-test-key",
        },
        stderrPath: fx.stderrPath,
      });
      await activeSession.waitForComposer(TIMEOUT);
      await activeSession.sendText('/allowlist remove command "echo ok"');
      await activeSession.waitForText("removed command", TIMEOUT);
      await closeTui();
      const keptShadow = await cli(["permissions", "--json"], fx, { FX_HOME: fx.profile });
      expect(keptShadow.code, keptShadow.stderr).toBe(0);
      expect(hasRule((JSON.parse(keptShadow.stdout) as { rules: PermRule[] }).rules, "bash", "echo global-allow", "allow")).toBe(false);
    } finally { fx.cleanup(); }
  }, 120_000);

  serialTest("never executes a globally denied or asked command across seeded workspace permission cases", async () => {
    const fx = makeCase();
    try {
      const SEED = 0x56140701;
      const rng = mulberry32(SEED);
      const tracePath = join(fx.home, "trace-perm-fuzz.log");
      const env = { FX_HOME: fx.profile, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "config,permission" };
      const wsOptions: readonly Record<string, unknown>[] = [
        {},
        { bash: { "echo ok": "allow" } },
        { bash: { "touch *": "allow" } },
        { "*": "allow" },
        { bash: { "touch *seeded*": "allow" } },
        { bash: { "touch *seeded*": "ask" } },
        { bash: { "touch *seeded*": "deny" } },
      ];
      for (let i = 0; i < 16; i += 1) {
        const wsPerm = wsOptions[Math.floor(rng() * wsOptions.length)]!;
        const isAsk = rng() < 0.5;
        const globalPerm = isAsk
          ? { bash: { "touch *seeded*": "ask" } }
          : { bash: { "touch *seeded*": "deny" } };
        const marker = join(fx.workspace, `seeded-${i}.txt`);
        rmSync(marker, { force: true });
        fx.writeSettings({
          permission_mode: "auto",
          permission: globalPerm,
          workspaces: { [fx.workspace]: { permission: wsPerm } },
        });
        const reqBefore = fx.gateway.requests.length;
        fx.queue.length = 0;
        fx.queue.push(
          () => fakeShellRun(`sg-${i}`, `touch seeded-${i}.txt`),
          () => fakeGatewayFinalText(`SG_${i}`),
        );
        const run = await cli(["ask", "--json", "--no-save", "--auto", `run seeded ${i}`], fx, env);
        const wsDenies = (wsPerm.bash as Record<string, string> | undefined)?.["touch *seeded*"] === "deny";
        const expectDeny = !isAsk || wsDenies;
        expect(run.code, `seed=${SEED} iter=${i} isAsk=${isAsk} wsDenies=${wsDenies} trace=${tracePath}\n${run.stderr}`).toBe(expectDeny ? 0 : 1);
        expect(existsSync(marker), `seed=${SEED} iter=${i} isAsk=${isAsk} trace=${tracePath}`).toBe(false);
        if (expectDeny) {
          expect(JSON.stringify(fx.gateway.requests.slice(reqBefore)), `seed=${SEED} iter=${i} trace=${tracePath}`).toContain(POLICY_DENIED);
        } else {
          expect(run.stderr, `seed=${SEED} iter=${i} trace=${tracePath}`).toContain("a permission rule asks before this action");
        }
      }
      // Working control: workspace allow runs when no global deny or ask matches.
      const okMarker = join(fx.workspace, "seeded-ok.txt");
      rmSync(okMarker, { force: true });
      fx.writeSettings({
        permission_mode: "auto",
        permission: { bash: { "touch *other*": "deny" } },
        workspaces: { [fx.workspace]: { permission: { bash: { "touch seeded-ok.txt": "allow" } } } },
      });
      fx.queue.length = 0;
      fx.queue.push(
        () => fakeShellRun("sg-ok", "touch seeded-ok.txt"),
        () => fakeGatewayFinalText("SG_OK"),
      );
      await cli(["ask", "--json", "--no-save", "--auto", "run control"], fx, env);
      expect(existsSync(okMarker), `control trace=${tracePath}`).toBe(true);
    } finally { fx.cleanup(); }
  }, 120_000);
});
