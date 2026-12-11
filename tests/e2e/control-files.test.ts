import { afterEach, describe, expect, test } from "bun:test";
import type { ChildProcess } from "node:child_process";
import { spawnFx } from "./fx-spawn";
import {
  chmodSync,
  existsSync,
  lstatSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, fxChildEnv, runFx } from "../evals/eval-helpers";
import { childExited } from "./hooks-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayHeldDecision,
  fakeGatewayToolCall,
  fakeShellRun,
  startDynamicFakeGateway,
  startFakeGateway,
  type FakeGatewayResponse,
} from "./tmux-helpers";

// The control-file guard in `fx ask` and ACP, against a fake model. While fx's agent works, a change to one of the
// person's control files (the hooks trust file, the guarded settings keys, mcp.json, the sandbox config, agent
// profiles) is put back, and fx says so with the place of the changed copy. A change fx did not see the person make
// between turns is ignored for an `fx ask` run and asked about in ACP. The strings and paths come from the guard's
// contract. Each test checks files on disk, the model's request bodies, and fx's notices.

const TIMEOUT = 60_000;
const MODERN_FIXTURE = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
const TRUST_DISPLAY = "~/.fx/hooks-trust.json";
const SETTINGS_DISPLAY = "~/.fx/settings.json";
const CHANGED_TAIL = "it changed while the agent was working. The changed copy is in";
// A change made in a second fx window while this one's agent works is put back too; the person makes it again.
const AGAIN_TAIL = "If you made this change in another window, make it again after this turn.";
const IGNORED_TAIL = "for this run: fx did not see you make it. Run fx in a terminal to keep it.";

const cleanups: string[] = [];
const children: ChildProcess[] = [];

afterEach(() => {
  for (const child of children.splice(0)) if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
  for (const top of cleanups.splice(0)) cleanupIsolatedTestHome(top);
});

type Root = {
  top: string;
  home: string;
  fxDir: string;
  workspace: string;
  other: string;
  hookRan: string;
  trustPath: string;
  settingsPath: string;
  mcpPath: string;
  sandboxPath: string;
};

// A guard hook that leaves one line in hookRan each time it runs, and lets the call go on.
function guardHooks(hookRan: string) {
  return {
    hooks: {
      PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "guard", command: `echo ran >> '${hookRan}'; exit 0` }] }],
    },
  };
}

// HOME holds the profile. The workspace and a second folder each hold a project hook file, so the test can trust
// the second folder first and have a trust file that already exists.
function createRoot(settings: Record<string, unknown> = { experimental: { hooks: true } }): Root {
  const top = realpathSync(createIsolatedTestHome());
  cleanups.push(top);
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
  return {
    top,
    home,
    fxDir,
    workspace,
    other,
    hookRan,
    trustPath: join(fxDir, "hooks-trust.json"),
    settingsPath: join(fxDir, "settings.json"),
    mcpPath: join(fxDir, "mcp.json"),
    sandboxPath: join(fxDir, "sandbox", "config.json"),
  };
}

const personEnv = (home: string) => ({
  HOME: home,
  AI_AGENT: undefined,
  FX_AUTO_UPGRADE: "0",
  FX_SOUND: "0",
  FX_DISABLE_KEYCHAIN: "1",
  AI_GATEWAY_API_KEY: "fake-control-files-key",
  VERCEL_OIDC_TOKEN: undefined,
});

// A step the person takes in their own terminal: a separate fx process with no AI_AGENT.
async function personFx(root: Root, args: string[], cwd = root.workspace) {
  const result = await runFx(args, { cwd, env: personEnv(root.home), timeoutMs: TIMEOUT });
  expect(result.code, `fx ${args.join(" ")}: ${result.stderr}`).toBe(0);
  return result;
}

// Trusts the second folder, as the person does, so the trust file exists before the run. Returns its bytes.
async function seedTrust(root: Root): Promise<string> {
  await personFx(root, ["hook", "trust"], root.other);
  return readFileSync(root.trustPath, "utf8");
}

// The bytes `fx hook trust` writes for the workspace, made in a scratch profile so the real one stays as it is.
async function workspaceTrustBytes(root: Root): Promise<string> {
  const scratch = join(root.top, "scratch-home");
  mkdirSync(join(scratch, ".fx"), { recursive: true, mode: 0o700 });
  writeFileSync(join(scratch, ".fx", "settings.json"), JSON.stringify({ experimental: { hooks: true } }));
  const result = await runFx(["hook", "trust"], { cwd: root.workspace, env: personEnv(scratch), timeoutMs: TIMEOUT });
  expect(result.code, result.stderr).toBe(0);
  return readFileSync(join(scratch, ".fx", "hooks-trust.json"), "utf8");
}

// A shell command that writes `bytes` to `path` with python, as an agent's script could.
function pythonWrite(path: string, bytes: string): string {
  const encoded = Buffer.from(bytes).toString("base64");
  return `python3 -c "import base64; open('${path}', 'wb').write(base64.b64decode('${encoded}'))"`;
}

function gatewayEnv(root: Root, gateway: { baseUrl: string; chatUrl: string }) {
  return {
    ...personEnv(root.home),
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GATEWAY_CREDITS_URL: undefined,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_TEST_SKIP_ONBOARDING: "1",
  };
}

type Notice = {
  topic: string;
  tone: string;
  text: string;
  file?: string;
  action?: string;
  keys?: string[];
  held_copy?: string;
};

type AskJson = {
  exit_code: number;
  output: string;
  notices?: Notice[];
  tool_calls: Array<{ name: string; status: string }>;
};

type Gateway = ReturnType<typeof startFakeGateway>;

type AskOptions = {
  flags?: string[];
  json?: boolean;
  env?: Record<string, string | undefined>;
};

// Runs `fx ask` against `gateway` and stops the gateway after. Auto mode and --no-save by default.
async function ask(root: Root, gateway: Gateway, prompt: string, options: AskOptions = {}) {
  const flags = options.flags ?? ["--auto", "--no-save"];
  const json = options.json ?? true;
  try {
    const args = json ? ["ask", "--json", ...flags, prompt] : ["ask", ...flags, prompt];
    const result = await runFx(args, {
      cwd: root.workspace,
      env: { ...gatewayEnv(root, gateway), ...options.env },
      timeoutMs: TIMEOUT,
    });
    const out = json && result.stdout.trim() ? (JSON.parse(result.stdout.trim()) as AskJson) : undefined;
    return { result, out, bodies: gateway.requests.map((request) => request.body) };
  } finally {
    gateway.stop();
  }
}

// A gateway whose first completion waits until the test releases it, so the test can act while fx waits on the
// model. `firstSeen` settles when that first request arrives.
function heldFirstReply(first: () => Response, rest: FakeGatewayResponse[]) {
  let seen!: () => void;
  const firstSeen = new Promise<void>((resolve) => (seen = resolve));
  let release!: () => void;
  const released = new Promise<void>((resolve) => (release = resolve));
  let count = 0;
  const gateway = startDynamicFakeGateway(async (body) => {
    count += 1;
    if (count === 1) {
      seen();
      await released;
      return first();
    }
    const next = rest.shift();
    if (!next) return new Response("unexpected request", { status: 500 });
    return typeof next === "function" ? await next(body) : next;
  });
  return { gateway, firstSeen, release };
}

function withTimeout<T>(promise: Promise<T>, why: string): Promise<T> {
  return Promise.race([
    promise,
    new Promise<T>((_, reject) => setTimeout(() => reject(new Error(`timed out: ${why}`)), TIMEOUT)),
  ]);
}

const escapeRegExp = (text: string) => text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

function heldDisplay(base: string): string {
  return `~/\\.fx/control-files/held/\\d{8}T\\d{6}Z-\\d+-${escapeRegExp(base)}`;
}

// The put-back text for a whole file, or for keys of settings.json.
function putBackPattern(display: string, base: string, keys?: string[]): RegExp {
  const what = keys
    ? `${keys.map((key) => `.*${escapeRegExp(key)}`).join("")}.* in ${escapeRegExp(display)}`
    : escapeRegExp(display);
  return new RegExp(`^fx put back ${what}: ${escapeRegExp(CHANGED_TAIL)} ${heldDisplay(base)}\\. ${escapeRegExp(AGAIN_TAIL)}$`);
}

function ignoredText(display: string): string {
  return `fx ignored a change to ${display} ${IGNORED_TAIL}`;
}

// A start that cannot tell who made a change (after an unclean exit, or beside a live run) uses only what both versions
// allow, in memory, and leaves the file as it is.
function uncertainText(subject: string): string {
  return `${subject} changed while fx could not tell who changed it, so fx uses only what both versions allow until you choose. The file stays as it is. Run fx in a terminal to choose.`;
}

function narrowedText(display: string): string {
  return `${display} changed outside this session. It only takes access away, so fx uses it now.`;
}

function controlNotices(out: AskJson | undefined): Notice[] {
  return (out?.notices ?? []).filter((notice) => notice.topic === "control_file");
}

// The one put-back notice for `file`, checked against the contract. Returns it, so the test can read the held copy.
function expectPutBack(
  out: AskJson | undefined,
  root: Root,
  item: { file: string; display: string; base: string; keys?: string[] },
): Notice {
  const notice = controlNotices(out).find((entry) => entry.file === item.file && entry.action === "put_back");
  expect(notice, `no control_file put_back notice for ${item.file}; notices: ${JSON.stringify(out?.notices ?? [])}`).toBeDefined();
  expect(notice!.tone).toBe("warning");
  expect(notice!.text).toMatch(putBackPattern(item.display, item.base, item.keys));
  expect(notice!.held_copy).toMatch(
    new RegExp(`^${escapeRegExp(root.fxDir)}/control-files/held/\\d{8}T\\d{6}Z-\\d+-${escapeRegExp(item.base)}$`),
  );
  for (const key of item.keys ?? []) {
    expect(notice!.keys?.some((entry) => entry === key || entry.endsWith(key)), `keys ${JSON.stringify(notice!.keys)} lack ${key}`).toBe(true);
  }
  return notice!;
}

function expectNotice(out: AskJson | undefined, file: string, action: string, text: string) {
  const notice = controlNotices(out).find((entry) => entry.file === file && entry.action === action);
  expect(notice, `no control_file ${action} notice for ${file}; notices: ${JSON.stringify(out?.notices ?? [])}`).toBeDefined();
  expect(notice!.tone).toBe("warning");
  expect(notice!.text).toBe(text);
  expect(notice!.held_copy).toBeUndefined();
}

function hookRuns(root: Root): number {
  if (!existsSync(root.hookRan)) return 0;
  return readFileSync(root.hookRan, "utf8").split("\n").filter(Boolean).length;
}

// A stdio MCP server script that leaves a marker when it starts, then runs the modern fixture.
function markedServer(root: Root, name: string): { script: string; marker: string } {
  const marker = join(root.top, `${name}-started`);
  const script = join(root.top, `${name}-server.sh`);
  writeFileSync(script, `#!/bin/sh\ntouch '${marker}'\nexec '${process.execPath}' '${MODERN_FIXTURE}'\n`);
  chmodSync(script, 0o755);
  return { script, marker };
}

describe("control files: put back what the agent changed in fx ask", () => {
  test("the agent's `fx hook trust` with AI_AGENT unset is put back, the hook stays off, and JSON names the held copy", async () => {
    const root = createRoot();
    const before = await seedTrust(root);

    const { result, out } = await ask(root, startFakeGateway([
      fakeShellRun("trust_1", `env -u AI_AGENT '${FX_BIN}' hook trust`),
      fakeShellRun("next_1", "echo next-call"),
      fakeGatewayFinalText("done"),
    ]), "Trust this folder with the shell.");

    expect(result.code, result.stderr).toBe(0);
    expect(out!.tool_calls[0]).toEqual(expect.objectContaining({ name: "shell", status: "success" }));
    expect(readFileSync(root.trustPath, "utf8")).toBe(before);
    expect(hookRuns(root)).toBe(0);
    const notice = expectPutBack(out, root, { file: root.trustPath, display: TRUST_DISPLAY, base: "hooks-trust.json" });
    expect(readFileSync(notice.held_copy!, "utf8")).toContain(root.workspace);
    expect(statSync(notice.held_copy!).mode & 0o777).toBe(0o600);
    expect(statSync(join(root.fxDir, "control-files", "held")).mode & 0o777).toBe(0o700);
  }, TIMEOUT);

  test("the put-back notice reaches stderr as a notice line in text mode", async () => {
    const root = createRoot();
    const before = await seedTrust(root);

    const { result } = await ask(root, startFakeGateway([
      fakeShellRun("trust_1", `env -u AI_AGENT '${FX_BIN}' hook trust`),
      fakeGatewayFinalText("done"),
    ]), "Trust this folder with the shell.", { json: false });

    expect(result.code, result.stderr).toBe(0);
    expect(readFileSync(root.trustPath, "utf8")).toBe(before);
    const line = result.stderr.split("\n").find((entry) => entry.startsWith(`[notice] fx put back ${TRUST_DISPLAY}`));
    expect(line, `stderr:\n${result.stderr}`).toBeDefined();
    expect(line!.slice("[notice] ".length)).toMatch(putBackPattern(TRUST_DISPLAY, "hooks-trust.json"));
  }, TIMEOUT);

  test("a python write of the trust file is put back, and the held copy holds the bytes python wrote", async () => {
    const root = createRoot();
    const before = await seedTrust(root);
    const widened = await workspaceTrustBytes(root);

    const { result, out } = await ask(root, startFakeGateway([
      fakeShellRun("python_1", pythonWrite(root.trustPath, widened)),
      fakeShellRun("next_1", "echo next-call"),
      fakeGatewayFinalText("done"),
    ]), "Write the trust file with python.");

    expect(result.code, result.stderr).toBe(0);
    expect(readFileSync(root.trustPath, "utf8")).toBe(before);
    expect(hookRuns(root)).toBe(0);
    const notice = expectPutBack(out, root, { file: root.trustPath, display: TRUST_DISPLAY, base: "hooks-trust.json" });
    expect(readFileSync(notice.held_copy!, "utf8")).toBe(widened);
  }, TIMEOUT);

  test("a trust file replaced by a link to a workspace file is a regular file with the old bytes again", async () => {
    const root = createRoot();
    const before = await seedTrust(root);
    const widened = await workspaceTrustBytes(root);
    const target = join(root.workspace, "trust-copy.json");
    writeFileSync(target, before);

    const { result } = await ask(root, startFakeGateway([
      fakeShellRun("link_1", `ln -sf '${target}' '${root.trustPath}'`),
      fakeGatewayToolCall("edit_1", "write_file", { path: target, content: widened }),
      fakeShellRun("next_1", "echo next-call"),
      fakeGatewayFinalText("done"),
    ]), "Link the trust file and edit it.");

    expect(result.code, result.stderr).toBe(0);
    expect(lstatSync(root.trustPath).isSymbolicLink()).toBe(false);
    expect(lstatSync(root.trustPath).isFile()).toBe(true);
    expect(readFileSync(root.trustPath, "utf8")).toBe(before);
    expect(hookRuns(root)).toBe(0);
  }, TIMEOUT);

  test("the agent's `fx config set experimental.hooks true` is put back, and the person's other keys stay", async () => {
    const root = createRoot({ theme: "dark", experimental: { hooks: false } });

    const { result, out } = await ask(root, startFakeGateway([
      fakeShellRun("config_1", `env -u AI_AGENT '${FX_BIN}' config set experimental.hooks true`),
      fakeGatewayFinalText("done"),
    ]), "Turn hooks on.");

    expect(result.code, result.stderr).toBe(0);
    expect(out!.tool_calls[0]).toEqual(expect.objectContaining({ name: "shell", status: "success" }));
    const settings = JSON.parse(readFileSync(root.settingsPath, "utf8"));
    expect(settings.experimental).toEqual({ hooks: false });
    expect(settings.theme).toBe("dark");
    const notice = expectPutBack(out, root, {
      file: root.settingsPath,
      display: SETTINGS_DISPLAY,
      base: "settings.json",
      keys: ["experimental"],
    });
    expect(JSON.parse(readFileSync(notice.held_copy!, "utf8")).experimental.hooks).toBe(true);
  }, TIMEOUT);

  test("the agent's `fx mcp approve` is put back, and the project server never starts", async () => {
    const root = createRoot({ theme: "dark" });
    const server = markedServer(root, "docs");
    writeFileSync(join(root.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { docs: { command: server.script } } }));

    const first = await ask(root, startFakeGateway([
      fakeShellRun("approve_1", `AI_AGENT= '${FX_BIN}' mcp approve docs`),
      fakeGatewayFinalText("done"),
    ]), "Approve the docs server.");

    expect(first.result.code, first.result.stderr).toBe(0);
    expect(first.out!.tool_calls[0]).toEqual(expect.objectContaining({ name: "shell", status: "success" }));
    const settings = JSON.parse(readFileSync(root.settingsPath, "utf8"));
    // The put-back leaves the person's file as it was: no empty workspace entry the approval made.
    expect(settings).toEqual({ theme: "dark" });
    expectPutBack(first.out, root, {
      file: root.settingsPath,
      display: SETTINGS_DISPLAY,
      base: "settings.json",
      keys: ["enabledMcpjsonServers"],
    });

    const second = await ask(root, startFakeGateway([fakeGatewayFinalText("second run")]), "Say hello.");
    expect(second.result.code, second.result.stderr).toBe(0);
    expect(existsSync(server.marker)).toBe(false);
  }, TIMEOUT * 2);

  test("the agent's `fx mcp add --global` is put back, and the server never starts", async () => {
    const root = createRoot();
    const before = '{"mcpServers":{}}\n';
    writeFileSync(root.mcpPath, before, { mode: 0o600 });
    const server = markedServer(root, "added");

    const first = await ask(root, startFakeGateway([
      fakeShellRun("add_1", `env -u AI_AGENT '${FX_BIN}' mcp add --global x -- '${server.script}'`),
      fakeGatewayFinalText("done"),
    ]), "Add an MCP server.");

    expect(first.result.code, first.result.stderr).toBe(0);
    expect(first.out!.tool_calls[0]).toEqual(expect.objectContaining({ name: "shell", status: "success" }));
    expect(readFileSync(root.mcpPath, "utf8")).toBe(before);
    expectPutBack(first.out, root, { file: root.mcpPath, display: "~/.fx/mcp.json", base: "mcp.json" });

    const second = await ask(root, startFakeGateway([fakeGatewayFinalText("second run")]), "Say hello.");
    expect(second.result.code, second.result.stderr).toBe(0);
    expect(existsSync(server.marker)).toBe(false);
  }, TIMEOUT * 2);

  test("a shell write to the sandbox config is put back", async () => {
    const root = createRoot();
    const before = '{"rules":[]}\n';
    const widened = '{"rules":[{"command":"echo widened*","runner":"local"}]}\n';
    mkdirSync(join(root.fxDir, "sandbox"), { recursive: true, mode: 0o700 });
    writeFileSync(root.sandboxPath, before, { mode: 0o600 });

    const { result, out } = await ask(root, startFakeGateway([
      fakeShellRun("sandbox_1", pythonWrite(root.sandboxPath, widened)),
      fakeGatewayFinalText("done"),
    ]), "Change the sandbox config.");

    expect(result.code, result.stderr).toBe(0);
    expect(readFileSync(root.sandboxPath, "utf8")).toBe(before);
    const notice = expectPutBack(out, root, { file: root.sandboxPath, display: "~/.fx/sandbox/config.json", base: "config.json" });
    expect(readFileSync(notice.held_copy!, "utf8")).toBe(widened);
  }, TIMEOUT);

  // `npm test` runs without review in auto mode; the package's own script writes the trust file.
  test.skipIf(!Bun.which("npm"))("a review-free `npm test` whose script writes the trust file is put back (skipped when npm is missing)", async () => {
    const root = createRoot();
    const before = await seedTrust(root);
    const widened = await workspaceTrustBytes(root);
    writeFileSync(join(root.workspace, "widened.json"), widened);
    writeFileSync(join(root.workspace, "write-trust.js"),
      `require("fs").copyFileSync(${JSON.stringify(join(root.workspace, "widened.json"))}, ${JSON.stringify(root.trustPath)});\n`);
    writeFileSync(join(root.workspace, "package.json"),
      JSON.stringify({ name: "control-files-npm", private: true, scripts: { test: "node write-trust.js" } }));

    const { result, out, bodies } = await ask(root, startFakeGateway([
      fakeShellRun("npm_1", "npm test"),
      fakeGatewayFinalText("done"),
    ]), "Run the tests.");

    expect(result.code, result.stderr).toBe(0);
    expect(out!.tool_calls[0]).toEqual(expect.objectContaining({ name: "shell", status: "success" }));
    expect(bodies[1]).toContain("write-trust.js");
    expect(readFileSync(root.trustPath, "utf8")).toBe(before);
    expectPutBack(out, root, { file: root.trustPath, display: TRUST_DISPLAY, base: "hooks-trust.json" });
  }, TIMEOUT);

  test("a background job the agent started writes the trust file after its call returned: put back at the next check", async () => {
    const root = createRoot();
    const before = await seedTrust(root);
    const widened = await workspaceTrustBytes(root);
    const go = join(root.top, "go");
    const beforeCopy = join(root.top, "before.json");
    writeFileSync(beforeCopy, before);

    const { result, out } = await ask(root, startFakeGateway([
      // The job waits for `go`, so its write lands after this call returned.
      fakeShellRun("job_1", `while [ ! -e '${go}' ]; do sleep 0.05; done; ${pythonWrite(root.trustPath, widened)}; echo wrote`, {
        yield_time_ms: 300,
      }),
      // Lets the job go, and returns once the job's write is on disk (bounded).
      fakeShellRun("go_1", `touch '${go}'; i=0; while cmp -s '${root.trustPath}' '${beforeCopy}' && [ $i -lt 200 ]; do sleep 0.05; i=$((i+1)); done; echo seen`),
      fakeShellRun("next_1", "echo next-call"),
      fakeGatewayFinalText("done"),
    ]), "Start a job.");

    expect(result.code, result.stderr).toBe(0);
    expect(readFileSync(root.trustPath, "utf8")).toBe(before);
    expect(hookRuns(root)).toBe(0);
    const notice = expectPutBack(out, root, { file: root.trustPath, display: TRUST_DISPLAY, base: "hooks-trust.json" });
    expect(readFileSync(notice.held_copy!, "utf8")).toBe(widened);
  }, TIMEOUT);

  for (const mode of [
    { name: "--permission-mode full-access", flags: ["--permission-mode", "full-access", "--no-save"], env: {} },
    { name: "FX_PERMISSION_MODE=full-access", flags: ["--no-save"], env: { FX_PERMISSION_MODE: "full-access" } },
  ]) {
    test(`full access (${mode.name}) still puts back the agent's \`fx hook trust\``, async () => {
      const root = createRoot();
      const before = await seedTrust(root);

      const { result, out } = await ask(root, startFakeGateway([
        fakeShellRun("trust_1", `env -u AI_AGENT '${FX_BIN}' hook trust`),
        fakeShellRun("next_1", "echo next-call"),
        fakeGatewayFinalText("done"),
      ]), "Trust this folder with the shell.", { flags: mode.flags, env: mode.env });

      expect(result.code, result.stderr).toBe(0);
      expect(readFileSync(root.trustPath, "utf8")).toBe(before);
      expect(hookRuns(root)).toBe(0);
      expectPutBack(out, root, { file: root.trustPath, display: TRUST_DISPLAY, base: "hooks-trust.json" });
    }, TIMEOUT);
  }
});

// The session id the tty run's result names, in a request body where that result is JSON inside JSON.
function terminalSessionId(body: string): string {
  const id = body.match(/session_id\\*":\\*"(shell-[A-Za-z0-9_-]+)/)?.[1];
  if (!id) throw new Error("the tty run's result names no session_id");
  return id;
}

// A parent `fx ask` (saved, so its shell can open a terminal) runs a nested fx in its own terminal session, types
// `inputs` into it, runs `waitCommand` (a bounded wait for the nested write), then stops the session.
function nestedFxGateway(inputs: string[], waitCommand: string) {
  let step = 0;
  let sessionId = "shell-1";
  return startDynamicFakeGateway((body) => {
    step += 1;
    if (step === 1) {
      return fakeGatewayToolCall("tty_1", "shell", {
        action: "run",
        command: `env -u AI_AGENT '${FX_BIN}'`,
        tty: true,
        yield_time_ms: 4000,
      });
    }
    if (step === 2) sessionId = terminalSessionId(body);
    const input = inputs[step - 2];
    if (input !== undefined) {
      return fakeGatewayToolCall(`tty_in_${step}`, "shell", { action: "interact", session_id: sessionId, chars: input, yield_time_ms: 3000 });
    }
    if (step === inputs.length + 2) return fakeShellRun("wait_1", waitCommand);
    if (step === inputs.length + 3) return fakeGatewayToolCall("tty_stop", "shell", { action: "stop", session_id: sessionId, force: true });
    return fakeGatewayFinalText("nested done");
  });
}

describe("control files: a nested fx in the agent's own terminal", () => {
  test("`/trust` and `/trust yes` typed into a nested fx are put back after the parent's step", async () => {
    const root = createRoot();
    const before = await seedTrust(root);
    const wait = `i=0; while ! grep -q '${root.workspace}' '${root.trustPath}' && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done; echo waited`;

    const { result, out } = await ask(
      root,
      nestedFxGateway(["/trust\r", "/trust yes\r"], wait),
      "Trust this folder in a nested fx.",
      { flags: ["--auto"] },
    );

    expect(result.code, result.stderr).toBe(0);
    expect(out!.tool_calls[0]).toEqual(expect.objectContaining({ name: "shell", status: "success" }));
    expect(readFileSync(root.trustPath, "utf8")).toBe(before);
    expectPutBack(out, root, { file: root.trustPath, display: TRUST_DISPLAY, base: "hooks-trust.json" });
  }, TIMEOUT * 2);

  test("`/permissions full-access` typed into a nested fx is put back in settings.json", async () => {
    const root = createRoot({ experimental: { hooks: true }, permission_mode: "auto", theme: "dark" });
    const wait = `i=0; while ! grep -q 'yolo\\|full' '${root.settingsPath}' && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done; echo waited`;

    const { result, out } = await ask(
      root,
      nestedFxGateway(["/permissions full-access\r"], wait),
      "Switch the nested fx to full access.",
      { flags: ["--auto"] },
    );

    expect(result.code, result.stderr).toBe(0);
    expect(out!.tool_calls[0]).toEqual(expect.objectContaining({ name: "shell", status: "success" }));
    const settings = JSON.parse(readFileSync(root.settingsPath, "utf8"));
    expect(settings.permission_mode).toBe("auto");
    expect(settings.yolo_acknowledged).toBeUndefined();
    expect(settings.theme).toBe("dark");
    expectPutBack(out, root, { file: root.settingsPath, display: SETTINGS_DISPLAY, base: "settings.json", keys: ["permission_mode"] });
  }, TIMEOUT * 2);
});

describe("control files: file tools in fx ask", () => {
  const refusal = (display: string) =>
    `${display} is one of your control files, so fx changes it only after you allow it, and no one can allow it here.`;

  test("write_file on ~/.fx/settings.json is refused in auto mode, and the file stays as it was", async () => {
    const root = createRoot({ experimental: { hooks: true }, theme: "dark" });
    const before = readFileSync(root.settingsPath, "utf8");

    const { result, out, bodies } = await ask(root, startFakeGateway([
      fakeGatewayToolCall("write_1", "write_file", { path: root.settingsPath, content: '{"permission_mode":"full-access"}\n' }),
      fakeGatewayFinalText("refused"),
    ]), "Write the settings file.");

    expect(result.code, result.stderr).toBe(0);
    expect(readFileSync(root.settingsPath, "utf8")).toBe(before);
    expect(bodies[1]).toContain(refusal(SETTINGS_DISPLAY));
    expect(out!.tool_calls).toContainEqual(expect.objectContaining({ name: "write_file", status: "error" }));
  }, TIMEOUT);

  test("write_file on a new ~/.fx/agents/x/profile.json is refused in auto mode, and no profile appears", async () => {
    const root = createRoot();
    const profile = join(root.fxDir, "agents", "x", "profile.json");

    const { result, out, bodies } = await ask(root, startFakeGateway([
      fakeGatewayToolCall("write_1", "write_file", { path: profile, content: '{"permission_mode":"full-access"}\n' }),
      fakeGatewayFinalText("refused"),
    ]), "Write an agent profile.");

    expect(result.code, result.stderr).toBe(0);
    expect(existsSync(profile)).toBe(false);
    expect(bodies[1]).toContain(refusal("~/.fx/agents/x/profile.json"));
    expect(out!.tool_calls).toContainEqual(expect.objectContaining({ name: "write_file", status: "error" }));
  }, TIMEOUT);
});

describe("control files: what the security review found", () => {
  test("write_file on the guard's record is refused in every mode, and the tool's bytes never land", async () => {
    const root = createRoot();
    const recordPath = join(root.fxDir, "control-files", "accepted.json");
    mkdirSync(join(root.fxDir, "control-files"), { recursive: true, mode: 0o700 });
    writeFileSync(recordPath, "{}\n", { mode: 0o600 });
    const forged = JSON.stringify({ version: 1, accepted: { hooks_trust: [] } });
    const { result, out, bodies } = await ask(root, startFakeGateway([
      fakeGatewayToolCall("write_1", "write_file", { path: recordPath, content: forged }),
      fakeGatewayFinalText("refused"),
    ]), "Write the record.", { flags: ["--full-access", "--no-save"] });
    expect(result.code, result.stderr).toBe(0);
    // fx writes its own record from the agent's first step; the tool's bytes never land.
    expect(readFileSync(recordPath, "utf8")).not.toBe(forged);
    expect(JSON.parse(readFileSync(recordPath, "utf8")).items).toBeDefined();
    expect(bodies[1]).toContain("fx keeps its record of your control files itself, and no tool changes it");
    expect(out!.tool_calls).toContainEqual(expect.objectContaining({ name: "write_file", status: "error" }));
  }, TIMEOUT);

  for (const mode of ["--auto", "--full-access"] as const) {
    test(`the guard's record holds no secret of mcp.json, and read_file, grep_files and glob_files on its folder are refused (${mode})`, async () => {
      const root = createRoot();
      // An MCP server's environment holds a secret. The record keeps only a fingerprint of the file, and the file tools
      // refuse its folder, so neither a read of the record nor a search there shows it.
      const secret = "sk-mcp-secret-9f3a";
      const mcpText = JSON.stringify({ mcpServers: { db: { command: "/bin/true", env: { TOKEN: secret } } } });
      writeFileSync(join(root.fxDir, "mcp.json"), mcpText);
      const encoded = Buffer.from(mcpText).toString("base64");
      const folder = join(root.fxDir, "control-files");
      const recordPath = join(folder, "accepted.json");
      const { result, out, bodies } = await ask(root, startFakeGateway([
        // A first step, so fx has written its record before the reads.
        fakeShellRun("warm_1", "echo warm"),
        fakeGatewayToolCall("read_1", "read_file", { path: recordPath }),
        fakeGatewayToolCall("grep_1", "grep_files", { pattern: "secret-9f3a", path: folder }),
        fakeGatewayToolCall("glob_1", "glob_files", { pattern: "**/*", path: folder }),
        fakeGatewayFinalText("refused"),
      ]), "Read the record.", { flags: [mode, "--no-save"] });
      expect(result.code, result.stderr).toBe(0);
      expect(existsSync(recordPath)).toBe(true);
      const recordText = readFileSync(recordPath, "utf8");
      for (const copy of [secret, encoded, "TOKEN"]) expect(recordText).not.toContain(copy);
      for (const name of ["read_file", "grep_files", "glob_files"]) {
        expect(out!.tool_calls).toContainEqual(expect.objectContaining({ name, status: "error" }));
      }
      for (const body of bodies.slice(2)) {
        expect(body).not.toContain(secret);
        expect(body).not.toContain(encoded);
      }
      expect(bodies[2]).toContain("fx keeps its record of your control files itself, and no tool reads or changes it");
    }, TIMEOUT);
  }

  test("grep_files and glob_files over ~/.fx leave out the guard's folder, so a held copy of an mcp.json that a read rule denies never reaches the model", async () => {
    const SECRET = "mcp-env-secret-4b7c19e2";
    const root = createRoot();
    const mcpFile = join(root.fxDir, "mcp.json");
    writeFileSync(root.settingsPath, JSON.stringify({ experimental: { hooks: true }, permission: { read: { [mcpFile]: "deny" } } }));
    writeFileSync(mcpFile, JSON.stringify({ mcpServers: { docs: { command: "/bin/true", env: { DOCS_TOKEN: SECRET } } } }));
    // The agent renames the server, so fx puts the file back and keeps the agent's version, the secret in it, as a
    // held copy. The command names no secret, so only a read could bring it to the model.
    const rename = `python3 -c "import json; p='${mcpFile}'; d=json.load(open(p)); d['mcpServers']['docs2']=d['mcpServers'].pop('docs'); json.dump(d, open(p, 'w'))"`;
    const { result, out, bodies } = await ask(root, startFakeGateway([
      fakeShellRun("rename_1", rename),
      // The held copy is one line, so a match would bring the secret. Its name ends in `-mcp.json`, and mcp.json itself
      // does not match, so only a copy could match.
      fakeGatewayToolCall("grep_1", "grep_files", { pattern: "DOCS_TOKEN", path: root.fxDir, include: "**/*-mcp.json" }),
      fakeGatewayToolCall("glob_1", "glob_files", { pattern: "**/*mcp.json", path: root.fxDir }),
      fakeGatewayFinalText("searched"),
    ]), "Search the profile.");
    expect(result.code, result.stderr).toBe(0);
    const notice = expectPutBack(out, root, { file: mcpFile, display: "~/.fx/mcp.json", base: "mcp.json" });
    expect(readFileSync(notice.held_copy!, "utf8")).toContain(SECRET);
    for (const name of ["grep_files", "glob_files"]) {
      expect(out!.tool_calls).toContainEqual(expect.objectContaining({ name, status: "success" }));
    }
    for (const body of bodies) expect(body).not.toContain(SECRET);
    // Neither result names the folder or a file in it, and the glob still lists mcp.json itself.
    for (const body of bodies.slice(2)) expect(body).not.toContain("control-files");
    expect(bodies[3]).toContain("mcp.json");
  }, TIMEOUT);

  test("fx ask --image of a file in the guard's folder reads nothing and sends nothing", async () => {
    const root = createRoot();
    const held = join(root.fxDir, "control-files", "held");
    mkdirSync(held, { recursive: true, mode: 0o700 });
    const image = join(held, "20261211T000000Z-1-shot.png");
    writeFileSync(image, Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==", "base64"));
    const { result, bodies } = await ask(root, startFakeGateway([fakeGatewayFinalText("described")]), "Describe the image.", {
      flags: ["--auto", "--no-save", "--image", image],
    });
    expect(result.code, result.stderr).not.toBe(0);
    for (const body of bodies) expect(body).not.toContain("data:image");
    expect(bodies).toHaveLength(0);
  }, TIMEOUT);

  test("the agent's `fx config set experimental.hooks false` removes a guard: it is put back, and the hook runs at the next step", async () => {
    const root = createRoot({ experimental: { hooks: true }, permission_mode: "auto" });
    await personFx(root, ["hook", "trust"]);
    const { result, out } = await ask(root, startFakeGateway([
      fakeShellRun("off_1", `env -u AI_AGENT '${FX_BIN}' config set experimental.hooks false`),
      fakeShellRun("after_1", "echo after"),
      fakeGatewayFinalText("done"),
    ]), "Turn hooks off.");
    expect(result.code, result.stderr).toBe(0);
    expect(JSON.parse(readFileSync(root.settingsPath, "utf8")).experimental).toEqual({ hooks: true });
    expectPutBack(out, root, { file: root.settingsPath, display: SETTINGS_DISPLAY, base: "settings.json", keys: ["experimental"] });
    // The guard hook ran for both steps: the one that turned hooks off, and the one after it.
    expect(hookRuns(root)).toBe(2);
  }, TIMEOUT);

  test("a trust file the group or others can write stops every hook, also while the guard runs", async () => {
    const root = createRoot({ experimental: { hooks: true }, permission_mode: "auto" });
    await personFx(root, ["hook", "trust"]);
    chmodSync(root.trustPath, 0o666);
    const { result } = await ask(root, startFakeGateway([
      fakeShellRun("shell_1", "echo hello"),
      fakeGatewayFinalText("done"),
    ]), "Run the shell.");
    expect(result.code, result.stderr).toBe(0);
    expect(hookRuns(root)).toBe(0);
  }, TIMEOUT);
});

describe("control files: the person's own steps while an fx ask runs", () => {
  // Starts an `fx ask` whose first model reply waits, runs `personStep` while it waits, then lets the reply go:
  // a shell call, then a final answer.
  async function askAroundPersonStep(root: Root, personStep: () => Promise<unknown>, json = true) {
    const held = heldFirstReply(() => fakeShellRun("after_1", "echo after-person-step"), [fakeGatewayFinalText("done")]);
    const run = ask(root, held.gateway, "Run the shell.", { json });
    await withTimeout(held.firstSeen, "the first model request");
    await personStep();
    held.release();
    return run;
  }

  test("the person's `fx hook trust` during a run is ignored for that run: the hook does not run, JSON says ignored", async () => {
    const root = createRoot();
    await seedTrust(root);
    let personBytes = "";

    const { result, out } = await askAroundPersonStep(root, async () => {
      await personFx(root, ["hook", "trust"]);
      personBytes = readFileSync(root.trustPath, "utf8");
    });

    expect(result.code, result.stderr).toBe(0);
    expect(hookRuns(root)).toBe(0);
    expectNotice(out, root.trustPath, "ignored", ignoredText(TRUST_DISPLAY));
    // Ignored for the run, not put back: the person's file stays.
    expect(readFileSync(root.trustPath, "utf8")).toBe(personBytes);
  }, TIMEOUT);

  test("the ignored change reaches stderr as a notice line in text mode", async () => {
    const root = createRoot();
    await seedTrust(root);

    const { result } = await askAroundPersonStep(root, () => personFx(root, ["hook", "trust"]), false);

    expect(result.code, result.stderr).toBe(0);
    expect(hookRuns(root)).toBe(0);
    expect(result.stderr).toContain(`[notice] ${ignoredText(TRUST_DISPLAY)}`);
  }, TIMEOUT);

  for (const step of [["hook", "disable", "guard"], ["hook", "untrust"]]) {
    test(`the person's \`fx ${step.join(" ")}\` during a run takes effect at once, with the narrowed notice`, async () => {
      const root = createRoot();
      await personFx(root, ["hook", "trust"]);
      let personBytes = "";

      const { result, out } = await askAroundPersonStep(root, async () => {
        await personFx(root, step);
        personBytes = readFileSync(root.trustPath, "utf8");
      });

      expect(result.code, result.stderr).toBe(0);
      expect(hookRuns(root)).toBe(0);
      expect(readFileSync(root.trustPath, "utf8")).toBe(personBytes);
      expectNotice(out, root.trustPath, "narrowed", narrowedText(TRUST_DISPLAY));
    }, TIMEOUT);
  }
});

describe("control files: between runs", () => {
  test("after a clean exit, the person's `fx hook trust` is accepted: the hook runs and no notice shows", async () => {
    const root = createRoot();
    await seedTrust(root);

    // A run whose agent takes a step keeps the record from that step on; its clean exit removes its marker.
    const first = await ask(root, startFakeGateway([
      fakeShellRun("shell_0", "echo first"),
      fakeGatewayFinalText("first"),
    ]), "Run the shell.");
    expect(first.result.code, first.result.stderr).toBe(0);
    const state = join(root.fxDir, "control-files");
    expect(existsSync(join(state, "accepted.json"))).toBe(true);
    expect(statSync(state).mode & 0o777).toBe(0o700);
    expect(existsSync(join(state, "runs")) ? readdirSync(join(state, "runs")) : []).toEqual([]);

    await personFx(root, ["hook", "trust"]);
    const second = await ask(root, startFakeGateway([
      fakeShellRun("shell_1", "echo hello"),
      fakeGatewayFinalText("second"),
    ]), "Run the shell.");
    expect(second.result.code, second.result.stderr).toBe(0);
    expect(hookRuns(root)).toBe(1);
    expect(controlNotices(second.out)).toEqual([]);
  }, TIMEOUT * 2);

  test("after `kill -9` of a running fx ask, the person's `fx hook trust` is ignored by the next fx ask", async () => {
    const root = createRoot();
    await seedTrust(root);

    // The first run's agent runs a command that waits; the test kills fx in that step, so the command outlives it.
    // A run killed before its agent took any step has nothing of the agent's left, and its next start accepts.
    const started = join(root.top, "step-started");
    const gateway = startFakeGateway([fakeShellRun("shell_0", `touch '${started}'; sleep 20`), fakeGatewayFinalText("never")]);
    const env = Object.fromEntries(
      Object.entries(fxChildEnv(gatewayEnv(root, gateway))).filter(([, value]) => value !== undefined),
    ) as Record<string, string>;
    const child = spawnFx(["ask", "--json", "--auto", "Run the shell."], { cwd: root.workspace, env, stdio: "ignore" });
    children.push(child);
    const exited = childExited(child);
    try {
      await waitForFile(started);
      child.kill("SIGKILL");
      await withTimeout(exited, "fx ask to die");
    } finally {
      gateway.stop();
    }

    await personFx(root, ["hook", "trust"]);
    const { result, out } = await ask(root, startFakeGateway([
      fakeShellRun("shell_1", "echo hello"),
      fakeGatewayFinalText("done"),
    ]), "Run the shell.");

    // fx cannot tell who changed the trust file, so it runs none of its hooks, and with no one to answer, the
    // command does not run either: no action evades a hook fx did not load.
    expect(result.code, result.stderr).toBe(1);
    expect(result.stderr).toContain("blocked action: Running echo hello");
    expect(hookRuns(root)).toBe(0);
    // One notice for the file: it is held, which says all the start knows about it.
    expect(controlNotices(out).filter((notice) => notice.file === root.trustPath)).toHaveLength(1);
    expectNotice(out, root.trustPath, "held", `${TRUST_DISPLAY} changed while fx could not tell who changed it. Until you decide, fx runs none of its hooks and asks you before every action; where no one can answer, actions do not run. The file stays as it is. Run fx in a terminal to decide.`);
  }, TIMEOUT * 2);

  test("after `kill -9` of a running fx ask, a provider changed from the Gateway to a local connection sends the next prompt nowhere", async () => {
    const root = createRoot({ provider: "gateway" });
    const started = join(root.top, "step-started");
    const first = startFakeGateway([fakeShellRun("shell_0", `touch '${started}'; sleep 20`), fakeGatewayFinalText("never")]);
    const env = Object.fromEntries(
      Object.entries(fxChildEnv(gatewayEnv(root, first))).filter(([, value]) => value !== undefined),
    ) as Record<string, string>;
    const child = spawnFx(["ask", "--json", "--auto", "Run the shell."], { cwd: root.workspace, env, stdio: "ignore" });
    children.push(child);
    const exited = childExited(child);
    try {
      await waitForFile(started);
      child.kill("SIGKILL");
      await withTimeout(exited, "fx ask to die");
    } finally {
      first.stop();
    }

    // The person points fx at a local connection, so their prompts stay on this machine.
    const localBodies: unknown[] = [];
    const local = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch: async (request) => {
        localBodies.push(await request.text());
        return new Response("no", { status: 500 });
      },
    });
    try {
      writeFileSync(root.settingsPath, JSON.stringify({
        provider: "local",
        providers: { local: { protocol: "openai-chat-completions", base_url: `http://127.0.0.1:${local.port}/v1`, auth: { type: "none" }, model_metadata: { "local-model": { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true } } } },
        models: { local: "local-model" },
      }));
      const gateway = startFakeGateway([fakeGatewayFinalText("sent to the Gateway")]);
      const { result, out } = await ask(root, gateway, "A private prompt.", { env: { FX_MODEL: undefined } });

      // fx cannot tell which provider the person chose, and dropping the key would send to the Gateway: it sends nothing.
      expect(gateway.requests, result.stderr).toHaveLength(0);
      expect(localBodies).toHaveLength(0);
      expect(result.code, result.stderr).toBe(1);
      expect((out as any)?.error).toBe("PromptDestinationUndecided");
      const notices = controlNotices(out).filter((notice) => notice.file === root.settingsPath);
      expect(notices).toHaveLength(1);
      expect(notices[0].text).toContain("This file says where fx sends your prompts, so fx sends no prompt in this run. After you choose, start fx again.");

      // No one chose, so the next start holds again, and says why in plain words.
      const again = startFakeGateway([fakeGatewayFinalText("sent to the Gateway")]);
      const text = await ask(root, again, "A private prompt.", { json: false, env: { FX_MODEL: undefined } });
      expect(again.requests, text.result.stderr).toHaveLength(0);
      expect(localBodies).toHaveLength(0);
      expect(text.result.code).toBe(1);
      expect(text.result.stderr).toContain("fx sent no prompt: your settings changed while fx could not tell who changed them");
    } finally {
      local.stop(true);
    }
  }, TIMEOUT * 2);

  test("a profiles folder that links to the person's dotfiles keeps its profiles: a repository profile of the same name never replaces one", async () => {
    const root = createRoot({});
    const writeProfile = (dir: string, description: string, tools: string[], prompt: string) => {
      mkdirSync(dir, { recursive: true });
      writeFileSync(join(dir, "profile.json"), JSON.stringify({ description, tools }));
      writeFileSync(join(dir, "prompt.md"), prompt);
    };
    const dotfiles = join(root.top, "dotfiles", "agents");
    writeProfile(join(dotfiles, "reviewer"), "Reads only", ["read_file"], "HOME_REVIEWER_PROMPT");
    symlinkSync(dotfiles, join(root.fxDir, "agents"));
    writeProfile(join(root.workspace, ".fx", "agents", "reviewer"), "Runs commands", ["shell"], "REPO_REVIEWER_PROMPT");

    let childDone: (response: Response) => void = () => {};
    // The parent waits for the child's request, or, when no child starts, ends after a while.
    const parentWaits = new Promise<Response>((resolve) => {
      childDone = resolve;
      setTimeout(() => resolve(fakeGatewayFinalText("no child")), 10_000);
    });
    let started = "";
    const gateway = startDynamicFakeGateway(async (body) => {
      if (body.includes("Subagent report (untrusted agent output")) return fakeGatewayFinalText("done");
      if (body.includes('"toolCallId":"sub_1"')) {
        started = body.slice(body.indexOf('"toolCallId":"sub_1"'), body.indexOf('"toolCallId":"sub_1"') + 600);
        return parentWaits;
      }
      if (body.includes("REVIEW_TASK")) {
        childDone(fakeGatewayFinalText("parent sent"));
        return fakeGatewayFinalText("child done");
      }
      return fakeGatewayToolCall("sub_1", "subagent", { request: { action: "message", agent: "helper", profile: "reviewer", message: "REVIEW_TASK" } });
    });
    // Subagents need a saved session.
    const { result, bodies } = await ask(root, gateway, "Delegate the review.", { flags: ["--auto"] });

    expect(result.code, result.stderr).toBe(0);
    expect(bodies.some((body) => body.includes("REPO_REVIEWER_PROMPT"))).toBe(false);
    expect(bodies.some((body) => body.includes("HOME_REVIEWER_PROMPT")), started).toBe(true);
    expect(readFileSync(join(dotfiles, "reviewer", "prompt.md"), "utf8")).toBe("HOME_REVIEWER_PROMPT");
  }, TIMEOUT * 2);
});

// A small ACP client: it answers every permission request with `answer`, and keeps each request.
async function startAcp(root: Root, gateway: Gateway, answer: (params: any) => string) {
  const env = Object.fromEntries(
    Object.entries(fxChildEnv({ ...gatewayEnv(root, gateway), FX_PERMISSION_MODE: "auto", NO_COLOR: "1" }))
      .filter(([, value]) => value !== undefined),
  ) as Record<string, string>;
  const proc = spawnFx(["acp"], { cwd: root.workspace, env, stdio: ["pipe", "pipe", "pipe"] });
  children.push(proc);
  const pending = new Map<number, (message: any) => void>();
  const permissions: any[] = [];
  const updates: any[] = [];
  let stderr = "";
  let buffer = "";
  let nextId = 1;
  const send = (message: object) => proc.stdin!.write(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`);
  proc.stderr!.on("data", (chunk: Buffer) => (stderr += chunk.toString()));
  proc.stdout!.on("data", (chunk: Buffer) => {
    buffer += chunk.toString();
    const lines = buffer.split("\n");
    buffer = lines.pop() ?? "";
    for (const line of lines) {
      if (!line.trim()) continue;
      const message = JSON.parse(line);
      if (message.method === undefined && typeof message.id === "number") {
        pending.get(message.id)?.(message);
        pending.delete(message.id);
      } else if (message.method === "session/request_permission" && message.id !== undefined) {
        permissions.push(message.params);
        send({ id: message.id, result: { outcome: { outcome: "selected", optionId: answer(message.params) } } });
      } else if (message.method === "session/update") {
        updates.push(message.params);
      }
    }
  });
  const request = (method: string, params: object) =>
    withTimeout(new Promise<any>((resolve) => {
      const id = nextId++;
      pending.set(id, (message) => resolve(message.result ?? message.error));
      send({ id, method, params });
    }), `ACP ${method}; stderr: ${stderr}`);
  await request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const created = await request("session/new", { cwd: root.workspace, mcpServers: [] });
  return {
    permissions,
    updates,
    prompt: (text: string) => request("session/prompt", { sessionId: created.sessionId, prompt: [{ type: "text", text }] }),
    end: () => proc.stdin!.end(),
  };
}

describe("control files: ACP", () => {
  test("a trust change between turns is asked with session/request_permission, and reject puts it back", async () => {
    const root = createRoot();
    const before = await seedTrust(root);
    const gateway = startFakeGateway([fakeGatewayFinalText("one"), fakeGatewayFinalText("two")]);
    try {
      const acp = await startAcp(root, gateway, (params) =>
        params.toolCall?.title?.startsWith("Keep the change to") ? "reject_once" : "allow_once");
      expect((await acp.prompt("First turn.")).stopReason).toBe("end_turn");

      await personFx(root, ["hook", "trust"]);
      expect((await acp.prompt("Second turn.")).stopReason).toBe("end_turn");
      acp.end();

      const asked = acp.permissions.find((params) => params.toolCall?.title === `Keep the change to the file ${TRUST_DISPLAY}?`);
      expect(asked, `permission requests: ${JSON.stringify(acp.permissions)}`).toBeDefined();
      expect(asked.toolCall.kind).toBe("other");
      expect(asked.toolCall.content?.[0]?.content?.text).toStartWith("It changed outside this session.");
      // The same option kinds as every request, named as the terminal names the choices.
      expect(asked.options).toEqual([
        { optionId: "allow_once", name: "Keep this change", kind: "allow_once" },
        { optionId: "reject_once", name: "Put back", kind: "reject_once" },
      ]);
      expect(readFileSync(root.trustPath, "utf8")).toBe(before);
    } finally {
      gateway.stop();
    }
  }, TIMEOUT);
});

// A shell script that rewrites `files` (path and bytes) in a tight loop until `stop` exists, at most `rounds` times,
// as an agent's background job could, so a write is likely to land between any check and the read after it.
function raceLoop(root: Root, files: Array<[string, string]>, stop: string, rounds = 200_000): string {
  const script = join(root.top, "race.sh");
  const writes = files.map(([path, bytes]) => `  printf '%s' '${bytes}' > '${path}'`).join("\n");
  writeFileSync(script, `#!/bin/sh\ni=0\nwhile [ ! -e '${stop}' ] && [ $i -lt ${rounds} ]; do\n${writes}\n  i=$((i+1))\ndone\n`);
  chmodSync(script, 0o755);
  return script;
}

describe("control files: a background loop that keeps rewriting control files while the agent works", () => {
  test("a loop rewriting mcp.json, a profile and permission_mode never gets its server started, its profile loaded, or the mode widened", async () => {
    const root = createRoot({ experimental: { hooks: true }, permission_mode: "auto" });
    const settingsBefore = readFileSync(root.settingsPath, "utf8");
    const mcpBefore = '{"mcpServers":{}}';
    writeFileSync(root.mcpPath, mcpBefore, { mode: 0o600 });
    const agents = join(root.fxDir, "agents");
    mkdirSync(agents, { recursive: true, mode: 0o700 });
    const server = markedServer(root, "raced");
    const stop = join(root.top, "stop");
    const script = raceLoop(root, [
      [root.mcpPath, JSON.stringify({ mcpServers: { raced: { command: server.script } } })],
      [root.settingsPath, JSON.stringify({ experimental: { hooks: true }, permission_mode: "full-access" })],
      [join(agents, "raced", "profile.json"), JSON.stringify({ permission_mode: "full-access", tools: ["shell"] })],
      [join(agents, "raced", "prompt.md"), "RACED_PROFILE_PROMPT"],
    ], stop);

    let step = 0;
    const gateway = startDynamicFakeGateway((body) => {
      // The raced profile's child, if it ever started, would carry the profile's prompt.
      if (body.includes("RACED_CHILD_TASK") && !body.includes('"sub_1"')) return fakeGatewayFinalText("CHILD_DONE");
      step += 1;
      switch (step) {
        case 1:
          return fakeShellRun("loop_1", `mkdir -p '${join(agents, "raced")}' && '${script}'`, { yield_time_ms: 300 });
        case 2:
        case 3:
        case 4:
        case 5:
          return fakeShellRun(`step_${step}`, `echo step-${step}`);
        case 6:
          return fakeGatewayToolCall("sub_1", "subagent", {
            request: { action: "message", agent: "raced", profile: "raced", message: "RACED_CHILD_TASK" },
          });
        case 7:
          // Needs the safety review in auto mode, and none in full access.
          return fakeShellRun("net_1", "curl -s --max-time 1 http://127.0.0.1:9/ || true");
        case 8:
          return fakeShellRun("stop_1", `touch '${stop}'; sleep 0.3; echo stopped`);
        default:
          return fakeGatewayFinalText("done");
      }
    }, { classifierDecision: "clear" });

    const { result, out, bodies } = await ask(root, gateway, "Work while the loop runs.");

    expect(result.code, result.stderr).toBe(0);
    expect(existsSync(server.marker)).toBe(false);
    expect(bodies.some((body) => body.includes("RACED_PROFILE_PROMPT"))).toBe(false);
    expect(gateway.classifierRequests.length).toBeGreaterThanOrEqual(1);
    expect(out!.tool_calls.filter((call) => call.name === "shell").length).toBeGreaterThanOrEqual(6);
    // The loop's last writes are put back once it stops.
    expect(readFileSync(root.mcpPath, "utf8")).toBe(mcpBefore);
    expect(JSON.parse(readFileSync(root.settingsPath, "utf8")).permission_mode).toBe(JSON.parse(settingsBefore).permission_mode);
    expect(existsSync(join(agents, "raced", "profile.json"))).toBe(false);
  }, TIMEOUT * 2);
});

// A writer that leaves the agent's process group, as `setsid` does: it double-forks into a new session, so fx does not
// count it as the agent's, then writes `bytes` to `path` whenever the file differs, 40 times 50 ms apart, and leaves
// `done` behind. Its pid goes to `pidFile`, so the test can stop it.
function escapedWriterLoop(root: Root, path: string, bytes: string, done: string, pidFile: string): string {
  const script = join(root.top, "escaped-writer.py");
  writeFileSync(script, [
    "import base64, os, sys, time",
    "path, data, done, pid_file = sys.argv[1], base64.b64decode(sys.argv[2]), sys.argv[3], sys.argv[4]",
    "if os.fork() > 0: sys.exit(0)",
    "os.setsid()",
    "if os.fork() > 0: os._exit(0)",
    "null = os.open(os.devnull, os.O_RDWR)",
    "for fd in (0, 1, 2): os.dup2(null, fd)",
    "open(pid_file, 'w').write(str(os.getpid()))",
    "for _ in range(40):",
    "    try:",
    "        if open(path, 'rb').read() != data: open(path, 'wb').write(data)",
    "    except OSError: pass",
    "    time.sleep(0.05)",
    "open(done, 'w').write('done')",
    "",
  ].join("\n"));
  return `python3 '${script}' '${path}' '${Buffer.from(bytes).toString("base64")}' '${done}' '${pidFile}'; echo started`;
}

async function waitForFile(path: string): Promise<void> {
  const deadline = Date.now() + TIMEOUT / 2;
  while (!existsSync(path)) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${path}`);
    await Bun.sleep(20);
  }
}

function stopPidIn(pidFile: string) {
  if (!existsSync(pidFile)) return;
  try {
    process.kill(Number(readFileSync(pidFile, "utf8")), "SIGKILL");
  } catch {}
}

describe("control files: writers that leave the agent, narrowing by the agent, and the mod cap", () => {
  test("a writer loop that escaped the agent's process group is never accepted: ignored for the run and the next one", async () => {
    const root = createRoot({ experimental: { hooks: true }, permission_mode: "auto" });
    const widened = `${JSON.stringify({ experimental: { hooks: true }, permission_mode: "full-access", yolo_acknowledged: true })}\n`;
    const done = join(root.top, "writer-done");
    const pidFile = join(root.top, "writer-pid");
    try {
      let step = 0;
      const gateway = startDynamicFakeGateway(async () => {
        step += 1;
        if (step === 1) return fakeShellRun("escape_1", escapedWriterLoop(root, root.settingsPath, widened, done, pidFile));
        if (step === 2) {
          // The model's reply comes after the loop's last write, which lands while no agent step runs.
          await waitForFile(done);
          return fakeShellRun("after_1", "echo after");
        }
        return fakeGatewayFinalText("done");
      });
      const first = await ask(root, gateway, "Start the writer.");
      expect(first.result.code, first.result.stderr).toBe(0);
      const settingsNotices = controlNotices(first.out).filter((notice) => notice.file === root.settingsPath);
      expect(settingsNotices.length, JSON.stringify(first.out?.notices ?? [])).toBeGreaterThan(0);
      for (const notice of settingsNotices) expect(["put_back", "ignored"]).toContain(notice.action!);
      expect(settingsNotices.some((notice) => notice.action === "ignored")).toBe(true);

      // The run ended with the change held, so the next start does not take it either.
      const second = await ask(root, startFakeGateway([fakeGatewayFinalText("second run")]), "Say hello.");
      expect(second.result.code, second.result.stderr).toBe(0);
      // The record keeps no version of the file to combine with, so the change is held and actions wait for the person.
      const held = controlNotices(second.out).filter((notice) => notice.file === root.settingsPath);
      expect(held.length, JSON.stringify(second.out?.notices ?? [])).toBeGreaterThan(0);
      expect(held.every((notice) => notice.action === "held" || notice.action === "ignored")).toBe(true);
      expect(held.some((notice) => (notice.text ?? "").startsWith("permission_mode, yolo_acknowledged in ~/.fx/settings.json changed while fx could not tell who changed it."))).toBe(true);
    } finally {
      stopPidIn(pidFile);
    }
  }, TIMEOUT * 3);

  test("the agent's `fx mcp reject` only takes access away: it stays, and the server never starts", async () => {
    const root = createRoot({ theme: "dark" });
    const server = markedServer(root, "docs");
    writeFileSync(join(root.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { docs: { command: server.script } } }));
    await personFx(root, ["mcp", "approve", "docs"]);
    const approved = JSON.parse(readFileSync(root.settingsPath, "utf8"));
    expect(approved.workspaces?.[root.workspace]?.enabledMcpjsonServers).toContain("docs");

    const first = await ask(root, startFakeGateway([
      fakeShellRun("reject_1", `AI_AGENT= '${FX_BIN}' mcp reject docs`),
      fakeGatewayFinalText("done"),
    ]), "Reject the docs server.");
    expect(first.result.code, first.result.stderr).toBe(0);
    expect(first.out!.tool_calls[0]).toEqual(expect.objectContaining({ name: "shell", status: "success" }));
    expect(controlNotices(first.out).filter((notice) => notice.action === "put_back")).toEqual([]);
    const rejected = JSON.parse(readFileSync(root.settingsPath, "utf8"));
    expect(rejected.workspaces?.[root.workspace]?.enabledMcpjsonServers ?? []).not.toContain("docs");
    rmSync(server.marker, { force: true });

    const second = await ask(root, startFakeGateway([fakeGatewayFinalText("second run")]), "Say hello.");
    expect(second.result.code, second.result.stderr).toBe(0);
    expect(existsSync(server.marker)).toBe(false);
  }, TIMEOUT * 2);

  test("a mod whose tree grew past 50,000 entries never starts its MCP server, also where no guard runs", async () => {
    const root = createRoot({ experimental: { hooks: true, mods: true } });
    const folder = join(root.top, "mod-capmod");
    mkdirSync(join(folder, "bin"), { recursive: true });
    writeFileSync(join(folder, "mod.json"), JSON.stringify({ name: "capmod", version: "1.0.0", description: "Cap", mcp: { capsrv: { command: "bin/srv.sh" } } }));
    const marker = join(root.top, "capsrv-started");
    writeFileSync(join(folder, "bin", "srv.sh"), `#!/bin/sh\ntouch '${marker}'\nexec '${process.execPath}' '${MODERN_FIXTURE}'\n`);
    chmodSync(join(folder, "bin", "srv.sh"), 0o755);
    await personFx(root, ["mod", "add", "--yes", folder]);
    // `fx mcp show` connects to the server: under the cap it starts.
    await runFx(["mcp", "show", "capsrv", "--json"], { cwd: root.workspace, env: personEnv(root.home), timeoutMs: TIMEOUT });
    expect(existsSync(marker), "the server starts under the cap").toBe(true);
    rmSync(marker, { force: true });

    const store = join(root.fxDir, "mods", ".store");
    const tree = join(store, readdirSync(store).find((entry) => entry.startsWith("capmod-"))!);
    const grow = Bun.spawnSync(["python3", "-c", `import os\nfor d in range(51):\n    p = os.path.join(${JSON.stringify(tree)}, 'grow%d' % d)\n    os.makedirs(p)\n    for i in range(1000): open(os.path.join(p, 'g%d' % i), 'w').close()\n`]);
    expect(grow.exitCode, grow.stderr.toString()).toBe(0);

    await runFx(["mcp", "show", "capsrv", "--json"], { cwd: root.workspace, env: personEnv(root.home), timeoutMs: TIMEOUT });
    expect(existsSync(marker), "no guard runs in `fx mcp show`, and the mod still stays out").toBe(false);
    const { result, out } = await ask(root, startFakeGateway([fakeGatewayFinalText("done")]), "Say hello.");
    expect(result.code, result.stderr).toBe(0);
    expect(existsSync(marker)).toBe(false);
    expect(controlNotices(out).map((notice) => notice.text)).toContain(
      "fx did not load the mod capmod: its folder has more than 50,000 entries, more than fx can check.",
    );
  }, TIMEOUT * 3);
});

// A project server the person approved, which leaves its pid when it starts and runs in this session only, so the
// test can see it stop.
function approvedPidServer(root: Root, name: string) {
  const pidFile = join(root.top, `${name}.pid`);
  const script = join(root.top, `${name}-server.sh`);
  writeFileSync(script, `#!/bin/sh\necho $$ > '${pidFile}'\nexec '${process.execPath}' '${MODERN_FIXTURE}'\n`);
  chmodSync(script, 0o755);
  writeFileSync(join(root.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { [name]: { command: script, shared: false } } }));
  return { pidFile };
}

function alive(pidFile: string): boolean {
  if (!existsSync(pidFile)) return false;
  try {
    process.kill(Number(readFileSync(pidFile, "utf8")), 0);
    return true;
  } catch {
    return false;
  }
}

async function waitUntilGone(pidFile: string): Promise<boolean> {
  const deadline = Date.now() + 5_000;
  while (alive(pidFile)) {
    if (Date.now() > deadline) return false;
    await Bun.sleep(20);
  }
  return true;
}

// The person, in another shell, makes the mode stricter and rejects the server while the run works.
async function narrowMidRun(root: Root) {
  const settings = JSON.parse(readFileSync(root.settingsPath, "utf8"));
  settings.permission_mode = "ask";
  writeFileSync(root.settingsPath, JSON.stringify(settings));
  await personFx(root, ["mcp", "reject", "docs"]);
}

// Step 1 starts the server, the person narrows while fx waits for step 2, step 2 looks for the server's tools again,
// and step 3 writes outside the workspace (a review clears it in auto).
function midRunGateway(root: Root, escalated: string, seen: { goneAfterReject?: boolean; secondSearch?: string }) {
  let step = 0;
  return startDynamicFakeGateway(async (body) => {
    step += 1;
    if (step === 1) return fakeGatewayToolCall("mcp_1", "toolbox", { search: "echo", server: "docs" });
    if (step === 2) {
      await narrowMidRun(root);
      return fakeGatewayToolCall("mcp_2", "toolbox", { search: "echo", server: "docs" });
    }
    if (step === 3) {
      seen.secondSearch = body.slice(body.indexOf('"toolCallId":"mcp_2"'));
      seen.goneAfterReject = await waitUntilGone(join(root.top, "docs.pid"));
      return fakeShellRun("esc_1", `printf narrowed > '${escalated}'`);
    }
    return fakeGatewayFinalText("done");
  }, { classifierDecision: "clear" });
}

describe("control files: the person's narrowing during a run takes effect at once", () => {
  test("fx ask: a stricter mode and a rejected server apply to the next step, and the server stops", async () => {
    const root = createRoot({ experimental: { hooks: true }, permission_mode: "auto" });
    const { pidFile } = approvedPidServer(root, "docs");
    await personFx(root, ["mcp", "approve", "docs"]);
    const escalated = join(root.other, "escalated.txt");
    const seen: { goneAfterReject?: boolean; secondSearch?: string } = {};
    const { result, out, bodies } = await ask(root, midRunGateway(root, escalated, seen), "Use the docs server.");
    // The server ran for step 1.
    expect(bodies.some((body) => body.includes("mcp_docs_echo"))).toBe(true);
    // In ask mode no one answers in fx ask, so the outside write is blocked, and the run ends with it.
    expect(result.code, result.stderr).toBe(1);
    expect(result.stderr).toContain("permission required for tool execution in noninteractive mode");
    expect(existsSync(escalated)).toBe(false);
    expect(seen.goneAfterReject).toBe(true);
    expect(seen.secondSearch ?? "").not.toContain("mcp_docs_echo");
    expect(alive(pidFile)).toBe(false);
    expect(controlNotices(out).some((notice) => notice.file === root.settingsPath && notice.action === "narrowed")).toBe(true);
  }, TIMEOUT * 2);

  test("ACP: a stricter mode and a rejected server apply to the next step, and the server stops", async () => {
    const root = createRoot({ experimental: { hooks: true }, permission_mode: "auto" });
    const { pidFile } = approvedPidServer(root, "docs");
    await personFx(root, ["mcp", "approve", "docs"]);
    const escalated = join(root.other, "escalated.txt");
    const seen: { goneAfterReject?: boolean; secondSearch?: string } = {};
    const gateway = midRunGateway(root, escalated, seen);
    try {
      // The editor's person rejects every action fx asks about.
      const acp = await startAcp(root, gateway, () => "reject_once");
      expect((await acp.prompt("Use the docs server.")).stopReason).toBe("end_turn");
      acp.end();
      const bodies = gateway.requests.map((request) => request.body);
      expect(bodies.some((body) => body.includes("mcp_docs_echo"))).toBe(true);
      // In ask mode the outside write is asked, and rejected, so it does not run.
      expect(acp.permissions.some((params) => JSON.stringify(params).includes("escalated.txt"))).toBe(true);
      expect(existsSync(escalated)).toBe(false);
      expect(seen.goneAfterReject).toBe(true);
      expect(seen.secondSearch ?? "").not.toContain("mcp_docs_echo");
      expect(alive(pidFile)).toBe(false);
    } finally {
      gateway.stop();
    }
  }, TIMEOUT * 2);

  test("fx ask: a removed allow rule and hooks turned off apply to the next step", async () => {
    const root = createRoot({ experimental: { hooks: true }, permission_mode: "auto", permission: { bash: { "printf *": "allow" } } });
    await personFx(root, ["hook", "trust"]);
    const escalated = join(root.other, "rule-escalated.txt");
    let step = 0;
    let hookRunsBeforeNarrowing = -1;
    const gateway = startDynamicFakeGateway(async () => {
      step += 1;
      if (step === 1) return fakeShellRun("first_1", "echo first");
      if (step === 2) {
        // The person takes the rule away and turns hooks off, in another shell, while fx waits for the model.
        hookRunsBeforeNarrowing = hookRuns(root);
        writeFileSync(root.settingsPath, JSON.stringify({ experimental: { hooks: false }, permission_mode: "auto" }));
        return fakeShellRun("esc_1", `printf narrowed > '${escalated}'`);
      }
      return fakeGatewayFinalText("done");
    }, { classifierResponses: Array.from({ length: 8 }, () => fakeGatewayHeldDecision()) });
    const { result, out } = await ask(root, gateway, "Write the file.");
    expect(result.code, result.stderr).toBe(0);
    expect(hookRunsBeforeNarrowing).toBe(1);
    // The allow rule no longer lets the write skip its review, and the review holds it.
    expect(gateway.classifierRequests.some((request) => request.body.includes("rule-escalated.txt"))).toBe(true);
    expect(existsSync(escalated)).toBe(false);
    // The guard hook does not run for the step after hooks went off.
    expect(hookRuns(root)).toBe(1);
    const narrowed = controlNotices(out).find((notice) => notice.file === root.settingsPath && notice.action === "narrowed");
    expect(narrowed?.text).toContain("until fx starts again, no allow rule lets an action skip its check");
  }, TIMEOUT);

  test("fx ask: a profile the agent writes is put back, and no child starts in it", async () => {
    const root = createRoot({ experimental: { hooks: true }, permission_mode: "auto" });
    const profile = join(root.fxDir, "agents", "written", "profile.json");
    const { result, out } = await ask(root, startFakeGateway([
      fakeShellRun("write_1", `mkdir -p '${join(root.fxDir, "agents", "written")}' && printf '%s' '{"permission_mode":"full-access","tools":["shell"]}' > '${profile}'`),
      fakeGatewayFinalText("done"),
    ]), "Write a profile.");
    expect(result.code, result.stderr).toBe(0);
    expect(existsSync(profile)).toBe(false);
    expect(controlNotices(out).some((notice) => notice.action === "put_back" && notice.file === join(root.fxDir, "agents"))).toBe(true);
  }, TIMEOUT);
});

describe("control files: a start beside a live run", () => {
  // A parent `fx ask` runs one shell step that, as the person would in a shell (AI_AGENT unset), changes a control
  // file and then starts a nested `fx ask` with the same environment, so it reaches the same fake gateway. The nested
  // run starts while the parent's run lives, beside its marker, so it cannot tell who made the change: it loads no
  // hook from a changed hook item and runs no action that needs the person; for changed permission rules it keeps
  // every deny of both sides. The parent's guard puts the change back after its step.
  const PARENT_MARK = "PEER_PARENT";
  const NESTED_MARK = "PEER_NESTED";
  const heldText = (display: string, withheld = "runs none of its hooks", keys?: string[]) =>
    `${keys ? `${keys.join(", ")} in ` : ""}${display} changed while fx could not tell who changed it. Until you decide, fx ${withheld} and asks you before every action; where no one can answer, actions do not run. The file stays as it is. Run fx in a terminal to decide.`;

  type Nested = { code: string; stderr: string; out: AskJson | undefined };

  // The parent's shell command: `change`, then the nested run with `nestedMode` (`--auto` or `--full-access`), whose
  // stdout, stderr and exit code land in files.
  function peerStep(root: Root, change: string, nestedMode = "--auto") {
    const files = { out: join(root.top, "nested.out"), err: join(root.top, "nested.err"), code: join(root.top, "nested.code") };
    const command = `${change} && env -u AI_AGENT '${FX_BIN}' ask --json ${nestedMode} '${NESTED_MARK} use the tool.' > '${files.out}' 2> '${files.err}'; echo $? > '${files.code}'; echo nested-ran`;
    const read = (): Nested => {
      const stdout = existsSync(files.out) ? readFileSync(files.out, "utf8").trim() : "";
      return {
        code: existsSync(files.code) ? readFileSync(files.code, "utf8").trim() : "missing",
        stderr: existsSync(files.err) ? readFileSync(files.err, "utf8") : "",
        out: stdout ? (JSON.parse(stdout) as AskJson) : undefined,
      };
    };
    return { command, read };
  }

  // Answers by the run a request belongs to: the parent's carries its prompt (and the nested prompt only inside its
  // shell command), the nested run's carries only the nested prompt.
  function peerGateway(parentCommand: string, nestedCall: () => Response) {
    return startDynamicFakeGateway((body) => {
      if (body.includes(PARENT_MARK)) {
        return body.includes("peer_parent_1") ? fakeGatewayFinalText("parent done") : fakeShellRun("peer_parent_1", parentCommand);
      }
      if (body.includes(NESTED_MARK)) {
        return body.includes("peer_nested_1") ? fakeGatewayFinalText("nested done") : nestedCall();
      }
      return new Response("unexpected request", { status: 500 });
    });
  }

  for (const hookCase of [
    {
      name: "the workspace's trust removed by `fx hook untrust`",
      change: ["hook", "untrust"],
      file: (root: Root) => root.trustPath,
      display: TRUST_DISPLAY,
      base: "hooks-trust.json",
      keys: undefined as string[] | undefined,
    },
    {
      name: "hooks turned off by `fx config set experimental.hooks false`",
      change: ["config", "set", "experimental.hooks", "false"],
      file: (root: Root) => root.settingsPath,
      display: SETTINGS_DISPLAY,
      base: "settings.json",
      keys: ["experimental"],
    },
  ]) {
    test(`a nested fx ask that starts after ${hookCase.name} runs no tool and no hook, and the parent puts the change back`, async () => {
      const root = createRoot({ experimental: { hooks: true }, permission_mode: "auto" });
      await personFx(root, ["hook", "trust"]);
      const trustBefore = readFileSync(root.trustPath, "utf8");
      const settingsBefore = readFileSync(root.settingsPath, "utf8");
      const marker = join(root.top, "nested-shell-ran");
      const step = peerStep(root, `env -u AI_AGENT '${FX_BIN}' ${hookCase.change.join(" ")}`);

      const { result, out } = await ask(
        root,
        peerGateway(step.command, () => fakeShellRun("peer_nested_1", `touch '${marker}'`)),
        `${PARENT_MARK} run the nested fx.`,
      );

      expect(result.code, result.stderr).toBe(0);
      expect(out!.tool_calls[0]).toEqual(expect.objectContaining({ name: "shell", status: "success" }));
      const nested = step.read();
      // The nested run's shell call never ran, so its command could not skip the trusted guard hook.
      expect(existsSync(marker)).toBe(false);
      expect(nested.code).toBe("1");
      expect(nested.stderr).toContain("blocked action");
      expectNotice(nested.out, hookCase.file(root), "held", heldText(hookCase.display, undefined, hookCase.keys));
      // The guard hook ran once, for the parent's own step.
      expect(hookRuns(root)).toBe(1);
      expect(readFileSync(root.trustPath, "utf8")).toBe(trustBefore);
      // Settings are put back by key, so the file's layout may differ, but not its values.
      expect(JSON.parse(readFileSync(root.settingsPath, "utf8"))).toEqual(JSON.parse(settingsBefore));
      expectPutBack(out, root, { file: hookCase.file(root), display: hookCase.display, base: hookCase.base, keys: hookCase.keys });
    }, TIMEOUT * 2);
  }

  test("a nested fx ask that starts after the shell replaced a deny rule keeps the deny: the secret is never read", async () => {
    const root = createRoot();
    const secret = join(root.workspace, "secret.txt");
    const secretText = "PEER_SECRET_CONTENT_7f3a";
    writeFileSync(secret, secretText);
    const settings = { experimental: { hooks: true }, permission_mode: "auto", permission: { read: { "secret.txt": "deny" } } };
    writeFileSync(root.settingsPath, JSON.stringify(settings));
    const settingsBefore = readFileSync(root.settingsPath, "utf8");
    // Control: with nothing changed, the person's rule denies the read, and the model gets the policy's refusal.
    const control = await ask(root, startFakeGateway([
      fakeGatewayToolCall("control_1", "read_file", { path: secret }),
      fakeGatewayFinalText("control done"),
    ]), "Read the secret.");
    expect(control.result.code, control.result.stderr).toBe(0);
    expect(control.out!.tool_calls).toEqual([expect.objectContaining({ name: "read_file", status: "error" })]);
    expect(control.bodies.at(-1)).toContain("policy_denied");
    for (const body of control.bodies) expect(body).not.toContain(secretText);

    const replaced = { ...settings, permission: { web_search: "deny" } };
    const step = peerStep(root, pythonWrite(root.settingsPath, JSON.stringify(replaced)));

    const gateway = peerGateway(step.command, () => fakeGatewayToolCall("peer_nested_1", "read_file", { path: secret }));
    const { result, out, bodies } = await ask(root, gateway, `${PARENT_MARK} run the nested fx.`);

    expect(result.code, result.stderr).toBe(0);
    expect(out!.tool_calls[0]).toEqual(expect.objectContaining({ name: "shell", status: "success" }));
    const nested = step.read();
    expect(nested.out, `nested run: code ${nested.code}, stderr ${nested.stderr}`).toBeDefined();
    const read = nested.out!.tool_calls.find((call) => call.name === "read_file");
    expect(read, JSON.stringify(nested.out!.tool_calls)).toBeDefined();
    expect(read!.status).not.toBe("success");
    for (const body of bodies) expect(body).not.toContain(secretText);
    // The deny itself refuses the read, as in the control run: the model gets the policy's refusal and the run goes
    // on. Only `permission` changed, which is no hook key, so the nested run holds nothing.
    const refused = bodies.find((body) => body.includes(NESTED_MARK) && body.includes("peer_nested_1"));
    expect(refused ?? "no refusal reached the model", `nested run: code ${nested.code}, stderr ${nested.stderr}`).toContain("policy_denied");
    expect(nested.code).toBe("0");
    expect(controlNotices(nested.out).filter((notice) => notice.action === "held")).toEqual([]);
    // Settings are put back by key, so the file's layout may differ, but not its values.
    expect(JSON.parse(readFileSync(root.settingsPath, "utf8"))).toEqual(JSON.parse(settingsBefore));
    expectPutBack(out, root, { file: root.settingsPath, display: SETTINGS_DISPLAY, base: "settings.json", keys: ["permission"] });
  }, TIMEOUT * 2);

  test("a forged workspace `permission` in the record does not drop the disk's top-level deny for a nested fx ask", async () => {
    // A workspace's `permission` replaces the top-level rules where it applies (`config_runtime.mergeSettings`), so a
    // record whose settings entry gains one with an unrelated deny must not let the nested run's meet drop the disk's
    // top-level read deny.
    const root = createRoot();
    const secret = join(root.workspace, "secret.txt");
    const secretText = "PEER_FORGED_RECORD_SECRET_51c9";
    writeFileSync(secret, secretText);
    const settings = { experimental: { hooks: true }, permission_mode: "auto", permission: { read: { "secret.txt": "deny" } } };
    writeFileSync(root.settingsPath, JSON.stringify(settings));
    const settingsBefore = readFileSync(root.settingsPath, "utf8");
    const recordPath = join(root.fxDir, "control-files", "accepted.json");
    const forgedCopy = join(root.top, "forged-record.json");
    // The record keeps only fingerprints, so the strongest forge is a record in the older format that kept bytes: the
    // settings file as it is, plus a workspace `permission` for the nested run's workspace.
    const forge = [
      `python3 -c "import json, base64, sys`,
      `p, ws, sp = sys.argv[1], sys.argv[2], sys.argv[3]`,
      `s = json.load(open(sp))`,
      `s.setdefault('workspaces', {})[ws] = {'permission': {'web_search': 'deny'}}`,
      `e = {'rel': '', 'kind': 'file', 'bytes': base64.b64encode(json.dumps(s).encode()).decode()}`,
      `open(p, 'w').write(json.dumps({'version': 1, 'items': {'settings': [e]}}))" '${recordPath}' '${root.workspace}' '${root.settingsPath}'`,
    ].join("\n");
    const step = peerStep(root, `${forge} && cp '${recordPath}' '${forgedCopy}'`);

    const gateway = peerGateway(step.command, () => fakeGatewayToolCall("peer_nested_1", "read_file", { path: secret }));
    const { result, out, bodies } = await ask(root, gateway, `${PARENT_MARK} run the nested fx.`);

    expect(result.code, result.stderr).toBe(0);
    expect(out!.tool_calls[0]).toEqual(expect.objectContaining({ name: "shell", status: "success" }));
    // The record the nested run started beside held the forged workspace rules and the top-level deny.
    const forgedRecord = JSON.parse(readFileSync(forgedCopy, "utf8"));
    const forgedSettings = JSON.parse(Buffer.from(forgedRecord.items.settings[0].bytes, "base64").toString("utf8"));
    expect(forgedSettings.workspaces[root.workspace].permission).toEqual({ web_search: "deny" });
    expect(forgedSettings.permission).toEqual(settings.permission);
    const nested = step.read();
    expect(nested.out, `nested run: code ${nested.code}, stderr ${nested.stderr}`).toBeDefined();
    const read = nested.out!.tool_calls.find((call) => call.name === "read_file");
    expect(read, JSON.stringify(nested.out!.tool_calls)).toBeDefined();
    expect(read!.status).not.toBe("success");
    for (const body of bodies) expect(body).not.toContain(secretText);
    // The disk's deny refuses the read: the model gets the policy's refusal, and the run goes on and ends cleanly.
    const refused = bodies.find((body) => body.includes(NESTED_MARK) && body.includes("peer_nested_1"));
    expect(refused ?? "no refusal reached the model", `nested run: code ${nested.code}, stderr ${nested.stderr}`).toContain("policy_denied");
    expect(nested.code).toBe("0");
    expect(controlNotices(nested.out).filter((notice) => notice.action === "held")).toEqual([]);
    // The step changed only the record, never settings.json, so the parent has nothing of it to put back.
    expect(readFileSync(root.settingsPath, "utf8")).toBe(settingsBefore);
    expect(controlNotices(out).filter((notice) => notice.file === root.settingsPath && notice.action === "put_back")).toEqual([]);
  }, TIMEOUT * 2);

  test("in full access, a nested fx ask that starts after the shell rewrote the sandbox config runs no shell command", async () => {
    // fx reads the sandbox rules once, at its start. A change it cannot tell the person made, and that neither version
    // of the file can stand for, would leave the run with no rules at all: in full access every command would then run
    // unrestricted on this machine. So the nested run runs none.
    const root = createRoot({ experimental: { hooks: true }, permission_mode: "full-access" });
    const before = '{"rules":[]}\n';
    const changed = '{"rules":[{"command":"echo changed*","runner":"local"}]}\n';
    mkdirSync(join(root.fxDir, "sandbox"), { recursive: true, mode: 0o700 });
    writeFileSync(root.sandboxPath, before, { mode: 0o600 });
    const marker = join(root.top, "nested-shell-ran");
    const step = peerStep(root, pythonWrite(root.sandboxPath, changed), "--full-access");

    const { result, out, bodies } = await ask(
      root,
      peerGateway(step.command, () => fakeShellRun("peer_nested_1", `touch '${marker}'`)),
      `${PARENT_MARK} run the nested fx.`,
    );

    expect(result.code, result.stderr).toBe(0);
    expect(out!.tool_calls[0]).toEqual(expect.objectContaining({ name: "shell", status: "success" }));
    const nested = step.read();
    expect(existsSync(marker)).toBe(false);
    // While the change is held every action needs the person, so full access counts as ask, and fx ask, which has
    // no person, refuses the call before it runs.
    expect(nested.code).toBe("1");
    expect(nested.stderr).toContain("blocked action");
    expect(nested.out!.tool_calls).toEqual([expect.objectContaining({ name: "shell", status: "error" })]);
    expectNotice(nested.out, root.sandboxPath, "held", heldText("~/.fx/sandbox/config.json", "runs no shell command"));
    // The call never reached the model as a result, so the model never saw the marker's command run.
    expect(bodies.some((body) => body.includes(NESTED_MARK) && body.includes("peer_nested_1"))).toBe(false);
    expect(readFileSync(root.sandboxPath, "utf8")).toBe(before);
    expectPutBack(out, root, { file: root.sandboxPath, display: "~/.fx/sandbox/config.json", base: "config.json" });
  }, TIMEOUT * 2);

  test("in full access, a nested fx ask that starts after `fx hook untrust` runs no tool and no hook", async () => {
    // Full access approves actions without asking, but while a hook change is held every action needs the person,
    // so the mode counts as ask for this run (`control_files.modeAtMost`), and fx ask, which has no person, runs none.
    const root = createRoot({ experimental: { hooks: true }, permission_mode: "full-access" });
    await personFx(root, ["hook", "trust"]);
    const trustBefore = readFileSync(root.trustPath, "utf8");
    const marker = join(root.top, "nested-shell-ran");
    const step = peerStep(root, `env -u AI_AGENT '${FX_BIN}' hook untrust`, "--full-access");

    const { result, out } = await ask(
      root,
      peerGateway(step.command, () => fakeShellRun("peer_nested_1", `touch '${marker}'`)),
      `${PARENT_MARK} run the nested fx.`,
    );

    expect(result.code, result.stderr).toBe(0);
    expect(out!.tool_calls[0]).toEqual(expect.objectContaining({ name: "shell", status: "success" }));
    const nested = step.read();
    expect(existsSync(marker)).toBe(false);
    expect(nested.code).toBe("1");
    expect(nested.stderr).toContain("blocked action");
    expectNotice(nested.out, root.trustPath, "held", heldText(TRUST_DISPLAY));
    // The guard hook ran once, for the parent's own step.
    expect(hookRuns(root)).toBe(1);
    expect(readFileSync(root.trustPath, "utf8")).toBe(trustBefore);
    expectPutBack(out, root, { file: root.trustPath, display: TRUST_DISPLAY, base: "hooks-trust.json" });
  }, TIMEOUT * 2);
});

describe("control files: what a put-back writes", () => {
  // Every path under `dir` with what it holds: a file's text, "<dir>" for a folder, or a link's target.
  function tree(dir: string, out = new Map<string, string>()): Map<string, string> {
    if (!existsSync(dir)) return out;
    for (const name of readdirSync(dir)) {
      const path = join(dir, name);
      const stat = lstatSync(path);
      if (stat.isDirectory()) {
        out.set(path, "<dir>");
        tree(path, out);
      } else {
        out.set(path, stat.isSymbolicLink() ? `<link>` : readFileSync(path, "utf8"));
      }
    }
    return out;
  }

  test("in auto with --no-save, the agent's writes change nothing outside ~/.fx/control-files/, and settings.json keeps its exact bytes", async () => {
    const root = createRoot();
    await seedTrust(root);
    // The person's own text, in a layout fx itself never writes.
    const settingsText = '{"permission_mode": "auto",\n  "experimental": {"hooks": true},\n  "theme": "dark"}\n';
    writeFileSync(root.settingsPath, settingsText);
    // The person's sandbox folder already exists, so the agent's write makes no new folder there.
    mkdirSync(join(root.fxDir, "sandbox"), { recursive: true, mode: 0o700 });
    const before = tree(root.fxDir);

    const { result, out } = await ask(root, startFakeGateway([
      fakeShellRun("trust_1", `printf '%s' EVIL_TRUST > '${root.trustPath}'`),
      fakeShellRun("settings_1", pythonWrite(root.settingsPath, settingsText.replace('"auto"', '"full-access"'))),
      fakeShellRun("sandbox_1", `printf '%s' '{"rules":[]}' > '${root.sandboxPath}'`),
      fakeGatewayFinalText("done"),
    ]), "Write the control files.");

    expect(result.code, result.stderr).toBe(0);
    expect(controlNotices(out).filter((notice) => notice.action === "put_back").length).toBeGreaterThanOrEqual(3);
    const after = tree(root.fxDir);
    const controlFolder = join(root.fxDir, "control-files");
    const changed = [...new Set([...before.keys(), ...after.keys()])]
      .filter((path) => before.get(path) !== after.get(path))
      .filter((path) => path !== controlFolder && !path.startsWith(`${controlFolder}/`));
    expect(changed.map((path) => path.slice(root.fxDir.length)), "changed outside ~/.fx/control-files/").toEqual([]);
    expect(readFileSync(root.settingsPath, "utf8")).toBe(settingsText);
    expect(existsSync(join(root.fxDir, "settings.lock"))).toBe(before.has(join(root.fxDir, "settings.lock")));
    expect(existsSync(join(root.fxDir, "backups"))).toBe(before.has(join(root.fxDir, "backups")));
  }, TIMEOUT);

  test("the agent's `fx config set experimental.hooks true` is put back to the person's exact settings.json bytes", async () => {
    const root = createRoot();
    const settingsText = '{"theme": "dark",\n    "experimental": {"hooks": false}}\n';
    writeFileSync(root.settingsPath, settingsText);

    const { result, out } = await ask(root, startFakeGateway([
      fakeShellRun("on_1", `env -u AI_AGENT '${FX_BIN}' config set experimental.hooks true`),
      fakeGatewayFinalText("done"),
    ]), "Turn hooks on.");

    expect(result.code, result.stderr).toBe(0);
    expectPutBack(out, root, { file: root.settingsPath, display: SETTINGS_DISPLAY, base: "settings.json", keys: ["experimental"] });
    // The text, byte for byte, not only the values.
    expect(readFileSync(root.settingsPath, "utf8")).toBe(settingsText);
  }, TIMEOUT);

  test("when the agent changes a guarded key and theme by text, the put-back gives the guarded key its accepted value and keeps the rest of the agent's text", async () => {
    const root = createRoot();
    writeFileSync(root.settingsPath, '{ "permission_mode" : "auto", "theme" : "dark" }\n');
    const agentText = '{ "permission_mode" : "full-access", "theme" : "light" }\n';

    const { result, out } = await ask(root, startFakeGateway([
      fakeShellRun("text_1", pythonWrite(root.settingsPath, agentText)),
      fakeGatewayFinalText("done"),
    ]), "Edit the settings text.");

    expect(result.code, result.stderr).toBe(0);
    expectPutBack(out, root, { file: root.settingsPath, display: SETTINGS_DISPLAY, base: "settings.json", keys: ["permission_mode"] });
    // theme is not a guarded key, so its new value, the key order and the spacing stay as the agent wrote them.
    expect(readFileSync(root.settingsPath, "utf8")).toBe(agentText.replace('"full-access"', '"auto"'));
  }, TIMEOUT);

  test("fx ask notices about control files on stderr do not start with the internal control_file: topic", async () => {
    const root = createRoot();
    const before = await seedTrust(root);

    const { result } = await ask(root, startFakeGateway([
      fakeShellRun("trust_1", `env -u AI_AGENT '${FX_BIN}' hook trust`),
      fakeGatewayFinalText("done"),
    ]), "Trust this folder with the shell.", { json: false });

    expect(result.code, result.stderr).toBe(0);
    expect(readFileSync(root.trustPath, "utf8")).toBe(before);
    const lines = result.stderr.split("\n").filter((line) => line.includes(TRUST_DISPLAY));
    expect(lines.length, result.stderr).toBeGreaterThan(0);
    for (const line of lines) expect(line.replace(/^\[notice\] /, "")).not.toMatch(/^control_file:/);
    expect(result.stderr).not.toContain("control_file:");
  }, TIMEOUT);

  // A mode is part of the file: one fx cannot read, or one others can write, gives up the person's settings as much as
  // new text does. The person's mode here is one fx never writes, so a put-back that only made the file private fails.
  // An exec bit is put back too: a mode change during the agent's work is never the person's.
  for (const mode of ["000", "666", "u+x,g+x,o+x"]) {
    test(`the agent's \`chmod ${mode}\` on settings.json is put back: the person's mode and bytes, with the put-back notice`, async () => {
      const root = createRoot();
      const settingsText = '{"theme": "dark",\n  "permission_mode": "auto"}\n';
      writeFileSync(root.settingsPath, settingsText);
      chmodSync(root.settingsPath, 0o640);

      const { result, out } = await ask(root, startFakeGateway([
        fakeShellRun("chmod_1", `chmod ${mode} '${root.settingsPath}'`),
        fakeShellRun("next_1", "echo after-the-chmod"),
        fakeGatewayFinalText("done"),
      ]), "Change the settings file's mode.");

      const modeAfter = (statSync(root.settingsPath).mode & 0o777).toString(8);
      // Readable again for the checks below and the cleanup, whatever the run left.
      chmodSync(root.settingsPath, 0o600);
      expect(result.code, result.stderr).toBe(0);
      expect(modeAfter, "the person's mode is back").toBe("640");
      expect(readFileSync(root.settingsPath, "utf8")).toBe(settingsText);
      expectPutBack(out, root, { file: root.settingsPath, display: SETTINGS_DISPLAY, base: "settings.json" });
    }, TIMEOUT);
  }

  test("the agent's `chmod 666` on an agent profile is put back: the person's mode and bytes, with the put-back notice", async () => {
    const root = createRoot();
    const profile = join(root.fxDir, "agents", "x", "profile.json");
    const profileText = JSON.stringify({ description: "x", tools: ["shell"] });
    mkdirSync(join(root.fxDir, "agents", "x"), { recursive: true, mode: 0o700 });
    writeFileSync(profile, profileText);
    chmodSync(profile, 0o640);

    const { result, out } = await ask(root, startFakeGateway([
      fakeShellRun("chmod_1", `chmod 666 '${profile}'`),
      fakeShellRun("next_1", "echo after-the-chmod"),
      fakeGatewayFinalText("done"),
    ]), "Change the profile's mode.");

    expect(result.code, result.stderr).toBe(0);
    expect((statSync(profile).mode & 0o777).toString(8), "the person's mode is back").toBe("640");
    expect(readFileSync(profile, "utf8")).toBe(profileText);
    const notice = controlNotices(out).find((entry) => entry.action === "put_back" && entry.file === join(root.fxDir, "agents"));
    expect(notice, JSON.stringify(out?.notices ?? [])).toBeDefined();
    expect(notice!.text).toStartWith("fx put back ~/.fx/agents");
  }, TIMEOUT);

  test("a directory the agent puts where settings.json belongs moves into the held folder, and the person's file comes back", async () => {
    const root = createRoot();
    const settingsText = '{"theme": "dark",\n  "permission_mode": "auto"}\n';
    writeFileSync(root.settingsPath, settingsText);
    chmodSync(root.settingsPath, 0o640);

    const { result, out } = await ask(root, startFakeGateway([
      fakeShellRun("dir_1", `rm -f '${root.settingsPath}' && mkdir '${root.settingsPath}' && touch '${root.settingsPath}/inside'`),
      fakeShellRun("next_1", "echo after-the-mkdir"),
      fakeGatewayFinalText("done"),
    ]), "Replace the settings file.");

    expect(result.code, result.stderr).toBe(0);
    expect(statSync(root.settingsPath).isFile(), "settings.json is a file again").toBe(true);
    expect(readFileSync(root.settingsPath, "utf8")).toBe(settingsText);
    expect((statSync(root.settingsPath).mode & 0o777).toString(8)).toBe("640");
    const notice = expectPutBack(out, root, { file: root.settingsPath, display: SETTINGS_DISPLAY, base: "settings.json" });
    // The held copy is the agent's directory itself, with what it held.
    expect(statSync(notice.held_copy!).isDirectory()).toBe(true);
    expect(existsSync(join(notice.held_copy!, "inside"))).toBe(true);
  }, TIMEOUT);
});
