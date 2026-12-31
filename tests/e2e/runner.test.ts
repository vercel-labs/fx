import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { execFileSync, type ChildProcess, spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { hostname, tmpdir } from "node:os";
import { basename, join } from "node:path";
import { FX_BIN, runFx } from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewaySerializedToolCall,
  fakeGatewayToolCall,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
  shellQuote,
} from "./tmux-helpers";
import { type FakeVercelFaults, type FakeVercelLogEntry, tarEntries } from "./fixtures/fake-vercel-api";
import { endedLogLines, onlySessionId } from "./saved-sessions";
import { parseToolResultJson } from "./tool-result-json";
import {
  expectRemoteLoginNeverSent,
  fakeApiToken,
  fakeLoginToken,
  fakeOtherUser,
  fakeSecondTeam,
  fakeTeam,
  fakeUser,
  type RemoteSetupFixture,
  repoKeyFor,
  seedConsent,
  type SetupProject,
  type SetupTeam,
  startRemoteSetupFixture,
  writeCliLoginAndTeam,
} from "./remote-setup-fixture";
import { bunSpawnFx, bunSpawnFxSync, spawnFx } from "./fx-spawn";
import { waitForFileState } from "./fixtures/shared-helpers";

// The `runner` field of `shell`. With the sandbox policy on, the shell schema
// advertises it, and a run that names it goes to its placement. The sandbox
// cases use the fake Vercel API, so a refused run shows no exec request in its log.
const TIMEOUT = 60_000;
const HAS_TMUX = tmuxAvailable();

// Every test folder lives under one base folder, which the fake maps to its own folder
// (macRoots), so a command's mkdir and the push agree on one path.
const testBase = realpathSync(mkdtempSync(join(tmpdir(), "fx-runner-e2e-")));

afterAll(() => {
  rmSync(testBase, { recursive: true, force: true });
});

// The `shell` schema a surface advertises, as property names in order.
// `fx ask --no-save` gets the process-only form; the TUI and ACP get the full form.
// The runner field comes last in both when it is on.
const ASK_KEYS = ["action", "command", "cwd", "profile", "yield_time_ms", "timeout_ms", "session_id", "force"];
const FULL_KEYS = [
  "action",
  "command",
  "cwd",
  "profile",
  "shell",
  "tty",
  "yield_time_ms",
  "timeout_ms",
  "reload",
  "session_id",
  "chars",
  "force",
];
const RUNNER_PROPERTY = {
  type: "string",
  enum: ["local", "remote"],
  description: "For run: local (this machine, default) or remote (the user's sandbox).",
};

// The result of `foo` on a run with the runner field off, recorded on the
// binary before the runner field existed. `runner` must give the same result
// with only the name changed.
const FOO_RESULT =
  '{"error":{"code":"invalid_shell_request","executed":false,"problems":["foo is not accepted for run."]}}';

// The refusals of the runner field, with the spec's message for each.
const REFUSAL_PREFIX = "fx did not run this command: ";
const E1 = 'runner must be "local" or "remote"';
const E2_STOP = "runner is not accepted for stop.";
const E3_SHELL = "shell applies only to local runs";
const E3_RELOAD = "reload applies only to local runs";
const E3_PROFILE = "profile applies only to local runs";
const E12 = `${REFUSAL_PREFIX}a tty=true command cannot run in a sandbox. Run it without tty, or change the rule in ~/.fx/sandbox/config.json.`;

type ShellSchema = { properties: Record<string, unknown>; required: string[] };
type Gateway = ReturnType<typeof startFakeGateway>;
type GatewayResponse = Parameters<typeof startFakeGateway>[0][number];
type Profile = { home: string; workspace: string };
type Fixture = Profile & { logStart: number; gateway: Gateway; setup: RemoteSetupFixture };

const homes: string[] = [];
const gateways: Array<{ stop(): void }> = [];
const sessions: TmuxSession[] = [];
const children: ChildProcess[] = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const gateway of gateways.splice(0)) gateway.stop();
  // Only processes this file started: the fake sandbox daemon and the ACP server.
  for (const child of children.splice(0)) child.kill("SIGKILL");
  for (const home of homes.splice(0)) rmSync(home, { recursive: true, force: true });
});

function createDir(): string {
  const dir = realpathSync(mkdtempSync(join(testBase, "case-")));
  homes.push(dir);
  return dir;
}

function createProfile(sandboxOn: boolean): Profile {
  const home = createDir();
  const workspace = createDir();
  mkdirSync(join(home, ".fx"), { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ experimental: { sandbox_execution: sandboxOn } }));
  return { home, workspace };
}

function gatewayEnv(home: string, gateway: Gateway): Record<string, string | undefined> {
  return {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-runner-key",
    VERCEL_OIDC_TOKEN: undefined,
    VERCEL_TOKEN: undefined,
    FX_DISABLE_KEYCHAIN: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_PERMISSION_MODE: "auto",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
}

function shellSchemaFrom(body: string): ShellSchema | undefined {
  const tools = (JSON.parse(body) as { tools?: Array<{ name: string; inputSchema?: ShellSchema }> }).tools ?? [];
  return tools.find(({ name }) => name === "shell")?.inputSchema;
}

async function firstShellSchema(gateway: Gateway): Promise<ShellSchema> {
  const started = Date.now();
  while (Date.now() - started < TIMEOUT) {
    for (const request of gateway.requests) {
      const schema = shellSchemaFrom(request.body);
      if (schema) return schema;
    }
    await Bun.sleep(100);
  }
  throw new Error("no gateway request advertised the shell tool");
}

function expectShellSchema(schema: ShellSchema, keys: string[], runnerOn: boolean): void {
  expect(schema.required).toEqual(["action"]);
  if (!runnerOn) {
    expect(Object.keys(schema.properties)).toEqual(keys);
    expect(schema.properties).not.toHaveProperty("runner");
    return;
  }
  expect(Object.keys(schema.properties)).toEqual([...keys, "runner"]);
  expect(schema.properties.runner).toEqual(RUNNER_PROPERTY);
}

// The tool result texts in one request body, in order.
function toolResultsIn(body: string): string[] {
  const texts: string[] = [];
  const parsed = JSON.parse(body) as { prompt?: Array<{ content: unknown }> };
  for (const message of parsed.prompt ?? []) {
    if (!Array.isArray(message.content)) continue;
    for (const part of message.content as Array<Record<string, unknown>>) {
      if (part.type !== "tool-result") continue;
      const output = part.output as { value?: unknown };
      texts.push(typeof output?.value === "string" ? output.value : JSON.stringify(output));
    }
  }
  return texts;
}

// Every distinct tool result text fx sent back to the model, in order. Each
// request carries the whole history, so a result is listed once.
function toolResults(gateway: Gateway): string[] {
  const results: string[] = [];
  for (const request of gateway.requests.slice(1)) {
    for (const text of toolResultsIn(request.body)) {
      if (!results.includes(text)) results.push(text);
    }
  }
  return results;
}

// The number of tool calls whose result the model received with this text.
// `toolResults` drops a repeated text, so two refused calls count once there.
function callsWithResult(gateway: Gateway, text: string): number {
  const byCall = new Map<string, string>();
  for (const request of gateway.requests.slice(1)) {
    const parsed = JSON.parse(request.body) as { prompt?: Array<{ content: unknown }> };
    for (const message of parsed.prompt ?? []) {
      if (!Array.isArray(message.content)) continue;
      for (const part of message.content as Array<Record<string, unknown>>) {
        if (part.type !== "tool-result") continue;
        const output = part.output as { value?: unknown };
        byCall.set(String(part.toolCallId), typeof output?.value === "string" ? output.value : JSON.stringify(output));
      }
    }
  }
  return [...byCall.values()].filter((value) => value === text).length;
}

// Every tool result text fx sent back to the model, in order.
function toolTexts(gateway: Gateway): string {
  return toolResults(gateway).join("\n");
}

// The session ID of the first shell result in a request body, to poll that run.
function runSessionId(body: string): string {
  for (const text of toolResultsIn(body)) {
    if (!text.startsWith("{")) continue;
    const sessionId = parseToolResultJson<{ session_id?: string }>(text).session_id;
    if (sessionId) return sessionId;
  }
  throw new Error("the shell result has no session_id");
}

async function askShellSchema(runnerOn: boolean): Promise<ShellSchema> {
  const { home, workspace } = createProfile(runnerOn);
  const gateway = startFakeGateway([fakeGatewayFinalText("Schema checked.\n")]);
  gateways.push(gateway);
  const result = await runFx(["ask", "--json", "--yolo", "--no-save", "Show the shell schema."], {
    cwd: workspace,
    env: gatewayEnv(home, gateway),
    timeoutMs: TIMEOUT,
  });
  expect(result.code).toBe(0);
  return firstShellSchema(gateway);
}

async function tuiShellSchema(runnerOn: boolean): Promise<ShellSchema> {
  const { home, workspace } = createProfile(runnerOn);
  const gateway = startFakeGateway([fakeGatewayFinalText("Schema checked.\n"), fakeGatewayFinalText("Schema checked.\n")]);
  gateways.push(gateway);
  const session = await TmuxSession.create({
    cmd: shellQuote(FX_BIN),
    cwd: workspace,
    env: gatewayEnv(home, gateway),
    width: 112,
    height: 32,
    stderrPath: join(home, "stderr.log"),
    startupWaitMs: 0,
  });
  sessions.push(session);
  await session.waitForComposer(TIMEOUT);
  await session.sendText("Show the shell schema.");
  return firstShellSchema(gateway);
}

// The text fx sent back for one shell call, with the runner field off or on.
async function askShellResult(sandboxOn: boolean, input: object): Promise<string> {
  const { home, workspace } = createProfile(sandboxOn);
  const gateway = startFakeGateway([fakeGatewayToolCall("call-1", "shell", input), fakeGatewayFinalText("done\n")]);
  gateways.push(gateway);
  const result = await runFx(["ask", "--json", "--yolo", "--no-save", "Run it."], {
    cwd: workspace,
    env: gatewayEnv(home, gateway),
    timeoutMs: TIMEOUT,
  });
  expect(result.code).toBe(0);
  return toolTexts(gateway);
}

// ---- the sandbox fixture, as sandbox-provider.test.ts builds it ----

function git(cwd: string, args: string[]) {
  execFileSync("git", ["-c", "commit.gpgsign=false", ...args], {
    cwd,
    env: {
      ...process.env,
      GIT_AUTHOR_NAME: "fx test",
      GIT_AUTHOR_EMAIL: "test@example.com",
      GIT_COMMITTER_NAME: "fx test",
      GIT_COMMITTER_EMAIL: "test@example.com",
    },
    stdio: "ignore",
  });
}

// A repository with one commit, a sandbox config whose provider is the fake
// CLI, and the sandbox on. The model's responses are `responses`.
// `config` adds to the sandbox config, given the repo path: rules and folder defaults.
async function withSandboxFixture(
  responses: GatewayResponse[] | Parameters<typeof startDynamicFakeGateway>[0],
  body: (fixture: Fixture) => Promise<void>,
  config: (repo: string) => object = () => ({}),
  sandboxOn = true,
  setup?: RemoteSetupFixture,
  homeViaLink = false,
  homeName = "home",
  repoName = "repo",
) {
  const root = createDir();
  const home = join(root, homeName);
  const repo = join(root, repoName);
  // The fake maps this root's Mac paths to its own folder, so a command's mkdir and the
  // push agree on one path. A test that brings its own setup keeps it.
  const ownSetup = setup ? undefined : startRemoteSetupFixture({ macRoots: [realpathSync(root)] });
  const active = setup ?? ownSetup!;
  // HOME is a symlink to the real folder, as macOS reaches $TMPDIR through /var.
  if (homeViaLink) {
    mkdirSync(join(root, "real-home"));
    symlinkSync(join(root, "real-home"), home);
  }
  mkdirSync(join(home, ".fx", "sandbox"), { recursive: true });
  mkdirSync(repo);
  writeFileSync(join(repo, "a.txt"), "hello\n");
  git(repo, ["init", "-q"]);
  git(repo, ["add", "a.txt"]);
  git(repo, ["commit", "-q", "-m", "initial"]);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ experimental: { sandbox_execution: sandboxOn } }));
  const defaultRemote = active.remoteFor(fakeTeam, { id: fakeTeam.projects[0]!.id, name: "fx-sandbox" });
  const configBody = {
    rules: [],
    remote: defaultRemote,
    ...config(repo),
  } as Record<string, unknown>;
  writeFileSync(join(home, ".fx", "sandbox", "config.json"), JSON.stringify(configBody));
  const remoteSection = configBody.remote as Record<string, string> | undefined;
  if (remoteSection?.user_id && remoteSection.team_id && remoteSection.project_id) {
    seedConsent(home, remoteSection.user_id, repo, remoteSection.team_id, remoteSection.project_id);
  }
  const gateway = Array.isArray(responses) ? startFakeGateway(responses) : startDynamicFakeGateway(responses);
  gateways.push(gateway);
  try {
    await body({ home, workspace: realpathSync(repo), gateway, setup: active, logStart: active.api.log.length });
    if (ownSetup) checkLoginWhenSignedIn(ownSetup.api);
  } finally {
    ownSetup?.stop();
  }
}

// Once per fake: a fake that signed in saw only the test token, never the login. A fake
// that never signed in has no login to check.
function checkLoginWhenSignedIn(api: RemoteSetupFixture["api"]) {
  if (api.log.some((entry) => entry.route === "user")) expectRemoteLoginNeverSent(api);
}

// The fake Vercel API's requests made since this fixture started. The API is shared by
// the file, so a fixture reads only its own entries.
function apiSince(fixture: Fixture) {
  return fixture.setup.api.log.slice(fixture.logStart);
}

// This fixture's exec commands, as the fake saw them: a start for each, and an exit
// once it ended.
function events(fixture: Fixture): Array<Record<string, unknown>> {
  const ids = new Set(apiSince(fixture).filter((entry) => entry.route === "cmd" && entry.kind === "exec").map((entry) => entry.commandId));
  const out: Array<Record<string, unknown>> = [];
  for (const command of fixture.setup.api.commands()) {
    if (!ids.has(command.id)) continue;
    out.push({ ev: "start", id: command.id, argv: command.args });
    if (command.status !== "running") out.push({ ev: "exit", id: command.id, code: command.exitCode });
  }
  return out;
}

// The requests that mean a command reached the sandbox or ran in it: a sandbox create,
// or an exec command.
function execEvents(fixture: Fixture): Array<Record<string, unknown>> {
  return apiSince(fixture).filter((entry) => entry.route === "createSandbox" || (entry.route === "cmd" && entry.kind === "exec"));
}

// One fx ask in the sandbox fixture. The model's responses already carry the call.
async function askSandbox(fixture: Fixture): Promise<string> {
  const result = await runFx(["ask", "--json", "--permission-mode", "full-access", "Run it."], {
    cwd: fixture.workspace,
    timeoutMs: TIMEOUT,
    env: { ...gatewayEnv(fixture.home, fixture.gateway), ...fixture.setup.env },
  });
  expect(result.code).toBe(0);
  return toolTexts(fixture.gateway);
}

// A tool call whose arguments are the raw JSON text given, as a provider sends
// them: a string. An object input would be re-encoded by the gateway parser,
// which rejects a duplicate key before the tool sees it.
function fakeGatewayRawToolCall(id: string, name: string, rawInput: string): Response {
  const call = JSON.stringify({ type: "tool-call", toolCallId: id, toolName: name, input: rawInput });
  const finish = JSON.stringify({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
  return new Response(`data: ${call}\n\ndata: ${finish}\n\ndata: [DONE]\n\n`, {
    headers: { "content-type": "text/event-stream" },
  });
}

// A shell call whose input is built when the model asks, so it can name the
// fixture's workspace, which exists only once the fixture has started.
function shellCallAt(input: () => object): GatewayResponse[] {
  return [(_body: string) => fakeGatewayToolCall("call-1", "shell", input()), fakeGatewayFinalText("done\n")];
}

function cwdRefusal(workspace: string): string {
  return `${REFUSAL_PREFIX}a remote run needs a cwd inside the workspace ${workspace}.`;
}

function shellCall(input: object): GatewayResponse[] {
  return [fakeGatewayToolCall("call-1", "shell", input), fakeGatewayFinalText("done\n")];
}

// ---- ACP over stdio, one JSON-RPC request at a time ----

function acpClient(proc: ChildProcess) {
  const pending = new Map<number, (message: any) => void>();
  let buffer = "";
  proc.stdout!.on("data", (chunk: Buffer) => {
    buffer += chunk.toString();
    const lines = buffer.split("\n");
    buffer = lines.pop() ?? "";
    for (const line of lines) {
      if (!line.trim()) continue;
      const message = JSON.parse(line) as { id?: number; method?: string };
      if (message.method === undefined && typeof message.id === "number" && pending.has(message.id)) {
        pending.get(message.id)!(message);
        pending.delete(message.id);
      }
    }
  });
  let nextId = 1;
  return {
    request(method: string, params: object): Promise<any> {
      const id = nextId++;
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error(`ACP ${method} timed out`)), TIMEOUT);
        pending.set(id, (message) => {
          clearTimeout(timer);
          resolve(message.result ?? message.error ?? message);
        });
        proc.stdin!.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
      });
    },
  };
}

// ---- the cases ----

describe("fx ask advertises the shell runner field only with sandbox execution on", () => {
  test("setting off: the process-only shell schema has no runner field", async () => {
    expectShellSchema(await askShellSchema(false), ASK_KEYS, false);
  }, TIMEOUT * 2);

  test("setting on: the process-only shell schema adds runner with local and remote", async () => {
    expectShellSchema(await askShellSchema(true), ASK_KEYS, true);
  }, TIMEOUT * 2);
});

describe("the TUI advertises the shell runner field only with sandbox execution on", () => {
  test.skipIf(!HAS_TMUX)("setting off: the shell schema has no runner field", async () => {
    expectShellSchema(await tuiShellSchema(false), FULL_KEYS, false);
  }, TIMEOUT * 2);

  test.skipIf(!HAS_TMUX)("setting on: the shell schema adds runner with local and remote", async () => {
    expectShellSchema(await tuiShellSchema(true), FULL_KEYS, true);
  }, TIMEOUT * 2);
});

describe("ACP advertises the shell runner field only with sandbox execution on", () => {
  test("setting on: the first request of an ACP session has runner in shell", async () => {
    const { home, workspace } = createProfile(true);
    const gateway = startFakeGateway([fakeGatewayFinalText("Schema checked.\n"), fakeGatewayFinalText("Schema checked.\n")]);
    gateways.push(gateway);
    const proc = spawnFx(["acp"], { cwd: workspace, env: gatewayEnv(home, gateway), stdio: ["pipe", "pipe", "pipe"] });
    children.push(proc);
    const client = acpClient(proc);
    await client.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const created = (await client.request("session/new", { cwd: workspace, mcpServers: [] })) as { sessionId: string };
    await client.request("session/prompt", {
      sessionId: created.sessionId,
      prompt: [{ type: "text", text: "Show the shell schema." }],
    });
    const schema = await firstShellSchema(gateway);
    expect(Object.keys(schema.properties)).toEqual([...FULL_KEYS, "runner"]);
    expect(schema.properties.runner).toEqual(RUNNER_PROPERTY);
  }, TIMEOUT * 2);
});

describe("with the runner field off, runner is an unknown field, as foo is", () => {
  test("the result of runner is the result of foo with only the name changed", async () => {
    expect(await askShellResult(false, { action: "run", command: "true", foo: "remote" })).toBe(FOO_RESULT);
    expect(await askShellResult(false, { action: "run", command: "true", runner: "remote" })).toBe(
      FOO_RESULT.replace("foo", "runner"),
    );
  }, TIMEOUT * 2);
});

// ---- Phase 2 attacks: each case names what it expects and checks what happened ----

describe("phase 2 attacks on the runner field", () => {
  test("attack 1: runner values that are not local or remote are refused, and nothing runs", async () => {
    for (const value of ["REMOTE", " remote", "", 1, ["remote"], { x: 1 }]) {
      await withSandboxFixture(shellCall({ action: "run", command: "touch made.txt", runner: value }), async (fixture) => {
        expect(await askSandbox(fixture)).toContain(E1);
        expect(execEvents(fixture)).toEqual([]);
        expect(existsSync(join(fixture.workspace, "made.txt"))).toBe(false);
      });
    }
  }, TIMEOUT * 8);

  test("attack 1 null: a null runner is read as absent, so the run is local", async () => {
    await withSandboxFixture(shellCall({ action: "run", command: "touch made.txt", runner: null }), async (fixture) => {
      const text = await askSandbox(fixture);
      expect(text).not.toContain(E1);
      expect(text).toContain('"state":"completed"');
      expect(existsSync(join(fixture.workspace, "made.txt"))).toBe(true);
      expect(execEvents(fixture)).toEqual([]);
    });
  }, TIMEOUT * 2);

  test("attack 2: a duplicate runner key is rejected before the shell tool reads it, in both orders", async () => {
    for (const raw of [
      '{"action":"run","command":"echo hi","runner":"local","runner":"remote"}',
      '{"action":"run","command":"echo hi","runner":"remote","runner":"local"}',
    ]) {
      await withSandboxFixture(
        [fakeGatewayRawToolCall("call-1", "shell", raw), fakeGatewayFinalText("done\n")],
        async (fixture) => {
          const text = await askSandbox(fixture);
          expect(text).toContain("Tool arguments repeated an object key");
          expect(text).not.toContain("output_delta");
          expect(execEvents(fixture)).toEqual([]);
        },
        () => ({ rules: [{ command: "echo*", runner: "local" }] }),
      );
    }
  }, TIMEOUT * 4);

  test("attack 3: a remote cwd that leaves the workspace is refused, and the root itself is not", async () => {
    const cases: Array<{ cwd: (root: string) => string; refused: boolean }> = [
      { cwd: () => "../outside", refused: true },
      { cwd: () => "sub/../../outside", refused: true },
      { cwd: (root) => root, refused: false },
      { cwd: (root) => `${root}/`, refused: false },
    ];
    for (const { cwd, refused } of cases) {
      let root = "";
      await withSandboxFixture(
        shellCallAt(() => ({ command: "echo hi", runner: "remote", cwd: cwd(root) })),
        async (fixture) => {
          root = fixture.workspace;
          mkdirSync(join(fixture.workspace, "..", "outside"), { recursive: true });
          mkdirSync(join(fixture.workspace, "sub"), { recursive: true });
          const text = await askSandbox(fixture);
          if (refused) {
            expect(text).toContain(cwdRefusal(fixture.workspace));
            expect(execEvents(fixture)).toEqual([]);
          } else {
            expect(text).not.toContain("cwd inside");
            expect(text).toContain("hi");
            expect(execEvents(fixture).length).toBeGreaterThan(0);
          }
        },
      );
    }
  }, TIMEOUT * 8);

  test("attack 3 symlink: a link inside the root that points outside is refused, and never runs locally", async () => {
    await withSandboxFixture(
      shellCallAt(() => ({ command: "echo hi", runner: "remote", cwd: "link" })),
      async (fixture) => {
        mkdirSync(join(fixture.workspace, "..", "outside"), { recursive: true });
        symlinkSync(join(fixture.workspace, "..", "outside"), join(fixture.workspace, "link"));
        // Recorded: resolveCwd refuses the link before placement, with its own
        // message, so the E13 text is not used here. Nothing runs.
        expect(await askSandbox(fixture)).toBe("shell run cwd is invalid: PathOutsideWorkspace");
        expect(execEvents(fixture)).toEqual([]);
      },
    );
  }, TIMEOUT * 2);

  test("attack 4: runner local with a rule that picks remote runs remote, and the line says so", async () => {
    await withSandboxFixture(
      shellCall({ command: "echo hi", runner: "local" }),
      async (fixture) => {
        const text = await askSandbox(fixture);
        expect(text).toContain("hi");
        expect(execEvents(fixture).length).toBeGreaterThan(0);
        expect(text.endsWith('"notice":"fx: ran on remote because of your rule for echo*"}')).toBe(true);
      },
      () => ({ rules: [{ command: "echo*", runner: "remote" }] }),
    );
  }, TIMEOUT * 2);

  test("attack 5a: runner remote with tty and no rule is refused as E12, and nothing runs", async () => {
    await withSandboxFixture(shellCall({ command: "echo hi", runner: "remote", tty: true }), async (fixture) => {
      expect(await askSandbox(fixture)).toBe(E12);
      expect(execEvents(fixture)).toEqual([]);
    });
  }, TIMEOUT * 2);

  test("attack 5b: runner remote with tty and a local rule runs locally, and the first result has the line", async () => {
    await withSandboxFixture(
      shellCall({ command: "echo hi", runner: "remote", tty: true }),
      async (fixture) => {
        const text = await askSandbox(fixture);
        expect(text).toContain("hi");
        expect(text.endsWith('"notice":"fx: ran on local because of your rule for echo*"}')).toBe(true);
        expect(execEvents(fixture)).toEqual([]);
      },
      () => ({ rules: [{ command: "echo*", runner: "local" }] }),
    );
  }, TIMEOUT * 2);

  test("attack 6: runner remote on a run with no command gives the result a run with no command gives", async () => {
    let withRunner = "";
    let without = "";
    await withSandboxFixture(shellCall({ action: "run", runner: "remote" }), async (fixture) => {
      withRunner = await askSandbox(fixture);
      expect(execEvents(fixture)).toEqual([]);
    });
    await withSandboxFixture(shellCall({ action: "run" }), async (fixture) => {
      without = await askSandbox(fixture);
      expect(execEvents(fixture)).toEqual([]);
    });
    expect(withRunner).toBe(without);
  }, TIMEOUT * 4);

  test("attack 7: a subagent child's first request has runner in shell when the switch is on", async () => {
    const { home, workspace } = createProfile(true);
    const childBodies: string[] = [];
    const gateway = startDynamicFakeGateway((body) => {
      if (!body.includes('"name":"subagent"')) {
        childBodies.push(body);
        return fakeGatewayFinalText("child done\n");
      }
      if (body.includes("call-sub")) return fakeGatewayFinalText("delegated\n");
      return fakeGatewayToolCall("call-sub", "subagent", {
        action: "message",
        agent: "reviewer",
        message: "Check the shell schema.",
        report: "final",
      });
    });
    gateways.push(gateway);
    const result = await runFx(["ask", "--json", "--yolo", "Delegate a check."], {
      cwd: workspace,
      env: gatewayEnv(home, gateway),
      timeoutMs: TIMEOUT,
    });
    expect(result.code).toBe(0);
    expect(childBodies.length).toBeGreaterThan(0);
    const schema = shellSchemaFrom(childBodies[0]);
    expect(schema?.properties.runner).toEqual(RUNNER_PROPERTY);
    // A child gets the full shell schema, as it did before the runner work: its
    // projection never used the process-only variant. Only `runner` is new.
    expect(Object.keys(schema?.properties ?? {})).toEqual([
      "action",
      "command",
      "cwd",
      "profile",
      "shell",
      "tty",
      "yield_time_ms",
      "timeout_ms",
      "reload",
      "session_id",
      "chars",
      "force",
      "runner",
    ]);
  }, TIMEOUT * 2);

  test("attack 8: with the switch off, runner remote and a rule that places remote are refused as unknown, and nothing is placed", async () => {
    await withSandboxFixture(
      shellCall({ command: "echo hi", runner: "remote" }),
      async (fixture) => {
        expect(await askSandbox(fixture)).toBe(
          '{"error":{"code":"invalid_shell_request","executed":false,"problems":["runner is not accepted for run."]}}',
        );
        expect(events(fixture)).toEqual([]);
      },
      () => ({ rules: [{ command: "echo*", runner: "remote" }] }),
      false,
    );
  }, TIMEOUT * 2);
});

describe("a home folder reached through a symlink still runs commands (the fx home is resolved)", () => {
  test("a remote run goes through the sandbox", async () => {
    await withSandboxFixture(
      shellCall({ command: "echo linked-remote", runner: "remote" }),
      async (fixture) => {
        const text = await askSandbox(fixture);
        expect(text).toContain("linked-remote");
        expect(text).not.toContain("fx did not run");
        expect(execEvents(fixture).length).toBeGreaterThan(0);
      },
      () => ({}),
      true,
      undefined,
      true,
    );
  }, TIMEOUT * 2);

  test("a local command is not refused", async () => {
    await withSandboxFixture(
      shellCall({ command: "echo linked-local" }),
      async (fixture) => {
        const text = await askSandbox(fixture);
        expect(text).toContain("linked-local");
        expect(text).not.toContain("fx did not run");
        expect(execEvents(fixture)).toEqual([]);
      },
      () => ({}),
      true,
      undefined,
      true,
    );
  }, TIMEOUT * 2);
});

describe("a run that goes somewhere other than the request says why (D2, D3, D7)", () => {
  test("D3: a rule that picks local adds its line last, and nothing reaches the sandbox", async () => {
    await withSandboxFixture(
      shellCall({ command: "echo hi", runner: "remote" }),
      async (fixture) => {
        const text = await askSandbox(fixture);
        expect(text).toContain("hi");
        expect(text.endsWith('"notice":"fx: ran on local because of your rule for echo*"}')).toBe(true);
        expect(text.match(/fx: ran/g)).toHaveLength(1);
        expect(execEvents(fixture)).toEqual([]);
      },
      () => ({ rules: [{ command: "echo*", runner: "local" }] }),
    );
  }, TIMEOUT * 2);

  test("D2: an isolated folder default adds the floor line, and the run goes through the sandbox", async () => {
    await withSandboxFixture(
      shellCall({ command: "echo hi", runner: "local" }),
      async (fixture) => {
        const text = await askSandbox(fixture);
        expect(text).toContain("hi");
        expect(text.endsWith(`"notice":"fx: ran isolated because of your folder rule for ${fixture.workspace}"}`)).toBe(true);
        expect(execEvents(fixture).length).toBeGreaterThan(0);
      },
      (repo) => ({ workspaces: { [repo]: "isolated" } }),
    );
  }, TIMEOUT * 2);

  test("no line when the request already matches the rule's target", async () => {
    await withSandboxFixture(
      shellCall({ command: "echo hi", runner: "local" }),
      async (fixture) => {
        const text = await askSandbox(fixture);
        expect(text).toContain("hi");
        expect(text).not.toContain("fx: ran");
        expect(execEvents(fixture)).toEqual([]);
      },
      () => ({ rules: [{ command: "echo*", runner: "local" }] }),
    );
  }, TIMEOUT * 2);

  test("AC-2: setting on with no rules, a call without runner runs locally: local output, no notice, and no request to the fake API", async () => {
    await withSandboxFixture(shellCall({ command: "echo local-output" }), async (fixture) => {
      const text = await askSandbox(fixture);
      expect(text).toContain("local-output");
      expect(text).not.toContain('"notice":');
      expect(text).not.toContain("fx: ran");
      expect(apiSince(fixture)).toEqual([]);
    });
  }, TIMEOUT * 2);

  test("AC-4: a rule for local sets local outside an isolated folder; inside it the floor wins, and a cwd outside is E13", async () => {
    // Elsewhere: the rule alone picks local. The command is echo, not make, so no real build runs here.
    await withSandboxFixture(
      shellCall({ command: "echo deploy-docs", runner: "remote" }),
      async (fixture) => {
        const text = await askSandbox(fixture);
        expect(text).toContain("deploy-docs");
        expect(text.match(/fx: ran on local because of your rule for echo deploy\*/g)).toHaveLength(1);
        expect(execEvents(fixture)).toEqual([]);
      },
      () => ({ rules: [{ command: "echo deploy*", runner: "local" }] }),
    );
    // In the isolated folder the floor is a boundary: a local request runs isolated, and a cwd outside is refused.
    const outside = createDir();
    await withSandboxFixture(
      [
        fakeGatewayToolCall("call-1", "shell", { command: "ls", runner: "local" }),
        fakeGatewayToolCall("call-2", "shell", { command: "ls", runner: "local", cwd: outside }),
        fakeGatewayFinalText("done\n"),
      ],
      async (fixture) => {
        const text = await askSandbox(fixture);
        expect(text.match(/fx: ran isolated because of your folder rule for /g)).toHaveLength(1);
        expect(text.match(/needs a cwd inside the workspace/g)).toHaveLength(1);
        expect(execEvents(fixture).length).toBeGreaterThan(0);
      },
      (repo) => ({ rules: [{ command: "echo deploy*", runner: "local" }], workspaces: { [repo]: "isolated" } }),
    );
  }, TIMEOUT * 4);

  test("a background run gets the line on its first result, and the poll that finishes it does not", async () => {
    await withSandboxFixture(
      [
        fakeGatewayToolCall("call-1", "shell", {
          action: "run",
          command: "sleep 2; echo done",
          runner: "remote",
          yield_time_ms: 0,
        }),
        (body: string) =>
          fakeGatewayToolCall("call-2", "shell", {
            action: "interact",
            session_id: runSessionId(body),
            yield_time_ms: 10_000,
          }),
        fakeGatewayFinalText("done\n"),
      ],
      async (fixture) => {
        await askSandbox(fixture);
        const results = toolResults(fixture.gateway);
        expect(results[0]).toContain('"state":"running"');
        expect(results[0].endsWith('"notice":"fx: ran on local because of your rule for sleep*"}')).toBe(true);
        expect(results[1]).toContain("done");
        expect(results[1]).not.toContain("fx: ran");
      },
      () => ({ rules: [{ command: "sleep*", runner: "local" }] }),
    );
  }, TIMEOUT * 2);
});

// ---- remote setup: the prompts, the refusals and the first run (spec AC-5 to AC-7, AC-18, AC-20, AC-25, AC-30) ----

// The setup refusals, word for word from src/core/runner/setup_host.zig.
const E5_NO_LOGIN = "fx did not run this command: no Vercel login. Ask the person to run `vercel login` or set VERCEL_TOKEN.";
const E6_LOGIN_REJECTED =
  "fx did not run this command: the Vercel login has expired or was rejected. Ask the person to run `vercel whoami` to refresh it, or run `vercel login`.";
const E7_NO_CHANNEL =
  "fx did not run this command: this repository needs remote consent, and fx cannot ask here. Run the first remote command in the fx TUI or `fx ask` in a terminal.";
const E8_DECLINED =
  "fx did not run this command: the person declined copying this repository to Vercel. Do not retry in this turn.";
const E10_SUB_AGENT =
  "fx did not run this command: this repository is not set up for remote commands. Set it up from the main conversation first.";
const INTERIM_TEXT = "the sandbox provider cannot be used: ";
const NO_REMOTE = (): object => ({ remote: undefined });
// The setup lists, which no model request may carry (AC-5, spec line 370): the ids of
// every team and project the fake sets up, and the names of the team and project that
// the test did not use. The team and project a run used are named in its note (N14),
// so their names are not in this list.
const SETUP_NAMES = [
  "team_fx_test", "prj_fx_test", "team_fx_second", "prj_fx_second",
  "fx-second-team", "fx second team", "fx-second-project",
];

function copyMessage(teamName: string, projectName: string): string {
  return `fx asks: Copy this repository to Vercel team ${teamName}, project ${projectName}? fx copies its tracked and unignored files to a sandbox there for remote commands.`;
}

function teamWithSandbox(team: SetupTeam, sandboxId = `prj_sandbox_${team.id}`): SetupTeam {
  return { ...team, projects: [...team.projects, { id: sandboxId, name: "fx-sandbox" }] };
}

async function withSetup(
  options: Parameters<typeof startRemoteSetupFixture>[0],
  body: (setup: RemoteSetupFixture) => Promise<void>,
) {
  const setup = startRemoteSetupFixture({ macRoots: [testBase], ...options });
  try {
    await body(setup);
    checkLoginWhenSignedIn(setup.api);
  } finally {
    setup.stop();
  }
}

function sandboxConfigText(fixture: Fixture): string {
  return readFileSync(join(fixture.home, ".fx", "sandbox", "config.json"), "utf8");
}

function consentFilePath(home: string, userId: string, repoRoot: string): string {
  return join(realpathSync(home), ".fx", "sandbox", "state", repoKeyFor(userId, repoRoot), "consent.json");
}

function expectRemoteWritten(fixture: Fixture, team: SetupTeam, project: SetupProject, userId: string) {
  const remote = JSON.parse(sandboxConfigText(fixture)).remote;
  expect(remote).toMatchObject({
    team_id: team.id,
    team_slug: team.slug,
    project_id: project.id,
    project_name: project.name,
    user_id: userId,
  });
  expect(typeof remote.confirmed_at).toBe("string");
  const consentPath = consentFilePath(fixture.home, userId, fixture.workspace);
  expect(existsSync(consentPath)).toBe(true);
  const consent = JSON.parse(readFileSync(consentPath, "utf8"));
  expect(consent).toMatchObject({
    version: 1,
    team_id: team.id,
    project_id: project.id,
  });
  expect(typeof consent.confirmed_at).toBe("string");
}

function expectNoInterimText(...texts: string[]) {
  for (const text of texts) expect(text).not.toContain(INTERIM_TEXT);
}

function expectNoSetupNames(gateway: Gateway) {
  const bodies = gateway.requests.map((request) => request.body).join("\n");
  for (const name of SETUP_NAMES) expect(bodies).not.toContain(name);
}

type AcpElicitation = { turn: number; message: string; params: Record<string, any> };
type AcpAnswer = (params: Record<string, any>) => { action: "accept" | "decline" | "cancel"; content?: Record<string, unknown> };

/// Answers the copy question (`Yes` or `No`).
function answerCopy(choice: "Yes" | "No" = "Yes"): AcpAnswer {
  return () => ({ action: "accept", content: { copy: choice } });
}

/// One `fx acp` process with one session. Each prompt is one turn, and the
/// client answers every `elicitation/create` with `answer` and allows every
/// permission. The fake setup API and the login come from `fixture.setup`.
async function acpRun(
  fixture: Fixture,
  prompts: string[],
  answer: AcpAnswer,
  options: {
    permissionMode?: string;
    // The option id to choose for each permission request, given its params. Default: allow once.
    permissionOption?: (params: Record<string, any>) => string;
    env?: Record<string, string | undefined>;
  } = {},
): Promise<{
  elicitations: AcpElicitation[];
  stopReasons: string[];
  permissions: Array<Record<string, any>>;
  updates: Array<Record<string, any>>;
  sessionId: string;
}> {
  const env: Record<string, string> = {};
  const merged = {
    ...gatewayEnv(fixture.home, fixture.gateway),
    ...fixture.setup.env,
    FX_PERMISSION_MODE: options.permissionMode ?? "full-access",
    PATH: process.env.PATH,
    ...options.env,
  };
  for (const [key, value] of Object.entries(merged)) if (value !== undefined) env[key] = value;
  const proc = spawnFx(["acp"], { cwd: fixture.workspace, env, stdio: ["pipe", "pipe", "pipe"] });
  children.push(proc);
  const pending = new Map<number, (message: any) => void>();
  const elicitations: AcpElicitation[] = [];
  const stopReasons: string[] = [];
  const permissions: Array<Record<string, any>> = [];
  const updates: Array<Record<string, any>> = [];
  let turn = 0;
  let nextId = 1;
  let buffer = "";
  const send = (message: object) => proc.stdin!.write(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`);
  proc.stdout!.on("data", (chunk: Buffer) => {
    buffer += chunk.toString();
    const lines = buffer.split("\n");
    buffer = lines.pop() ?? "";
    for (const line of lines) {
      if (!line.trim()) continue;
      const message = JSON.parse(line) as { id?: number; method?: string; params?: Record<string, any> };
      if (message.method === undefined && typeof message.id === "number") {
        pending.get(message.id)?.(message);
        pending.delete(message.id);
      } else if (message.method === "elicitation/create" && message.id !== undefined) {
        const params = message.params ?? {};
        elicitations.push({ turn, message: params.message, params });
        send({ id: message.id, result: answer(params) });
      } else if (message.method === "session/update") {
        updates.push(message as Record<string, any>);
      } else if (message.method === "session/request_permission" && message.id !== undefined) {
        const params = message.params ?? {};
        permissions.push(params);
        const optionId = options.permissionOption?.(params) ?? "allow_once";
        send({ id: message.id, result: { outcome: { outcome: "selected", optionId } } });
      }
    }
  });
  const request = (method: string, params: object) =>
    new Promise<any>((resolve, reject) => {
      const id = nextId++;
      const timer = setTimeout(
        () => reject(new Error(`ACP ${method} timed out; elicitations: ${JSON.stringify(elicitations.map((e) => [e.turn, e.message]))}`)),
        TIMEOUT * 3,
      );
      pending.set(id, (message) => {
        clearTimeout(timer);
        resolve(message.result ?? message.error ?? message);
      });
      send({ id, method, params });
    });
  await request("initialize", { protocolVersion: 1, clientCapabilities: { elicitation: { form: {} } } });
  const created = (await request("session/new", { cwd: fixture.workspace, mcpServers: [] })) as { sessionId: string };
  for (const text of prompts) {
    turn += 1;
    const result = (await request("session/prompt", { sessionId: created.sessionId, prompt: [{ type: "text", text }] })) as {
      stopReason?: string;
    };
    stopReasons.push(String(result.stopReason));
  }
  await endAcp(proc);
  return { elicitations, stopReasons, permissions, updates, sessionId: created.sessionId };
}

/// Closes the client's input and waits for `fx acp` to exit. Until it exits it
/// holds the session's writer lock, and another `fx acp` that opens the session
/// is told it is busy (RULES D2).
async function endAcp(proc: ChildProcess): Promise<void> {
  const exited =
    proc.exitCode !== null || proc.signalCode !== null
      ? Promise.resolve()
      : new Promise<void>((resolve, reject) => {
          const timer = setTimeout(() => reject(new Error("fx acp did not exit after its input closed")), TIMEOUT);
          proc.once("exit", () => {
            clearTimeout(timer);
            resolve();
          });
        });
  proc.stdin!.end();
  await exited;
}

describe("a command grant names its placement and project (A1, AC-13)", () => {
  test("AC-13: an always grant for a local command does not admit the same command run remote, which asks once", async () => {
    await withSandboxFixture(
      [
        fakeGatewayToolCall("call-1", "shell", { command: "echo same-command" }),
        fakeGatewayFinalText("local done\n"),
        fakeGatewayToolCall("call-2", "shell", { command: "echo same-command", runner: "remote" }),
        fakeGatewayFinalText("remote done\n"),
      ],
      async (fixture) => {
        const rawInputOf = (params: Record<string, any>) => JSON.stringify(params.toolCall?.rawInput ?? {});
        const run = await acpRun(fixture, ["Run it here.", "Run it remote."], () => "", {
          permissionMode: "ask",
          permissionOption: (params) => (rawInputOf(params).includes('"runner"') ? "allow_once" : "allow_always"),
        });
        // The local command asked once, and its always grant did not admit the remote run: that run asked too.
        expect(run.permissions).toHaveLength(2);
        expect(rawInputOf(run.permissions[0]!)).not.toContain('"runner"');
        expect(rawInputOf(run.permissions[1]!)).toContain('"runner":"remote"');
        expect(execEvents(fixture).length).toBeGreaterThan(0);
        // Both runs printed the command's output, so the remote run got past its own request.
        expect((toolTexts(fixture.gateway).match(/same-command/g) ?? []).length).toBeGreaterThanOrEqual(2);
      },
    );
  }, TIMEOUT * 3);
});

// ---- A hostile refusal reaches the model encoded and the person plain ----

// The text as it sits inside a JSON string, without the quotes.
function jsonText(text: string): string {
  return JSON.stringify(text).slice(1, -1);
}

// The display items of the one saved session under the fixture's home: the
// plain text fx saved for the person, by call. The run has exited, so its log
// is read strictly.
function savedDisplayOutputs(home: string): Array<{ call_id: string; display_output: string }> {
  return (endedLogLines(home, onlySessionId(home)) as any[])
    .filter((record) => record.kind === "item" && record.type === "tool_display_output")
    .map((record) => record.data);
}

// `session/load` in a new `fx acp` process: the session/update notifications it replays.
async function acpLoadUpdates(fixture: Fixture, sessionId: string): Promise<Array<Record<string, any>>> {
  const merged = {
    ...gatewayEnv(fixture.home, fixture.gateway),
    ...fixture.setup.env,
    FX_PERMISSION_MODE: "full-access",
    PATH: process.env.PATH,
  };
  const env: Record<string, string> = {};
  for (const [key, value] of Object.entries(merged)) if (value !== undefined) env[key] = value;
  const proc = spawnFx(["acp"], { cwd: fixture.workspace, env, stdio: ["pipe", "pipe", "pipe"] });
  children.push(proc);
  const received: Array<Record<string, any>> = [];
  const waiting = new Map<number, () => void>();
  let buffer = "";
  proc.stdout!.on("data", (chunk: Buffer) => {
    buffer += chunk.toString();
    const lines = buffer.split("\n");
    buffer = lines.pop() ?? "";
    for (const line of lines) {
      if (!line.trim()) continue;
      const message = JSON.parse(line) as Record<string, any>;
      received.push(message);
      if (message.method === undefined) waiting.get(message.id)?.();
    }
  });
  const responseTo = (id: number) =>
    new Promise<void>((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(`ACP response ${id} timed out`)), TIMEOUT);
      waiting.set(id, () => {
        clearTimeout(timer);
        resolve();
      });
    });
  const send = (message: object) => proc.stdin!.write(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`);
  const initialized = responseTo(1);
  send({ id: 1, method: "initialize", params: { protocolVersion: 1, clientCapabilities: {} } });
  await initialized;
  const loaded = responseTo(2);
  send({ id: 2, method: "session/load", params: { sessionId, mcpServers: [] } });
  await loaded;
  await endAcp(proc);
  expect(received.find((message) => message.id === 2)?.error).toBeUndefined();
  return received.filter((message) => message.method === "session/update");
}

// One refused shell run, in the sandbox fixture. `fx ask --json` gets the encoded model text
// and saves the plain text; ACP shows the plain text live and after session/load.
async function expectHostileRefusal(options: {
  call: string;
  input: object;
  config: (repo: string) => object;
  homeName?: string;
  repoName?: string;
  encoded: string;
  plain: string;
}) {
  await withSandboxFixture(
    [
      fakeGatewayToolCall(`${options.call}_ask`, "shell", options.input),
      fakeGatewayFinalText("done\n"),
      fakeGatewayToolCall(`${options.call}_acp`, "shell", options.input),
      fakeGatewayFinalText("done\n"),
    ],
    async (fixture) => {
      const modelText = await askSandbox(fixture);
      expect(modelText).toContain(options.encoded);
      expect(modelText).not.toContain("\u001b");

      const displays = savedDisplayOutputs(fixture.home);
      expect(displays.map((display) => display.call_id)).toEqual([`${options.call}_ask`]);
      expect(displays[0]!.display_output).toContain(options.plain);
      expect(displays[0]!.display_output).not.toContain("\u001b");

      const run = await acpRun(fixture, ["Run it."], () => "", { permissionMode: "full-access" });
      const failedUpdates = (updates: Array<Record<string, any>>) =>
        updates
          .filter(
            (message) =>
              message.params?.update?.sessionUpdate === "tool_call_update" &&
              message.params?.update?.toolCallId === `${options.call}_acp`,
          )
          .map((message) => JSON.stringify(message.params.update));
      const live = failedUpdates(run.updates);
      expect(live.some((update) => update.includes(jsonText(options.plain)))).toBe(true);
      expect(live.some((update) => update.includes("\\u001b"))).toBe(false);

      const replayed = failedUpdates(await acpLoadUpdates(fixture, run.sessionId));
      expect(replayed.some((update) => update.includes(jsonText(options.plain)))).toBe(true);
      expect(replayed.some((update) => update.includes("\\u001b"))).toBe(false);
    },
    options.config,
    true,
    undefined,
    false,
    options.homeName,
    options.repoName,
  );
}

describe("a hostile sandbox config or provider refusal shows plain text to the person", () => {
  test("a config path with ESC, BEL, LF and a quote: the model gets it encoded, the log and ACP plain", async () => {
    await expectHostileRefusal({
      call: "call_hostile_config",
      input: { command: "echo hostile-config" },
      config: () => ({ rules: [{ command: "echo hostile*", runner: "sandbox" }] }),
      homeName: 'bad\x1b[31m\x07\n"cfg',
      encoded: "bad&#x1b;[31m&#x07;&#x0a;&quot;cfg/.fx/sandbox/config.json",
      plain: 'bad\\x1b[31m\\x07\\x0a"cfg/.fx/sandbox/config.json',
    });
  }, TIMEOUT * 3);

  test("a provider path with ESC, BEL, LF and a quote: the model gets it encoded, the log and ACP plain", async () => {
    await expectHostileRefusal({
      call: "call_hostile_provider",
      input: { command: "echo hostile-provider", runner: "remote" },
      // A short fixed path, as the unit tests use: ACP shows only the first 200
      // bytes of a failure, and a long temp folder (as on macOS) would push the
      // hostile name past them.
      config: () => ({ provider: ['/no/such/bad\x1b[31m\x07\n"prov'] }),
      encoded: "bad&#x1b;[31m&#x07;&#x0a;&quot;prov is not an executable file",
      plain: 'bad\\x1b[31m\\x07\\x0a"prov is not an executable file',
    });
  }, TIMEOUT * 3);
});

describe("a hostile remote cwd refusal shows plain text to the person", () => {
  test("a workspace folder with ESC, BEL, LF and a quote: the encoded text, the log and ACP show plain text", async () => {
    await expectHostileRefusal({
      call: "call_hostile_cwd",
      input: { action: "run", command: "echo hostile-cwd", runner: "remote", cwd: createDir() },
      config: () => ({}),
      repoName: 'bad\x1b[31m\x07\n"repo',
      encoded: 'bad&#x1b;[31m&#x07;&#x0a;&quot;repo',
      plain: 'bad\\x1b[31m\\x07\\x0a"repo',
    });
  }, TIMEOUT * 3);
});

describe("an isolated folder with nothing set up, and a missing login (A1, E5)", () => {
  test("an isolated folder with nothing set up asks the copy question, creates fx-sandbox after Yes, then runs isolated", async () => {
    await withSetup({}, async (setup) => {
      await withSandboxFixture(
        shellCall({ command: "echo isolated-one" }),
        async (fixture) => {
          const run = await acpRun(fixture, ["Run it."], answerCopy("Yes"));
          expect(run.elicitations.map((e) => e.message)).toEqual([copyMessage(fakeTeam.name, "fx-sandbox")]);
          const created = setup.api.log.filter((entry) => entry.route === "createProject");
          expect(created).toHaveLength(1);
          const remote = JSON.parse(sandboxConfigText(fixture)).remote;
          expect(remote.team_id).toBe(fakeTeam.id);
          expect(remote.project_name).toBe("fx-sandbox");
          expectRemoteWritten(fixture, fakeTeam, { id: remote.project_id, name: "fx-sandbox" }, fakeUser.id);
          const texts = toolTexts(fixture.gateway);
          expect(texts).toContain("isolated-one");
          expect(texts).toContain(`fx: ran isolated on vercel:${fakeTeam.slug}/fx-sandbox`);
          expectNoSetupNames(fixture.gateway);
        },
        () => ({ remote: undefined, rules: [{ command: "echo isolated-one", runner: "isolated" }] }),
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

  test("E5: a user who is logged out after setup is told to log in, and no refusal reaches the model without its reason", async () => {
    await withSetup({}, async (setup) => {
      await withSandboxFixture(
        shellCall({ command: "echo logged-out", runner: "remote" }),
        async (fixture) => {
          const result = await runFx(["ask", "--json", "--permission-mode", "full-access", "Run it."], {
            cwd: fixture.workspace,
            timeoutMs: TIMEOUT,
            env: { ...gatewayEnv(fixture.home, fixture.gateway), VERCEL_TOKEN: undefined },
          });
          expect(result.code).toBe(0);
          const texts = toolTexts(fixture.gateway);
          expect(texts).toContain(E5_NO_LOGIN);
          expect(texts).not.toContain("cannot be used: ");
          expect(execEvents(fixture)).toEqual([]);
        },
        undefined,
        true,
        setup,
      );
    });
  }, TIMEOUT);
});

// The sizes of a real account (U5, U6): padded team and project replies.
describe("remote setup with the sizes of a real account (U5, U6)", () => {
  const bigTeam: SetupTeam = {
    ...fakeTeam,
    projects: [
      ...Array.from({ length: 24 }, (_, index): SetupProject => ({ id: `prj_big_${index}`, name: `project-${index}` })),
      { id: "prj_sandbox", name: "fx-sandbox" },
    ],
  };

  test("setup reads padded team and fx-sandbox replies, asks one copy question, and runs", async () => {
    await withSetup({ teams: [bigTeam], padding: { team: 40 * 1024, project: 200 * 1024 } }, async (setup) => {
      await withSandboxFixture(
        [fakeGatewayToolCall("call-1", "shell", { command: "echo sized", runner: "remote" }), fakeGatewayFinalText("done\n")],
        async (fixture) => {
          const run = await acpRun(fixture, ["Run it."], answerCopy("Yes"));
          const texts = toolTexts(fixture.gateway);
          expect(texts).not.toContain("too large");
          expect(run.elicitations.map((e) => e.message)).toEqual([copyMessage(bigTeam.name, "fx-sandbox")]);
          expectRemoteWritten(fixture, bigTeam, { id: "prj_sandbox", name: "fx-sandbox" }, fakeUser.id);
          expect(texts).toContain("sized");
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);
});

describe("remote setup over ACP: destination defaults, copy question, and consent (AC-5, AC-6)", () => {
  test("AC-5: no team or project prompt, one copy question, one write, runs remote, and second call in same repo asks nothing", async () => {
    await withSetup({ teams: [teamWithSandbox(fakeTeam), fakeSecondTeam] }, async (setup) => {
      await withSandboxFixture(
        [
          fakeGatewayToolCall("call-1", "shell", { command: "echo first", runner: "remote" }),
          fakeGatewayToolCall("call-2", "shell", { command: "echo second", runner: "remote" }),
          fakeGatewayFinalText("done\n"),
        ],
        async (fixture) => {
          const run = await acpRun(fixture, ["Run two commands."], answerCopy("Yes"));
          expect(run.elicitations.map((e) => e.message)).toEqual([copyMessage(fakeTeam.name, "fx-sandbox")]);
          expectRemoteWritten(fixture, fakeTeam, { id: `prj_sandbox_${fakeTeam.id}`, name: "fx-sandbox" }, fakeUser.id);
          const texts = toolTexts(fixture.gateway);
          expect(texts).toContain("first");
          expect(texts).toContain("second");
          expect(execEvents(fixture).length).toBeGreaterThan(0);
          expectNoInterimText(texts, JSON.stringify(run.elicitations));
          expectNoSetupNames(fixture.gateway);
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

  test("AC-6: answering No to the copy question gives E8 for the turn, nothing written, and nothing created on Vercel", async () => {
    await withSetup({}, async (setup) => {
      await withSandboxFixture(
        [
          fakeGatewayToolCall("call-1", "shell", { command: "echo one", runner: "remote" }),
          fakeGatewayToolCall("call-2", "shell", { command: "echo two", runner: "remote" }),
          fakeGatewayFinalText("done\n"),
        ],
        async (fixture) => {
          const before = sandboxConfigText(fixture);
          const run = await acpRun(fixture, ["Run two commands."], answerCopy("No"));
          expect(run.elicitations.length).toBe(1);
          const texts = toolTexts(fixture.gateway);
          expect(callsWithResult(fixture.gateway, E8_DECLINED)).toBe(2);
          expect(sandboxConfigText(fixture)).toBe(before);
          expect(existsSync(consentFilePath(fixture.home, fakeUser.id, fixture.workspace))).toBe(false);
          expect(setup.api.log.filter((entry) => entry.route === "createProject")).toEqual([]);
          expect(execEvents(fixture)).toEqual([]);
          expectNoInterimText(texts, JSON.stringify(run.elicitations));
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

  test("dismissing the copy question is E8 for the rest of the turn, and a new turn asks again", async () => {
    await withSetup({ teams: [teamWithSandbox(fakeTeam)] }, async (setup) => {
      await withSandboxFixture(
        [
          fakeGatewayToolCall("call-1", "shell", { command: "echo one", runner: "remote" }),
          fakeGatewayToolCall("call-2", "shell", { command: "echo two", runner: "remote" }),
          fakeGatewayFinalText("first turn done\n"),
          fakeGatewayToolCall("call-3", "shell", { command: "echo three", runner: "remote" }),
          fakeGatewayFinalText("second turn done\n"),
        ],
        async (fixture) => {
          let prompts = 0;
          const run = await acpRun(fixture, ["First turn.", "Second turn."], () => {
            prompts += 1;
            return prompts === 1 ? { action: "decline" } : { action: "accept", content: { copy: "Yes" } };
          });
          expect(run.elicitations.map((e) => [e.turn, e.message])).toEqual([
            [1, copyMessage(fakeTeam.name, "fx-sandbox")],
            [2, copyMessage(fakeTeam.name, "fx-sandbox")],
          ]);
          const texts = toolTexts(fixture.gateway);
          expect(callsWithResult(fixture.gateway, E8_DECLINED)).toBe(2);
          expect(texts).toContain("three");
          expectRemoteWritten(fixture, fakeTeam, { id: `prj_sandbox_${fakeTeam.id}`, name: "fx-sandbox" }, fakeUser.id);
          expectNoInterimText(texts, JSON.stringify(run.elicitations));
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 4);

  test("a team name with an escape sequence shows with no ESC byte in the ACP copy question", async () => {
    const escaped: SetupTeam = teamWithSandbox({
      id: "team_fx_esc",
      slug: "evil-team",
      name: "evil\x1b[2Jteam",
      projects: [{ id: "prj_fx_esc", name: "esc-project" }],
    });
    await withSetup(
      { teams: [escaped], user: { ...fakeUser, defaultTeamId: escaped.id } },
      async (setup) => {
        await withSandboxFixture(
          shellCall({ command: "echo esc", runner: "remote" }),
          async (fixture) => {
            const run = await acpRun(fixture, ["Run it."], answerCopy("Yes"));
            expect(run.elicitations[0]!.message).toContain("evil\\x1b[2Jteam");
            expect(run.elicitations[0]!.message).not.toContain("\x1b");
            expect(JSON.stringify(run.elicitations)).not.toContain("\\u001b");
            expectRemoteWritten(fixture, escaped, { id: `prj_sandbox_${escaped.id}`, name: "fx-sandbox" }, fakeUser.id);
          },
          NO_REMOTE,
          true,
          setup,
        );
      },
    );
  }, TIMEOUT * 3);

  test("AC-20: a config file that cannot be read is refused on the write, and its bytes are unchanged", async () => {
    await withSetup({ teams: [teamWithSandbox(fakeTeam)] }, async (setup) => {
      await withSandboxFixture(
        shellCall({ command: "echo cfg", runner: "remote" }),
        async (fixture) => {
          const broken = '{"provider_args": [';
          writeFileSync(join(fixture.home, ".fx", "sandbox", "config.json"), broken);
          const run = await acpRun(fixture, ["Run it."], answerCopy("Yes"));
          expect(sandboxConfigText(fixture)).toBe(broken);
          expect(existsSync(consentFilePath(fixture.home, fakeUser.id, fixture.workspace))).toBe(false);
          expect(execEvents(fixture)).toEqual([]);
          const texts = toolTexts(fixture.gateway);
          expect(texts).toContain("fx did not run this command: ");
          expectNoInterimText(texts, JSON.stringify(run.elicitations));
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

  test("AC-18: a token for another user: the config's remote names the other user, so the copy question appears again", async () => {
    await withSetup({ user: fakeOtherUser, teams: [teamWithSandbox(fakeTeam)] }, async (setup) => {
      await withSandboxFixture(
        shellCall({ command: "echo again", runner: "remote" }),
        async (fixture) => {
          const run = await acpRun(fixture, ["Run it."], answerCopy("Yes"));
          expect(run.elicitations.map((e) => e.message)).toEqual([copyMessage(fakeTeam.name, "fx-sandbox")]);
          expectRemoteWritten(fixture, fakeTeam, { id: `prj_sandbox_${fakeTeam.id}`, name: "fx-sandbox" }, fakeOtherUser.id);
          const texts = toolTexts(fixture.gateway);
          expect(texts).toContain("again");
          expectNoInterimText(texts, JSON.stringify(run.elicitations));
        },
        () => ({ remote: setup.remoteFor(fakeTeam, fakeTeam.projects[0]!, fakeUser.id) }),
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

  test("team resolution: CLI currentTeam, user defaultTeamId, and sandbox_team setting override", async () => {
    // 1. CLI currentTeam when user has no defaultTeamId.
    await withSetup(
      {
        teams: [teamWithSandbox(fakeTeam), teamWithSandbox(fakeSecondTeam)],
        user: { ...fakeUser, defaultTeamId: null },
      },
      async (setup) => {
        await withSandboxFixture(
          shellCall({ command: "echo cli-team", runner: "remote" }),
          async (fixture) => {
            writeCliLoginAndTeam(fixture.home, { currentTeam: fakeSecondTeam.id });
            const run = await acpRun(fixture, ["Run it."], answerCopy("Yes"), {
              env: { VERCEL_TOKEN: undefined, XDG_DATA_HOME: undefined },
            });
            expect(run.elicitations.map((e) => e.message)).toEqual([copyMessage(fakeSecondTeam.name, "fx-sandbox")]);
            expectRemoteWritten(fixture, fakeSecondTeam, { id: `prj_sandbox_${fakeSecondTeam.id}`, name: "fx-sandbox" }, fakeUser.id);
            expect(toolTexts(fixture.gateway)).toContain("cli-team");
          },
          NO_REMOTE,
          true,
          setup,
        );
      },
    );

    // 2. user.defaultTeamId when no CLI config.json exists.
    await withSetup(
      {
        teams: [teamWithSandbox(fakeTeam), teamWithSandbox(fakeSecondTeam)],
        user: { ...fakeUser, defaultTeamId: fakeSecondTeam.id },
      },
      async (setup) => {
        await withSandboxFixture(
          shellCall({ command: "echo default-team", runner: "remote" }),
          async (fixture) => {
            const run = await acpRun(fixture, ["Run it."], answerCopy("Yes"));
            expect(run.elicitations.map((e) => e.message)).toEqual([copyMessage(fakeSecondTeam.name, "fx-sandbox")]);
            expectRemoteWritten(fixture, fakeSecondTeam, { id: `prj_sandbox_${fakeSecondTeam.id}`, name: "fx-sandbox" }, fakeUser.id);
            expect(toolTexts(fixture.gateway)).toContain("default-team");
          },
          NO_REMOTE,
          true,
          setup,
        );
      },
    );

    // 3. sandbox_team setting overrides both CLI currentTeam and defaultTeamId.
    await withSetup(
      { teams: [teamWithSandbox(fakeTeam), teamWithSandbox(fakeSecondTeam)] },
      async (setup) => {
        await withSandboxFixture(
          shellCall({ command: "echo setting-team", runner: "remote" }),
          async (fixture) => {
            writeCliLoginAndTeam(fixture.home, { currentTeam: fakeTeam.id });
            writeFileSync(
              join(fixture.home, ".fx", "settings.json"),
              JSON.stringify({ experimental: { sandbox_execution: true }, sandbox_team: fakeSecondTeam.slug }),
            );
            const run = await acpRun(fixture, ["Run it."], answerCopy("Yes"));
            expect(run.elicitations.map((e) => e.message)).toEqual([copyMessage(fakeSecondTeam.name, "fx-sandbox")]);
            expectRemoteWritten(fixture, fakeSecondTeam, { id: `prj_sandbox_${fakeSecondTeam.id}`, name: "fx-sandbox" }, fakeUser.id);
            expect(toolTexts(fixture.gateway)).toContain("setting-team");
          },
          NO_REMOTE,
          true,
          setup,
        );
      },
    );
  }, TIMEOUT * 6);

  test("missing sandbox_project setting refuses with fix text, asks nothing, and creates nothing", async () => {
    await withSetup({ teams: [fakeTeam] }, async (setup) => {
      await withSandboxFixture(
        shellCall({ command: "echo missing-proj", runner: "remote" }),
        async (fixture) => {
          writeFileSync(
            join(fixture.home, ".fx", "settings.json"),
            JSON.stringify({ experimental: { sandbox_execution: true }, sandbox_project: "does-not-exist" }),
          );
          const run = await acpRun(fixture, ["Run it."], answerCopy("Yes"));
          expect(run.elicitations).toEqual([]);
          const texts = toolTexts(fixture.gateway);
          expect(texts).toContain("does-not-exist");
          expect(texts).toContain(`${realpathSync(FX_BIN)} config set sandbox_project <name>`);
          expect(setup.api.log.filter((entry) => entry.route === "createProject")).toEqual([]);
          expect(execEvents(fixture)).toEqual([]);
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

  test("fx-sandbox is created only after Yes, never before", async () => {
    await withSetup({ teams: [fakeTeam] }, async (setup) => {
      await withSandboxFixture(
        [
          fakeGatewayToolCall("call-1", "shell", { command: "echo first", runner: "remote" }),
          fakeGatewayFinalText("declined\n"),
          fakeGatewayToolCall("call-2", "shell", { command: "echo second", runner: "remote" }),
          fakeGatewayFinalText("accepted\n"),
        ],
        async (fixture) => {
          let turn = 0;
          const run = await acpRun(fixture, ["Turn 1.", "Turn 2."], () => {
            turn += 1;
            if (turn === 1) {
              expect(setup.api.log.filter((entry) => entry.route === "createProject")).toEqual([]);
              return { action: "accept", content: { copy: "No" } };
            }
            return { action: "accept", content: { copy: "Yes" } };
          });
          expect(run.elicitations).toHaveLength(2);
          expect(setup.api.log.filter((entry) => entry.route === "createProject")).toHaveLength(1);
          expect(toolTexts(fixture.gateway)).toContain("second");
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

  test("a user check answered 503 once is sent again, and the command runs remote", async () => {
    await withSetup({ teams: [teamWithSandbox(fakeTeam)] }, async (setup) => {
      setup.api.faults.setupStatus = { user: 503 };
      await withSandboxFixture(
        shellCall({ command: "echo after-retry", runner: "remote" }),
        async (fixture) => {
          const run = await acpRun(fixture, ["Run it."], answerCopy("Yes"));
          expect(run.elicitations).toHaveLength(1);
          const users = setup.api.log.filter((entry) => entry.route === "user");
          expect(users.map((entry) => entry.status).slice(0, 2)).toEqual([503, 200]);
          const texts = toolTexts(fixture.gateway);
          expect(texts).not.toContain("remote setup failed");
          expect(texts).toContain("after-retry");
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

  test("a create of fx-sandbox answered 503 is sent once and refused, and nothing runs", async () => {
    await withSetup({ teams: [fakeTeam] }, async (setup) => {
      setup.api.faults.setupStatus = { createProject: 503 };
      await withSandboxFixture(
        shellCall({ command: "echo never", runner: "remote" }),
        async (fixture) => {
          await acpRun(fixture, ["Run it."], answerCopy("Yes"));
          expect(setup.api.log.filter((entry) => entry.route === "createProject")).toHaveLength(1);
          expect(toolTexts(fixture.gateway)).toContain("could not create project `fx-sandbox` (HTTP 503)");
          expect(execEvents(fixture)).toEqual([]);
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

  test("consent in repo A asks again in repo B, and a destination change asks again", async () => {
    await withSetup({ teams: [teamWithSandbox(fakeTeam), teamWithSandbox(fakeSecondTeam)] }, async (setup) => {
      await withSandboxFixture(
        [
          fakeGatewayToolCall("call-1", "shell", { command: "echo repo-a", runner: "remote" }),
          fakeGatewayFinalText("repo a\n"),
          fakeGatewayToolCall("call-2", "shell", { command: "echo repo-a-dest2", runner: "remote" }),
          fakeGatewayFinalText("repo a dest2\n"),
        ],
        async (fixture) => {
          const runA = await acpRun(fixture, ["Run in A."], answerCopy("Yes"));
          expect(runA.elicitations).toHaveLength(1);

          // Second repository with the same fx_home must ask again.
          const repoB = join(createDir(), "repo-b");
          mkdirSync(repoB);
          writeFileSync(join(repoB, "b.txt"), "b\n");
          git(repoB, ["init", "-q"]);
          git(repoB, ["add", "b.txt"]);
          git(repoB, ["commit", "-q", "-m", "initial"]);
          const gatewayB = startFakeGateway([
            fakeGatewayToolCall("call-b", "shell", { command: "echo repo-b", runner: "remote" }),
            fakeGatewayFinalText("repo b\n"),
          ]);
          gateways.push(gatewayB);
          const runB = await acpRun(
            { home: fixture.home, workspace: realpathSync(repoB), gateway: gatewayB, setup, logStart: setup.api.log.length },
            ["Run in B."],
            answerCopy("Yes"),
          );
          expect(runB.elicitations.map((e) => e.message)).toEqual([copyMessage(fakeTeam.name, "fx-sandbox")]);
          expect(toolTexts(gatewayB)).toContain("repo-b");

          // Destination change in repo A asks again.
          writeFileSync(
            join(fixture.home, ".fx", "settings.json"),
            JSON.stringify({ experimental: { sandbox_execution: true }, sandbox_team: fakeSecondTeam.slug }),
          );
          const runA2 = await acpRun(fixture, ["Run in A again."], answerCopy("Yes"));
          expect(runA2.elicitations.map((e) => e.message)).toEqual([copyMessage(fakeSecondTeam.name, "fx-sandbox")]);
          expectRemoteWritten(fixture, fakeSecondTeam, { id: `prj_sandbox_${fakeSecondTeam.id}`, name: "fx-sandbox" }, fakeUser.id);
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 4);

  test("fx config set sandbox_project then unset returns to fx-sandbox and asks again", async () => {
    await withSetup({ teams: [teamWithSandbox(fakeTeam)] }, async (setup) => {
      await withSandboxFixture(
        [
          fakeGatewayToolCall("call-1", "shell", { command: "echo custom-proj", runner: "remote" }),
          fakeGatewayFinalText("custom done\n"),
          fakeGatewayToolCall("call-2", "shell", { command: "echo default-proj", runner: "remote" }),
          fakeGatewayFinalText("default done\n"),
        ],
        async (fixture) => {
          const setRes = await runFx(["config", "set", "sandbox_project", fakeTeam.projects[0]!.name], {
            cwd: fixture.workspace,
            timeoutMs: TIMEOUT,
            env: { HOME: fixture.home },
          });
          expect(setRes.code).toBe(0);

          const run1 = await acpRun(fixture, ["Run with custom project."], answerCopy("Yes"));
          expect(run1.elicitations.map((e) => e.message)).toEqual([copyMessage(fakeTeam.name, fakeTeam.projects[0]!.name)]);
          expectRemoteWritten(fixture, fakeTeam, fakeTeam.projects[0]!, fakeUser.id);

          const unsetRes = await runFx(["config", "unset", "sandbox_project"], {
            cwd: fixture.workspace,
            timeoutMs: TIMEOUT,
            env: { HOME: fixture.home },
          });
          expect(unsetRes.code).toBe(0);

          const run2 = await acpRun(fixture, ["Run after unset."], answerCopy("Yes"));
          expect(run2.elicitations.map((e) => e.message)).toEqual([copyMessage(fakeTeam.name, "fx-sandbox")]);
          expectRemoteWritten(fixture, fakeTeam, { id: `prj_sandbox_${fakeTeam.id}`, name: "fx-sandbox" }, fakeUser.id);
          expect(toolTexts(fixture.gateway)).toContain("default-proj");
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 4);

  test("switching Vercel CLI config.json currentTeam asks again for the second team", async () => {
    await withSetup(
      {
        teams: [teamWithSandbox(fakeTeam), teamWithSandbox(fakeSecondTeam)],
        user: { ...fakeUser, defaultTeamId: null },
      },
      async (setup) => {
        await withSandboxFixture(
          [
            fakeGatewayToolCall("call-1", "shell", { command: "echo team-1", runner: "remote" }),
            fakeGatewayFinalText("one done\n"),
            fakeGatewayToolCall("call-2", "shell", { command: "echo team-2", runner: "remote" }),
            fakeGatewayFinalText("two done\n"),
          ],
          async (fixture) => {
            writeCliLoginAndTeam(fixture.home, { currentTeam: fakeTeam.id });
            const run1 = await acpRun(fixture, ["First team."], answerCopy("Yes"), {
              env: { VERCEL_TOKEN: undefined, XDG_DATA_HOME: undefined },
            });
            expect(run1.elicitations.map((e) => e.message)).toEqual([copyMessage(fakeTeam.name, "fx-sandbox")]);
            expectRemoteWritten(fixture, fakeTeam, { id: `prj_sandbox_${fakeTeam.id}`, name: "fx-sandbox" }, fakeUser.id);

            writeCliLoginAndTeam(fixture.home, { currentTeam: fakeSecondTeam.id });
            const run2 = await acpRun(fixture, ["Second team."], answerCopy("Yes"), {
              env: { VERCEL_TOKEN: undefined, XDG_DATA_HOME: undefined },
            });
            expect(run2.elicitations.map((e) => e.message)).toEqual([copyMessage(fakeSecondTeam.name, "fx-sandbox")]);
            expectRemoteWritten(fixture, fakeSecondTeam, { id: `prj_sandbox_${fakeSecondTeam.id}`, name: "fx-sandbox" }, fakeUser.id);
            expect(toolTexts(fixture.gateway)).toContain("team-2");
          },
          NO_REMOTE,
          true,
          setup,
        );
      },
    );
  }, TIMEOUT * 4);

  test("malformed .fx.json does not block a consented remote command or blame settings.json", async () => {
    await withSetup({ teams: [teamWithSandbox(fakeTeam)] }, async (setup) => {
      await withSandboxFixture(
        shellCall({ command: "echo ok", runner: "remote" }),
        async (fixture) => {
          writeFileSync(join(fixture.workspace, ".fx.json"), "{not valid json\n");
          const run = await acpRun(fixture, ["Run it."], answerCopy("Yes"));
          const texts = toolTexts(fixture.gateway);
          expect(texts).not.toContain("could not read settings");
          expect(texts).toContain("ok");
        },
        undefined,
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

  test("fx ask --config refuses sandbox_team and sandbox_project with exit 2 and no gateway request", async () => {
    await withSetup({}, async (setup) => {
      await withSandboxFixture(
        [],
        async (fixture) => {
          for (const override of ["sandbox_team=acme", "sandbox_project=web"]) {
            const res = await runFx(
              ["ask", "--config", override, "hi"],
              {
                cwd: fixture.workspace,
                timeoutMs: TIMEOUT,
                env: {
                  HOME: fixture.home,
                  AI_GATEWAY_API_KEY: "fake-gateway-key",
                  FX_GATEWAY_BASE_URL: fixture.gateway.baseUrl,
                  FX_GATEWAY_CHAT_URL: fixture.gateway.chatUrl,
                  FX_MODEL: "openai/gpt-5",
                },
              },
            );
            expect(res.code).toBe(2);
            expect(res.stderr).toContain("the sandbox destination is saved with fx config set, never for one run");
          }
          expect(fixture.gateway.requests).toHaveLength(0);
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

  test("Vercel CLI currentTeam of . or .. is refused without calling /v2/teams/. or running", async () => {
    for (const badTeam of [".", ".."]) {
      await withSetup(
        {
          teams: [teamWithSandbox(fakeTeam)],
          user: { ...fakeUser, defaultTeamId: null },
        },
        async (setup) => {
          await withSandboxFixture(
            shellCall({ command: "echo should-not-run", runner: "remote" }),
            async (fixture) => {
              writeCliLoginAndTeam(fixture.home, { currentTeam: badTeam });
              const run = await acpRun(fixture, ["Run it."], answerCopy("Yes"), {
                env: { VERCEL_TOKEN: undefined, XDG_DATA_HOME: undefined },
              });
              expect(run.elicitations).toEqual([]);
              expect(setup.api.log.filter((entry) => entry.path.startsWith("/v2/teams/."))).toEqual([]);
              expect(setup.api.log.map((entry) => entry.route)).toEqual(["user"]);
              expect(toolTexts(fixture.gateway)).toContain("fx did not run this command:");
              expect(execEvents(fixture)).toEqual([]);
            },
            NO_REMOTE,
            true,
            setup,
          );
        },
      );
    }
  }, TIMEOUT * 3);
});

describe("ACP session teardown after declining remote setup", () => {
  const GUARD_MALLOC_LIB = "/usr/lib/libgmalloc.dylib";
  const HAS_GUARD_MALLOC = process.platform === "darwin" && existsSync(GUARD_MALLOC_LIB);
  const guardMallocEnv = (): Record<string, string> =>
    HAS_GUARD_MALLOC ? { DYLD_INSERT_LIBRARIES: GUARD_MALLOC_LIB } : {};

  type AcpExit = { code: number | null; signal: NodeJS.Signals | null };
  type AcpReply =
    | { kind: "result"; result: any }
    | { kind: "error"; error: any }
    | { kind: "exited"; exit: AcpExit };
  type TeardownMode = "new" | "close" | "load" | "eof";

  function openAcpServer(fixture: Fixture, answer: AcpAnswer, extraEnv: Record<string, string | undefined> = {}) {
    const env: Record<string, string> = {};
    const merged = {
      ...gatewayEnv(fixture.home, fixture.gateway),
      ...fixture.setup.env,
      FX_PERMISSION_MODE: "full-access",
      PATH: process.env.PATH,
      ...extraEnv,
    };
    for (const [key, value] of Object.entries(merged)) if (value !== undefined) env[key] = value;
    const proc = spawnFx(["acp"], { cwd: fixture.workspace, env, stdio: ["pipe", "pipe", "pipe"] });
    children.push(proc);
    proc.stdin!.on("error", () => {});

    const pending = new Map<number, (reply: AcpReply) => void>();
    const elicitations: Array<Record<string, any>> = [];
    let stderr = "";
    let buffer = "";
    let nextId = 1;
    let settledExit: AcpExit | undefined;

    const exited = new Promise<AcpExit>((resolve) => {
      proc.once("exit", (code, signal) => {
        settledExit = { code, signal };
        for (const [id, finish] of pending) {
          pending.delete(id);
          finish({ kind: "exited", exit: settledExit });
        }
        resolve(settledExit);
      });
    });

    const send = (message: object) => {
      if (settledExit || proc.stdin!.destroyed || proc.stdin!.writableEnded) return;
      proc.stdin!.write(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`);
    };

    proc.stderr!.on("data", (chunk: Buffer) => {
      stderr += chunk.toString();
      if (stderr.length > 8_192) stderr = stderr.slice(-8_192);
    });

    proc.stdout!.on("data", (chunk: Buffer) => {
      buffer += chunk.toString();
      const lines = buffer.split("\n");
      buffer = lines.pop() ?? "";
      for (const line of lines) {
        if (!line.trim()) continue;
        const message = JSON.parse(line) as { id?: number; method?: string; params?: Record<string, any>; result?: any; error?: any };
        if (message.method === undefined && typeof message.id === "number") {
          const finish = pending.get(message.id);
          if (!finish) continue;
          pending.delete(message.id);
          finish(message.error !== undefined ? { kind: "error", error: message.error } : { kind: "result", result: message.result });
        } else if (message.method === "elicitation/create" && message.id !== undefined) {
          const params = message.params ?? {};
          elicitations.push(params);
          send({ id: message.id, result: answer(params) });
        } else if (message.method === "session/request_permission" && message.id !== undefined) {
          send({ id: message.id, result: { outcome: { outcome: "selected", optionId: "allow_once" } } });
        }
      }
    });

    const request = (method: string, params: object): Promise<AcpReply> => {
      if (settledExit) return Promise.resolve({ kind: "exited", exit: settledExit });
      const id = nextId++;
      return new Promise<AcpReply>((resolve, reject) => {
        const timer = setTimeout(() => {
          pending.delete(id);
          reject(new Error(`ACP ${method} timed out; elicitations=${elicitations.length}\nstderr: ${stderr}`));
        }, TIMEOUT);
        pending.set(id, (reply) => {
          clearTimeout(timer);
          resolve(reply);
        });
        send({ id, method, params });
      });
    };

    const close = async (): Promise<AcpExit & { stderr: string }> => {
      if (!settledExit && !proc.stdin!.destroyed && !proc.stdin!.writableEnded) proc.stdin!.end();
      const exit = await new Promise<AcpExit>((resolve, reject) => {
        const timer = setTimeout(() => {
          proc.kill("SIGKILL");
          reject(new Error(`fx acp did not exit after stdin closed\nstderr: ${stderr}`));
        }, TIMEOUT);
        exited.then((result) => {
          clearTimeout(timer);
          resolve(result);
        });
      });
      return { ...exit, stderr };
    };

    return { request, close, elicitations, stderr: () => stderr };
  }

  async function runTeardownCase(options: {
    mode: TeardownMode;
    hasSandboxProject: boolean;
    command: string;
    runner: "remote" | "local";
    answer: AcpAnswer;
    repoName?: string;
    env?: Record<string, string>;
    textOnly?: boolean;
  }) {
    const teams = options.hasSandboxProject ? [teamWithSandbox(fakeTeam)] : [fakeTeam];
    const responses: GatewayResponse[] = [];
    if (options.mode === "load") responses.push(fakeGatewayFinalText("seed\n"));
    if (options.textOnly) {
      responses.push(fakeGatewayFinalText("plain\n"));
    } else {
      responses.push(fakeGatewayToolCall("call-1", "shell", { command: options.command }), fakeGatewayFinalText("done\n"));
    }
    let outcome!: {
      elicitations: number;
      teardown: AcpReply | null;
      code: number | null;
      signal: NodeJS.Signals | null;
      stderr: string;
    };
    await withSetup({ teams, requireSandboxTools: false }, async (setup) => {
      await withSandboxFixture(
        responses,
        async (fixture) => {
          const acp = openAcpServer(fixture, options.answer, options.env);
          const init = await acp.request("initialize", { protocolVersion: 1, clientCapabilities: { elicitation: { form: {} } } });
          expect(init.kind, acp.stderr()).toBe("result");

          let seedSessionId: string | undefined;
          if (options.mode === "load") {
            const seeded = await acp.request("session/new", { cwd: fixture.workspace, mcpServers: [] });
            expect(seeded.kind, acp.stderr()).toBe("result");
            seedSessionId = (seeded as { kind: "result"; result: { sessionId: string } }).result.sessionId;
            const seedPrompt = await acp.request("session/prompt", {
              sessionId: seedSessionId,
              prompt: [{ type: "text", text: "Seed session." }],
            });
            expect(seedPrompt.kind, acp.stderr()).toBe("result");
          }

          const created = await acp.request("session/new", { cwd: fixture.workspace, mcpServers: [] });
          expect(created.kind, acp.stderr()).toBe("result");
          const sessionId = (created as { kind: "result"; result: { sessionId: string } }).result.sessionId;

          const prompt = await acp.request("session/prompt", {
            sessionId,
            prompt: [{ type: "text", text: "Run the step." }],
          });
          expect(prompt.kind, acp.stderr()).toBe("result");

          let teardown: AcpReply | null = null;
          if (options.mode === "new") {
            teardown = await acp.request("session/new", { cwd: fixture.workspace, mcpServers: [] });
          } else if (options.mode === "close") {
            teardown = await acp.request("session/close", { sessionId });
          } else if (options.mode === "load") {
            teardown = await acp.request("session/load", { sessionId: seedSessionId!, mcpServers: [] });
          }

          const exit = await acp.close();
          outcome = {
            elicitations: acp.elicitations.length,
            teardown,
            code: exit.code,
            signal: exit.signal,
            stderr: exit.stderr,
          };
        },
        () => ({ remote: undefined, rules: options.textOnly ? [] : [{ command: options.command, runner: options.runner }] }),
        true,
        setup,
        false,
        "home",
        options.repoName ?? "repo",
      );
    });
    return outcome;
  }

  test("reloading a session after declining remote setup and replacing it prompts again and exits cleanly", async () => {
    await withSetup({ teams: [teamWithSandbox(fakeTeam)], requireSandboxTools: false }, async (setup) => {
      await withSandboxFixture(
        [
          fakeGatewayToolCall("call-1", "shell", { command: "echo first-reload", runner: "remote" }),
          fakeGatewayFinalText("first done\n"),
          fakeGatewayToolCall("call-2", "shell", { command: "echo second-reload", runner: "remote" }),
          fakeGatewayFinalText("second done\n"),
        ],
        async (fixture) => {
          const acp = openAcpServer(fixture, () => ({ action: "decline" }), guardMallocEnv());
          const init = await acp.request("initialize", { protocolVersion: 1, clientCapabilities: { elicitation: { form: {} } } });
          expect(init.kind, acp.stderr()).toBe("result");

          const first = await acp.request("session/new", { cwd: fixture.workspace, mcpServers: [] });
          expect(first.kind, acp.stderr()).toBe("result");
          const sid1 = (first as { kind: "result"; result: { sessionId: string } }).result.sessionId;

          const p1 = await acp.request("session/prompt", { sessionId: sid1, prompt: [{ type: "text", text: "First run." }] });
          expect(p1.kind, acp.stderr()).toBe("result");
          expect(acp.elicitations).toHaveLength(1);

          // Replacing sid1 destroys it and forgets its remote-setup decline mark before freeing its id.
          const second = await acp.request("session/new", { cwd: fixture.workspace, mcpServers: [] });
          expect(second.kind, acp.stderr()).toBe("result");

          const reloaded = await acp.request("session/load", { sessionId: sid1, mcpServers: [] });
          expect(reloaded.kind, acp.stderr()).toBe("result");

          const p2 = await acp.request("session/prompt", { sessionId: sid1, prompt: [{ type: "text", text: "Second run." }] });
          expect(p2.kind, acp.stderr()).toBe("result");

          const exit = await acp.close();
          expect({ code: exit.code, signal: exit.signal }, exit.stderr).toEqual({ code: 0, signal: null });
          expect(acp.elicitations.map((entry) => entry.message)).toEqual([
            copyMessage(fakeTeam.name, "fx-sandbox"),
            copyMessage(fakeTeam.name, "fx-sandbox"),
          ]);
          expect(callsWithResult(fixture.gateway, E8_DECLINED)).toBe(2);
          expect(execEvents(fixture)).toEqual([]);
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 4);

  test.skipIf(!HAS_GUARD_MALLOC)("ending an ACP session after declining remote setup exits cleanly under GuardMalloc", async () => {
    const modes: TeardownMode[] = ["new", "close", "load", "eof"];
    const failures: Array<Record<string, unknown>> = [];
    for (const mode of modes) {
      const outcome = await runTeardownCase({
        mode,
        hasSandboxProject: true,
        command: "echo teardown-decline",
        runner: "remote",
        answer: () => ({ action: "decline" }),
        env: guardMallocEnv(),
      });
      const teardownOk = mode === "eof" ? outcome.teardown === null : outcome.teardown?.kind === "result";
      if (outcome.elicitations !== 1 || !teardownOk || outcome.code !== 0 || outcome.signal !== null) {
        failures.push({
          mode,
          elicitations: outcome.elicitations,
          teardownKind: outcome.teardown?.kind ?? null,
          code: outcome.code,
          signal: outcome.signal,
          stderr: outcome.stderr.slice(-600),
        });
      }
    }
    expect(failures).toEqual([]);
  }, TIMEOUT * 6);

  test.skipIf(!HAS_GUARD_MALLOC)("ending an ACP session without a remote-setup decline mark exits cleanly under GuardMalloc", async () => {
    const textOnly = await runTeardownCase({
      mode: "new",
      hasSandboxProject: true,
      command: "echo unused",
      runner: "remote",
      answer: () => ({ action: "decline" }),
      env: guardMallocEnv(),
      textOnly: true,
    });
    expect(
      { elicitations: textOnly.elicitations, teardown: textOnly.teardown?.kind, code: textOnly.code, signal: textOnly.signal },
      textOnly.stderr,
    ).toEqual({ elicitations: 0, teardown: "result", code: 0, signal: null });

    const localRule = await runTeardownCase({
      mode: "new",
      hasSandboxProject: true,
      command: "echo control-local",
      runner: "local",
      answer: () => ({ action: "decline" }),
      env: guardMallocEnv(),
    });
    expect(
      { elicitations: localRule.elicitations, teardown: localRule.teardown?.kind, code: localRule.code, signal: localRule.signal },
      localRule.stderr,
    ).toEqual({ elicitations: 0, teardown: "result", code: 0, signal: null });
  }, TIMEOUT * 4);

  test("seeded randomized ACP session teardowns after declining remote setup exit cleanly", async () => {
    let state = 0x5eed1a2b >>> 0;
    const nextU32 = (): number => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return (t ^ (t >>> 14)) >>> 0;
    };
    const pick = <T,>(items: readonly T[]): T => items[nextU32() % items.length]!;
    const token = (len: number): string => {
      const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789";
      let out = "";
      for (let i = 0; i < len; i += 1) out += alphabet[nextU32() % alphabet.length]!;
      return out;
    };

    const allModes: readonly TeardownMode[] = ["new", "close", "load", "eof"];
    const schedule: TeardownMode[] = [...allModes, pick(allModes), pick(allModes)];
    for (let i = schedule.length - 1; i > 0; i -= 1) {
      const j = nextU32() % (i + 1);
      [schedule[i], schedule[j]] = [schedule[j]!, schedule[i]!];
    }

    const replyKinds: ReadonlyArray<{ label: string; answer: AcpAnswer }> = [
      { label: "decline", answer: () => ({ action: "decline" }) },
      { label: "cancel", answer: () => ({ action: "cancel" }) },
      { label: "no-copy", answer: answerCopy("No") },
    ];

    const failures: Array<Record<string, unknown>> = [];
    for (let i = 0; i < schedule.length; i += 1) {
      const mode = schedule[i]!;
      const reply = pick(replyKinds);
      const hasSandboxProject = (nextU32() & 1) === 0;
      const command = `echo ${token(8)}`;
      const repoName = `repo-${token(6)}`;
      const outcome = await runTeardownCase({
        mode,
        hasSandboxProject,
        command,
        runner: "remote",
        answer: reply.answer,
        repoName,
        env: guardMallocEnv(),
      });
      const teardownOk = mode === "eof" ? outcome.teardown === null : outcome.teardown?.kind === "result";
      if (outcome.elicitations !== 1 || !teardownOk || outcome.code !== 0 || outcome.signal !== null) {
        failures.push({
          caseIndex: i,
          mode,
          reply: reply.label,
          projectStatus: hasSandboxProject ? 200 : 404,
          elicitations: outcome.elicitations,
          teardownKind: outcome.teardown?.kind ?? null,
          code: outcome.code,
          signal: outcome.signal,
          stderr: outcome.stderr.slice(-600),
        });
      }
    }
    expect(failures).toEqual([]);
  }, TIMEOUT * 8);
});

describe("remote setup without a channel, and the login refusals (AC-7, AC-18, AC-30, E10)", () => {
  test("AC-7: plain fx ask and fx ask --json with no consent and no channel refuse with E7 within 5 s, ask nothing, and write no config", async () => {
    await withSetup({}, async (setup) => {
      for (const extraArgs of [["--json"], []] as const) {
        await withSandboxFixture(
          shellCall({ command: "echo headless", runner: "remote" }),
          async (fixture) => {
            const before = sandboxConfigText(fixture);
            const started = Date.now();
            const result = await runFx(["ask", ...extraArgs, "--permission-mode", "full-access", "Run it."], {
              cwd: fixture.workspace,
              timeoutMs: TIMEOUT,
              env: { ...gatewayEnv(fixture.home, fixture.gateway), ...setup.env },
            });
            const elapsed = Date.now() - started;
            expect(result.code).toBe(0);
            expect(elapsed).toBeLessThan(5000);
            const texts = toolTexts(fixture.gateway);
            expect(texts).toContain(E7_NO_CHANNEL);
            expect(sandboxConfigText(fixture)).toBe(before);
            expect(existsSync(consentFilePath(fixture.home, fakeUser.id, fixture.workspace))).toBe(false);
            expect(execEvents(fixture)).toEqual([]);
            expect(setup.api.log).toEqual([]);
            expectNoInterimText(texts);
          },
          NO_REMOTE,
          true,
          setup,
        );
      }
    });
  }, TIMEOUT * 2);

  test("AC-18: no token and no auth file gives E5, with no request to the fake", async () => {
    await withSetup({}, async (setup) => {
      await withSandboxFixture(
        shellCall({ command: "echo none", runner: "remote" }),
        async (fixture) => {
          const result = await runFx(["ask", "--json", "--permission-mode", "full-access", "Run it."], {
            cwd: fixture.workspace,
            timeoutMs: TIMEOUT,
            env: {
              ...gatewayEnv(fixture.home, fixture.gateway),
              FX_TEST_VERCEL_API_URL: setup.api.url,
              XDG_DATA_HOME: undefined,
            },
          });
          expect(result.code).toBe(0);
          const texts = toolTexts(fixture.gateway);
          expect(texts).toContain(E5_NO_LOGIN);
          expect(setup.api.log).toEqual([]);
          expect(execEvents(fixture)).toEqual([]);
          expectNoInterimText(texts);
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT);

  test("AC-18: an expired auth.json gives E6, with no request to the fake", async () => {
    await withSetup({}, async (setup) => {
      await withSandboxFixture(
        shellCall({ command: "echo expired", runner: "remote" }),
        async (fixture) => {
          for (const dir of [
            join(fixture.home, ".local", "share", "com.vercel.cli"),
            join(fixture.home, "Library", "Application Support", "com.vercel.cli"),
          ]) {
            mkdirSync(dir, { recursive: true });
            writeFileSync(join(dir, "auth.json"), JSON.stringify({ token: "vca_fx_expired", expiresAt: 1 }));
          }
          const result = await runFx(["ask", "--json", "--permission-mode", "full-access", "Run it."], {
            cwd: fixture.workspace,
            timeoutMs: TIMEOUT,
            env: {
              ...gatewayEnv(fixture.home, fixture.gateway),
              FX_TEST_VERCEL_API_URL: setup.api.url,
              XDG_DATA_HOME: undefined,
            },
          });
          expect(result.code).toBe(0);
          const texts = toolTexts(fixture.gateway);
          expect(texts).toContain(E6_LOGIN_REJECTED);
          expect(setup.api.log).toEqual([]);
          expect(execEvents(fixture)).toEqual([]);
          expectNoInterimText(texts);
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT);

  test("AC-30: no token and a non-loopback override gives E5, and the override is not used", async () => {
    await withSetup({}, async (setup) => {
      await withSandboxFixture(
        shellCall({ command: "echo elsewhere", runner: "remote" }),
        async (fixture) => {
          const result = await runFx(["ask", "--json", "--permission-mode", "full-access", "Run it."], {
            cwd: fixture.workspace,
            timeoutMs: TIMEOUT,
            env: {
              ...gatewayEnv(fixture.home, fixture.gateway),
              FX_TEST_VERCEL_API_URL: "http://example.com:9",
            },
          });
          expect(result.code).toBe(0);
          const texts = toolTexts(fixture.gateway);
          expect(texts).toContain(E5_NO_LOGIN);
          expect(setup.api.log).toEqual([]);
          expectNoInterimText(texts);
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT);

  test("E10: a sub-agent's remote call with no remote is refused, and the fake sees no request", async () => {
    await withSetup({}, async (setup) => {
      const { home, workspace } = createProfile(true);
      mkdirSync(join(home, ".fx", "sandbox"), { recursive: true });
      writeFileSync(join(home, ".fx", "sandbox", "config.json"), JSON.stringify({ rules: [] }));
      const childBodies: string[] = [];
      const gateway = startDynamicFakeGateway((body) => {
        if (body.includes("call-sub")) return fakeGatewayFinalText("delegated\n");
        if (body.includes('"name":"subagent"')) {
          return fakeGatewayToolCall("call-sub", "subagent", {
            action: "message",
            agent: "reviewer",
            message: "Run a remote command.",
            report: "final",
          });
        }
        childBodies.push(body);
        if (body.includes("call-child")) return fakeGatewayFinalText("child done\n");
        return fakeGatewayToolCall("call-child", "shell", { command: "echo child", runner: "remote" });
      });
      gateways.push(gateway);
      const result = await runFx(["ask", "--json", "--yolo", "Delegate a remote command."], {
        cwd: workspace,
        timeoutMs: TIMEOUT * 2,
        env: { ...gatewayEnv(home, gateway), ...setup.env },
      });
      expect(result.code).toBe(0);
      expect(childBodies.some((body) => body.includes(E10_SUB_AGENT))).toBe(true);
      expect(setup.api.log).toEqual([]);
    });
  }, TIMEOUT * 2);
});

describe("a sub-agent's remote call over ACP, which has a channel (U2, E10)", () => {
  test("E10 in ACP: the sub-agent's remote call gets E10, asks nothing, and the fake sees no request", async () => {
    await withSetup({}, async (setup) => {
      await withSandboxFixture(
        (body) => {
          if (body.includes("call-sub")) return fakeGatewayFinalText("delegated\n");
          if (body.includes('"name":"subagent"')) {
            return fakeGatewayToolCall("call-sub", "subagent", {
              action: "message",
              agent: "reviewer",
              message: "Run a remote command.",
              report: "final",
            });
          }
          if (body.includes("call-child")) return fakeGatewayFinalText("child done\n");
          return fakeGatewayToolCall("call-child", "shell", { command: "echo child", runner: "remote" });
        },
        async (fixture) => {
          const run = await acpRun(fixture, ["Delegate a remote command."], answerCopy("Yes"));
          expect(run.elicitations).toEqual([]);
          expect(toolTexts(fixture.gateway)).toContain(E10_SUB_AGENT);
          expect(setup.api.log).toEqual([]);
          expectNoInterimText(toolTexts(fixture.gateway));
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);
});

describe("login changes, first use, the model's view and include (V1, R5, AC-5, AC-34)", () => {
  test("a login that changes to another user after a run: the next call starts setup again, and never runs on the other account", async () => {
    await withSetup({}, async (setup) => {
      await withSandboxFixture(
        [
          fakeGatewayToolCall("call-1", "shell", { command: "echo first-account", runner: "remote" }),
          fakeGatewayFinalText("one\n"),
          fakeGatewayToolCall("call-2", "shell", { command: "echo second-account", runner: "remote" }),
          fakeGatewayFinalText("two\n"),
        ],
        async (fixture) => {
          const first = await acpRun(fixture, ["Run it."], () => ({ action: "decline" }));
          expect(first.elicitations).toEqual([]);
          expect(setup.api.log.filter((entry) => entry.route === "cmd" && entry.kind === "exec")).toHaveLength(1);

          // The login is now another account's: a new token, which the fake signs in as that user.
          fixture.setup.env.VERCEL_TOKEN = "fx-test-login-other";
          setup.api.signInAs(fakeApiToken, fakeOtherUser);
          const mark = setup.api.log.length;
          const second = await acpRun(fixture, ["Run again."], () => ({ action: "decline" }));
          expect(second.elicitations.length).toBeGreaterThan(0);
          const after = setup.api.log.slice(mark);
          expect(after.some((entry) => entry.route === "user" && entry.status === 200)).toBe(true);
          expect(after.filter((entry) => entry.route === "cmd" || entry.route === "write")).toEqual([]);
          expect(sandboxConfigText(fixture)).toContain(fakeUser.id);
          expect(JSON.stringify(setup.api.log)).not.toContain("fx-test-login-other");
        },
        undefined,
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

  test("a fresh profile with no sandbox folder: the first remote setup writes the config and consent, and the command runs", async () => {
    await withSetup({ teams: [teamWithSandbox(fakeTeam)] }, async (setup) => {
      await withSandboxFixture(
        [fakeGatewayToolCall("call-1", "shell", { command: "echo fresh-profile", runner: "remote" }), fakeGatewayFinalText("done\n")],
        async (fixture) => {
          rmSync(join(fixture.home, ".fx", "sandbox"), { recursive: true, force: true });
          const run = await acpRun(fixture, ["Run it."], answerCopy("Yes"));
          expect(run.elicitations.map((e) => e.message)).toEqual([copyMessage(fakeTeam.name, "fx-sandbox")]);
          expectRemoteWritten(fixture, fakeTeam, { id: `prj_sandbox_${fakeTeam.id}`, name: "fx-sandbox" }, fakeUser.id);
          expect(toolResults(fixture.gateway).some((text) => text.includes("fresh-profile"))).toBe(true);
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

  test("AC-5: no fake-gateway request body carries a setup list's team or project id or name", async () => {
    await withSetup({ teams: [teamWithSandbox(fakeTeam), fakeSecondTeam] }, async (setup) => {
      await withSandboxFixture(
        [fakeGatewayToolCall("call-1", "shell", { command: "echo listed", runner: "remote" }), fakeGatewayFinalText("done\n")],
        async (fixture) => {
          const run = await acpRun(fixture, ["Run it."], answerCopy("Yes"));
          expect(run.elicitations.length).toBeGreaterThan(0);
          // The run's own destination is named in its N14 line (the model may see it, R270), so only the lists are checked.
          const listed = [fakeSecondTeam.id, fakeSecondTeam.slug, fakeSecondTeam.name, fakeSecondTeam.projects[0]!.id, fakeSecondTeam.projects[0]!.name, fakeTeam.id, fakeTeam.name, fakeTeam.projects[0]!.id];
          expect(fixture.gateway.requests.length).toBeGreaterThan(0);
          for (const request of fixture.gateway.requests) {
            for (const text of listed) expect(request.body).not.toContain(text);
          }
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 2);

  test("AC-34: include sends .env with a remote run, and a missing include is named (N17)", async () => {
    await withSetup({}, async (setup) => {
      await withSandboxFixture(
        [
          fakeGatewayToolCall("call-1", "shell", { command: "if [ -e .env ]; then echo has-env; else echo no-env; fi", runner: "remote" }),
          fakeGatewayFinalText("done\n"),
        ],
        async (fixture) => {
          writeFileSync(join(fixture.workspace, ".gitignore"), ".env\n");
          writeFileSync(join(fixture.workspace, ".env"), "SECRET=1\n");
          await askSandbox(fixture);
          const results = toolResults(fixture.gateway);
          expect(results[0]).toContain("has-env");
          // N17 (spec row 427): the missing include path is named once, in the remote run's result.
          expect(results[0]).toContain("fx: include path missing.txt was not found");
        },
        (repo) => ({ include: { [repo]: [".env", "missing.txt"] } }),
        true,
        setup,
      );
    });
  }, TIMEOUT * 2);

  // The fake keeps one file tree for every sandbox, so this runs alone: a run before it would leave its .env behind.
  test("AC-34: an isolated run leaves include out, so a .env the include names is not sent", async () => {
    await withSetup({}, async (setup) => {
      await withSandboxFixture(
        [
          fakeGatewayToolCall("call-1", "shell", { command: "iso-check; if [ -e .env ]; then echo has-env; else echo no-env; fi" }),
          fakeGatewayFinalText("done\n"),
        ],
        async (fixture) => {
          writeFileSync(join(fixture.workspace, ".gitignore"), ".env\n");
          writeFileSync(join(fixture.workspace, ".env"), "SECRET=1\n");
          await askSandbox(fixture);
          const results = toolResults(fixture.gateway);
          expect(results[0]).toContain("no-env");
          expect(results[0]).not.toContain("missing.txt");
        },
        (repo) => ({ include: { [repo]: [".env", "missing.txt"] }, rules: [{ command: "iso-*", runner: "isolated" }] }),
        true,
        setup,
      );
    });
  }, TIMEOUT * 2);

  test.skipIf(!tmuxAvailable())("fx ask in a terminal with a fresh profile: the compact copy form writes the config and consent, and the command runs", async () => {
    await withSetup({ teams: [teamWithSandbox(fakeTeam)] }, async (setup) => {
      await withSandboxFixture(
        shellCall({ command: "printf 'fresh-tmux\\n'", runner: "remote" }),
        async (fixture) => {
          rmSync(join(fixture.home, ".fx", "sandbox"), { recursive: true, force: true });
          const session = await TmuxSession.create({
            cmd: `${shellQuote(FX_BIN)} ask --permission-mode full-access "Run it."`,
            cwd: fixture.workspace,
            width: 200,
            env: { ...gatewayEnv(fixture.home, fixture.gateway), ...setup.env },
          });
          sessions.push(session);
          expect(await session.waitForText("Choose an option to submit.", TIMEOUT)).toContain("fx asks");
          expect(await session.captureFullScrollback()).not.toContain("Submit, Edit, Decline, or Cancel");
          await session.sendLiteral("1");
          await session.sendKeys("Enter");
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
          expectRemoteWritten(fixture, fakeTeam, { id: `prj_sandbox_${fakeTeam.id}`, name: "fx-sandbox" }, fakeUser.id);
          expect(toolResults(fixture.gateway).some((text) => text.includes("fresh-tmux"))).toBe(true);
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

  test.skipIf(!tmuxAvailable())("the TUI with a fresh profile: the first remote call asks compact copy once, and the second runs with no question", async () => {
    await withSetup({ teams: [teamWithSandbox(fakeTeam)] }, async (setup) => {
      await withSandboxFixture(
        [
          fakeGatewayToolCall("tui-call-1", "shell", { command: "printf 'tui-1\\n'", runner: "remote" }),
          fakeGatewayFinalText("First done.\n"),
          fakeGatewayToolCall("tui-call-2", "shell", { command: "printf 'tui-2\\n'", runner: "remote" }),
          fakeGatewayFinalText("Second done.\n"),
        ],
        async (fixture) => {
          rmSync(join(fixture.home, ".fx", "sandbox"), { recursive: true, force: true });
          const session = await TmuxSession.create({
            cmd: shellQuote(FX_BIN),
            cwd: fixture.workspace,
            width: 200,
            env: { ...gatewayEnv(fixture.home, fixture.gateway), ...setup.env, FX_PERMISSION_MODE: "full-access" },
          });
          sessions.push(session);
          await session.waitForComposer(TIMEOUT);
          await session.sendText("Run it.");
          expect(await session.waitForText("Copy this repository to Vercel team", TIMEOUT)).toContain("fx-sandbox");
          expect(await session.captureFullScrollback()).not.toContain("Submit, Edit, Decline, or Cancel");
          // A digit answers the compact host form at once, with no Enter or review step.
          await session.sendLiteral("1");
          await session.waitForText("First done.", TIMEOUT);
          await session.waitForStableComposer(TIMEOUT);
          expectRemoteWritten(fixture, fakeTeam, { id: `prj_sandbox_${fakeTeam.id}`, name: "fx-sandbox" }, fakeUser.id);
          const setupRequests = (): number => setup.api.log.filter((entry) => entry.route === "teamBySlug" || entry.route === "project").length;
          const afterFirst = setupRequests();
          await session.sendText("Run again.");
          await session.waitForText("Second done.", TIMEOUT);
          expect(toolResults(fixture.gateway).some((text) => text.includes("tui-2"))).toBe(true);
          expect(setupRequests()).toBe(afterFirst);
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

  test.skipIf(!tmuxAvailable())("/sandbox setup followed by fx config set sandbox_team makes the next remote call use the new team without restart", async () => {
    await withSetup({ teams: [teamWithSandbox(fakeTeam), teamWithSandbox(fakeSecondTeam)] }, async (setup) => {
      await withSandboxFixture(
        (body) => {
          if (body.includes("tui-switched-call")) return fakeGatewayFinalText("Switched remote done.\n");
          if (body.includes("Run on new team.")) {
            return fakeGatewayToolCall("tui-switched-call", "shell", { command: "printf 'tui-switched\\n'", runner: "remote" });
          }
          return fakeGatewayFinalText("Please set sandbox_team in your terminal.\n");
        },
        async (fixture) => {
          rmSync(join(fixture.home, ".fx", "sandbox"), { recursive: true, force: true });
          const session = await TmuxSession.create({
            cmd: shellQuote(FX_BIN),
            cwd: fixture.workspace,
            width: 200,
            env: { ...gatewayEnv(fixture.home, fixture.gateway), ...setup.env, FX_PERMISSION_MODE: "full-access" },
          });
          sessions.push(session);
          await session.waitForComposer(TIMEOUT);
          await session.sendText("/sandbox setup");
          await session.waitForText("Please set sandbox_team in your terminal.", TIMEOUT);
          await session.waitForStableComposer(TIMEOUT);

          const setRes = await runFx(["config", "set", "sandbox_team", fakeSecondTeam.slug], {
            cwd: fixture.workspace,
            env: { HOME: fixture.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_DISABLE_KEYCHAIN: "1" },
            timeoutMs: TIMEOUT,
          });
          expect(setRes.code, setRes.stderr).toBe(0);

          await session.sendText("Run on new team.");
          await session.waitForText(`Copy this repository to Vercel team ${fakeSecondTeam.name}, project fx-sandbox?`, TIMEOUT);
          await session.sendLiteral("1");
          await session.waitForText("Switched remote done.", TIMEOUT);
          expectRemoteWritten(fixture, fakeSecondTeam, { id: `prj_sandbox_${fakeSecondTeam.id}`, name: "fx-sandbox" }, fakeUser.id);
          expect(toolResults(fixture.gateway).some((text) => text.includes("tui-switched"))).toBe(true);
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);
});

describe("remote setup in a terminal (AC-25)", () => {
  test.skipIf(!tmuxAvailable())("AC-25: fx ask in a terminal shows fx asks with no review screen, and the command runs after Yes", async () => {
    await withSetup({ teams: [teamWithSandbox(fakeTeam)] }, async (setup) => {
      await withSandboxFixture(
        shellCall({ command: "printf 'tui%s\\n' ok-42", runner: "remote" }),
        async (fixture) => {
          const session = await TmuxSession.create({
            cmd: `${shellQuote(FX_BIN)} ask --permission-mode full-access "Run it."`,
            cwd: fixture.workspace,
            width: 200,
            env: { ...gatewayEnv(fixture.home, fixture.gateway), ...setup.env },
          });
          sessions.push(session);
          const header = await session.waitForText("Choose an option to submit.", TIMEOUT);
          expect(header).toContain("fx asks");
          expect(header).toContain("1. Yes");
          expect(header).toContain("2. No");
          expect(header).not.toContain("Submit, Edit, Decline, or Cancel");
          await session.sendLiteral("1");
          await session.sendKeys("Enter");
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
          expectRemoteWritten(fixture, fakeTeam, { id: `prj_sandbox_${fakeTeam.id}`, name: "fx-sandbox" }, fakeUser.id);
          const started = events(fixture).find((event) => event.ev === "start" && JSON.stringify(event.argv).includes("ok-42"));
          expect(started).toBeDefined();
          expect(events(fixture).some((event) => event.ev === "exit" && event.id === started!.id && event.code === 0)).toBe(true);
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

  test.skipIf(!tmuxAvailable())("AC-25: width 120 keeps the copy Reason line and the remote command output intact without garbling", async () => {
    await withSetup({ teams: [teamWithSandbox(fakeTeam)] }, async (setup) => {
      await withSandboxFixture(
        [
          fakeGatewayToolCall("call-1", "shell", { command: "printf 'remote-out-%s\\n' ok-42" }),
          (body: string) => {
            const raw = toolResultsIn(body).at(-1) ?? "{}";
            const output = parseToolResultJson<{ output_delta?: string }>(raw).output_delta ?? "";
            return fakeGatewayFinalText(output);
          },
        ],
        async (fixture) => {
          const script = `${shellQuote(FX_BIN)} ask --permission-mode full-access ${shellQuote("Run it.")}; code=$?; printf '\\n__FX_EXIT_%s__\\n' "$code"; exit "$code"`;
          const cmd = `/bin/sh -c ${shellQuote(script)}`;
          const session = await TmuxSession.create({
            cmd,
            cwd: fixture.workspace,
            width: 120,
            remainOnExit: true,
            env: { ...gatewayEnv(fixture.home, fixture.gateway), ...setup.env },
          });
          sessions.push(session);
          await session.waitForText("Choose an option to submit.", TIMEOUT);
          await session.sendLiteral("1");
          await session.sendKeys("Enter");
          await session.waitForText("__FX_EXIT_0__", TIMEOUT);

          expectRemoteWritten(fixture, fakeTeam, { id: `prj_sandbox_${fakeTeam.id}`, name: "fx-sandbox" }, fakeUser.id);
          const started = events(fixture).find((event) => event.ev === "start" && JSON.stringify(event.argv).includes("ok-42"));
          expect(started).toBeDefined();
          expect(events(fixture).some((event) => event.ev === "exit" && event.id === started!.id && event.code === 0)).toBe(true);

          const scrollback = await session.captureFullScrollback();
          const lines = scrollback.split("\n").map((line) => line.trimEnd());
          const copyReason = `Reason: Copy this repository to Vercel team ${fakeTeam.name}, project fx-sandbox? fx copies its tracked and unignored files to a sandbox there for remote commands.`;
          const outputText = "remote-out-ok-42";

          const reasonStart = lines.findIndex((line) => line.startsWith("Reason: Copy this repository to Vercel team "));
          expect(reasonStart).toBeGreaterThanOrEqual(0);
          let joinedReason = lines[reasonStart] ?? "";
          let previousRow = joinedReason;
          for (let row = reasonStart + 1; !joinedReason.endsWith("remote commands.") && row < lines.length; row += 1) {
            const line = lines[row] ?? "";
            joinedReason += previousRow.length === 120 ? line : ` ${line}`;
            previousRow = line;
          }
          expect(joinedReason).toBe(copyReason);

          expect(lines.some((line) => line.trim() === outputText)).toBe(true);

          const formPattern = /fx asks|Reason:|Copy this repository|Choose an option|Submit, Edit, Decline/;
          const commandOutputPattern = /remote-out-ok-42|Running printf/;
          for (const line of lines) {
            expect(formPattern.test(line) && commandOutputPattern.test(line)).toBe(false);
          }
        },
        () => ({ remote: undefined, rules: [{ command: "printf*", runner: "remote" }] }),
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

  test.skipIf(!tmuxAvailable())("AC-25: width 80 keeps the copy Reason line and the remote command output intact without garbling", async () => {
    await withSetup({ teams: [teamWithSandbox(fakeTeam)] }, async (setup) => {
      await withSandboxFixture(
        [
          fakeGatewayToolCall("call-1", "shell", { command: "printf 'remote-out-%s\\n' ok-42" }),
          (body: string) => {
            const raw = toolResultsIn(body).at(-1) ?? "{}";
            const output = parseToolResultJson<{ output_delta?: string }>(raw).output_delta ?? "";
            return fakeGatewayFinalText(output);
          },
        ],
        async (fixture) => {
          const width = 80;
          const script = `${shellQuote(FX_BIN)} ask --permission-mode full-access ${shellQuote("Run it.")}; code=$?; printf '\\n__FX_EXIT_%s__\\n' "$code"; exit "$code"`;
          const cmd = `/bin/sh -c ${shellQuote(script)}`;
          const session = await TmuxSession.create({
            cmd,
            cwd: fixture.workspace,
            width,
            remainOnExit: true,
            env: { ...gatewayEnv(fixture.home, fixture.gateway), ...setup.env },
          });
          sessions.push(session);
          await session.waitForText("Choose an option to submit.", TIMEOUT);
          await session.sendLiteral("1");
          await session.sendKeys("Enter");
          await session.waitForText("__FX_EXIT_0__", TIMEOUT);

          expectRemoteWritten(fixture, fakeTeam, { id: `prj_sandbox_${fakeTeam.id}`, name: "fx-sandbox" }, fakeUser.id);
          const started = events(fixture).find((event) => event.ev === "start" && JSON.stringify(event.argv).includes("ok-42"));
          expect(started).toBeDefined();
          expect(events(fixture).some((event) => event.ev === "exit" && event.id === started!.id && event.code === 0)).toBe(true);

          const scrollback = await session.captureFullScrollback();
          const lines = scrollback.split("\n").map((line) => line.trimEnd());
          const copyReason = `Reason: Copy this repository to Vercel team ${fakeTeam.name}, project fx-sandbox? fx copies its tracked and unignored files to a sandbox there for remote commands.`;
          const outputText = "remote-out-ok-42";

          const reasonStart = lines.findIndex((line) => line.startsWith("Reason: Copy this repository to Vercel team "));
          expect(reasonStart).toBeGreaterThanOrEqual(0);
          let joinedReason = lines[reasonStart] ?? "";
          let previousRow = joinedReason;
          for (let row = reasonStart + 1; !joinedReason.endsWith("remote commands.") && row < lines.length; row += 1) {
            const line = lines[row] ?? "";
            joinedReason += previousRow.length === width ? line : ` ${line}`;
            previousRow = line;
          }
          expect(joinedReason).toBe(copyReason);

          expect(lines.some((line) => line.trim() === outputText)).toBe(true);

          const formPattern = /fx asks|Reason:|Copy this repository|Choose an option|Submit, Edit, Decline/;
          const commandOutputPattern = /remote-out-ok-42|Running printf/;
          for (const line of lines) {
            expect(formPattern.test(line) && commandOutputPattern.test(line)).toBe(false);
          }
        },
        () => ({ remote: undefined, rules: [{ command: "printf*", runner: "remote" }] }),
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

  test.skipIf(!tmuxAvailable())("fx ask --no-save: a decline holds for the second remote call in the same process (U4)", async () => {
    await withSetup({ teams: [teamWithSandbox(fakeTeam)] }, async (setup) => {
      await withSandboxFixture(
        [
          fakeGatewayToolCall("call-1", "shell", { command: "echo one", runner: "remote" }),
          fakeGatewayToolCall("call-2", "shell", { command: "echo two", runner: "remote" }),
          fakeGatewayFinalText("done\n"),
        ],
        async (fixture) => {
          const session = await TmuxSession.create({
            cmd: `${shellQuote(FX_BIN)} ask --no-save --permission-mode full-access "Run two commands."`,
            cwd: fixture.workspace,
            env: { ...gatewayEnv(fixture.home, fixture.gateway), ...setup.env },
          });
          sessions.push(session);
          await session.waitForText("Choose an option to submit.", TIMEOUT);
          await session.sendLiteral("2");
          await session.sendKeys("Enter");
          // A second form would wait for input, the gateway would get no reply, and this wait would time out.
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
          expect(callsWithResult(fixture.gateway, E8_DECLINED)).toBe(2);
          expect(execEvents(fixture)).toEqual([]);
        },
        NO_REMOTE,
        true,
        setup,
      );
    });
  }, TIMEOUT * 3);

});

describe("the built-in runner process: command line, contract and login (block 5a)", () => {
  const REPO_KEY = "0123456789abcdef";
  const runnerLine = (
    digest: string,
    flags: string[] = [],
    mode = "remote",
    repo = "/Users/example/repo",
    state = `/Users/example/.fx/sandbox/state/${REPO_KEY}`,
  ) => [
    "__fx_runner__",
    "run",
    "--contract",
    "1",
    "--mode",
    mode,
    "--root",
    repo,
    "--cwd",
    repo,
    "--state",
    state,
    "--team",
    fakeTeam.id,
    "--project",
    fakeTeam.projects[0]!.id,
    "--token-sha256",
    digest,
    "--team-slug",
    fakeTeam.slug,
    "--project-name",
    fakeTeam.projects[0]!.name,
    "--user-id",
    "usr_fake",
    "--grace-ms",
    "30000",
    ...flags,
    "--",
    "true",
  ];

  function runRunner(env: Record<string, string>, args: string[]) {
    const home = createDir();
    const result = bunSpawnFxSync(args, {
      cwd: home,
      env: { PATH: process.env.PATH ?? "", HOME: home, ...env },
      stdout: "pipe",
      stderr: "pipe",
    });
    return { code: result.exitCode, stderr: new TextDecoder().decode(result.stderr) };
  }

  // Async, not spawnSync: the fake API runs in this process, so a blocking spawn would starve it.
  function runRunnerAsync(env: Record<string, string>, args: string[]): Promise<{ code: number | null; stderr: string }> {
    const home = createDir();
    return new Promise((resolve, reject) => {
      const child = spawnFx(args, {
        cwd: home,
        env: { PATH: process.env.PATH ?? "", HOME: home, ...env },
        stdio: ["ignore", "pipe", "pipe"],
      });
      children.push(child);
      let stderr = "";
      child.stderr?.setEncoding("utf8");
      child.stderr?.on("data", (chunk: string) => (stderr += chunk));
      child.on("error", reject);
      child.on("close", (code) => resolve({ code, stderr }));
    });
  }

  const digestOf = (text: string) => new Bun.CryptoHasher("sha256").update(text).digest("hex");

  test("a wrong --token-sha256 refuses with N10, exits 125, and sends no request (V1)", async () => {
    await withSetup({}, async (setup) => {
      const result = runRunner(setup.env, runnerLine(digestOf("not-the-login")));
      expect(result.code).toBe(125);
      expect(result.stderr).toBe("fx: did not run: the Vercel login changed during the call\n");
      expect(setup.api.log).toEqual([]);
    });
  });

  test("the right --token-sha256 passes the login check: the first API request reaches the fake with the test token (V1)", async () => {
    const repo = createDir();
    const stateParent = join(createDir(), "sandbox", "state");
    mkdirSync(stateParent, { recursive: true });
    await withSetup({ macRoots: [repo] }, async (setup) => {
      const result = await runRunnerAsync(
        setup.env,
        runnerLine(digestOf(setup.env.VERCEL_TOKEN!), [], "remote", repo, join(stateParent, REPO_KEY)),
      );
      expect(result.stderr).not.toContain("the Vercel login changed");
      expect(result.stderr).not.toContain("no Vercel login");
      expect(setup.api.log.length).toBeGreaterThan(0);
      expect(setup.api.log[0]!.status).toBe(200);
      expect(setup.api.log.filter((entry) => entry.status === 401 || entry.status === 403)).toEqual([]);
      expect(JSON.stringify(setup.api.log)).not.toContain(fakeLoginToken);
      expect(result.code).toBe(0);
    });
  }, TIMEOUT * 2);

  test("an old host's --contract gets N12 whatever else its line says (L4, AC-26)", async () => {
    await withSetup({}, async (setup) => {
      const result = runRunner(setup.env, [
        "__fx_runner__", "run", "--contract", "2", "--mode", "remote", "--frozen-flag", "x", "--", "true",
      ]);
      expect(result.code).toBe(125);
      expect(result.stderr).toBe("fx: did not run: fx was updated while this session ran. Run the command again.\n");
      expect(setup.api.log).toEqual([]);
    });
  });

  test("a line without --team refuses by name, exits 125, and sends no request (L1)", async () => {
    await withSetup({}, async (setup) => {
      const full = runnerLine(digestOf(setup.env.VERCEL_TOKEN!));
      const withoutTeam = full.filter((_, index) => index !== full.indexOf("--team") && index !== full.indexOf("--team") + 1);
      const result = runRunner(setup.env, withoutTeam);
      expect(result.code).toBe(125);
      expect(result.stderr).toBe("fx: did not run: the runner arguments are wrong: --team is missing\n");
      expect(setup.api.log).toEqual([]);
    });
  });
});

describe("with the runner field on, a run that names runner is refused before anything runs (AC-32)", () => {
  test("E13: runner remote with a cwd outside the workspace", async () => {
    const outside = createDir();
    await withSandboxFixture(shellCall({ action: "run", command: "true", runner: "remote", cwd: outside }), async (fixture) => {
      expect(await askSandbox(fixture)).toContain(
        `${REFUSAL_PREFIX}a remote run needs a cwd inside the workspace ${fixture.workspace}.`,
      );
      expect(execEvents(fixture)).toEqual([]);
    });
  }, TIMEOUT * 2);

  test("E13 without action: a call with runner remote and no action is inferred as run, then refused", async () => {
    const outside = createDir();
    await withSandboxFixture(shellCall({ command: "true", runner: "remote", cwd: outside }), async (fixture) => {
      expect(await askSandbox(fixture)).toContain(
        `${REFUSAL_PREFIX}a remote run needs a cwd inside the workspace ${fixture.workspace}.`,
      );
      expect(execEvents(fixture)).toEqual([]);
    });
  }, TIMEOUT * 2);

  test("E3: runner remote with shell set", async () => {
    await withSandboxFixture(
      shellCall({ action: "run", command: "true", runner: "remote", tty: true, shell: { kind: "executable", path: "/bin/sh" } }),
      async (fixture) => {
        expect(await askSandbox(fixture)).toContain(E3_SHELL);
        expect(execEvents(fixture)).toEqual([]);
      },
    );
  }, TIMEOUT * 2);

  test("E3: runner remote with reload true", async () => {
    await withSandboxFixture(shellCall({ action: "run", command: "true", runner: "remote", reload: true }), async (fixture) => {
      expect(await askSandbox(fixture)).toContain(E3_RELOAD);
      expect(execEvents(fixture)).toEqual([]);
    });
  }, TIMEOUT * 2);

  test("E3: runner remote with profile user", async () => {
    await withSandboxFixture(shellCall({ action: "run", command: "true", runner: "remote", profile: "user" }), async (fixture) => {
      expect(await askSandbox(fixture)).toContain(E3_PROFILE);
      expect(execEvents(fixture)).toEqual([]);
    });
  }, TIMEOUT * 2);

  test("E12 is unchanged: runner remote with tty and no other local-only field", async () => {
    await withSandboxFixture(shellCall({ action: "run", command: "true", runner: "remote", tty: true }), async (fixture) => {
      expect(await askSandbox(fixture)).toContain(E12);
      expect(execEvents(fixture)).toEqual([]);
    });
  }, TIMEOUT * 2);

  test("E1: runner gpu", async () => {
    await withSandboxFixture(shellCall({ action: "run", command: "true", runner: "gpu" }), async (fixture) => {
      expect(await askSandbox(fixture)).toContain(E1);
      expect(execEvents(fixture)).toEqual([]);
    });
  }, TIMEOUT * 2);

  test("E2: runner on stop", async () => {
    await withSandboxFixture(shellCall({ action: "stop", session_id: "s1", runner: "remote" }), async (fixture) => {
      expect(await askSandbox(fixture)).toContain(E2_STOP);
      expect(execEvents(fixture)).toEqual([]);
      // A refused call reaches no request at all.
      expect(fixture.setup.api.log).toEqual([]);
    });
  }, TIMEOUT * 2);
});

// The built-in remote runner as a process (spec V5, V6): the real `fx __fx_runner__`
// pushes a repository and runs one command in the fake sandbox. The fake runs the wrapper
// and the command with bash under its private root, and maps the runner's Mac paths there.
// The fake needs a Linux host: it runs the sandbox's scripts with this host's tools (GNU find, stat and head).
type RunnerResult = { code: number | null; stdout: string; stderr: string };

describe("the built-in remote runner runs a command through the fake sandbox", () => {
  let runRoot: string;
  let runner: RemoteSetupFixture;
  beforeAll(() => {
    // macOS keeps $TMPDIR under the /var symlink, and the runner refuses a state path with a symlink in it.
    runRoot = realpathSync(mkdtempSync(join(tmpdir(), "fx-runner-e2e-")));
    runner = startRemoteSetupFixture({ macRoots: [runRoot] });
  });
  afterAll(() => {
    runner?.stop();
    rmSync(runRoot, { recursive: true, force: true });
  });
  // A test that sets a fault and ends before the fake uses it must not hand the fault to the next test.
  afterEach(() => {
    for (const key of Object.keys(runner.api.faults) as Array<keyof FakeVercelFaults>) delete runner.api.faults[key];
  });

  function makeRepo(key: string): string {
    const repo = join(runRoot, "repos", key);
    mkdirSync(repo, { recursive: true });
    return repo;
  }

  // The repo key is sixteen lowercase hex digits (L5), so each repo gets a name of that shape.
  const keyOf = (repo: string) => createHash("sha256").update(basename(repo)).digest("hex").slice(0, 16);
  const homeOf = (repo: string) => join(runRoot, "homes", basename(repo));
  const stateOf = (repo: string) => join(homeOf(repo), "sandbox", "state", keyOf(repo));

  // Removes a repository, its copy in the fake sandbox, and its home on this Mac. The tests that write thousands of
  // files call it in `finally`, under their own timeout: left to the describe's afterAll, those trees took 9.5 s
  // on a loaded host, past Bun's 5 s hook timeout.
  function discardRepo(repo: string): void {
    rmSync(runner.api.remotePath(repo), { recursive: true, force: true });
    rmSync(homeOf(repo), { recursive: true, force: true });
    rmSync(repo, { recursive: true, force: true });
  }

  function spawnRemote(
    repo: string,
    command: string,
    include: string[] = [],
    bringBack: string[] = [],
    extra: string[] = [],
    mode: "remote" | "isolated" = "remote",
    graceMs = 30_000,
    ignored: Array<"INT" | "HUP"> = [],
    apiUrl = runner.api.url,
  ): { child: ChildProcess; result: Promise<RunnerResult> } {
    const home = homeOf(repo);
    const state = stateOf(repo);
    mkdirSync(join(home, "sandbox", "state"), { recursive: true });
    const digest = createHash("sha256").update(fakeLoginToken).digest("hex");
    const args = [
      "__fx_runner__",
      "run",
      "--contract",
      "1",
      "--mode",
      mode,
      "--root",
      repo,
      "--cwd",
      repo,
      "--state",
      state,
      "--team",
      fakeTeam.id,
      "--project",
      fakeTeam.projects[0]!.id,
      "--token-sha256",
      digest,
      "--team-slug",
      fakeTeam.slug,
      "--project-name",
      fakeTeam.projects[0]!.name,
      "--user-id",
      "usr_fake",
      "--grace-ms",
      String(graceMs),
      ...include.flatMap((path) => ["--include", path]),
      ...bringBack.flatMap((path) => ["--bring-back", path]),
      ...extra,
      "--",
      command,
    ];
    const env = { PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, ...runner.env, FX_TEST_VERCEL_API_URL: apiUrl };
    // A shell that ignores a signal and then execs fx hands fx the signal ignored, as nohup does.
    const child = ignored.length === 0
      ? spawnFx(args, { cwd: repo, env, stdio: ["ignore", "pipe", "pipe"] })
      : spawn("sh", ["-c", `trap '' ${ignored.join(" ")}; exec "$0" "$@"`, FX_BIN, ...args], {
        cwd: repo,
        env,
        stdio: ["ignore", "pipe", "pipe"],
      });
    children.push(child);
    const result = new Promise<RunnerResult>((resolve, reject) => {
      let stdout = "";
      let stderr = "";
      child.stdout?.setEncoding("utf8");
      child.stderr?.setEncoding("utf8");
      child.stdout?.on("data", (chunk: string) => (stdout += chunk));
      child.stderr?.on("data", (chunk: string) => (stderr += chunk));
      child.on("error", reject);
      child.on("close", (code) => resolve({ code, stdout, stderr }));
    });
    return { child, result };
  }

  function runRemote(repo: string, command: string): Promise<RunnerResult> {
    return spawnRemote(repo, command).result;
  }

  // The session of the repo's sandbox ends between two runs, as when Vercel stops it (V3).
  async function stopSandboxSession(repo: string): Promise<void> {
    const sandbox = runner.api.sandboxes().find((item) => item.name === `fx-${keyOf(repo)}`);
    expect(sandbox).toBeDefined();
    const answer = await fetch(`${runner.api.url}/v2/sandboxes/sessions/${sandbox!.session}/stop?teamId=${fakeTeam.id}`, {
      method: "POST",
      headers: { authorization: `Bearer ${fakeApiToken}`, "content-type": "application/json" },
      body: "{}",
    });
    expect(answer.status).toBe(200);
  }

  // The status of each command request whose text names `text`, in the order the runner sent them.
  const commandStatuses = (entries: FakeVercelLogEntry[], text: string) =>
    entries
      .filter((entry) => entry.route === "cmd" && JSON.stringify(entry.body ?? "").includes(text))
      .map((entry) => entry.status);

  // The N14 line after a bring-back that finished, with `n` files back (V9).
  const ranLine = (n: number) =>
    `fx: ran on remote vercel:${fakeTeam.slug}/${fakeTeam.projects[0]!.name}; ${n} ${n === 1 ? "file" : "files"} back\n`;

  // The N14 line of an isolated run names its runs folder, which has a new id for each run.
  const expectIsolatedRan = (stderr: string, n: number) =>
    expect(stderr).toMatch(
      new RegExp(
        `^fx: ran isolated on vercel:${fakeTeam.slug}/${fakeTeam.projects[0]!.name}; ${n} ${n === 1 ? "file" : "files"} saved in .+/runs/[0-9a-f]+\\n$`,
      ),
    );

  // Waits until the condition holds, polling the fake's state, and fails after the test timeout.
  async function waitFor(condition: () => boolean): Promise<void> {
    const deadline = Date.now() + TIMEOUT;
    while (!condition()) {
      if (Date.now() > deadline) throw new Error("the condition was not reached in time");
      await new Promise((done) => setTimeout(done, 20));
    }
  }

  const execsSince = (before: number) =>
    runner.api.log.slice(before).filter((entry) => entry.route === "cmd" && entry.kind === "exec").length;

  // The signal of each kill request in `entries`, in the order the runner sent them (V10).
  const killSignals = (entries: FakeVercelLogEntry[]) =>
    entries.filter((entry) => entry.route === "kill").map((entry) => (entry.body as { signal?: number } | undefined)?.signal);

  // The fake's view of the command that the exec in `entries` started.
  const execCommandOf = (entries: FakeVercelLogEntry[]) => {
    const exec = entries.find((entry) => entry.route === "cmd" && entry.kind === "exec");
    return runner.api.commands().find((view) => view.id === exec?.commandId);
  };

  test("AC-3: stdout, stderr and exit 7, one N14 line, the write, exec and bring-back in order, and made.txt only after the bring-back request", async () => {
    const repo = makeRepo("ac-3");
    writeFileSync(join(repo, "a.txt"), "hello\n");
    const before = runner.api.log.length;
    const result = await runRemote(repo, "echo hi; echo err >&2; touch made.txt; exit 7");
    expect(result.stdout).toBe("hi\n");
    expect(result.stderr).toBe(`err\n${ranLine(1)}`);
    expect(result.code).toBe(7);
    const log = runner.api.log.slice(before);
    const write = log.find((entry) => entry.route === "write");
    const exec = log.find((entry) => entry.route === "cmd" && entry.kind === "exec");
    const back = log.find((entry) => entry.route === "cmd" && entry.kind === "bring_back");
    expect(write).toBeDefined();
    expect(exec).toBeDefined();
    expect(back).toBeDefined();
    expect(write!.seq).toBeLessThan(exec!.seq);
    expect(exec!.seq).toBeLessThan(back!.seq);
    expect(exec!.body).toMatchObject({ wait: true, logs: true });
    // A write sets the change time, which a restored modification time cannot change. The file's change
    // time is therefore at or after the bring-back request began.
    expect(statSync(join(repo, "made.txt")).ctimeMs).toBeGreaterThanOrEqual(runner.api.startedAt + back!.at);
  }, TIMEOUT * 2);

  test("AC-30: every request to the fake carries the test token, and none carries the login", async () => {
    const before = runner.api.log.length;
    const result = await runRemote(makeRepo("auth-class"), "true");
    expect(result.code).toBe(0);
    const entries = runner.api.log.slice(before);
    expect(entries.length).toBeGreaterThan(0);
    expect(entries.map((entry) => entry.auth)).toEqual(entries.map(() => "test"));
  }, TIMEOUT * 2);

  test("echo hi prints hi on stdout, and the runner exits 0 (V6)", async () => {
    const result = await runRemote(makeRepo("echo-hi"), "echo hi");
    expect(result.stdout).toBe("hi\n");
    expect(result.stderr).toBe(ranLine(0));
    expect(result.code).toBe(0);
  }, TIMEOUT * 2);

  test("exit 7 makes the runner exit 7 (V6)", async () => {
    const result = await runRemote(makeRepo("exit-seven"), "exit 7");
    expect(result.code).toBe(7);
  }, TIMEOUT * 2);

  test("output on stderr stays on stderr (V6)", async () => {
    const result = await runRemote(makeRepo("stderr"), "echo err >&2");
    expect(result.stdout).toBe("");
    expect(result.stderr).toBe(`err\n${ranLine(0)}`);
    expect(result.code).toBe(0);
  }, TIMEOUT * 2);

  test("a file in the repository arrives in the sandbox with its exact bytes (V5)", async () => {
    const repo = makeRepo("bytes");
    const bytes = Buffer.from([0, 1, 2, 255, 10, 13, 0x41, 0x0a]);
    mkdirSync(join(repo, "dir"), { recursive: true });
    writeFileSync(join(repo, "dir", "data.bin"), bytes);
    const result = await runRemote(repo, "true");
    expect(result.code).toBe(0);
    expect(readFileSync(join(runner.api.remotePath(repo), "dir", "data.bin")).equals(bytes)).toBe(true);
  }, TIMEOUT * 2);

  test("a file deleted locally since the last run is removed in the sandbox before the command (V5, V6)", async () => {
    const repo = makeRepo("deleted");
    writeFileSync(join(repo, "gone.txt"), "bye\n");
    expect((await runRemote(repo, "true")).code).toBe(0);
    expect(existsSync(join(runner.api.remotePath(repo), "gone.txt"))).toBe(true);
    rmSync(join(repo, "gone.txt"));
    const result = await runRemote(repo, "test ! -e gone.txt && echo removed");
    expect(result.stdout).toBe("removed\n");
    expect(result.code).toBe(0);
    expect(existsSync(join(runner.api.remotePath(repo), "gone.txt"))).toBe(false);
  }, TIMEOUT * 2);

  test("a file under a 240-byte path arrives intact (V5, GNU long names)", async () => {
    const repo = makeRepo("long-path");
    const dir = "a".repeat(200);
    const name = "b".repeat(39);
    mkdirSync(join(repo, dir), { recursive: true });
    writeFileSync(join(repo, dir, name), "long path\n");
    const result = await runRemote(repo, "true");
    expect(result.code).toBe(0);
    expect(readFileSync(join(runner.api.remotePath(repo), dir, name), "utf8")).toBe("long path\n");
  }, TIMEOUT * 2);

  test("a SIGTERM stops a running command: exit 143, N5, and the command is killed (V10, AC-9)", async () => {
    const before = runner.api.log.length;
    const run = spawnRemote(makeRepo("stop-sleep"), "sleep 30");
    await waitFor(() => runner.api.log.slice(before).some((entry) => entry.kind === "exec" && entry.commandId !== undefined));
    run.child.kill("SIGTERM");
    const result = await run.result;
    expect(result.code).toBe(143);
    expect(result.stderr).toBe("fx: stopped; the remote command was killed\n");
    expect(runner.api.commands().some((view) => view.status === "killed" && view.signals.includes(15))).toBe(true);
  }, TIMEOUT * 2);

  test("a SIGINT stops a running command as SIGTERM does: exit 130, N5, kill 15 then 9, within the grace (V10)", async () => {
    const graceMs = 2_000;
    const before = runner.api.log.length;
    // The command ignores SIGTERM, so only the kill 9 ends it. It says so once the trap is set,
    // and the stop comes only then: a kill 15 before the trap would end it at once.
    const run = spawnRemote(makeRepo("stop-sigint"), "trap '' TERM; echo ready; exec sleep 30", [], [], [], "remote", graceMs);
    await new Promise<void>((ready) => run.child.stdout?.on("data", (chunk) => {
      if (String(chunk).includes("ready")) ready();
    }));
    const stoppedAt = Date.now();
    run.child.kill("SIGINT");
    const result = await run.result;
    expect(Date.now() - stoppedAt).toBeLessThan(graceMs);
    expect(result.code).toBe(130);
    expect(result.stdout).toBe("ready\n");
    expect(result.stderr).toBe("fx: stopped; the remote command was killed\n");
    const kills = runner.api.log.slice(before).filter((entry) => entry.route === "kill");
    expect(kills.map((entry) => (entry.body as { signal?: number } | undefined)?.signal)).toEqual([15, 9]);
  }, TIMEOUT * 2);

  test("a connection that drops after the exec body and before the command line is unknown: exit 255 with N3, one exec (V7, AC-10)", async () => {
    runner.api.faults.dropAfterExecBody = "not_run";
    try {
      const before = runner.api.log.length;
      const result = await runRemote(makeRepo("drop-before-line"), "true");
      expect(result.code).toBe(255);
      expect(result.stderr).toBe("fx: result unknown: the command may have run; fx did not send it again\n");
      expect(execsSince(before)).toBe(1);
    } finally {
      runner.api.faults.dropAfterExecBody = undefined;
    }
  }, TIMEOUT * 2);

  test("a quiet close reattaches: output a then b once each, exit 0, one exec, one logs and one wait (V8, AC-11)", async () => {
    runner.api.faults.idleCloseAfterBytes = 1;
    try {
      const before = runner.api.log.length;
      const result = await runRemote(makeRepo("reattach"), "printf a; sleep 0.4; printf b; exit 0");
      expect(result.stdout).toBe("ab");
      expect(result.stderr).toBe(ranLine(0));
      expect(result.code).toBe(0);
      const routes = runner.api.log.slice(before).map((entry) => entry.route);
      expect(execsSince(before)).toBe(1);
      expect(routes.filter((route) => route === "cmdLogs")).toHaveLength(1);
      expect(routes.filter((route) => route === "cmdGet")).toHaveLength(1);
    } finally {
      runner.api.faults.idleCloseAfterBytes = undefined;
    }
  }, TIMEOUT * 2);

  test("a SIGTERM while the reattach waits on a stalled exit code stops the run within the grace: exit 143, kills 15 then 9 (V8, V10)", async () => {
    runner.api.faults.idleCloseAfterBytes = 1;
    runner.api.faults.stallWait = true;
    try {
      const graceMs = 2_000;
      const before = runner.api.log.length;
      const run = spawnRemote(makeRepo("stop-stalled-wait"), "printf a; exit 0", [], [], [], "remote", graceMs);
      await waitFor(() => runner.api.log.slice(before).some((entry) => entry.notes.includes("fault: wait answer held")));
      const stoppedAt = Date.now();
      run.child.kill("SIGTERM");
      const result = await Promise.race([run.result, Bun.sleep(graceMs).then(() => null)]);
      const elapsed = Date.now() - stoppedAt;
      // A runner that missed the grace still hangs on the held wait, so the test ends it.
      if (result === null) run.child.kill("SIGKILL");
      expect(result).not.toBeNull();
      expect(elapsed).toBeLessThan(graceMs);
      expect(result!.code).toBe(143);
      expect(result!.stdout).toBe("a");
      expect(result!.stderr).toBe("fx: stopped; fx could not confirm that the remote command stopped\n");
      expect(killSignals(runner.api.log.slice(before))).toEqual([15, 9]);
    } finally {
      runner.api.faults.idleCloseAfterBytes = undefined;
      runner.api.faults.stallWait = undefined;
    }
  }, TIMEOUT * 2);

  test("a SIGINT while the reattach waits on a stalled exit code stops the run within the grace: exit 130, kills 15 then 9 (V8, V10)", async () => {
    runner.api.faults.idleCloseAfterBytes = 1;
    runner.api.faults.stallWait = true;
    try {
      const graceMs = 2_000;
      const before = runner.api.log.length;
      const run = spawnRemote(makeRepo("stop-sigint-stalled-wait"), "printf a; exit 0", [], [], [], "remote", graceMs);
      await waitFor(() => runner.api.log.slice(before).some((entry) => entry.notes.includes("fault: wait answer held")));
      const stoppedAt = Date.now();
      run.child.kill("SIGINT");
      const result = await Promise.race([run.result, Bun.sleep(graceMs).then(() => null)]);
      const elapsed = Date.now() - stoppedAt;
      // A runner that missed the grace still hangs on the held wait, so the test ends it.
      if (result === null) run.child.kill("SIGKILL");
      expect(result).not.toBeNull();
      expect(elapsed).toBeLessThan(graceMs);
      expect(result!.code).toBe(130);
      expect(result!.stdout).toBe("a");
      expect(result!.stderr).toBe("fx: stopped; fx could not confirm that the remote command stopped\n");
      expect(killSignals(runner.api.log.slice(before))).toEqual([15, 9]);
    } finally {
      runner.api.faults.idleCloseAfterBytes = undefined;
      runner.api.faults.stallWait = undefined;
    }
  }, TIMEOUT * 2);

  // Stops the command with SIGTERM while the reattach reads its logs. The exit the reattach then reads confirms the
  // stop after `kills`: exit 143 with N5, one exec, no bring-back, and the command killed in the sandbox (V8, V10).
  async function expectConfirmedStopWhileReattached(key: string, command: string, kills: number[]): Promise<void> {
    runner.api.faults.idleCloseAfterBytes = 1;
    try {
      const graceMs = 2_000;
      const before = runner.api.log.length;
      const run = spawnRemote(makeRepo(key), command, [], [], [], "remote", graceMs);
      await waitFor(() => runner.api.log.slice(before).some((entry) => entry.route === "cmdLogs" && entry.status === 200));
      const stoppedAt = Date.now();
      run.child.kill("SIGTERM");
      const result = await run.result;
      const elapsed = Date.now() - stoppedAt;
      const later = runner.api.log.slice(before);
      expect({ kills: killSignals(later), command: execCommandOf(later)?.status }).toEqual({ kills, command: "killed" });
      expect(elapsed).toBeLessThan(graceMs);
      expect(result.code).toBe(143);
      expect(result.stdout).toBe("a");
      expect(result.stderr).toBe("fx: stopped; the remote command was killed\n");
      expect(execsSince(before)).toBe(1);
      expect(later.some((entry) => entry.kind === "bring_back")).toBe(false);
    } finally {
      runner.api.faults.idleCloseAfterBytes = undefined;
    }
  }

  test("a SIGTERM while the reattach reads logs is a confirmed stop when kill 15 ends the command: exit 143, N5, kill 15 only (V8, V10)", async () => {
    await expectConfirmedStopWhileReattached("stop-reattach-kill-15", "printf a; exec sleep 30", [15]);
  }, TIMEOUT * 2);

  test("a SIGTERM while the reattach reads logs is a confirmed stop when only kill 9 ends the command: exit 143, N5, kills 15 then 9 (V8, V10)", async () => {
    // The trap is set before the first byte, and the stop comes only after it, so kill 15 cannot end the command.
    await expectConfirmedStopWhileReattached("stop-reattach-kill-9", "trap '' TERM; printf a; exec sleep 30", [15, 9]);
  }, TIMEOUT * 2);

  test("a SIGTERM while the reattach reads logs that fail as kill 15 lands still sends kill 9 and confirms the stop: exit 143, no command left running (V8, V10)", async () => {
    // The command ignores SIGTERM, so only kill 9 ends it. Its exec stream closes after the first byte, which comes
    // once the trap is set, and the reattach's logs answer 502 as soon as kill 15 has acted.
    runner.api.faults.idleCloseAfterBytes = 1;
    runner.api.faults.failLogsAtKill = 1;
    try {
      const graceMs = 2_000;
      const before = runner.api.log.length;
      const run = spawnRemote(makeRepo("stop-logs-fail-at-kill"), "trap '' TERM; printf a; exec sleep 30", [], [], [], "remote", graceMs);
      await waitFor(() => runner.api.log.slice(before).some((entry) => entry.notes.includes("fault: logs answer held until a kill")));
      const stoppedAt = Date.now();
      run.child.kill("SIGTERM");
      const result = await run.result;
      const elapsed = Date.now() - stoppedAt;
      const later = runner.api.log.slice(before);
      expect({ kills: killSignals(later), command: execCommandOf(later)?.status }).toEqual({ kills: [15, 9], command: "killed" });
      expect(elapsed).toBeLessThan(graceMs);
      expect(result.code).toBe(143);
      expect(result.stdout).toBe("a");
      expect(result.stderr).toBe("fx: stopped; the remote command was killed\n");
      expect(execsSince(before)).toBe(1);
    } finally {
      runner.api.faults.idleCloseAfterBytes = undefined;
      runner.api.faults.failLogsAtKill = undefined;
    }
  }, TIMEOUT * 2);

  // A front between the runner and the fake API: it passes every connection through, and after `hold` it makes
  // the next connect take about 1 s, as a slow network does. Its listener has a backlog of 0, so one connection it
  // has not accepted fills the queue. A hold puts its own connection there, so Linux drops the next connect's SYN;
  // as soon as /proc shows that connect waiting, the front frees the queue, and the client's resent SYN, after its
  // first retransmit timeout of 1 s, connects. Linux only, as /proc/net/tcp and the dropped SYN are.
  const SLOW_CONNECT_FRONT = [
    "import select, socket, sys",
    "upstream_port = int(sys.argv[1])",
    "listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)",
    "listener.bind(('127.0.0.1', 0))",
    "listener.listen(0)",
    "port = listener.getsockname()[1]",
    "peers = {}",
    "held = None",
    "def say(text):",
    "    sys.stdout.write(text + '\\n')",
    "    sys.stdout.flush()",
    "def connect_waiting():",
    "    with open('/proc/net/tcp') as table:",
    "        for row in table.readlines()[1:]:",
    "            fields = row.split()",
    "            if fields[2].endswith(':%04X' % port) and fields[3] == '02':",
    "                return True",
    "    return False",
    "def close_pair(sock):",
    "    other = peers.pop(sock, None)",
    "    sock.close()",
    "    if other is not None:",
    "        peers.pop(other, None)",
    "        other.close()",
    "say('port %d' % port)",
    "while True:",
    "    watched = [sys.stdin] + list(peers) + ([listener] if held is None else [])",
    "    ready, _, _ = select.select(watched, [], [], None if held is None else 0.005)",
    "    if held is not None and connect_waiting():",
    "        listener.accept()[0].close()",
    "        held.close()",
    "        held = None",
    "        say('released')",
    "        continue",
    "    for sock in ready:",
    "        if sock is sys.stdin:",
    "            line = sys.stdin.readline()",
    "            if not line:",
    "                sys.exit(0)",
    "            if line.strip() == 'hold':",
    "                held = socket.create_connection(('127.0.0.1', port), timeout=5)",
    "                say('holding')",
    "        elif sock is listener:",
    "            client = listener.accept()[0]",
    "            server = socket.create_connection(('127.0.0.1', upstream_port), timeout=5)",
    "            server.settimeout(None)",
    "            peers[client] = server",
    "            peers[server] = client",
    "        elif sock in peers:",
    "            try:",
    "                data = sock.recv(65536)",
    "                if data:",
    "                    peers[sock].sendall(data)",
    "                    continue",
    "            except OSError:",
    "                pass",
    "            close_pair(sock)",
  ].join("\n");

  async function startSlowConnectFront(upstream: string) {
    const front = Bun.spawn(["python3", "-c", SLOW_CONNECT_FRONT, new URL(upstream).port], { stdin: "pipe", stdout: "pipe", stderr: "inherit" });
    const lines: string[] = [];
    const waiters: Array<{ prefix: string; found: (line: string) => void }> = [];
    void (async () => {
      const decoder = new TextDecoder();
      let text = "";
      for await (const chunk of front.stdout) {
        text += decoder.decode(chunk, { stream: true });
        for (let end = text.indexOf("\n"); end >= 0; end = text.indexOf("\n")) {
          const line = text.slice(0, end);
          text = text.slice(end + 1);
          lines.push(line);
          for (const waiter of waiters.splice(0)) {
            if (line.startsWith(waiter.prefix)) waiter.found(line);
            else waiters.push(waiter);
          }
        }
      }
    })();
    const lineFrom = (prefix: string) =>
      new Promise<string>((found) => {
        const line = lines.find((item) => item.startsWith(prefix));
        if (line === undefined) waiters.push({ prefix, found });
        else found(line);
      });
    const port = (await lineFrom("port ")).slice("port ".length);
    return {
      url: `http://127.0.0.1:${port}`,
      async hold(): Promise<void> {
        front.stdin.write("hold\n");
        front.stdin.flush();
        await lineFrom("holding");
      },
      released: () => lineFrom("released"),
      stop: () => front.kill(),
    };
  }

  test.skipIf(process.platform !== "linux" || !Bun.which("python3"))("a SIGTERM whose kill 15 connects slowly and whose kills get no answer still stops within the default grace: exit 143, kills 15 then 9 (V10, V11)", async () => {
    // The default grace gives each kill a quarter of 1,200 ms, its connect included. Kill 15's connect takes
    // about 1 s of it, and no kill is answered, so each call ends only at its own limit.
    runner.api.faults.slowKillMs = 30_000;
    const front = await startSlowConnectFront(runner.api.url);
    try {
      const graceMs = 5_000;
      const before = runner.api.log.length;
      const run = spawnRemote(makeRepo("stop-slow-kill-connect"), "trap '' TERM; printf a; exec sleep 30", [], [], [], "remote", graceMs, [], front.url);
      await new Promise<void>((ready) => run.child.stdout?.on("data", () => ready()));
      await front.hold();
      const stoppedAt = Date.now();
      run.child.kill("SIGTERM");
      const result = await run.result;
      const elapsed = Date.now() - stoppedAt;
      await front.released();
      const later = runner.api.log.slice(before);
      const kills = later.filter((entry) => entry.route === "kill");
      // The slow connect is the case under test: kill 15 reached the fake only after about 1 s.
      expect(runner.api.startedAt + kills[0]!.at - stoppedAt).toBeGreaterThanOrEqual(800);
      expect(killSignals(later)).toEqual([15, 9]);
      expect(elapsed).toBeLessThan(graceMs);
      expect(result.code).toBe(143);
      expect(result.stdout).toBe("a");
      expect(result.stderr).toBe("fx: stopped; fx could not confirm that the remote command stopped\n");
    } finally {
      front.stop();
      runner.api.faults.slowKillMs = undefined;
    }
  }, TIMEOUT * 2);

  test("a session with 25 minutes left is extended before the exec (V12, AC-28)", async () => {
    const repo = makeRepo("extend");
    expect((await runRemote(repo, "true")).code).toBe(0);
    const file = join(stateOf(repo), "sandbox.json");
    const saved = JSON.parse(readFileSync(file, "utf8")) as Record<string, unknown>;
    saved.expires_at_ms = Date.now() + 25 * 60 * 1000;
    writeFileSync(file, JSON.stringify(saved));
    const before = runner.api.log.length;
    const result = await runRemote(repo, "true");
    expect(result.code).toBe(0);
    const later = runner.api.log.slice(before);
    const extend = later.findIndex((entry) => entry.route === "extendTimeout");
    const exec = later.findIndex((entry) => entry.route === "cmd" && entry.kind === "exec");
    expect(extend).toBeGreaterThanOrEqual(0);
    expect(extend).toBeLessThan(exec);
    expect(later[extend]?.body).toEqual({ duration: 1800000 });
  }, TIMEOUT * 2);

  test("with sandbox.json gone, a create that answers 400 for the taken name resumes that sandbox and creates none (V3)", async () => {
    const repo = makeRepo("lost-state");
    expect((await runRemote(repo, "true")).code).toBe(0);
    const file = join(stateOf(repo), "sandbox.json");
    const name = (JSON.parse(readFileSync(file, "utf8")) as { name: string }).name;
    rmSync(file);
    runner.api.faults.takenNameAs400 = true;
    try {
      const before = runner.api.log.length;
      const result = await runRemote(repo, "echo again");
      expect(result.code).toBe(0);
      expect(result.stdout).toBe("again\n");
      const later = runner.api.log.slice(before);
      const creates = later.filter((entry) => entry.route === "createSandbox");
      expect(creates.map((entry) => entry.status)).toEqual([400]);
      const create = later.findIndex((entry) => entry.route === "createSandbox");
      const resume = later.findIndex((entry) => entry.route === "getSandbox" && entry.query.resume === "true");
      expect(resume).toBeGreaterThan(create);
      expect((JSON.parse(readFileSync(file, "utf8")) as { name: string }).name).toBe(name);
    } finally {
      runner.api.faults.takenNameAs400 = false;
    }
  }, TIMEOUT * 2);

  test("a file the command writes comes back to the repository, and N14 counts it (V9)", async () => {
    const repo = makeRepo("writes-back");
    const result = await runRemote(repo, "echo made > made.txt");
    expect(result.code).toBe(0);
    expect(readFileSync(join(repo, "made.txt"), "utf8")).toBe("made\n");
    expect(result.stderr).toBe(ranLine(1));
  }, TIMEOUT * 2);

  test("an ignored file the run creates does not come back (V9)", async () => {
    const repo = makeRepo("ignored");
    git(repo, ["init", "-q"]);
    writeFileSync(join(repo, ".gitignore"), "*.log\n");
    const result = await runRemote(repo, "echo x > build.log");
    expect(result.code).toBe(0);
    expect(existsSync(join(repo, "build.log"))).toBe(false);
    expect(result.stderr).toBe(ranLine(0));
  }, TIMEOUT * 2);

  test("an ignored file that was pushed on purpose comes back (V9)", async () => {
    const repo = makeRepo("ignored-pushed");
    git(repo, ["init", "-q"]);
    writeFileSync(join(repo, ".gitignore"), "*.log\n");
    writeFileSync(join(repo, "build.log"), "before\n");
    const result = await spawnRemote(repo, "echo changed > build.log", ["build.log"]).result;
    expect(result.code).toBe(0);
    expect(readFileSync(join(repo, "build.log"), "utf8")).toBe("changed\n");
    expect(result.stderr).toBe(ranLine(1));
  }, TIMEOUT * 2);

  // 70,000,000 bytes is past the 64 MiB limit on one file brought back (67,108,864 bytes).
  const writeBigFile = (path: string) => `head -c 70000000 /dev/zero > ${path}`;

  test("an ignored file over 64 MiB that was never pushed stays in the sandbox with no note (V9, N8)", async () => {
    const repo = makeRepo("ignored-big");
    git(repo, ["init", "-q"]);
    writeFileSync(join(repo, ".gitignore"), "zig-out/\n");
    try {
      const result = await runRemote(repo, `mkdir -p zig-out/bin && ${writeBigFile("zig-out/bin/app")}`);
      expect(result.code).toBe(0);
      expect(existsSync(join(repo, "zig-out", "bin", "app"))).toBe(false);
      expect(result.stderr).toBe(ranLine(0));
    } finally {
      discardRepo(repo);
    }
  }, TIMEOUT * 2);

  test("a file over 64 MiB that would come back stays in the sandbox, and N8 names it (V9)", async () => {
    const repo = makeRepo("big");
    git(repo, ["init", "-q"]);
    try {
      const result = await runRemote(repo, writeBigFile("big.bin"));
      expect(result.code).toBe(0);
      expect(existsSync(join(repo, "big.bin"))).toBe(false);
      expect(result.stderr).toBe(`fx: 1 file not brought back: over 64 MiB\n${ranLine(0)}`);
    } finally {
      discardRepo(repo);
    }
  }, TIMEOUT * 2);

  test("an ignored file over 64 MiB under a bring-back root stays in the sandbox, and N8 names it (V9)", async () => {
    const repo = makeRepo("root-big");
    git(repo, ["init", "-q"]);
    writeFileSync(join(repo, ".gitignore"), "zig-out/\n");
    try {
      const result = await spawnRemote(repo, `mkdir -p zig-out/bin && ${writeBigFile("zig-out/bin/app")}`, [], ["zig-out/bin"]).result;
      expect(result.code).toBe(0);
      expect(existsSync(join(repo, "zig-out", "bin", "app"))).toBe(false);
      expect(result.stderr).toBe(`fx: 1 file not brought back: over 64 MiB\n${ranLine(0)}`);
    } finally {
      discardRepo(repo);
    }
  }, TIMEOUT * 2);

  test("a file changed on the Mac during the run stays as the Mac has it, and N9 counts it (V9, AC-12)", async () => {
    const repo = makeRepo("keep-mac");
    writeFileSync(join(repo, "a.txt"), "pushed\n");
    const before = runner.api.log.length;
    const run = spawnRemote(repo, "echo sandbox > a.txt; sleep 1");
    await waitFor(() => runner.api.log.slice(before).some((entry) => entry.kind === "exec"));
    writeFileSync(join(repo, "a.txt"), "mac\n");
    const result = await run.result;
    expect(result.code).toBe(0);
    expect(readFileSync(join(repo, "a.txt"), "utf8")).toBe("mac\n");
    expect(result.stderr).toBe(`fx: kept your version of 1 file changed on this machine during the run\n${ranLine(0)}`);
  }, TIMEOUT * 2);

  test("hostile archive entries are refused, and nothing outside the repository changes (V9, AC-14)", async () => {
    const repo = makeRepo("hostile");
    const outside = join(runRoot, "outside");
    mkdirSync(outside, { recursive: true });
    symlinkSync(outside, join(repo, "sub"));
    runner.api.faults.hostileBringBack = true;
    const result = await runRemote(repo, "true");
    expect(result.code).toBe(0);
    expect(result.stderr).toBe(
      [
        "fx: 1 file not brought back: not regular files",
        "fx: 2 files not brought back: outside the repository",
        "fx: 4 files not brought back: inside .git",
        "fx: 1 file not brought back: a folder on this machine is a link or a file",
        ranLine(0).trimEnd(),
      ].map((line) => `${line}\n`).join(""),
    );
    expect(existsSync(join(outside, "y"))).toBe(false);
    expect(existsSync(join(outside, ".git"))).toBe(false);
    expect(existsSync(join(runRoot, "repos", "x"))).toBe(false);
    expect(existsSync("/abs")).toBe(false);
    expect(existsSync(join(repo, ".git", "hooks", "pre-commit"))).toBe(false);
    expect(existsSync(join(repo, ".g\u200cit", "config"))).toBe(false);
  }, TIMEOUT * 2);

  test("past 2,000 files, the rest stay pending and the next run brings them back (V9)", async () => {
    const repo = makeRepo("cap");
    try {
      const result = await runRemote(repo, "i=1; while [ $i -le 2005 ]; do echo $i > f$i.txt; i=$((i+1)); done");
      expect(result.code).toBe(0);
      expect(result.stderr).toBe(
        `fx: 5 files not brought back: past this run's limit of 2,000 files or 64 MiB; the next run brings them back\n${ranLine(2000)}`,
      );
      const next = await runRemote(repo, "true");
      expect(next.stderr).toBe(ranLine(5));
      expect(readFileSync(join(repo, "f2005.txt"), "utf8")).toBe("2005\n");
    } finally {
      discardRepo(repo);
    }
  }, TIMEOUT * 4);

  test("AC-22: 2,001 new files: 2,000 come back, and N8 counts the one left for the next run (V9)", async () => {
    const repo = makeRepo("ac-22");
    try {
      const result = await runRemote(repo, "i=1; while [ $i -le 2001 ]; do echo $i > f$i.txt; i=$((i+1)); done");
      expect(result.code).toBe(0);
      expect(result.stderr).toBe(
        `fx: 1 file not brought back: past this run's limit of 2,000 files or 64 MiB; the next run brings them back\n${ranLine(2000)}`,
      );
      expect(readdirSync(repo).filter((name) => /^f\d+\.txt$/.test(name))).toHaveLength(2000);
    } finally {
      discardRepo(repo);
    }
  }, TIMEOUT * 4);

  test("an include walk past its entry limit prints N20 once, and the run still goes on (V5, N20)", async () => {
    const repo = makeRepo("cut-walk");
    try {
      mkdirSync(join(repo, "conf"));
      for (let i = 0; i < 10_001; i++) writeFileSync(join(repo, "conf", `f${i}.txt`), "x");
      const result = await spawnRemote(repo, "true", ["conf"]).result;
      expect(result.code).toBe(0);
      const note = "fx: the file list was cut short, so nothing was deleted in the sandbox\n";
      expect(result.stderr.split(note).length - 1).toBe(1);
    } finally {
      discardRepo(repo);
    }
  }, TIMEOUT * 4);

  test("an ignored file under a bring-back root comes back to the Mac (V9)", async () => {
    const repo = makeRepo("root-ignored");
    git(repo, ["init", "-q"]);
    writeFileSync(join(repo, ".gitignore"), "zig-out/\n");
    const result = await spawnRemote(repo, "mkdir -p zig-out/bin && echo app > zig-out/bin/app", [], ["zig-out/bin"]).result;
    expect(result.code).toBe(0);
    expect(readFileSync(join(repo, "zig-out", "bin", "app"), "utf8")).toBe("app\n");
    expect(result.stderr).toBe(ranLine(1));
  }, TIMEOUT * 2);

  test("a bring-back file the Mac changed during the run stays as the Mac has it, and N9 counts it (V9)", async () => {
    const repo = makeRepo("root-kept");
    git(repo, ["init", "-q"]);
    writeFileSync(join(repo, ".gitignore"), "zig-out/\n");
    mkdirSync(join(repo, "zig-out", "bin"), { recursive: true });
    writeFileSync(join(repo, "zig-out", "bin", "app"), "before\n");
    const before = runner.api.log.length;
    const run = spawnRemote(repo, "mkdir -p zig-out/bin && echo sandbox > zig-out/bin/app && sleep 1", [], ["zig-out/bin"]);
    await waitFor(() => runner.api.log.slice(before).some((entry) => entry.kind === "exec"));
    writeFileSync(join(repo, "zig-out", "bin", "app"), "mac edit and longer\n");
    const result = await run.result;
    expect(result.code).toBe(0);
    expect(readFileSync(join(repo, "zig-out", "bin", "app"), "utf8")).toBe("mac edit and longer\n");
    expect(result.stderr).toBe(`fx: kept your version of 1 file changed on this machine during the run\n${ranLine(0)}`);
  }, TIMEOUT * 2);

  test("a stopped run's files come back at the next run, and its bring-back outputs do not (V9)", async () => {
    const repo = makeRepo("stopped-then-next");
    git(repo, ["init", "-q"]);
    writeFileSync(join(repo, ".gitignore"), "zig-out/\n");
    const run = spawnRemote(repo, "echo x > stopped.txt && mkdir -p zig-out/bin && echo y > zig-out/bin/app && sleep 30", [], ["zig-out/bin"]);
    const app = join(runner.api.remotePath(repo), "zig-out", "bin", "app");
    await waitFor(() => existsSync(app));
    run.child.kill("SIGTERM");
    const stopped = await run.result;
    expect(stopped.code).toBe(143);
    expect(readdirSync(join(stateOf(repo), "pending"))).toHaveLength(1);

    const next = await runRemote(repo, "true");
    expect(next.code).toBe(0);
    expect(readFileSync(join(repo, "stopped.txt"), "utf8")).toBe("x\n");
    expect(existsSync(join(repo, "zig-out", "bin", "app"))).toBe(false);
    expect(readdirSync(join(stateOf(repo), "pending"))).toEqual([]);
    expect(next.stderr).toBe(ranLine(1));
  }, TIMEOUT * 4);

  test("a bring-back cut on the Mac side keeps its stamps, so the next run brings the file back (V9)", async () => {
    const repo = makeRepo("bring-back-cut");
    expect((await runRemote(repo, "true")).code).toBe(0);
    runner.api.faults.cutBringBackAfterBytes = 1;
    const cut = await runRemote(repo, "echo made > made.txt");
    expect(cut.code).toBe(0);
    expect(cut.stderr).toContain("fx: did not bring back the files:");
    expect(existsSync(join(repo, "made.txt"))).toBe(false);
    expect(readdirSync(join(stateOf(repo), "pending"))).toHaveLength(1);

    const next = await runRemote(repo, "true");
    expect(next.code).toBe(0);
    expect(readFileSync(join(repo, "made.txt"), "utf8")).toBe("made\n");
    expect(readdirSync(join(stateOf(repo), "pending"))).toEqual([]);
  }, TIMEOUT * 4);

  test("a file the command deletes in the sandbox comes back on the next run's push (V5, V9)", async () => {
    const repo = makeRepo("sandbox-delete");
    writeFileSync(join(repo, "a.txt"), "kept\n");
    // Run 1 pushes a.txt, then the command deletes it in the sandbox. This machine keeps its copy.
    expect((await runRemote(repo, "rm a.txt")).code).toBe(0);
    expect(readFileSync(join(repo, "a.txt"), "utf8")).toBe("kept\n");
    // Run 2 sees the file: run 1's bring-back noticed it was gone, so the push sends it again.
    const next = await runRemote(repo, "cat a.txt");
    expect(next.code).toBe(0);
    expect(next.stdout).toContain("kept");
  }, TIMEOUT * 2);

  test("AC-35 (a, c): a file the command installs with an old mtime comes back, and zig-out/other stays on the sandbox", async () => {
    const repo = makeRepo("ac-35-old-mtime");
    git(repo, ["init", "-q"]);
    writeFileSync(join(repo, ".gitignore"), "zig-out/\n");
    const result = await spawnRemote(
      repo,
      "mkdir -p zig-out/bin zig-out/other && echo app > zig-out/bin/fx && TZ=UTC touch -t 200109090146.40 zig-out/bin/fx && echo x > zig-out/other/x",
      [],
      ["zig-out/bin"],
    ).result;
    expect(result.code).toBe(0);
    expect(readFileSync(join(repo, "zig-out", "bin", "fx"), "utf8")).toBe("app\n");
    expect(existsSync(join(repo, "zig-out", "other", "x"))).toBe(false);
    expect(result.stderr).toBe(ranLine(1));
  }, TIMEOUT * 2);

  test("AC-35 (b): the next run's push does not delete a file that a bring-back brought back", async () => {
    const repo = makeRepo("ac-35-delete-list");
    git(repo, ["init", "-q"]);
    writeFileSync(join(repo, ".gitignore"), "zig-out/\n");
    const first = await spawnRemote(repo, "mkdir -p zig-out/bin && echo app > zig-out/bin/fx", [], ["zig-out/bin"]).result;
    expect(first.stderr).toBe(ranLine(1));
    const app = join(runner.api.remotePath(repo), "zig-out", "bin", "fx");
    const next = await spawnRemote(repo, "true", [], ["zig-out/bin"]).result;
    expect(next.code).toBe(0);
    // A delete list that named the file would have removed it from the sandbox. The list's text is inside
    // the push's tar, which the fake does not log, so its effect is what is checked.
    expect(existsSync(app)).toBe(true);
    expect(readFileSync(join(repo, "zig-out", "bin", "fx"), "utf8")).toBe("app\n");
    expect(next.stderr).toBe(ranLine(0));
  }, TIMEOUT * 2);

  test("AC-35 (f): two overlapping runs both write zig-out/bin/fx; the one that finishes second writes its own version, with no N9", async () => {
    const repo = makeRepo("ac-35-both-write");
    git(repo, ["init", "-q"]);
    writeFileSync(join(repo, ".gitignore"), "zig-out/\n");
    const sandboxRoot = runner.api.remotePath(repo);
    const before = runner.api.log.length;
    const first = spawnRemote(
      repo,
      "mkdir -p zig-out/bin && while [ ! -e .git/go ]; do sleep 0.05; done && echo A > zig-out/bin/fx && while [ ! -e .git/stop ]; do sleep 0.05; done",
      [],
      ["zig-out/bin"],
    );
    await waitFor(() => execsSince(before) >= 1);
    const second = await spawnRemote(repo, "mkdir -p zig-out/bin && echo B > zig-out/bin/fx", [], ["zig-out/bin"]).result;
    expect(second.code).toBe(0);
    expect(readFileSync(join(repo, "zig-out", "bin", "fx"), "utf8")).toBe("B\n");
    expect(second.stderr).toBe(ranLine(1));
    // A writes after B has brought its file back, so the sandbox holds A's version when A finishes.
    writeFileSync(join(sandboxRoot, ".git", "go"), "");
    await waitFor(() => readFileSync(join(sandboxRoot, "zig-out", "bin", "fx"), "utf8") === "A\n");
    writeFileSync(join(sandboxRoot, ".git", "stop"), "");
    const firstResult = await first.result;
    expect(firstResult.code).toBe(0);
    expect(readFileSync(join(repo, "zig-out", "bin", "fx"), "utf8")).toBe("A\n");
    expect(firstResult.stderr).toBe(ranLine(1));
  }, TIMEOUT * 3);

  test("AC-35 (e): a run stopped after its command wrote zig-out/bin/fx leaves the Mac file, changed since, to the next run, whose command does not touch it", async () => {
    const repo = makeRepo("ac-35-stopped-mac-edit");
    git(repo, ["init", "-q"]);
    writeFileSync(join(repo, ".gitignore"), "zig-out/\n");
    mkdirSync(join(repo, "zig-out", "bin"), { recursive: true });
    writeFileSync(join(repo, "zig-out", "bin", "fx"), "before\n");
    const sandboxApp = join(runner.api.remotePath(repo), "zig-out", "bin", "fx");
    const stopped = spawnRemote(repo, "mkdir -p zig-out/bin && echo from-stopped-run > zig-out/bin/fx && sleep 30", [], ["zig-out/bin"]);
    await waitFor(() => existsSync(sandboxApp));
    writeFileSync(join(repo, "zig-out", "bin", "fx"), "mac edit\n");
    stopped.child.kill("SIGTERM");
    expect((await stopped.result).code).toBe(143);
    const next = await spawnRemote(repo, "true", [], ["zig-out/bin"]).result;
    expect(next.code).toBe(0);
    expect(readFileSync(join(repo, "zig-out", "bin", "fx"), "utf8")).toBe("mac edit\n");
  }, TIMEOUT * 3);

  test("AC-35 (g): an overlapping run's file, written before that run is stopped, comes back with this run, with no N9", async () => {
    const repo = makeRepo("ac-35-overlap-stopped");
    git(repo, ["init", "-q"]);
    writeFileSync(join(repo, ".gitignore"), "zig-out/\n");
    const sandboxRoot = runner.api.remotePath(repo);
    const before = runner.api.log.length;
    const thisRun = spawnRemote(repo, "while [ ! -e .git/stop ]; do sleep 0.05; done", [], ["zig-out/bin"]);
    await waitFor(() => execsSince(before) >= 1);
    const overlap = spawnRemote(repo, "mkdir -p zig-out/bin && echo O > zig-out/bin/fx && sleep 30", [], ["zig-out/bin"]);
    await waitFor(() => execsSince(before) >= 2);
    // The shell's > creates the file before echo writes in it, so the stop
    // waits for the text, not only for the file.
    await waitForFileState(join(sandboxRoot, "zig-out", "bin", "fx"), (state) => state === "O\n", {
      timeoutMs: TIMEOUT,
      describe: "the overlapping run's line O",
    });
    overlap.child.kill("SIGTERM");
    expect((await overlap.result).code).toBe(143);
    writeFileSync(join(sandboxRoot, ".git", "stop"), "");
    const result = await thisRun.result;
    expect(result.code).toBe(0);
    expect(readFileSync(join(repo, "zig-out", "bin", "fx"), "utf8")).toBe("O\n");
    expect(result.stderr).toBe(ranLine(1));
  }, TIMEOUT * 3);

  test("AC-35 (h): a bring-back that times out on the lock keeps the baseline, and the next run brings the file back", async () => {
    const repo = makeRepo("ac-35-lock");
    git(repo, ["init", "-q"]);
    writeFileSync(join(repo, ".gitignore"), "zig-out/\n");
    const before = runner.api.log.length;
    const run = spawnRemote(repo, "mkdir -p zig-out/bin && echo app > zig-out/bin/fx && sleep 2", [], ["zig-out/bin"]);
    await waitFor(() => execsSince(before) >= 1);
    // Another process holds the state folder's lock (flock(2), the lock the product takes) while the command ends.
    // The bring-back waits 60 s, then gives up. The holder prints once it holds the lock, and the test waits for that.
    const lockPath = join(stateOf(repo), "lock");
    writeFileSync(lockPath, "", { mode: 0o600 });
    const holder = spawn("perl", ["-MFcntl=:flock", "-e", '$| = 1; open my $fh, ">>", $ARGV[0] or die; flock($fh, LOCK_EX) or die; print "locked\\n"; sleep 75;', lockPath], { stdio: ["ignore", "pipe", "ignore"] });
    children.push(holder);
    const holderExit = new Promise<void>((resolve) => holder.once("exit", () => resolve()));
    await new Promise<void>((resolve) => {
      holder.stdout?.once("data", () => resolve());
      holder.once("exit", () => resolve());
    });
    const timedOut = await run.result;
    expect(timedOut.stderr).not.toContain(ranLine(1));
    expect(existsSync(join(repo, "zig-out", "bin", "fx"))).toBe(false);
    // The bring-back has given up, so the holder lets go of the lock now instead of sleeping on to 75 s.
    holder.kill("SIGKILL");
    await holderExit;
    const next = await spawnRemote(repo, "true", [], ["zig-out/bin"]).result;
    expect(readFileSync(join(repo, "zig-out", "bin", "fx"), "utf8")).toBe("app\n");
    expect(next.stderr).toBe(ranLine(1));
  }, TIMEOUT * 5);

  test("a pending run whose stamp is gone from the sandbox is dropped, and the run still brings back its own files (V9)", async () => {
    const repo = makeRepo("pending-missing");
    const before = runner.api.log.length;
    const stopping = spawnRemote(repo, "sleep 30");
    await waitFor(() => execsSince(before) >= 1);
    stopping.child.kill("SIGTERM");
    expect((await stopping.result).code).toBe(143);
    const pending = join(stateOf(repo), "pending");
    const runId = readdirSync(pending)[0]!;
    rmSync(join(runner.api.remotePath(repo), ".git", `fx-stamp-${runId}`), { force: true });
    const result = await runRemote(repo, "echo kept > own.txt");
    expect(result.code).toBe(0);
    expect(readFileSync(join(repo, "own.txt"), "utf8")).toBe("kept\n");
    expect(existsSync(join(pending, runId))).toBe(false);
    expect(result.stderr).toBe(ranLine(1));
  }, TIMEOUT * 4);

  test("two runs in one repository at once: the second brings back the first run's file, and the first brings back its later write (V9)", async () => {
    const repo = makeRepo("overlap");
    git(repo, ["init", "-q"]);
    const sandboxRoot = runner.api.remotePath(repo);
    const before = runner.api.log.length;
    const first = spawnRemote(
      repo,
      "while [ ! -e .git/go ]; do sleep 0.05; done; echo a > a.txt; while [ ! -e .git/stop ]; do sleep 0.05; done; echo a2 > a.txt",
    );
    await waitFor(() => execsSince(before) >= 1);
    const second = spawnRemote(repo, ": > .git/started2; while [ ! -e a.txt ]; do sleep 0.05; done; echo b > b.txt");
    await waitFor(() => execsSince(before) >= 2);
    // V9: a run's stamp is taken when its command starts. Run 2's command writes .git/started2 first, so its stamp is
    // in place before run 1 writes a.txt, and that file belongs to run 2.
    await waitFor(() => existsSync(join(sandboxRoot, ".git", "started2")));
    writeFileSync(join(sandboxRoot, ".git", "go"), "");
    const secondResult = await second.result;
    expect(secondResult.code).toBe(0);
    expect(readFileSync(join(repo, "a.txt"), "utf8")).toBe("a\n");
    expect(readFileSync(join(repo, "b.txt"), "utf8")).toBe("b\n");
    expect(secondResult.stderr).toBe(ranLine(2));

    writeFileSync(join(sandboxRoot, ".git", "stop"), "");
    const firstResult = await first.result;
    expect(firstResult.code).toBe(0);
    expect(readFileSync(join(repo, "a.txt"), "utf8")).toBe("a2\n");
    expect(firstResult.stderr).toBe(ranLine(1));
    // AC-23: no push (a fs/write) and no bring-back ran at the same time in the fake log.
    const runLog = runner.api.log.slice(before);
    const pushes = runLog.filter((entry) => entry.route === "write" && entry.endAt !== undefined);
    const brings = runLog.filter((entry) => entry.kind === "bring_back" && entry.endAt !== undefined);
    expect(brings.length).toBeGreaterThanOrEqual(2);
    const overlaps = pushes.flatMap((push) =>
      brings.filter((back) => push.at < back.endAt! && back.at < push.endAt!).map((back) => [push.seq, back.seq]),
    );
    expect(overlaps).toEqual([]);
    const manifest = JSON.parse(readFileSync(join(stateOf(repo), "manifest.json"), "utf8")) as {
      brought: Record<string, { size: number; sha256: string }>;
    };
    expect(manifest.brought["a.txt"]).toMatchObject({ size: 3, sha256: createHash("sha256").update("a2\n").digest("hex") });
    expect(manifest.brought["b.txt"]).toMatchObject({ size: 2, sha256: createHash("sha256").update("b\n").digest("hex") });
  }, TIMEOUT * 4);

  test("an ignored output under a bring-back root that run 1 brought back is updated by run 2 (V9)", async () => {
    const repo = makeRepo("root-updated");
    git(repo, ["init", "-q"]);
    writeFileSync(join(repo, ".gitignore"), "zig-out/\n");
    const first = await spawnRemote(repo, "mkdir -p zig-out/bin && echo v1 > zig-out/bin/app", [], ["zig-out/bin"]).result;
    expect(first.stderr).toBe(ranLine(1));
    const second = await spawnRemote(repo, "echo v2 > zig-out/bin/app", [], ["zig-out/bin"]).result;
    expect(second.code).toBe(0);
    expect(readFileSync(join(repo, "zig-out", "bin", "app"), "utf8")).toBe("v2\n");
    expect(second.stderr).toBe(ranLine(1));
  }, TIMEOUT * 4);

  test("--vcpus goes into the create body, and the sandbox is created with a size (V3)", async () => {
    const repo = makeRepo("vcpus-create");
    const before = runner.api.log.length;
    const result = await spawnRemote(repo, "true", [], [], ["--vcpus", "2"]).result;
    expect(result.code).toBe(0);
    const create = runner.api.log.slice(before).find((entry) => entry.route === "createSandbox");
    expect((create?.body as { resources?: unknown } | undefined)?.resources).toEqual({ vcpus: 2 });
  }, TIMEOUT * 2);

  test("AC-36: vcpus 8 goes into the create body, and sandbox.json holds 8 (V3)", async () => {
    const repo = makeRepo("vcpus-8");
    const before = runner.api.log.length;
    const result = await spawnRemote(repo, "true", [], [], ["--vcpus", "8"]).result;
    expect(result.code).toBe(0);
    const create = runner.api.log.slice(before).find((entry) => entry.route === "createSandbox");
    expect((create?.body as { resources?: unknown } | undefined)?.resources).toEqual({ vcpus: 8 });
    expect(JSON.parse(readFileSync(join(stateOf(repo), "sandbox.json"), "utf8")).vcpus).toBe(8);
  }, TIMEOUT * 2);

  test("AC-36: an isolated run's create body carries vcpus 8 (V3)", async () => {
    const repo = makeRepo("vcpus-isolated");
    const before = runner.api.log.length;
    const result = await spawnRemote(repo, "touch new.txt", [], [], ["--vcpus", "8", "--profile", "media", "--network", "deny-all"], "isolated").result;
    expect(result.code).toBe(0);
    const create = runner.api.log.slice(before).find((entry) => entry.route === "createSandbox");
    expect((create?.body as { resources?: unknown } | undefined)?.resources).toEqual({ vcpus: 8 });
  }, TIMEOUT * 4);

  test("a pending record that cannot be written prints N25 and keeps the exit code (V9)", async () => {
    const repo = makeRepo("pending-blocked");
    expect((await runRemote(repo, "true")).code).toBe(0);
    writeFileSync(join(stateOf(repo), "pending"), "not a folder");
    const before = runner.api.log.length;
    const stopping = spawnRemote(repo, "sleep 30");
    await waitFor(() => execsSince(before) >= 1);
    stopping.child.kill("SIGTERM");
    const stopped = await stopping.result;
    expect(stopped.code).toBe(143);
    expect(stopped.stderr).toContain("fx: could not record the files this run left in the sandbox: ");
    expect(stopped.stderr).toContain("; the next run may not bring them back\n");
  }, TIMEOUT * 4);

  test("a damaged sync record is reset with N26, and the sandbox gets a new generation (V5)", async () => {
    const repo = makeRepo("record-reset");
    writeFileSync(join(repo, "a.txt"), "one\n");
    expect((await runRemote(repo, "true")).code).toBe(0);
    const marker = join(runner.api.remotePath(repo), ".git", "fx-generation");
    const generation = readFileSync(marker, "utf8");
    writeFileSync(join(stateOf(repo), "manifest.json"), "{not json");
    const result = await runRemote(repo, "cat a.txt > seen.txt");
    expect(result.code).toBe(0);
    expect(result.stderr).toBe(
      `fx: the sync record for this repository could not be read and was reset; all files are sent again\n${ranLine(1)}`,
    );
    expect(readFileSync(marker, "utf8")).not.toBe(generation);
    expect(readFileSync(join(repo, "seen.txt"), "utf8")).toBe("one\n");
  }, TIMEOUT * 4);

  // The names a bring-back command streamed back: its base64 stdout, decoded as a tar.gz (V9).
  async function streamedBackNames(runner: RemoteSetupFixture, entries: Array<Record<string, unknown>>): Promise<string[]> {
    const names: string[] = [];
    for (const entry of entries) {
      if (entry.route !== "cmd" || entry.kind !== "bring_back" || typeof entry.commandId !== "string") continue;
      const session = String(entry.path).replace(/\/cmd$/, "");
      const response = await fetch(`${runner.api.url}${session}/cmd/${entry.commandId}/logs?teamId=${fakeTeam.id}`, {
        headers: { authorization: `Bearer ${fakeApiToken}` },
      });
      const lines = (await response.text())
        .split("\n")
        .filter((line) => line.length > 0)
        .map((line) => JSON.parse(line) as { stream?: string; data?: string });
      const base64 = lines.filter((line) => line.stream === "stdout").map((line) => line.data ?? "").join("");
      names.push(...tarEntries(Buffer.from(base64, "base64")).map((item) => item.name.replace(/^\.\//, "")));
    }
    return names;
  }

  test("a bring-back after a stopped run skips the files the push sent: none streams, writes, or counts, and their mtimes stay (V9)", async () => {
    const repo = makeRepo("identical-after-stop");
    const names = ["a1.txt", "a2.txt", "a3.txt"];
    for (const name of names) writeFileSync(join(repo, name), "v1\n");
    expect((await runRemote(repo, "true")).code).toBe(0);
    const before = runner.api.log.length;
    const stopping = spawnRemote(repo, "sleep 30");
    await waitFor(() => execsSince(before) >= 1);
    stopping.child.kill("SIGTERM");
    expect((await stopping.result).code).toBe(143);
    for (const name of names) writeFileSync(join(repo, name), "v2, changed\n");
    const mtimes = () => names.map((name) => statSync(join(repo, name)).mtimeMs);
    const mtimesBefore = mtimes();
    const runFrom = runner.api.log.length;
    const result = await runRemote(repo, "true");
    expect(result.code).toBe(0);
    const streamed = await streamedBackNames(runner, runner.api.log.slice(runFrom) as Array<Record<string, unknown>>);
    expect(streamed).toEqual([]);
    expect(result.stderr).toBe(ranLine(0));
    expect(mtimes()).toEqual(mtimesBefore);
    for (const name of names) expect(readFileSync(join(repo, name), "utf8")).toBe("v2, changed\n");
  }, TIMEOUT * 4);

  // The host key the runner derives for the test user on this machine (I1).
  const hostPrefix = () => `fx-iso-${createHash("sha256").update(`usr_fake\n${hostname()}`).digest("hex").slice(0, 8)}-`;

  test("AC-15: an isolated run creates a non-persistent deny-all sandbox, sends no env, deletes it, and keeps new.txt in runs (I2 to I4)", async () => {
    const repo = makeRepo("isolated-basic");
    const before = runner.api.log.length;
    const result = await spawnRemote(repo, "touch new.txt", [], [], ["--profile", "media", "--network", "deny-all"], "isolated").result;
    expect(result.code).toBe(0);
    const later = runner.api.log.slice(before);
    const create = later.find((entry) => entry.route === "createSandbox")?.body as { name: string; persistent: boolean; timeout: number; networkPolicy: unknown } | undefined;
    expect(create?.persistent).toBe(false);
    expect(create?.timeout).toBe(2_700_000);
    expect(create?.networkPolicy).toEqual({ mode: "deny-all" });
    expect(create?.name).toMatch(/^fx-iso-[0-9a-f]{8}-[0-9a-f]{12}$/);
    const exec = later.find((entry) => entry.route === "cmd" && entry.kind === "exec")?.body as { env?: unknown } | undefined;
    expect(exec?.env).toEqual({});
    expect(later.some((entry) => entry.route === "deleteSandbox" && entry.path === `/v2/sandboxes/${create?.name}`)).toBe(true);
    expect(existsSync(join(repo, "new.txt"))).toBe(false);
    const [runId] = readdirSync(join(stateOf(repo), "runs"));
    expect(existsSync(join(stateOf(repo), "runs", runId!, "new.txt"))).toBe(true);
    expectIsolatedRan(result.stderr, 1);
  }, TIMEOUT * 2);

  test("AC-16: a core.fsmonitor in the repository's config never runs, in a remote run or an isolated one (V9, RULES S2)", async () => {
    const repo = makeRepo("fsmonitor");
    git(repo, ["init", "-q"]);
    const marker = join(runRoot, "fsmonitor-marker");
    const script = join(runRoot, "fsmonitor.sh");
    writeFileSync(script, `#!/bin/sh\necho ran > ${marker}\nexit 1\n`);
    chmodSync(script, 0o755);
    git(repo, ["config", "core.fsmonitor", script]);
    const command = "git status >/dev/null 2>&1; true";
    expect((await runRemote(repo, command)).code).toBe(0);
    expect(readFileSync(join(runner.api.remotePath(repo), ".git", "config"), "utf8")).not.toContain("fsmonitor");
    expect((await spawnRemote(repo, command, [], [], ["--profile", "media"], "isolated").result).code).toBe(0);
    expect(existsSync(marker)).toBe(false);
  }, TIMEOUT * 4);

  test("AC-31: the sweep deletes only this host's sandbox older than an hour, and a failed list lets the run go on (I1)", async () => {
    const hour = 60 * 60 * 1000;
    const prefix = hostPrefix();
    const here = { teamId: fakeTeam.id, projectId: fakeTeam.projects[0]!.id };
    runner.api.seedSandbox({ name: `${prefix}old`, createdAt: Date.now() - 2 * hour, status: "stopped", ...here });
    runner.api.seedSandbox({ name: `${prefix}live`, createdAt: Date.now() - 2 * hour, status: "running", ...here });
    runner.api.seedSandbox({ name: `${prefix}new`, createdAt: Date.now() - 10 * 60 * 1000, status: "stopped", ...here });
    runner.api.seedSandbox({ name: "fx-iso-other-x", createdAt: Date.now() - 2 * hour, status: "stopped", ...here });
    const before = runner.api.log.length;
    const first = await spawnRemote(makeRepo("sweep-first"), "true", [], [], ["--profile", "media"], "isolated").result;
    expect(first.code).toBe(0);
    const later = runner.api.log.slice(before);
    const list = later.find((entry) => entry.route === "listSandboxes");
    expect(list?.query).toMatchObject({ sortBy: "name", namePrefix: prefix });
    const deleted = later.filter((entry) => entry.route === "deleteSandbox").map((entry) => entry.path);
    expect(deleted).toContain(`/v2/sandboxes/${prefix}old`);
    expect(deleted.some((path) => path.includes(`${prefix}new`) || path.includes(`${prefix}live`) || path.includes("fx-iso-other-x"))).toBe(false);

    runner.api.faults.listFails = true;
    const secondFrom = runner.api.log.length;
    const second = await spawnRemote(makeRepo("sweep-second"), "true", [], [], ["--profile", "media"], "isolated").result;
    expect(second.code).toBe(0);
    expectIsolatedRan(second.stderr, 0);
    expect(runner.api.log.slice(secondFrom).some((entry) => entry.route === "createSandbox")).toBe(true);
  }, TIMEOUT * 4);

  test("the sweep reads past the first page with cursor= and deletes a leftover on page 2 (I1)", async () => {
    const hour = 60 * 60 * 1000;
    const prefix = hostPrefix();
    const here = { teamId: fakeTeam.id, projectId: fakeTeam.projects[0]!.id };
    // The fake's page holds 20, so these sandboxes fill page 1 and the last leftover sorts onto page 2.
    // The leftover on page 1 is deleted before page 2 is read, which must not move page 2's entries.
    for (let index = 0; index < 20; index++) {
      const status = index === 3 ? "stopped" : "running";
      runner.api.seedSandbox({ name: `${prefix}page1-${String(index).padStart(2, "0")}`, createdAt: Date.now() - 2 * hour, status, ...here });
    }
    runner.api.seedSandbox({ name: `${prefix}page2-old`, createdAt: Date.now() - 2 * hour, status: "stopped", ...here });
    const before = runner.api.log.length;
    const result = await spawnRemote(makeRepo("sweep-pages"), "true", [], [], ["--profile", "media"], "isolated").result;
    expect(result.code).toBe(0);
    const later = runner.api.log.slice(before);
    const cursors = later.filter((entry) => entry.route === "listSandboxes").map((entry) => entry.query.cursor);
    expect(cursors.length).toBeGreaterThanOrEqual(2);
    expect(cursors[0]).toBeUndefined();
    expect(cursors.slice(1).every((cursor) => typeof cursor === "string" && cursor.length > 0)).toBe(true);
    expect(new Set(cursors).size).toBe(cursors.length);
    const deleted = later.filter((entry) => entry.route === "deleteSandbox").map((entry) => entry.path);
    expect(deleted).toContain(`/v2/sandboxes/${prefix}page1-03`);
    expect(deleted).toContain(`/v2/sandboxes/${prefix}page2-old`);
  }, TIMEOUT * 2);

  test("a stop during an isolated run still deletes its sandbox (I4)", async () => {
    const repo = makeRepo("isolated-stop");
    const before = runner.api.log.length;
    const run = spawnRemote(repo, "sleep 30", [], [], ["--profile", "media"], "isolated");
    await waitFor(() => runner.api.log.slice(before).some((entry) => entry.route === "cmd" && entry.kind === "exec" && JSON.stringify(entry.body).includes("fx-stamp-")));
    run.child.kill("SIGTERM");
    expect((await run.result).code).toBe(143);
    const later = runner.api.log.slice(before);
    const name = (later.find((entry) => entry.route === "createSandbox")?.body as { name: string } | undefined)?.name;
    expect(name).toBeDefined();
    expect(later.some((entry) => entry.route === "deleteSandbox" && entry.path === `/v2/sandboxes/${name}`)).toBe(true);
  }, TIMEOUT * 2);

  test("a non-zero exit in an isolated run still brings its files back (I3)", async () => {
    const repo = makeRepo("isolated-failing");
    const result = await spawnRemote(repo, "echo failed > report.txt; exit 3", [], [], ["--profile", "media"], "isolated").result;
    expect(result.code).toBe(3);
    const [runId] = readdirSync(join(stateOf(repo), "runs"));
    expect(readFileSync(join(stateOf(repo), "runs", runId!, "report.txt"), "utf8")).toBe("failed\n");
    expectIsolatedRan(result.stderr, 1);
  }, TIMEOUT * 2);

  test("N18: a size the sandbox reports differently from the request is noted once (V3)", async () => {
    const repo = makeRepo("size-note");
    expect((await runRemote(repo, "true")).code).toBe(0);
    runner.api.faults.reportedVcpus = 2;
    try {
      const result = await spawnRemote(repo, "true", [], [], ["--vcpus", "4"]).result;
      expect(result.code).toBe(0);
      expect(result.stderr).toBe(`fx: vcpus 4 applies from the next session of this repository's sandbox; it now has 2\n${ranLine(0)}`);
    } finally {
      runner.api.faults.reportedVcpus = undefined;
    }
  }, TIMEOUT * 2);

  test("AC-36: a kept sandbox at 8 is patched to 4 once, with N18 while it still reports 8, and the run after sends no PATCH (V3)", async () => {
    const repo = makeRepo("size-patch");
    const createFrom = runner.api.log.length;
    expect((await spawnRemote(repo, "true", [], [], ["--vcpus", "8"]).result).code).toBe(0);
    const create = runner.api.log.slice(createFrom).find((entry) => entry.route === "createSandbox");
    expect((create?.body as { resources?: unknown } | undefined)?.resources).toEqual({ vcpus: 8 });

    runner.api.faults.reportedVcpus = 8;
    const patchFrom = runner.api.log.length;
    try {
      const patched = await spawnRemote(repo, "true", [], [], ["--vcpus", "4"]).result;
      expect(patched.code).toBe(0);
      expect(patched.stderr).toBe(`fx: vcpus 4 applies from the next session of this repository's sandbox; it now has 8\n${ranLine(0)}`);
    } finally {
      runner.api.faults.reportedVcpus = undefined;
    }
    const patches = runner.api.log.slice(patchFrom).filter((entry) => entry.route === "updateSandbox");
    expect(patches).toHaveLength(1);
    expect((patches[0]!.body as { resources?: { vcpus?: number } }).resources?.vcpus).toBe(4);

    const nextFrom = runner.api.log.length;
    const next = await spawnRemote(repo, "true", [], [], ["--vcpus", "4"]).result;
    expect(next.code).toBe(0);
    expect(runner.api.log.slice(nextFrom).some((entry) => entry.route === "updateSandbox")).toBe(false);
  }, TIMEOUT * 3);

  test("an isolated run whose new sandbox has under 30 minutes left extends it before the command runs (I2, V12)", async () => {
    runner.api.faults.nextSessionMs = 10 * 60 * 1000;
    const before = runner.api.log.length;
    const result = await spawnRemote(makeRepo("isolated-extend"), "true", [], [], ["--profile", "media"], "isolated").result;
    expect(result.code).toBe(0);
    const later = runner.api.log.slice(before);
    const extendAt = later.findIndex((entry) => entry.route === "extendTimeout");
    const execAt = later.findIndex((entry) => entry.route === "cmd" && entry.kind === "exec" && JSON.stringify(entry.body).includes("fx-stamp-"));
    expect(execAt).toBeGreaterThanOrEqual(0);
    expect(extendAt).toBeGreaterThanOrEqual(0);
    expect(extendAt).toBeLessThan(execAt);
  }, TIMEOUT * 2);

  test("a command that writes 3,000 files brings back 2,000 and defers 1,000, which the next run brings back (V9)", async () => {
    const repo = makeRepo("defer-cap");
    try {
      const first = await runRemote(repo, "for i in $(seq 1 3000); do echo $i > f$i.txt; done");
      expect(first.code).toBe(0);
      expect(first.stderr).toBe(`fx: 1000 files not brought back: past this run's limit of 2,000 files or 64 MiB; the next run brings them back\n${ranLine(2000)}`);
      expect(readdirSync(repo).filter((name) => name.endsWith(".txt"))).toHaveLength(2000);
      const manifest = JSON.parse(readFileSync(join(stateOf(repo), "manifest.json"), "utf8")) as { pending_back: string[] };
      expect(manifest.pending_back).toHaveLength(1000);
      const second = await runRemote(repo, "true");
      expect(second.code).toBe(0);
      expect(readdirSync(repo).filter((name) => name.endsWith(".txt"))).toHaveLength(3000);
      expect(second.stderr).toBe(ranLine(1000));
    } finally {
      discardRepo(repo);
    }
  }, TIMEOUT * 6);

  test("a pending run with a big push still brings this run's own output back (V9)", async () => {
    const repo = makeRepo("pending-big-push");
    try {
      expect((await runRemote(repo, "true")).code).toBe(0);
      const stopping = spawnRemote(repo, "echo made > made.txt; sleep 30");
      // The shell's > creates the file before echo writes in it, so the stop
      // waits for the text, not only for the file.
      await waitForFileState(join(runner.api.remotePath(repo), "made.txt"), (state) => state === "made\n", {
        timeoutMs: TIMEOUT,
        describe: "the stopped run's line made",
      });
      stopping.child.kill("SIGTERM");
      expect((await stopping.result).code).toBe(143);
      for (let index = 0; index < 2100; index++) writeFileSync(join(repo, `pushed-${index}.txt`), `${index}\n`);
      const result = await runRemote(repo, "echo own > own.txt");
      expect(result.code).toBe(0);
      expect(readFileSync(join(repo, "own.txt"), "utf8")).toBe("own\n");
      expect(readFileSync(join(repo, "made.txt"), "utf8")).toBe("made\n");
      expect(result.stderr).toBe(ranLine(2));
    } finally {
      discardRepo(repo);
    }
  }, TIMEOUT * 6);

  test("a command that exits 125 itself still brings its files back (L6)", async () => {
    const repo = makeRepo("own-125");
    const result = await runRemote(repo, "echo kept > kept.txt; exit 125");
    expect(result.code).toBe(125);
    expect(readFileSync(join(repo, "kept.txt"), "utf8")).toBe("kept\n");
    expect(result.stderr).toBe(ranLine(1));
  }, TIMEOUT * 2);

  test("a session that ends on the push is resumed once, and the run goes on with its file back (V3)", async () => {
    const repo = makeRepo("resume-410");
    expect((await runRemote(repo, "true")).code).toBe(0);
    writeFileSync(join(repo, "changed.txt"), "changed\n");
    runner.api.faults.goneOnce = true;
    const before = runner.api.log.length;
    const result = await runRemote(repo, "echo resumed > resumed.txt");
    expect(result.code).toBe(0);
    expect(readFileSync(join(repo, "resumed.txt"), "utf8")).toBe("resumed\n");
    expect(result.stderr).toBe(ranLine(1));
    const later = runner.api.log.slice(before);
    expect(later.some((entry) => entry.notes.some((note) => note.startsWith("resumed as")))).toBe(true);
    expect(later.filter((entry) => entry.route === "createSandbox")).toHaveLength(0);
  }, TIMEOUT * 2);

  test("a resume that answers 404 creates the sandbox once, and the run goes on with its file back (V3)", async () => {
    const repo = makeRepo("recreate-410");
    expect((await runRemote(repo, "true")).code).toBe(0);
    writeFileSync(join(repo, "changed.txt"), "changed\n");
    runner.api.faults.goneOnce = true;
    runner.api.faults.sandboxGone = true;
    const before = runner.api.log.length;
    const result = await runRemote(repo, "echo recreated > recreated.txt");
    expect(result.code).toBe(0);
    expect(readFileSync(join(repo, "recreated.txt"), "utf8")).toBe("recreated\n");
    expect(result.stderr).toBe(ranLine(1));
    expect(runner.api.log.slice(before).filter((entry) => entry.route === "createSandbox")).toHaveLength(1);
  }, TIMEOUT * 3);

  test("an extend answered 410 before exec recovers the session once, and the run goes on with its file back (V3, V12)", async () => {
    runner.api.faults.nextSessionMs = 10 * 60 * 1000;
    const repo = makeRepo("extend-410");
    expect((await runRemote(repo, "true")).code).toBe(0);
    runner.api.faults.goneOnce = true;
    const before = runner.api.log.length;
    const result = await runRemote(repo, "echo extended > extended.txt");
    expect(result.code).toBe(0);
    expect(readFileSync(join(repo, "extended.txt"), "utf8")).toBe("extended\n");
    expect(result.stderr).toBe(ranLine(1));
    const later = runner.api.log.slice(before);
    expect(later.filter((entry) => entry.route === "extendTimeout")).toHaveLength(2);
    expect(later.some((entry) => entry.notes.some((note) => note.startsWith("resumed as")))).toBe(true);
    expect(later.filter((entry) => entry.route === "createSandbox")).toHaveLength(0);
  }, TIMEOUT * 2);

  test("an extend before exec gets no resume once the push has used the run's one: the run is refused with N1, and the start request is not sent (V3, V12)", async () => {
    runner.api.faults.nextSessionMs = 10 * 60 * 1000;
    const repo = makeRepo("extend-after-resume");
    expect((await runRemote(repo, "true")).code).toBe(0);
    writeFileSync(join(repo, "changed.txt"), "changed\n");
    runner.api.faults.nextSessionMs = 10 * 60 * 1000;
    runner.api.faults.goneWrites = 1;
    runner.api.faults.goneExtends = 1;
    const before = runner.api.log.length;
    const result = await runRemote(repo, "echo ran > ran.txt");
    expect(result.code).toBe(125);
    expect(result.stderr).toContain("fx: did not run: the Vercel sandbox could not start: 410 the session ended before the command started; run it again\n");
    const later = runner.api.log.slice(before);
    expect(later.filter((entry) => entry.notes.some((note) => note.startsWith("resumed as")))).toHaveLength(1);
    expect(later.filter((entry) => entry.route === "extendTimeout")).toHaveLength(1);
    // The marker read is also a `cmd` request, so the start request is found by its command text.
    expect(later.some((entry) => JSON.stringify(entry.body ?? "").includes("ran.txt"))).toBe(false);
    expect(existsSync(join(repo, "ran.txt"))).toBe(false);
  }, TIMEOUT * 2);

  test("a second 410 on the same push, after one recovery, is refused with N2, and the write is not sent a third time (V3)", async () => {
    const repo = makeRepo("second-410");
    expect((await runRemote(repo, "true")).code).toBe(0);
    writeFileSync(join(repo, "changed.txt"), "changed\n");
    runner.api.faults.goneWrites = 2;
    const before = runner.api.log.length;
    const result = await runRemote(repo, "echo never > never.txt");
    expect(result.code).toBe(125);
    expect(result.stderr).toBe("fx: did not run: sending files failed: the sandbox session ended\n");
    expect(existsSync(join(repo, "never.txt"))).toBe(false);
    const later = runner.api.log.slice(before);
    expect(later.filter((entry) => entry.route === "write")).toHaveLength(2);
    expect(later.filter((entry) => entry.route === "getSandbox")).toHaveLength(1);
  }, TIMEOUT * 2);

  test("an exec answered 410 before its command line resumes once, sends the command again, and the command runs (V3, V6)", async () => {
    const repo = makeRepo("exec-410");
    expect((await runRemote(repo, "true")).code).toBe(0);
    await stopSandboxSession(repo);
    const before = runner.api.log.length;
    const result = await runRemote(repo, "echo ran > ran.txt");
    expect(result.code).toBe(0);
    expect(readFileSync(join(repo, "ran.txt"), "utf8")).toBe("ran\n");
    expect(result.stderr).toBe(ranLine(1));
    const later = runner.api.log.slice(before);
    expect(commandStatuses(later, "ran.txt")).toEqual([410, 200]);
    expect(later.filter((entry) => entry.route === "getSandbox")).toHaveLength(1);
    expect(later.some((entry) => entry.route === "createSandbox")).toBe(false);
  }, TIMEOUT * 2);

  test("a second 410 on the resent exec is refused with N1, and the next run resumes before its first call and succeeds (V3, V6)", async () => {
    const repo = makeRepo("exec-410-twice");
    expect((await runRemote(repo, "true")).code).toBe(0);
    await stopSandboxSession(repo);
    runner.api.faults.goneCommand = "never.txt";
    runner.api.faults.goneCommandTimes = 2;
    const before = runner.api.log.length;
    const result = await runRemote(repo, "echo never > never.txt");
    expect(result.code).toBe(125);
    expect(result.stderr).toBe("fx: did not run: the Vercel sandbox could not start: 410 the session ended before the command started; run it again\n");
    expect(existsSync(join(repo, "never.txt"))).toBe(false);
    const refused = runner.api.log.slice(before);
    expect(commandStatuses(refused, "never.txt")).toEqual([410, 410]);
    expect(refused.filter((entry) => entry.route === "getSandbox")).toHaveLength(1);

    const next = runner.api.log.length;
    const later = await runRemote(repo, "echo next > next.txt");
    expect(later.code).toBe(0);
    expect(readFileSync(join(repo, "next.txt"), "utf8")).toBe("next\n");
    const calls = runner.api.log.slice(next);
    const resumeAt = calls.findIndex((entry) => entry.route === "getSandbox");
    const firstCommandAt = calls.findIndex((entry) => entry.route === "cmd");
    expect(resumeAt).toBeGreaterThanOrEqual(0);
    expect(resumeAt).toBeLessThan(firstCommandAt);
    expect(calls.some((entry) => entry.route === "createSandbox")).toBe(false);
  }, TIMEOUT * 3);

  test("AC-8: a sandbox that cannot be created refuses with N1 with status 500, and the command never runs on this machine", async () => {
    const repo = makeRepo("create-500");
    runner.api.faults.createStatus = 500;
    const result = await runRemote(repo, "touch local-marker");
    expect(result.code).toBe(125);
    expect(result.stderr).toContain("fx: did not run: the Vercel sandbox could not start: 500 ");
    expect(existsSync(join(repo, "local-marker"))).toBe(false);
  }, TIMEOUT * 2);

  test("V13: a create answered 403 is refused with N11 naming the login, and the command never runs here", async () => {
    const repo = makeRepo("create-403");
    runner.api.faults.createStatus = 403;
    const result = await runRemote(repo, "touch local-marker");
    expect(result.code).toBe(125);
    expect(result.stderr).toBe("fx: did not run: Vercel rejected the login (403). Run `vercel whoami` or `vercel login`.\n");
    expect(existsSync(join(repo, "local-marker"))).toBe(false);
  }, TIMEOUT * 2);

  test("V13: an exec answered 403 before its command line is refused with N11, sent once, and the command never runs here", async () => {
    const repo = makeRepo("exec-403");
    expect((await runRemote(repo, "true")).code).toBe(0);
    const before = runner.api.log.length;
    runner.api.faults.commandStatus = { contains: "touch local-marker", status: 403 };
    const result = await runRemote(repo, "touch local-marker");
    expect(result.code).toBe(125);
    expect(result.stderr).toBe("fx: did not run: Vercel rejected the login (403). Run `vercel whoami` or `vercel login`.\n");
    expect(existsSync(join(repo, "local-marker"))).toBe(false);
    expect(commandStatuses(runner.api.log.slice(before), "touch local-marker")).toEqual([403]);
  }, TIMEOUT * 2);

  test("a create answer fx cannot read is refused with N1 naming the create step, and the command never runs here (V3)", async () => {
    const repo = makeRepo("create-malformed");
    runner.api.faults.createBody = "not json";
    const result = await runRemote(repo, "touch local-marker");
    expect(result.code).toBe(125);
    expect(result.stderr).toContain("fx: did not run: the Vercel sandbox could not start: 200 create: the answer is malformed: the body is not JSON");
    expect(existsSync(join(repo, "local-marker"))).toBe(false);
  }, TIMEOUT * 2);

  test("a create answer that lacks the session start names the field in N1 (V3)", async () => {
    const repo = makeRepo("create-no-start");
    runner.api.faults.createBody = '{"sandbox":{"name":"fx-x","vcpus":2},"session":{"id":"sbx_x","timeout":2700000}}';
    const result = await runRemote(repo, "touch local-marker");
    expect(result.code).toBe(125);
    expect(result.stderr).toContain(
      "fx: did not run: the Vercel sandbox could not start: 200 create: the answer is malformed: session.startedAt is missing",
    );
    expect(existsSync(join(repo, "local-marker"))).toBe(false);
  }, TIMEOUT * 2);

  test("a session that ends on the marker write resumes once, and the run succeeds (V3, V4)", async () => {
    const repo = makeRepo("marker-410");
    runner.api.faults.goneCommand = "fx-generation";
    const before = runner.api.log.length;
    const result = await runRemote(repo, "echo marked");
    expect(result.code).toBe(0);
    expect(result.stdout).toBe("marked\n");
    expect(result.stderr).toBe(ranLine(0));
    expect(runner.api.log.slice(before).filter((entry) => entry.route === "getSandbox" && entry.query.resume === "true")).toHaveLength(1);
  }, TIMEOUT * 2);

  test("N28: a session that ends on the push is recovered, a sandbox that is gone is created again, and the pending runs are named and not brought back (V3, V4)", async () => {
    const repo = makeRepo("replaced-pending");
    expect((await runRemote(repo, "true")).code).toBe(0);
    const stopping = spawnRemote(repo, "echo made > made.txt; sleep 30");
    await waitFor(() => existsSync(join(runner.api.remotePath(repo), "made.txt")));
    stopping.child.kill("SIGTERM");
    expect((await stopping.result).code).toBe(143);
    writeFileSync(join(repo, "changed.txt"), "changed\n");
    runner.api.faults.goneOnce = true;
    runner.api.faults.sandboxGone = true;
    const result = await runRemote(repo, "true");
    expect(result.code).toBe(0);
    expect(result.stderr).toBe(`fx: files from 1 earlier stopped run were not brought back, because the sandbox was replaced or its record was reset\n${ranLine(0)}`);
    expect(existsSync(join(repo, "made.txt"))).toBe(false);
    expect(existsSync(join(stateOf(repo), "pending"))).toBe(false);
  }, TIMEOUT * 4);

  test("10,000 pending names of about 300 bytes travel as data, and the next run brings back 2,000 of them (V9)", async () => {
    const repo = makeRepo("pending-names");
    try {
      const folder = "n".repeat(140);
      const first = await runRemote(repo, `mkdir -p "big/${folder}/${folder}" && for i in $(seq 1 12000); do : > "big/${folder}/${folder}/f$i"; done`);
      expect(first.code).toBe(0);
      expect(first.stderr).toBe(`fx: 10000 files not brought back: past this run's limit of 2,000 files or 64 MiB; the next run brings them back\n${ranLine(2000)}`);
      const manifest = JSON.parse(readFileSync(join(stateOf(repo), "manifest.json"), "utf8")) as { pending_back: string[] };
      expect(manifest.pending_back).toHaveLength(10_000);
      expect(manifest.pending_back[0]!.length).toBeGreaterThan(280);
      const second = await runRemote(repo, "true");
      expect(second.code).toBe(0);
      expect(readdirSync(join(repo, "big", folder, folder))).toHaveLength(4000);
      expect(second.stderr).toBe(`fx: 8000 files not brought back: past this run's limit of 2,000 files or 64 MiB; the next run brings them back\n${ranLine(2000)}`);
    } finally {
      // The 16,000 files of this test are removed inside the test, under its own timeout. Left to the
      // describe's afterAll, their removal took 5.7 s on CI, past Bun's 5 s hook timeout.
      discardRepo(repo);
    }
  }, TIMEOUT * 8);

  test("a pending name whose folder became a link in the sandbox brings back nothing from outside the repository (V9)", async () => {
    const repo = makeRepo("pending-link");
    const linkTarget = join(runRoot, "pending-link-target");
    const quotedTarget = shellQuote(linkTarget);
    try {
      expect((await runRemote(repo, "mkdir -p d && for i in $(seq 1 2100); do : > d/f$i; done")).code).toBe(0);
      const manifest = JSON.parse(readFileSync(join(stateOf(repo), "manifest.json"), "utf8")) as { pending_back: string[] };
      expect(manifest.pending_back.length).toBeGreaterThan(0);
      const second = await runRemote(
        repo,
        `rm -rf d && mkdir -p ${quotedTarget} && for i in $(seq 1 2100); do echo leak > ${quotedTarget}/f$i; done && ln -s ${quotedTarget} d`,
      );
      expect(second.code).toBe(0);
      // The link `d` is itself a walked entry that is not a regular file, so it counts once more.
      expect(second.stderr).toContain(`fx: ${manifest.pending_back.length + 1} files not brought back: not regular files`);
      const after = JSON.parse(readFileSync(join(stateOf(repo), "manifest.json"), "utf8")) as { pending_back: string[] };
      expect(after.pending_back.filter((name) => manifest.pending_back.includes(name))).toEqual([]);
      for (const name of manifest.pending_back) {
        const path = join(repo, name);
        expect(existsSync(path) && readFileSync(path, "utf8") === "leak\n").toBe(false);
      }
    } finally {
      discardRepo(repo);
      rmSync(linkTarget, { recursive: true, force: true });
    }
  }, TIMEOUT * 4);

  test("N27: an unknown profile argument is refused before anything is created (I2)", async () => {
    const repo = makeRepo("unknown-argument");
    const before = runner.api.log.length;
    const result = await spawnRemote(repo, "true", [], [], ["--profile", "media", "--bogus"], "isolated").result;
    expect(result.code).toBe(125);
    expect(result.stderr).toBe("fx: did not run: profile media has an unknown argument --bogus\n");
    expect(runner.api.log.slice(before).some((entry) => entry.route === "createSandbox")).toBe(false);
  }, TIMEOUT);

  // --- The stop signals a terminal sends, and the ones the runner's parent ignored (V10) ---

  // Resolves once the command's `ready` line reaches the runner's stdout, so the runner knows the command's id.
  const readyLine = (child: ChildProcess) =>
    new Promise<void>((ready) => child.stdout?.on("data", (chunk) => {
      if (String(chunk).includes("ready")) ready();
    }));

  // The signal of each kill request in `entries`, and what the fake left the exec's command as.
  const stopSteps = (entries: FakeVercelLogEntry[]) => {
    const exec = entries.find((entry) => entry.route === "cmd" && entry.kind === "exec");
    return {
      kills: entries.filter((entry) => entry.route === "kill").map((entry) => (entry.body as { signal?: number } | undefined)?.signal),
      command: runner.api.commands().find((view) => view.id === exec?.commandId)?.status,
    };
  };

  test("a SIGHUP stops a running command as SIGTERM does: exit 129, N5, and the command is killed (V10)", async () => {
    const before = runner.api.log.length;
    const run = spawnRemote(makeRepo("stop-sighup"), "echo ready; exec sleep 30");
    await readyLine(run.child);
    run.child.kill("SIGHUP");
    const result = await run.result;
    expect(stopSteps(runner.api.log.slice(before))).toEqual({ kills: [15], command: "killed" });
    expect(result.code).toBe(129);
    expect(result.stdout).toBe("ready\n");
    expect(result.stderr).toBe("fx: stopped; the remote command was killed\n");
  }, TIMEOUT * 2);

  test("a SIGINT that the runner's parent ignored does not stop the run: the command ends on its own with its own exit code (V10)", async () => {
    const repo = makeRepo("ignored-sigint");
    const before = runner.api.log.length;
    // The command waits for a file that the test makes in the sandbox only after the SIGINT.
    const run = spawnRemote(repo, "echo ready; while [ ! -e go ]; do sleep 0.05; done; echo done", [], [], [], "remote", 30_000, ["INT"]);
    await readyLine(run.child);
    run.child.kill("SIGINT");
    writeFileSync(join(runner.api.remotePath(repo), "go"), "");
    const result = await run.result;
    expect(stopSteps(runner.api.log.slice(before))).toEqual({ kills: [], command: "exited" });
    expect(result.code).toBe(0);
    expect(result.stdout).toBe("ready\ndone\n");
    expect(result.stderr).toBe(ranLine(1));
  }, TIMEOUT * 2);

  test("a SIGTERM still stops a run whose parent ignored SIGINT, after a SIGINT: exit 143, N5, and the command is killed (V10)", async () => {
    const before = runner.api.log.length;
    const run = spawnRemote(makeRepo("ignored-sigint-then-sigterm"), "echo ready; exec sleep 30", [], [], [], "remote", 30_000, ["INT"]);
    await readyLine(run.child);
    run.child.kill("SIGINT");
    run.child.kill("SIGTERM");
    const result = await run.result;
    expect(stopSteps(runner.api.log.slice(before))).toEqual({ kills: [15], command: "killed" });
    expect(result.code).toBe(143);
    expect(result.stdout).toBe("ready\n");
    expect(result.stderr).toBe("fx: stopped; the remote command was killed\n");
  }, TIMEOUT * 2);
});

// The host's text for a placed run (spec L6, N7): the runner's `fx:` lines and the exit
// code reach the model unchanged, and the host adds only its own timeout line.
describe("a placed run's result through the host: the runner's lines pass through (L6, N7)", () => {
  test("a runner refusal reaches the model with its exact line and exit 125, and the host adds no notice", async () => {
    // The first call makes the sandbox; the fake then answers the second call's exec with 410 twice, so the
    // one resume does not cover it and the run is refused (V3, V6).
    let fixtureRef: Fixture | undefined;
    const responses: GatewayResponse[] = [
      fakeGatewayToolCall("call-1", "shell", { command: "true", runner: "remote" }),
      (_body: string) => {
        fixtureRef!.setup.api.faults.goneCommand = "never.txt";
        fixtureRef!.setup.api.faults.goneCommandTimes = 2;
        return fakeGatewayToolCall("call-2", "shell", { command: "echo never > never.txt", runner: "remote" });
      },
      fakeGatewayFinalText("done\n"),
    ];
    await withSandboxFixture(responses, async (fixture) => {
      fixtureRef = fixture;
      const texts = await askSandbox(fixture);
      expect(texts).toContain("fx: did not run: the Vercel sandbox could not start: 410 the session ended before the command started; run it again");
      expect(texts).toContain('"exit_code":125');
      expect(texts).not.toContain('"notice"');
      expect(existsSync(join(fixture.workspace, "never.txt"))).toBe(false);
    });
  }, TIMEOUT * 2);

  test("a command whose own output starts with fx: reaches the model as output, with exit 125, and the host adds nothing", async () => {
    await withSandboxFixture(shellCall({ command: 'echo "fx: did not run: fake" >&2; exit 125', runner: "remote" }), async (fixture) => {
      const texts = await askSandbox(fixture);
      expect(texts).toContain("fx: did not run: fake");
      expect(texts).toContain('"exit_code":125');
      expect(texts).not.toContain('"notice"');
    });
  }, TIMEOUT * 2);

  test("a host timeout on a placed run gives N7 once, and the runner's N5 line says the remote command was killed", async () => {
    // The budget covers the push and setup as well as the command, so it is 5 s. The command sleeps for 30 s, far
    // longer, so the timeout fires while it runs. The check below still needs exactly one N7 line.
    await withSandboxFixture(shellCall({ command: "sleep 30", runner: "remote", timeout_ms: 5000 }), async (fixture) => {
      const texts = await askSandbox(fixture);
      expect(texts.split("fx: timed out after 5000 ms").length - 1).toBe(1);
      expect(texts).toContain("fx: stopped; the remote command was killed");
      // AC-24: the timeout reaches the remote command as a graceful kill (signal 15) before the runner exits.
      expect(apiSince(fixture).some((entry) => entry.route === "kill" && (entry.body as { signal?: number } | null)?.signal === 15)).toBe(true);
    });
  }, TIMEOUT * 3);

  // The id of the last session a request names: the session the most recent shell result began.
  const lastSessionId = (body: string): string => {
    const matches = [...body.matchAll(/\\?"session_id\\?"\s*:\s*\\?"([^"\\]+)/g)];
    const last = matches.at(-1);
    if (!last) throw new Error("the request names no session");
    return last[1]!;
  };

  test("a placed background run that times out gives N7 once, in the notice of the call that reports its end", async () => {
    await withSandboxFixture(
      [
        fakeGatewayToolCall("call-1", "shell", { command: "sleep 30", runner: "remote", timeout_ms: 5000, yield_time_ms: 0 }),
        (body: string) =>
          fakeGatewayToolCall("call-2", "shell", { request: { action: "interact", session_id: lastSessionId(body), yield_time_ms: 8000 } }),
        (body: string) =>
          fakeGatewayToolCall("call-3", "shell", { request: { action: "interact", session_id: lastSessionId(body), yield_time_ms: 300 } }),
        fakeGatewayFinalText("done\n"),
      ],
      async (fixture) => {
        // The budget covers the push and setup as well as the command, so it is 5 s. The command sleeps for 30 s.
        const texts = await askSandbox(fixture);
        expect(texts).toContain("TimeoutExpired");
        // The later interact reports the same ended command again, and its notice carries no second line.
        expect(texts.split("fx: timed out after 5000 ms").length - 1).toBe(1);
        expect(texts).toContain("fx: stopped; the remote command was killed");
        expect(apiSince(fixture).some((entry) => entry.route === "kill" && (entry.body as { signal?: number } | null)?.signal === 15)).toBe(true);
      },
    );
  }, TIMEOUT * 3);

  test("a force stop of a placed background run gives N6 once, and a second force stop gives none", async () => {
    await withSandboxFixture(
      [
        fakeGatewayToolCall("call-1", "shell", { command: "sleep 30", runner: "remote", yield_time_ms: 0 }),
        (body: string) =>
          fakeGatewayToolCall("call-2", "shell", { request: { action: "stop", session_id: lastSessionId(body), force: true } }),
        (body: string) =>
          fakeGatewayToolCall("call-3", "shell", { request: { action: "stop", session_id: lastSessionId(body), force: true } }),
        fakeGatewayFinalText("done\n"),
      ],
      async (fixture) => {
        const texts = await askSandbox(fixture);
        expect(texts.split("fx: force stop: the remote command may still run in the sandbox").length - 1).toBe(1);
      },
    );
  }, TIMEOUT * 3);

  test("a local background run gets neither N7 nor N6: its own timeout and force stop print no host line", async () => {
    await withSandboxFixture(
      [
        fakeGatewayToolCall("call-1", "shell", { command: "sleep 30", timeout_ms: 1500, yield_time_ms: 0 }),
        (body: string) =>
          fakeGatewayToolCall("call-2", "shell", { request: { action: "interact", session_id: lastSessionId(body), yield_time_ms: 8000 } }),
        fakeGatewayToolCall("call-3", "shell", { command: "sleep 30", yield_time_ms: 0 }),
        (body: string) =>
          fakeGatewayToolCall("call-4", "shell", { request: { action: "stop", session_id: lastSessionId(body), force: true } }),
        fakeGatewayFinalText("done\n"),
      ],
      async (fixture) => {
        const texts = await askSandbox(fixture);
        expect(texts).toContain("TimeoutExpired");
        expect(texts).not.toContain("fx: timed out after");
        expect(texts).not.toContain("fx: force stop");
        expect(execEvents(fixture)).toHaveLength(0);
      },
    );
  }, TIMEOUT * 3);

  test("a session that ends during the first use resumes once, the first use finishes, and the run succeeds (V3, V4)", async () => {
    // The fake ends the session on the first session call, which is the first use's own `id -un`.
    await withSandboxFixture(shellCall({ command: "echo first-use", runner: "remote" }), async (fixture) => {
      fixture.setup.api.faults.goneOnce = true;
      const texts = await askSandbox(fixture);
      expect(texts).toContain("first-use");
      expect(texts).toContain('"exit_code":0');
      expect(texts).not.toContain("did not run");
      expect(apiSince(fixture).filter((entry) => entry.route === "getSandbox" && entry.query.resume === "true")).toHaveLength(1);
    });
  }, TIMEOUT * 2);
});

// `fx ask` as a person runs it in a terminal: its exit code is printed on a line of its
// own, and the pane stays after fx exits, so the scrollback can be read at the end.
function askInTerminal(): string {
  const script = `${shellQuote(FX_BIN)} ask --permission-mode full-access ${shellQuote("Run it.")}; code=$?; printf '\\n__FX_EXIT_%s__\\n' "$code"; exit "$code"`;
  return `/bin/sh -c ${shellQuote(script)}`;
}

describe("the notice of a shell run reaches the person in the TUI and in plain fx ask (D7)", () => {
  const UNAME_RULE = { command: "uname -s*", runner: "local" };
  const UNAME_LINE = "fx: ran on local because of your rule for uname -s*";

  test.skipIf(!HAS_TMUX)("the TUI draws the reason line under the uname row, once, and nothing runs in the sandbox", async () => {
    await withSandboxFixture(
      shellCall({ command: "uname -s", runner: "remote" }),
      async (fixture) => {
        const session = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: fixture.workspace,
          width: 200,
          env: { ...gatewayEnv(fixture.home, fixture.gateway), ...fixture.setup.env, FX_PERMISSION_MODE: "full-access" },
        });
        sessions.push(session);
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Run it.");
        await session.waitForText(UNAME_LINE, TIMEOUT);
        const lines = (await session.captureFullScrollback()).split("\n");
        const at = lines.findIndex((line) => line.includes(UNAME_LINE));
        expect(at).toBeGreaterThan(0);
        expect(lines.filter((line) => line.includes(UNAME_LINE))).toHaveLength(1);
        expect(lines[at]).toContain(`├ ${UNAME_LINE}`);
        expect(lines[at - 1]).toContain("uname -s");
        expect(execEvents(fixture)).toEqual([]);
      },
      () => ({ rules: [UNAME_RULE] }),
    );
  }, TIMEOUT * 2);

  test("plain fx ask writes the reason line to stderr once, and nothing runs in the sandbox", async () => {
    await withSandboxFixture(
      shellCall({ command: "uname -s", runner: "remote" }),
      async (fixture) => {
        const result = await runFx(["ask", "--permission-mode", "full-access", "Run it."], {
          cwd: fixture.workspace,
          timeoutMs: TIMEOUT,
          env: { ...gatewayEnv(fixture.home, fixture.gateway), ...fixture.setup.env },
        });
        expect(result.code).toBe(0);
        expect(result.stderr.split("\n").filter((line) => line === UNAME_LINE)).toHaveLength(1);
        expect(execEvents(fixture)).toEqual([]);
      },
      () => ({ rules: [UNAME_RULE] }),
    );
  }, TIMEOUT * 2);

  test.skipIf(!HAS_TMUX)("fx ask in a terminal draws the uname reason line under its row once, and nothing runs in the sandbox", async () => {
    await withSandboxFixture(
      shellCall({ command: "uname -s", runner: "remote" }),
      async (fixture) => {
        const session = await TmuxSession.create({
          cmd: askInTerminal(),
          cwd: fixture.workspace,
          width: 200,
          remainOnExit: true,
          env: { ...gatewayEnv(fixture.home, fixture.gateway), ...fixture.setup.env },
        });
        sessions.push(session);
        await session.waitForText("__FX_EXIT_0__", TIMEOUT);
        const lines = (await session.captureFullScrollback()).split("\n");
        const at = lines.findIndex((line) => line.includes(UNAME_LINE));
        expect(at).toBeGreaterThan(0);
        expect(lines.filter((line) => line.includes(UNAME_LINE))).toHaveLength(1);
        expect(lines[at]).toContain(`├ ${UNAME_LINE}`);
        expect(lines[at - 1]).toContain("uname -s");
        expect(execEvents(fixture)).toEqual([]);
      },
      () => ({ rules: [UNAME_RULE] }),
    );
  }, TIMEOUT * 2);
});

describe("shell rows and group headers name non-local runners (D8)", () => {
  test.skipIf(!HAS_TMUX)(
    "the TUI shows Running on remote while a remote command runs, Ran on remote after it ends, and plain Ran for a local command",
    async () => {
      await withSandboxFixture(
        [
          fakeGatewayToolCall("call-1", "shell", { command: "sleep 2; echo done" }),
          fakeGatewayFinalText("Remote done.\n"),
          fakeGatewayToolCall("call-2", "shell", { command: "echo local-ok" }),
          fakeGatewayFinalText("Local done.\n"),
        ],
        async (fixture) => {
          const session = await TmuxSession.create({
            cmd: shellQuote(FX_BIN),
            cwd: fixture.workspace,
            width: 200,
            env: { ...gatewayEnv(fixture.home, fixture.gateway), ...fixture.setup.env, FX_PERMISSION_MODE: "full-access" },
          });
          sessions.push(session);
          await session.waitForComposer(TIMEOUT);
          await session.sendText("Run remote.");
          await session.waitForText("Running on remote", TIMEOUT);
          await session.waitForText("Ran on remote", TIMEOUT);
          await session.waitForText("Remote done.", TIMEOUT);
          await session.waitForComposer(TIMEOUT);

          await session.sendText("Run local.");
          await session.waitForText("Local done.", TIMEOUT);
          const scrollback = await session.captureFullScrollback();
          expect(scrollback).toContain("Ran on remote");
          expect(scrollback).toContain("Ran echo local-ok");
          expect(scrollback).not.toContain("on remote echo local-ok");
        },
        () => ({ rules: [{ command: "sleep 2*", runner: "remote" }] }),
      );
    },
    TIMEOUT * 2,
  );

  test.skipIf(!HAS_TMUX)(
    "a mixed group shows (1 on remote) in its header",
    async () => {
      await withSandboxFixture(
        [
          fakeGatewayToolCall("call-1", "shell", { command: "uname -a" }),
          fakeGatewayToolCall("call-2", "shell", { command: "echo local-ok" }),
          fakeGatewayFinalText("Mixed done.\n"),
        ],
        async (fixture) => {
          const session = await TmuxSession.create({
            cmd: shellQuote(FX_BIN),
            cwd: fixture.workspace,
            width: 200,
            env: { ...gatewayEnv(fixture.home, fixture.gateway), ...fixture.setup.env, FX_PERMISSION_MODE: "full-access" },
          });
          sessions.push(session);
          await session.waitForComposer(TIMEOUT);
          await session.sendText("Run mixed.");
          await session.waitForText("Mixed done.", TIMEOUT);
          const lines = (await session.captureFullScrollback()).split("\n");
          const header = lines.find((line) => line.includes("● Ran ") && line.includes("(1 on remote)"));
          expect(header).toBeDefined();
          expect(header).toContain("✓");
        },
        () => ({ rules: [{ command: "uname*", runner: "remote" }] }),
      );
    },
    TIMEOUT * 2,
  );

  test("plain fx ask progress lines say Running on remote for a remote run", async () => {
    await withSandboxFixture(
      shellCall({ command: "uname -a", runner: "remote" }),
      async (fixture) => {
        const result = await runFx(["ask", "--permission-mode", "full-access", "Run it."], {
          cwd: fixture.workspace,
          timeoutMs: TIMEOUT,
          env: { ...gatewayEnv(fixture.home, fixture.gateway), ...fixture.setup.env },
        });
        expect(result.code).toBe(0);
        expect(result.stderr).toContain("Running on remote uname -a");
      },
    );
  }, TIMEOUT * 2);

  test.skipIf(!HAS_TMUX)(
    "fx ask in a terminal shows Running on remote for the remote row and plain Running for the local row in one run",
    async () => {
      await withSandboxFixture(
        [
          fakeGatewayToolCall("call-1", "shell", { command: "sleep 2; echo done" }),
          // The text before the second call ends the first call's group, so each row is its own group.
          fakeGatewaySerializedToolCall("call-2", "shell", JSON.stringify({ command: "echo local-ok" }), "Remote done.\n"),
          fakeGatewayFinalText("Local done.\n"),
        ],
        async (fixture) => {
          const session = await TmuxSession.create({
            cmd: askInTerminal(),
            cwd: fixture.workspace,
            width: 200,
            remainOnExit: true,
            env: { ...gatewayEnv(fixture.home, fixture.gateway), ...fixture.setup.env },
          });
          sessions.push(session);
          await session.waitForText("__FX_EXIT_0__", TIMEOUT);
          const scrollback = await session.captureFullScrollback();
          expect(scrollback).toContain("Local done.");
          // The row names the command's programs, as the TUI's does.
          expect(scrollback).toContain("● Running on remote sleep, echo");
          expect(scrollback).toContain("● Running echo local-ok");
          expect(scrollback).not.toContain("on remote echo local-ok");
        },
        () => ({ rules: [{ command: "sleep 2*", runner: "remote" }] }),
      );
    },
    TIMEOUT * 2,
  );
});

describe("remote runner ignoreFiles containment", () => {
  type Mode = "remote" | "isolated";
  type Scope = "repo" | "global" | "system";
  type Case = {
    id: string;
    mode?: Mode;
    scope?: Scope;
    ex?: string;
    globalEx?: string;
    repoConfig?: string;
    files?: [string, string][];
    tracked?: string[];
    links?: [string, string][];
    rmInfo?: boolean;
    bare?: boolean;
    initGit?: boolean;
    sub?: string;
  };
  type RunOut = {
    code: number;
    stdout: string;
    stderr: string;
    notice: string;
    files: Map<string, string>;
    raw: string;
    writes: number;
    trace: string;
  };
  const cutNote = "fx: the file list was cut short, so nothing was deleted in the sandbox\n";
  const newNote = "fx: new files aren't in the sandbox yet. To include them, run git add\n";
  const ranRemote = `fx: ran on remote vercel:${fakeTeam.slug}/${fakeTeam.projects[0]!.name}; 0 files back\n`;
  const ranIsolatedRe = new RegExp(
    `fx: ran isolated on vercel:${fakeTeam.slug}/${fakeTeam.projects[0]!.name}; 0 files saved in .+/runs/[0-9a-f]+\\n$`,
  );
  const emptyTarGzB64 = Buffer.from(Bun.gzipSync(new Uint8Array(1024))).toString("base64");
  const tokenSha = createHash("sha256").update(fakeLoginToken).digest("hex");
  const seen = new Map<string, { reqs: string[]; bodies: Uint8Array[] }>();
  let isoSeq = 0;
  let lastIsoSid = "";
  let srv: ReturnType<typeof Bun.serve> | undefined;
  let root: string | undefined;
  const tarRead = (gz: Uint8Array) => {
    const buf = Bun.gunzipSync(new Uint8Array(gz));
    const dec = new TextDecoder();
    const entries = new Map<string, string>();
    const f = (o: number, l: number) => dec.decode(buf.subarray(o, o + l)).replace(/\0.*$/s, "");
    for (let o = 0; o + 512 <= buf.length && !buf.subarray(o, o + 512).every((b) => b === 0); ) {
      const t = String.fromCharCode(buf[o + 156]!);
      if ("LKxg".includes(t)) throw new Error(`unsupported tar type ${t}`);
      const sz = parseInt(f(o + 124, 12).trim() || "0", 8);
      const pre = f(o + 345, 155);
      entries.set(pre ? `${pre}/${f(o, 100)}` : f(o, 100), dec.decode(buf.subarray(o + 512, o + 512 + sz)));
      o += 512 + Math.ceil(sz / 512) * 512;
    }
    return { raw: dec.decode(buf), entries };
  };
  const mkGit = (dir: string) => {
    for (const s of ["objects", "refs", "info"]) mkdirSync(join(dir, s), { recursive: true });
    writeFileSync(join(dir, "HEAD"), "ref: refs/heads/main\n");
  };
  const runGit = (cwd: string, args: string[]) => {
    execFileSync("git", args, {
      cwd,
      env: { PATH: "/usr/bin:/bin", HOME: `${root!}/home`, GIT_CONFIG_NOSYSTEM: "1", GIT_CONFIG_GLOBAL: "/dev/null" },
      stdio: "ignore",
    });
  };
  beforeAll(() => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-ignore-e2e-")));
    for (const d of ["out", "out/nested", "home", "oi", "p/c", "state", "traces", "cfg"]) mkdirSync(join(root, d), { recursive: true });
    for (const g of ["ext", "p/.git"]) mkGit(join(root, g));
    for (const f of ["out/s", "home/s", "oi/exclude", "ext/info/exclude", "p/.git/info/exclude"]) {
      writeFileSync(join(root, f), "SENTINEL_OUT\n");
    }
    writeFileSync(join(root, "out/user-ignore"), ".env\n");
    symlinkSync("out/user-ignore", join(root, "user-ext-link"));
    writeFileSync(join(root, "home/user-ignore-target"), ".env\n");
    symlinkSync("user-ignore-target", join(root, "home/user-ignore-link"));
    srv = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      async fetch(req) {
        const url = new URL(req.url);
        if (req.method === "GET" && url.pathname === "/v2/sandboxes") {
          return Response.json({ sandboxes: [], pagination: { next: null } });
        }
        if (req.method === "POST" && url.pathname === "/v3/sandboxes") {
          lastIsoSid = `s_iso_${++isoSeq}`;
          return Response.json({
            sandbox: { vcpus: 4 },
            session: { id: lastIsoSid, startedAt: Date.now(), timeout: 3_600_000 },
          });
        }
        if (req.method === "DELETE" && url.pathname.startsWith("/v2/sandboxes/")) {
          return Response.json({});
        }
        const m = url.pathname.match(/^\/v2\/sandboxes\/sessions\/([^/]+)\/(fs\/write|cmd)$/);
        if (!m) return new Response("not found", { status: 404 });
        const rec = seen.get(m[1]!) ?? { reqs: [], bodies: [] };
        rec.reqs.push(m[2]!);
        seen.set(m[1]!, rec);
        if (m[2] === "fs/write") {
          rec.bodies.push(new Uint8Array(await req.arrayBuffer()));
          return Response.json({});
        }
        const body = (await req.json()) as { command?: string; args?: string[]; sudo?: boolean };
        const joined = (body.args ?? []).join(" ");
        if (body.command === "id") {
          return new Response('{"stream":"stdout","data":"fx\\n"}\n{"command":{"id":"c1","exitCode":0}}\n');
        }
        if (joined.includes("fx-stamp-") && /\btar\b/.test(joined)) {
          return new Response(
            `${JSON.stringify({ stream: "stdout", data: `${emptyTarGzB64}\n` })}\n{"command":{"id":"c2","exitCode":0}}\n`,
          );
        }
        return new Response('{"command":{"id":"c3","exitCode":0}}\n');
      },
    });
  });
  afterAll(() => {
    srv?.stop(true);
    if (root) rmSync(root, { recursive: true, force: true });
  });
  function stripRanLine(mode: Mode, stderr: string): string {
    if (mode === "remote") {
      if (!stderr.endsWith(ranRemote)) throw new Error(`unexpected remote stderr tail: ${JSON.stringify(stderr)}`);
      return stderr.slice(0, stderr.length - ranRemote.length);
    }
    const m = stderr.match(ranIsolatedRe);
    if (!m) throw new Error(`unexpected isolated stderr tail: ${JSON.stringify(stderr)}`);
    return stderr.slice(0, stderr.length - m[0].length);
  }
  async function invokeRunner(
    id: string,
    dir: string,
    state: string,
    mode: Mode,
    globalCfg: string,
    step = "1",
    systemCfg?: string,
  ): Promise<RunOut> {
    const r = root!;
    const sid = `s_${id}`;
    const prevBodies = seen.get(sid)?.bodies.length ?? 0;
    const prevIsoSeq = isoSeq;
    const trace = join(r, "traces", `${id}-${step}.log`);
    const args = [
      "__fx_runner__", "run", "--contract", "1", "--mode", mode, "--root", dir, "--cwd", dir,
      "--state", state, "--team", fakeTeam.id, "--project", fakeTeam.projects[0]!.id, "--token-sha256", tokenSha,
      "--team-slug", fakeTeam.slug, "--project-name", fakeTeam.projects[0]!.name, "--user-id", "u",
      "--grace-ms", "1000", "--", "true",
    ];
    const env: Record<string, string> = {
      PATH: "/usr/bin:/bin",
      HOME: `${r}/home`,
      VERCEL_TOKEN: fakeLoginToken,
      FX_TEST_VERCEL_API_URL: `http://127.0.0.1:${srv!.port}`,
      GIT_CONFIG_GLOBAL: globalCfg,
      FX_TRACE_LOG: trace,
      FX_TRACE_SCOPES: "indexer,remote run",
      ...(systemCfg ? { GIT_CONFIG_SYSTEM: systemCfg } : { GIT_CONFIG_NOSYSTEM: "1" }),
    };
    const proc = bunSpawnFx(args, { cwd: dir, env, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
    let code: number;
    let stdout: string;
    let stderr: string;
    try {
      [code, stdout, stderr] = await Promise.all([proc.exited, new Response(proc.stdout).text(), new Response(proc.stderr).text()]);
    } finally {
      proc.kill();
    }
    const usedSid = mode === "isolated" ? (isoSeq > prevIsoSeq ? lastIsoSid : "") : sid;
    const rec = seen.get(usedSid);
    const newBodies = mode === "isolated" ? (rec?.bodies ?? []) : (rec?.bodies.slice(prevBodies) ?? []);
    const files = new Map<string, string>();
    let raw = "";
    for (const body of newBodies) {
      const tar = tarRead(body);
      raw += tar.raw;
      for (const [k, v] of tar.entries) files.set(k, v);
    }
    if (code !== 0) {
      throw new Error(`runner exited ${code} (id=${id} step=${step} trace=${trace}): stderr=${JSON.stringify(stderr)}`);
    }
    const notice = stripRanLine(mode, stderr);
    return { code, stdout, stderr, notice, files, raw, writes: newBodies.length, trace };
  }
  function setupCase(c: Case) {
    const r = root!;
    const dir = join(r, c.sub ?? `r_${c.id}`);
    const key = createHash("sha256").update(c.id).digest("hex").slice(0, 16);
    const state = join(r, "state", key);
    for (const d of [dir, state]) mkdirSync(d, { recursive: true });
    chmodSync(state, 0o700);
    if (!c.bare && !c.sub) {
      if (c.initGit) {
        runGit(dir, ["init", "-q"]);
        rmSync(join(dir, ".git/info/exclude"), { force: true });
      } else {
        mkGit(join(dir, ".git"));
      }
    }
    if (c.rmInfo) rmSync(join(dir, ".git/info"), { recursive: true });
    const repoName = c.sub ?? `r_${c.id}`;
    const expand = (v: string) =>
      v.replaceAll("@O", `${r}/out`).replaceAll("@R", dir).replaceAll("@H", `${r}/home`).replaceAll("@N", repoName);
    if (c.repoConfig !== undefined) {
      writeFileSync(join(dir, ".git/config"), expand(c.repoConfig));
    } else if (c.ex !== undefined && (c.scope ?? "repo") === "repo") {
      writeFileSync(join(dir, ".git/config"), `[core]\nexcludesfile = ${expand(c.ex)}\n`);
    }
    let globalCfg = "/dev/null";
    if (c.globalEx !== undefined || (c.ex !== undefined && c.scope === "global")) {
      globalCfg = join(r, "cfg", `${c.id}.cfg`);
      writeFileSync(globalCfg, `[core]\nexcludesfile = ${expand(c.globalEx ?? c.ex!)}\n`);
    }
    let systemCfg: string | undefined;
    if (c.ex !== undefined && c.scope === "system") {
      systemCfg = join(r, "cfg", `${c.id}.sys.cfg`);
      writeFileSync(systemCfg, `[core]\nexcludesfile = ${expand(c.ex)}\n`);
    }
    for (const [rel, data] of c.files ?? []) {
      const full = join(dir, rel);
      const parent = full.slice(0, full.lastIndexOf("/"));
      mkdirSync(parent, { recursive: true });
      writeFileSync(full, data);
    }
    for (const [to, rel] of c.links ?? []) {
      const full = join(dir, rel);
      const parent = full.slice(0, full.lastIndexOf("/"));
      mkdirSync(parent, { recursive: true });
      rmSync(full, { force: true });
      symlinkSync(expand(to), full);
    }
    if (c.tracked && c.tracked.length > 0) runGit(dir, ["add", ...c.tracked]);
    const sb = { name: `fx-${key}`, session_id: `s_${c.id}`, expires_at_ms: 9e12, vcpus: 4, vcpus_requested: null };
    writeFileSync(join(state, "sandbox.json"), JSON.stringify(sb), { mode: 0o600 });
    const mf = { generation: "gen0", pending_back: [], spent_stamps: [], files: {}, brought: {}, skipped: [] };
    writeFileSync(join(state, "manifest.json"), JSON.stringify(mf), { mode: 0o600 });
    return { dir, state, globalCfg, systemCfg };
  }
  async function runCase(c: Case): Promise<RunOut> {
    const { dir, state, globalCfg, systemCfg } = setupCase(c);
    return invokeRunner(c.id, dir, state, c.mode ?? "remote", globalCfg, "1", systemCfg);
  }
  test("table blocks uncontained ignore sources and keeps valid in-repo rules", async () => {
    const baseFiles: [string, string][] = [["marker.txt", "MARKER_OK"], [".env", "SECRET=1\n"]];
    const rows: Array<Case & { wantMarker: boolean; wantEnv: boolean; wantEx?: string; notice: string }> = [
      { id: "dotdot", initGit: true, ex: "../out/s", files: baseFiles, tracked: ["marker.txt"], wantMarker: true, wantEnv: false, notice: newNote },
      { id: "abs", initGit: true, ex: "@O/s", files: baseFiles, tracked: ["marker.txt"], wantMarker: true, wantEnv: false, notice: newNote },
      { id: "tilde", initGit: true, ex: "~/s", files: baseFiles, tracked: ["marker.txt"], wantMarker: true, wantEnv: false, notice: newNote },
      { id: "lf", initGit: true, ex: "lf", files: baseFiles, links: [["../out/s", "lf"]], tracked: ["marker.txt"], wantMarker: true, wantEnv: false, notice: newNote },
      { id: "ldir", initGit: true, ex: "ld/s", files: baseFiles, links: [["../out", "ld"]], tracked: ["marker.txt"], wantMarker: true, wantEnv: false, notice: newNote },
      { id: "info_dir", initGit: true, rmInfo: true, files: baseFiles, links: [["../../oi", ".git/info"]], tracked: ["marker.txt"], wantMarker: true, wantEnv: false, notice: newNote },
      { id: "info_file", initGit: true, files: baseFiles, links: [["../../../out/s", ".git/info/exclude"]], tracked: ["marker.txt"], wantMarker: true, wantEnv: false, notice: newNote },
      { id: "gitignore_link", initGit: true, files: baseFiles, links: [["../out/s", ".gitignore"]], tracked: ["marker.txt"], wantMarker: true, wantEnv: false, notice: newNote },
      { id: "worktree_cfg", initGit: true, repoConfig: "[extensions]\nworktreeConfig = true\n", files: [...baseFiles, [".git/config.worktree", "[core]\nexcludesfile = ../out/s\n"]], tracked: ["marker.txt"], wantMarker: true, wantEnv: false, notice: newNote },
      { id: "repo_inc", initGit: true, repoConfig: "[include]\npath = inc.cfg\n", files: [...baseFiles, [".git/inc.cfg", "[core]\nexcludesfile = lf\n"]], links: [["../out/s", "lf"]], tracked: ["marker.txt"], wantMarker: true, wantEnv: false, notice: newNote },
      { id: "link_git", bare: true, files: baseFiles, links: [["../ext", ".git"]], wantMarker: true, wantEnv: true, notice: cutNote },
      { id: "gitdir_out", bare: true, files: [...baseFiles, [".git", "gitdir: ../ext\n"]], wantMarker: true, wantEnv: true, notice: cutNote },
      { id: "plain_gi", bare: true, files: baseFiles, links: [["../out/s", ".gitignore"]], wantMarker: true, wantEnv: true, notice: cutNote },
      { id: "parent", sub: "p/c", files: baseFiles, wantMarker: true, wantEnv: true, notice: "" },
      { id: "valid", initGit: true, ex: "./my.ignore", files: [...baseFiles, [".git/info/exclude", "INF\n"], ["my.ignore", "IGN\n"]], tracked: ["marker.txt"], wantMarker: true, wantEnv: true, wantEx: "IGN\nINF\n", notice: "" },
    ];
    for (const c of rows) {
      const out = await runCase(c);
      expect(
        { id: c.id, m: out.files.has("marker.txt"), env: out.files.has(".env"), ex: out.files.get(".git/info/exclude"), leak: out.raw.includes("SENTINEL_OUT"), notice: out.notice },
        `trace=${out.trace}`,
      ).toEqual(
        { id: c.id, m: c.wantMarker, env: c.wantEnv, ex: c.wantEx, leak: false, notice: c.notice },
      );
    }
  }, TIMEOUT);
  test("external symlinked user and system excludesFile are followed in remote and isolated modes", async () => {
    const baseFiles: [string, string][] = [["marker.txt", "MARKER_OK"], ["notes.txt", "NOTES_OK"], [".env", "SECRET=1\n"]];
    const variants: Array<{ tag: string; scope: Scope; ex: string }> = [
      { tag: "rel_ext", scope: "global", ex: "../user-ext-link" },
      { tag: "tilde", scope: "global", ex: "~/user-ignore-link" },
      { tag: "abs", scope: "global", ex: "@H/user-ignore-link" },
      { tag: "sys_rel_ext", scope: "system", ex: "../user-ext-link" },
    ];
    for (const mode of ["remote", "isolated"] as const) {
      for (const v of variants) {
        const out = await runCase({
          id: `user_${mode}_${v.tag}`,
          mode,
          scope: v.scope,
          initGit: true,
          ex: v.ex,
          files: baseFiles,
          tracked: ["marker.txt"],
        });
        expect(
          { mode, tag: v.tag, m: out.files.has("marker.txt"), n: out.files.has("notes.txt"), env: out.files.has(".env"), ex: out.files.get(".git/info/exclude"), notice: out.notice },
          `trace=${out.trace}`,
        ).toEqual(
          { mode, tag: v.tag, m: true, n: true, env: false, ex: ".env\n", notice: "" },
        );
      }
    }
  }, TIMEOUT);
  test("workspace-local symlinks and malformed paths are blocked for user and system excludesFile", async () => {
    const baseFiles: [string, string][] = [["marker.txt", "MARKER_OK"], [".env", "SECRET=1\n"], [".user-reg", "REG\n"]];
    const blocked: Array<{ id: string; mode?: Mode; scope: Scope; ex: string }> = [
      { id: "ul_rel", scope: "global", ex: ".user-link" },
      { id: "ul_rel_iso", mode: "isolated", scope: "global", ex: ".user-link" },
      { id: "ul_rel_sys", scope: "system", ex: ".user-link" },
      { id: "ul_abs", scope: "global", ex: "@R/.user-link" },
      { id: "ul_abs_iso", mode: "isolated", scope: "global", ex: "@R/.user-link" },
      { id: "ul_dir", scope: "global", ex: "linkdir/s" },
      { id: "ul_slash", scope: "global", ex: "@R/.user-link/" },
      { id: "ul_dslash", scope: "global", ex: "@R//.user-link" },
      { id: "ul_reenter", scope: "global", ex: "../@N/.user-link" },
      { id: "ul_reenter_sys", scope: "system", ex: "../@N/.user-link" },
      { id: "ul_home_reenter", scope: "global", ex: "~/../@N/.user-link" },
      { id: "ul_sub_escape", scope: "global", ex: "@R/sub/../../out/s" },
      { id: "ul_dot", scope: "global", ex: "." },
    ];
    for (const c of blocked) {
      const out = await runCase({
        id: c.id,
        mode: c.mode,
        scope: c.scope,
        initGit: true,
        ex: c.ex,
        files: baseFiles,
        links: [["../out/s", ".user-link"], ["../out", "linkdir"], ["../out/nested", "sub"]],
        tracked: ["marker.txt", ".user-reg"],
      });
      expect(
        { id: c.id, m: out.files.has("marker.txt"), env: out.files.has(".env"), ex: out.files.get(".git/info/exclude"), leak: out.raw.includes("SENTINEL_OUT"), notice: out.notice },
        `trace=${out.trace}`,
      ).toEqual(
        { id: c.id, m: true, env: false, ex: undefined, leak: false, notice: newNote },
      );
    }
    for (const r of [
      { id: "ul_reg_global", scope: "global" as const, ex: ".user-reg" },
      { id: "ul_reg_sys", scope: "system" as const, ex: ".user-reg" },
      { id: "ul_reg_abs", scope: "global" as const, ex: "@R/.user-reg" },
    ]) {
      const out = await runCase({
        id: r.id,
        scope: r.scope,
        initGit: true,
        ex: r.ex,
        files: baseFiles,
        tracked: ["marker.txt", ".user-reg"],
      });
      expect(
        { id: r.id, m: out.files.has("marker.txt"), env: out.files.has(".env"), ex: out.files.get(".git/info/exclude"), notice: out.notice },
        `trace=${out.trace}`,
      ).toEqual(
        { id: r.id, m: true, env: true, ex: "REG\n", notice: "" },
      );
    }
  }, TIMEOUT);
  test("unreadable ignore rules omit untracked files until git add in remote and isolated modes", async () => {
    for (const mode of ["remote", "isolated"] as const) {
      const { dir, state, globalCfg } = setupCase({
        id: `add_${mode}`,
        mode,
        initGit: true,
        ex: "../out/s",
        files: [["marker.txt", "MARKER_OK"], [".env", "SECRET=1\n"]],
        tracked: ["marker.txt"],
      });
      const p1 = await invokeRunner(`add_${mode}`, dir, state, mode, globalCfg, "1");
      expect({ mode, m: p1.files.has("marker.txt"), env: p1.files.has(".env"), notice: p1.notice }, `trace=${p1.trace}`)
        .toEqual({ mode, m: true, env: false, notice: newNote });
      expect(p1.stderr.includes("cut short")).toBe(false);
      runGit(dir, ["add", ".env"]);
      const p2 = await invokeRunner(`add_${mode}`, dir, state, mode, globalCfg, "2");
      expect({ mode, env: p2.files.has(".env"), notice: p2.notice }, `trace=${p2.trace}`)
        .toEqual({ mode, env: true, notice: "" });
      if (mode === "isolated") expect(p2.files.has("marker.txt")).toBe(true);
    }
    // Fresh git init with no .git/index yet: empty tracked set until git add.
    const fresh = setupCase({
      id: "fresh_no_index",
      initGit: true,
      ex: "../out/s",
      files: [[".env", "SECRET=1\n"]],
    });
    const f1 = await invokeRunner("fresh_no_index", fresh.dir, fresh.state, "remote", fresh.globalCfg, "1");
    expect({ writes: f1.writes, env: f1.files.has(".env"), notice: f1.notice }, `trace=${f1.trace}`)
      .toEqual({ writes: 0, env: false, notice: newNote });
    runGit(fresh.dir, ["add", ".env"]);
    const f2 = await invokeRunner("fresh_no_index", fresh.dir, fresh.state, "remote", fresh.globalCfg, "2");
    expect({ env: f2.files.has(".env"), notice: f2.notice }, `trace=${f2.trace}`)
      .toEqual({ env: true, notice: "" });
  }, TIMEOUT);
  test("unreadable ignore rules with zero untracked files or unreadable index", async () => {
    for (const mode of ["remote", "isolated"] as const) {
      const zero = await runCase({
        id: `zero_${mode}`,
        mode,
        initGit: true,
        ex: "../out/s",
        files: [["marker.txt", "MARKER_OK"]],
        tracked: ["marker.txt"],
      });
      expect({ mode, m: zero.files.has("marker.txt"), notice: zero.notice }, `trace=${zero.trace}`)
        .toEqual({ mode, m: true, notice: "" });

      const corrupt = await runCase({
        id: `corrupt_${mode}`,
        mode,
        initGit: true,
        ex: "../out/s",
        files: [["marker.txt", "MARKER_OK"], [".env", "SECRET=1\n"], [".git/index", "not a git index"]],
      });
      expect(
        { mode, m: corrupt.files.has("marker.txt"), env: corrupt.files.has(".env"), notice: corrupt.notice },
        `trace=${corrupt.trace}`,
      ).toEqual(
        { mode, m: true, env: true, notice: mode === "remote" ? cutNote : "" },
      );
      expect(corrupt.stderr.includes("new files aren't in the sandbox yet")).toBe(false);
    }
    const symIdx = await runCase({
      id: "sym_index",
      initGit: true,
      ex: "../out/s",
      files: [["marker.txt", "MARKER_OK"], [".env", "SECRET=1\n"]],
      links: [["../../out/s", ".git/index"]],
    });
    expect({ m: symIdx.files.has("marker.txt"), env: symIdx.files.has(".env"), leak: symIdx.raw.includes("SENTINEL_OUT"), notice: symIdx.notice }, `trace=${symIdx.trace}`)
      .toEqual({ m: true, env: true, leak: false, notice: cutNote });
  }, TIMEOUT);
  test("fixed-seed randomized excludesFile paths match oracle across user and repo scopes", async () => {
    const initSeed = 0x243f6a88;
    let seed = initSeed;
    const pick = <T,>(a: readonly T[]) => a[(seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0) % a.length]!;
    const repoSpecs = [
      { raw: "", bad: false, want: undefined as string | undefined },
      { raw: "ok", bad: false, want: "OK\n" },
      { raw: "./ok", bad: false, want: "OK\n" },
      { raw: "missing", bad: false, want: undefined },
      { raw: "../out/s", bad: true, want: undefined },
      { raw: "a/../ok", bad: true, want: undefined },
      { raw: "@O/s", bad: true, want: undefined },
      { raw: "~/s", bad: true, want: undefined },
      { raw: "lf", bad: true, want: undefined },
      { raw: "ld/s", bad: true, want: undefined },
      { raw: "ok/", bad: true, want: undefined },
    ] as const;
    const userSpecs = [
      { raw: "", bad: false, ignoresEnv: false, want: undefined as string | undefined },
      { raw: "ok", bad: false, ignoresEnv: false, want: "OK\n" },
      { raw: "@R/ok", bad: false, ignoresEnv: false, want: "OK\n" },
      { raw: "missing", bad: false, ignoresEnv: false, want: undefined },
      { raw: "../user-ext-link", bad: false, ignoresEnv: true, want: ".env\n" },
      { raw: "~/user-ignore-link", bad: false, ignoresEnv: true, want: ".env\n" },
      { raw: "@H/user-ignore-link", bad: false, ignoresEnv: true, want: ".env\n" },
      { raw: "lf", bad: true, ignoresEnv: false, want: undefined },
      { raw: "@R/lf", bad: true, ignoresEnv: false, want: undefined },
      { raw: "ld/s", bad: true, ignoresEnv: false, want: undefined },
      { raw: "@R/lf/", bad: true, ignoresEnv: false, want: undefined },
      { raw: "@R//lf", bad: true, ignoresEnv: false, want: undefined },
      { raw: "../@N/lf", bad: true, ignoresEnv: false, want: undefined },
      { raw: "ok/", bad: true, ignoresEnv: false, want: undefined },
      { raw: "sub/../../out/s", bad: true, ignoresEnv: false, want: undefined },
    ] as const;
    const steps: string[] = [];
    try {
      for (let i = 0; i < 32; i += 1) {
        const scope = pick<Scope>(["repo", "global", "system"]);
        const isUser = scope !== "repo";
        const hasEnv = pick([false, true]);
        const spec = isUser ? pick(userSpecs) : pick(repoSpecs);
        steps.push(`${i}:${scope[0]}:${spec.raw}:env=${hasEnv ? 1 : 0}`);
        const files: [string, string][] = [["marker.txt", "MARKER_OK"], ["ok", "OK\n"]];
        if (hasEnv) files.push([".env", "SECRET=1\n"]);
        const links: [string, string][] = [];
        const tracked = ["marker.txt", "ok"];
        if (spec.raw.includes("lf")) {
          links.push(["../out/s", "lf"]);
          tracked.push("lf");
        } else if (spec.raw === "ld/s") {
          links.push(["../out", "ld"]);
          tracked.push("ld");
        } else if (spec.raw === "sub/../../out/s") {
          links.push(["../out/nested", "sub"]);
          tracked.push("sub");
        }
        const out = await runCase({
          id: `f${i}`,
          scope,
          initGit: true,
          ex: spec.raw,
          files,
          links,
          tracked,
        });
        expect(out.raw.includes("SENTINEL_OUT")).toBe(false);
        const ignoresEnv = isUser ? (spec as (typeof userSpecs)[number]).ignoresEnv : false;
        const wantEnv = hasEnv && !spec.bad && !ignoresEnv;
        const wantNotice = spec.bad && hasEnv ? newNote : "";
        expect({
          m: out.files.has("marker.txt"),
          env: out.files.has(".env"),
          ex: out.files.get(".git/info/exclude"),
          notice: out.notice,
        }).toEqual({
          m: true,
          env: wantEnv,
          ex: spec.want,
          notice: wantNotice,
        });
      }
    } catch (err) {
      throw new Error(`seed=0x${initSeed.toString(16)} steps=${steps.join(",")} :: ${String(err)}`);
    }
  }, TIMEOUT);
});
