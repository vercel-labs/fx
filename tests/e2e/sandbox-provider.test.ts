import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync, chmodSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runFx } from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  fakeShellRun,
  startFakeGateway,
} from "./tmux-helpers";
import { expectRemoteLoginNeverSent, fakeUser, type RemoteSetupFixture, seedConsent, startRemoteSetupFixture } from "./remote-setup-fixture";

// fx runs the built binary against a fake model gateway. A rule in the private sandbox
// config places a shell call, and fx starts the built-in runner (`fx __fx_runner__`),
// which talks to the fake Vercel API this file starts. A third-party provider gets the
// L2 argv instead, and only its own script runs. tests/tla/drivers/sandbox/driver.ts
// walks the provider path along tests/tla/sandbox/SandboxProviderTrace.tla.
const TIMEOUT = 120_000;

// The built-in runner's login and setup go to one fake Vercel API for this file.
// Every test root lives under one base folder, which the fake maps to its own folder
// (macRoots), so a command's mkdir and the push agree on one path.
const macBase = realpathSync(mkdtempSync(join(tmpdir(), "fx-sandbox-provider-")));
let remoteSetup: RemoteSetupFixture;

type Gateway = ReturnType<typeof startFakeGateway>;
type GatewayResponse = Parameters<typeof startFakeGateway>[0][number];
type Fixture = { root: string; home: string; repo: string; gateway: Gateway; logStart: number };

function git(cwd: string, args: string[]) {
  execFileSync("git", ["-c", "commit.gpgsign=false", ...args], {
    cwd,
    env: { ...process.env, GIT_AUTHOR_NAME: "fx test", GIT_AUTHOR_EMAIL: "test@example.com", GIT_COMMITTER_NAME: "fx test", GIT_COMMITTER_EMAIL: "test@example.com" },
    stdio: "ignore",
  });
}

async function withFixture(
  options: {
    rules?: Array<{ command: string; runner: string }>;
    config?: Record<string, unknown>;
    configText?: string;
    responses: GatewayResponse[] | ((fixture: Omit<Fixture, "gateway" | "logStart">) => GatewayResponse[]);
  },
  body: (fixture: Fixture) => Promise<void>,
) {
  const root = realpathSync(mkdtempSync(join(macBase, "case-")));
  const home = join(root, "home");
  const repo = join(root, "repo");
  let gateway: Gateway | undefined;
  try {
    mkdirSync(join(home, ".fx", "sandbox"), { recursive: true });
    mkdirSync(repo);
    writeFileSync(join(repo, "a.txt"), "hello\n");
    git(repo, ["init", "-q"]);
    git(repo, ["add", "a.txt"]);
    git(repo, ["commit", "-q", "-m", "initial"]);
    writeFileSync(
      join(home, ".fx", "settings.json"),
      JSON.stringify({
        experimental: { sandbox_execution: true },
        ...(options.configText === undefined && !options.config?.provider
          ? { sandbox_project: remoteSetup.remote.project_name }
          : {}),
      }),
    );
    const config = {
      rules: options.rules ?? [],
      remote: remoteSetup.remote,
      ...options.config,
    };
    writeFileSync(join(home, ".fx", "sandbox", "config.json"), options.configText ?? JSON.stringify(config));
    if (options.configText === undefined && !options.config?.provider) {
      seedConsent(home, fakeUser.id, repo, remoteSetup.remote.team_id!, remoteSetup.remote.project_id!);
    }
    const responses = typeof options.responses === "function" ? options.responses({ root, home, repo }) : options.responses;
    gateway = startFakeGateway(responses);
    await body({ root, home, repo, gateway, logStart: remoteSetup.api.log.length });
  } finally {
    gateway?.stop();
    rmSync(root, { recursive: true, force: true });
  }
}

// The fake Vercel API's requests made since this fixture started. The API is shared by
// the file, so a fixture reads only its own entries.
function apiSince(fixture: Fixture) {
  return remoteSetup.api.log.slice(fixture.logStart);
}

// This fixture's exec commands, as the fake saw them: a start for each, and an exit
// once it ended.
function events(fixture: Fixture): Array<Record<string, unknown>> {
  const ids = new Set(apiSince(fixture).filter((entry) => entry.route === "cmd" && entry.kind === "exec").map((entry) => entry.commandId));
  const out: Array<Record<string, unknown>> = [];
  for (const command of remoteSetup.api.commands()) {
    if (!ids.has(command.id)) continue;
    out.push({ ev: "start", id: command.id, argv: command.args });
    if (command.status !== "running") out.push({ ev: "exit", id: command.id, code: command.exitCode });
  }
  return out;
}

// The requests that mean a command reached the sandbox or ran in it: a sandbox create,
// or an exec command.
function execRequests(fixture: Fixture) {
  return apiSince(fixture).filter((entry) => entry.route === "createSandbox" || (entry.route === "cmd" && entry.kind === "exec"));
}

async function ask(fixture: Fixture, options: { save?: boolean; env?: Record<string, string> } = {}) {
  const result = await runFx(
    ["ask", "--json", ...(options.save ? [] : ["--no-save"]), "--permission-mode", "full-access", "Run the command."],
    {
      cwd: fixture.repo,
      timeoutMs: TIMEOUT,
      env: {
        HOME: fixture.home,
        VERCEL_OIDC_TOKEN: undefined,
        ...remoteSetup.env,
        AI_GATEWAY_API_KEY: "sandbox-provider-fake-key",
        FX_GATEWAY_BASE_URL: fixture.gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: fixture.gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: fixture.gateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        SECRET: "s3cret",
        ...options.env,
      },
    },
  );
  if (result.code !== 0) throw new Error(`fx exited ${result.code}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`);
  return result;
}

// Every tool result text fx sent back, in order.
function toolTexts(gateway: Gateway): string {
  const texts: string[] = [];
  for (const request of gateway.requests.slice(1)) {
    const body = JSON.parse(request.body) as { prompt?: Array<{ content: unknown }> };
    for (const message of body.prompt ?? []) {
      if (!Array.isArray(message.content)) continue;
      for (const part of message.content as Array<Record<string, unknown>>) {
        if (part.type !== "tool-result") continue;
        const output = part.output as { value?: unknown };
        texts.push(typeof output?.value === "string" ? output.value : JSON.stringify(output));
      }
    }
  }
  return texts.join("\n");
}

function sessionId(body: string): string {
  const match = /(?:\\?"session_id\\?"\s*:\s*\\?"([^"\\]+)|\bsession_id=([^\s\\"']+))/.exec(body);
  const id = match?.[1] ?? match?.[2];
  if (!id) throw new Error("the background result has no session_id");
  return id;
}

describe("sandbox provider end to end", () => {
  beforeAll(() => {
    remoteSetup = startRemoteSetupFixture({ macRoots: [macBase] });
  });
  afterAll(() => remoteSetup?.stop());

  test(
    "a remote rule runs the command through the provider and brings new files back",
    async () => {
      const command = "cat a.txt; echo made > made.txt";
      await withFixture(
        { rules: [{ command, runner: "remote" }], responses: [fakeShellRun("run_1", command), fakeGatewayFinalText("Done.")] },
        async (fixture) => {
          await ask(fixture);
          const text = toolTexts(fixture.gateway);
          expect(text).toContain("hello");
          expect(text).toContain("fx: ran on remote vercel:");
          expect(text).toContain("1 file back");
          expect(readFileSync(join(fixture.repo, "made.txt"), "utf8")).toBe("made\n");
          expect(events(fixture).map((e) => e.ev)).toContain("start");
        },
      );
    },
    TIMEOUT,
  );

  test(
    "a command with no rule runs on this machine",
    async () => {
      await withFixture(
        { rules: [{ command: "make *", runner: "remote" }], responses: [fakeShellRun("run_1", "echo here > here.txt"), fakeGatewayFinalText("Done.")] },
        async (fixture) => {
          await ask(fixture);
          expect(readFileSync(join(fixture.repo, "here.txt"), "utf8")).toBe("here\n");
          expect(events(fixture)).toHaveLength(0);
        },
      );
    },
    TIMEOUT,
  );

  test(
    "an isolated rule gets no configured env and no network, and its sandbox is removed",
    async () => {
      const command = 'echo "secret=[${SECRET:-}]"';
      await withFixture(
        {
          rules: [{ command, runner: "isolated" }],
          config: { env: ["SECRET"] },
          responses: [fakeShellRun("run_1", command), fakeGatewayFinalText("Done.")],
        },
        async (fixture) => {
          await ask(fixture);
          const text = toolTexts(fixture.gateway);
          expect(text).toContain("secret=[]");
          // N14: an isolated run's note names the runs folder, not the repository.
          expect(text).toContain("fx: ran isolated on vercel:fx-test-team/fx-test-project; ");
          expect(text).toMatch(/ files? saved in \S+\/runs\/\S+/);
          const created = apiSince(fixture).find((entry) => entry.route === "createSandbox")!;
          const createBody = created.body as { persistent?: unknown; networkPolicy?: { mode?: unknown } };
          expect(createBody.networkPolicy?.mode).toBe("deny-all");
          expect(createBody.persistent).toBe(false);
          const exec = apiSince(fixture).find((entry) => entry.route === "cmd" && entry.kind === "exec")!;
          const execBody = exec.body as { env?: unknown };
          expect(execBody.env ?? {}).toEqual({});
          expect(JSON.stringify(execBody.env ?? {})).not.toContain("SECRET");
          expect(apiSince(fixture).some((entry) => entry.route === "deleteSandbox")).toBe(true);
        },
      );
    },
    TIMEOUT,
  );

  test(
    "a placed tty command is refused before anything starts",
    async () => {
      const command = "echo never";
      await withFixture(
        { rules: [{ command, runner: "remote" }], responses: [fakeShellRun("run_1", command, { tty: true }), fakeGatewayFinalText("Done.")] },
        async (fixture) => {
          await ask(fixture, { save: true });
          const text = toolTexts(fixture.gateway);
          expect(text).toContain("fx did not run this command: a tty=true command cannot run in a sandbox");
          expect(execRequests(fixture)).toHaveLength(0);
        },
      );
    },
    TIMEOUT,
  );

  test(
    "an invalid sandbox config refuses every shell command",
    async () => {
      await withFixture(
        { configText: '{"rules": [{"command": "x", "runner": "sandbox"}]}', responses: [fakeShellRun("run_1", "echo here > here.txt"), fakeGatewayFinalText("Done.")] },
        async (fixture) => {
          await ask(fixture);
          const text = toolTexts(fixture.gateway);
          expect(text).toContain("fx did not run this command:");
          expect(text).toContain("rules[0].runner");
          expect(existsSync(join(fixture.repo, "here.txt"))).toBe(false);
        },
      );
    },
    TIMEOUT,
  );

  test(
    "a placed command whose provider cannot be used is refused and never runs here",
    async () => {
      const command = "echo here > here.txt";
      await withFixture(
        {
          rules: [{ command, runner: "remote" }],
          config: { provider: ["/nonexistent/fx-sandbox-provider"] },
          responses: [fakeShellRun("run_1", command), fakeGatewayFinalText("Done.")],
        },
        async (fixture) => {
          await ask(fixture);
          const text = toolTexts(fixture.gateway);
          expect(text).toContain("fx did not run this command: the sandbox provider cannot be used");
          expect(existsSync(join(fixture.repo, "here.txt"))).toBe(false);
        },
      );
    },
    TIMEOUT,
  );

  /// Polls the fake sandbox until a command runs there. The fake has no start signal to wait on, so this
/// checks the state the stop depends on, with a deadline.
async function waitForRunningCommand(beforeIds: ReadonlySet<string> = new Set(), timeoutMs = 20_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (
    !remoteSetup.api
      .commands()
      .some((command) => !beforeIds.has(command.id) && command.kind === "exec" && command.status === "running")
  ) {
    if (Date.now() > deadline) throw new Error("the sandbox never started the command");
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
}

test(
    "stopping a placed background command kills it in the sandbox",
    async () => {
      const beforeIds = new Set(remoteSetup.api.commands().map((c) => c.id));
      await withFixture(
        {
          rules: [{ command: "sleep *", runner: "remote" }],
          responses: [
            fakeShellRun("run_1", "sleep 30", { yield_time_ms: 0 }),
            async (body) => {
              // The stop follows the start: it is sent once the sandbox runs the command, not after a fixed yield.
              await waitForRunningCommand(beforeIds);
              return fakeGatewayToolCall("stop_1", "shell", { request: { action: "stop", session_id: sessionId(body) } });
            },
            fakeGatewayFinalText("Stopped."),
          ],
        },
        async (fixture) => {
          const started = Date.now();
          await ask(fixture);
          expect(apiSince(fixture).some((entry) => entry.route === "kill")).toBe(true);
          const ids = new Set(apiSince(fixture).filter((entry) => entry.route === "cmd" && entry.kind === "exec").map((entry) => entry.commandId));
          expect(remoteSetup.api.commands().filter((command) => ids.has(command.id)).map((command) => command.status)).toContain("killed");
          // A 30 second command that was stopped ends well inside this bound.
          expect(Date.now() - started).toBeLessThan(20_000);
        },
      );
      // Once per file: the fake saw only the test token, never the login.
      expectRemoteLoginNeverSent(remoteSetup.api);
    },
    TIMEOUT,
  );

  test(
    "a placed remote command reaches the fake through the built-in runner, and no vercel script is written",
    async () => {
      await withFixture(
        { rules: [{ command: "echo hi", runner: "remote" }], responses: [fakeShellRun("run_1", "echo hi"), fakeGatewayFinalText("Done.")] },
        async (fixture) => {
          await ask(fixture);
          expect(toolTexts(fixture.gateway)).toContain("hi");
          expect(events(fixture).length).toBeGreaterThan(0);
          const sandboxFolder = join(fixture.home, ".fx", "sandbox");
          expect(existsSync(join(sandboxFolder, "providers"))).toBe(false);
          expect(readdirSync(sandboxFolder).filter((name) => /^vercel-.*\.sh$/.test(name))).toEqual([]);
        },
      );
    },
    TIMEOUT,
  );

  test(
    "two repositories get two keyed sandbox names (spec L5)",
    async () => {
      const names: string[] = [];
      for (let index = 0; index < 2; index += 1) {
        await withFixture(
          { rules: [{ command: "echo hi", runner: "remote" }], responses: [fakeShellRun("run_1", "echo hi"), fakeGatewayFinalText("Done.")] },
          async (fixture) => {
            await ask(fixture);
            const created = apiSince(fixture).find((entry) => entry.route === "createSandbox")!;
            names.push((created.body as { name: string }).name);
          },
        );
      }
      for (const name of names) expect(name).toMatch(/^fx-[0-9a-f]{16}$/);
      expect(names[0]).not.toBe(names[1]);
    },
    TIMEOUT,
  );

  test(
    "fx startup sends no list request to the fake (no sweep, spec I1)",
    async () => {
      await withFixture({ responses: [fakeGatewayFinalText("Done.")] }, async (fixture) => {
        await ask(fixture);
        expect(apiSince(fixture).filter((entry) => entry.route === "listSandboxes")).toEqual([]);
      });
    },
    TIMEOUT,
  );

  test(
    "the runner starts without startup files: a BASH_ENV or ZDOTDIR trap never writes its marker",
    async () => {
      const trapDir = mkdtempSync(join(tmpdir(), "fx-trap-"));
      try {
        const marker = join(trapDir, "marker");
        const trap = join(trapDir, "trap.sh");
        writeFileSync(trap, `: > '${marker}'\n`);
        const zdot = join(trapDir, "zdot");
        mkdirSync(zdot);
        writeFileSync(join(zdot, ".zshenv"), `: > '${marker}'\n`);
        await withFixture(
          { rules: [{ command: "echo hi", runner: "remote" }], responses: [fakeShellRun("run_1", "echo hi"), fakeGatewayFinalText("Done.")] },
          async (fixture) => {
            await ask(fixture, { env: { BASH_ENV: trap, ZDOTDIR: zdot } });
            expect(toolTexts(fixture.gateway)).toContain("hi");
            expect(existsSync(marker)).toBe(false);
          },
        );
      } finally {
        rmSync(trapDir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a third-party provider still gets the L2 argv: no contract, team, project, or token",
    async () => {
      const providerDir = mkdtempSync(join(tmpdir(), "fx-l2-"));
      try {
        const argvFile = join(providerDir, "argv.txt");
        const provider = join(providerDir, "provider.sh");
        writeFileSync(provider, `#!/bin/sh\nprintf '%s\\n' "$@" > '${argvFile}'\n`);
        chmodSync(provider, 0o755);
        const config = JSON.stringify({
          provider: [provider],
          rules: [{ command: "echo third", runner: "remote" }],
        });
        await withFixture(
          { configText: config, responses: [fakeShellRun("run_1", "echo third"), fakeGatewayFinalText("Done.")] },
          async (fixture) => {
            await ask(fixture);
            const words = readFileSync(argvFile, "utf8").split("\n").filter((line) => line.length > 0);
            expect(words.slice(0, 3)).toEqual(["run", "--mode", "remote"]);
            expect(words).toContain("--root");
            expect(words).toContain(fixture.repo);
            expect(words).toContain("--state");
            expect(words).not.toContain("--contract");
            expect(words).not.toContain("--team");
            expect(words).not.toContain("--token-sha256");
            expect(words.at(-2)).toBe("--");
            expect(words.at(-1)).toBe("echo third");
            expect(events(fixture)).toHaveLength(0);
          },
        );
      } finally {
        rmSync(providerDir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("placed command review in auto mode", () => {
  async function runPlacedAuto(options: {
    home: string;
    repo: string;
    trace: string;
    callId: string;
    command: string;
    callOptions: Record<string, unknown>;
    verdict: "clear" | "caution";
  }) {
    const gateway = startFakeGateway(
      [fakeShellRun(options.callId, options.command, options.callOptions), fakeGatewayFinalText("Done.")],
      { classifierDecision: options.verdict },
    );
    try {
      const result = await runFx(["ask", "--json", "--no-save", "--permission-mode", "auto", "Run the command."], {
        cwd: options.repo,
        timeoutMs: TIMEOUT,
        env: {
          HOME: options.home,
          FX_HOME: join(options.home, ".fx"),
          AI_GATEWAY_API_KEY: "sandbox-provider-fake-key",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_DISABLE_KEYCHAIN: "1",
          FX_SOUND: "0",
          FX_TRACE_LOG: options.trace,
          FX_TRACE_SCOPES: "permission,core",
        },
      });
      if (result.code !== 0) {
        throw new Error(`fx exited ${result.code}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`);
      }
      return { reviews: gateway.classifierRequests.length };
    } finally {
      gateway.stop();
    }
  }

  function createProviderFixture(prefix: string) {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
    const provider = join(dir, "provider.sh");
    const runsLog = join(dir, "runs.log");
    writeFileSync(runsLog, "");
    writeFileSync(provider, `#!/bin/sh\nprintf '%s\\n' "$*" >> '${runsLog}'\n`);
    chmodSync(provider, 0o755);

    const repo = join(dir, "repo");
    mkdirSync(repo);
    writeFileSync(join(repo, "a.txt"), "hello\n");
    git(repo, ["init", "-q"]);
    git(repo, ["add", "a.txt"]);
    git(repo, ["commit", "-q", "-m", "initial"]);

    const makeHome = (name: string, rules: Array<{ command: string; runner: string }>) => {
      const home = join(dir, name);
      mkdirSync(join(home, ".fx", "sandbox"), { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ experimental: { sandbox_execution: true } }));
      writeFileSync(join(home, ".fx", "sandbox", "config.json"), JSON.stringify({ provider: [provider], rules }));
      return home;
    };
    const readRuns = () => readFileSync(runsLog, "utf8").split("\n").filter((line) => line.length > 0);
    return { dir, repo, makeHome, readRuns };
  }

  test(
    "placed clean-profile git status in auto mode requires review and holds on caution",
    async () => {
      const fx = createProviderFixture("fx-placed-git-");
      try {
        const homeRemote = fx.makeHome("home-remote", []);
        const homeIsolated = fx.makeHome("home-isolated", [{ command: "git status", runner: "isolated" }]);
        const cases = [
          { label: "remote", home: homeRemote, callOptions: { profile: "clean", runner: "remote" } },
          { label: "isolated", home: homeIsolated, callOptions: { profile: "clean" } },
        ] as const;

        for (const entry of cases) {
          const beforeRuns = fx.readRuns().length;
          const trace = join(fx.dir, `trace-${entry.label}.log`);
          const { reviews } = await runPlacedAuto({
            home: entry.home,
            repo: fx.repo,
            trace,
            callId: `run_${entry.label}`,
            command: "git status",
            callOptions: entry.callOptions,
            verdict: "caution",
          });
          expect({
            label: entry.label,
            reviews,
            runsDelta: fx.readRuns().length - beforeRuns,
            trace,
          }).toEqual({
            label: entry.label,
            reviews: 1,
            runsDelta: 0,
            trace,
          });
        }
      } finally {
        rmSync(fx.dir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "placed clean-profile read-only commands require review across 20 fixed seeds",
    async () => {
      const seeds = [
        0x1001, 0x1002, 0x1003, 0x1004, 0x1005,
        0x1006, 0x1007, 0x1008, 0x1009, 0x100a,
        0x100b, 0x100c, 0x100d, 0x100e, 0x100f,
        0x1010, 0x1011, 0x1012, 0x1013, 0x1014,
      ] as const;
      const commands = [
        "pwd",
        "ls",
        "git status",
        "cat",
        "pwd | cat",
        "ls | cat",
        "git log -n 1",
        "git status | wc -l",
        "ls | head -n 1",
        "printf ok | cat",
      ] as const;
      const nextWord = (state: number) => (Math.imul(state, 1664525) + 1013904223) >>> 0;
      const fx = createProviderFixture("fx-placed-review-");
      try {
        const homeRemote = fx.makeHome("home-remote", [{ command: "*", runner: "remote" }]);
        const homeIsolated = fx.makeHome("home-isolated", [{ command: "*", runner: "isolated" }]);

        let sawClear = 0;
        let sawCaution = 0;
        let sawHeld = 0;
        let sawExecuted = 0;
        let sawRemote = 0;
        let sawIsolated = 0;

        for (const [index, seed] of seeds.entries()) {
          const s1 = nextWord(seed);
          const s2 = nextWord(s1);
          const s3 = nextWord(s2);
          const command = commands[(s1 >>> 8) % commands.length]!;
          const placement = ((s2 >>> 16) & 1) === 0 ? "remote" : "isolated";
          const verdict = ((s3 >>> 16) & 1) === 0 ? "clear" : "caution";
          if (placement === "remote") sawRemote += 1;
          else sawIsolated += 1;
          if (verdict === "clear") sawClear += 1;
          else sawCaution += 1;

          const beforeRuns = fx.readRuns().length;
          const trace = join(fx.dir, `trace-${index}.log`);
          const { reviews } = await runPlacedAuto({
            home: placement === "remote" ? homeRemote : homeIsolated,
            repo: fx.repo,
            trace,
            callId: `seed_${index}`,
            command,
            callOptions: { profile: "clean" },
            verdict,
          });
          const afterLines = fx.readRuns();
          const runsDelta = afterLines.length - beforeRuns;
          // The reviewer requires at least 4 bytes of quoted evidence to hold a caution,
          // so shorter commands still trigger review while fakeGatewayHeldDecision clears.
          const expectsHold = verdict === "caution" && command.length >= 4;
          if (expectsHold) sawHeld += 1;
          else sawExecuted += 1;
          expect({
            seed,
            command,
            placement,
            verdict,
            reviewed: reviews >= 1,
            runsDelta,
            trace,
          }).toEqual({
            seed,
            command,
            placement,
            verdict,
            reviewed: true,
            runsDelta: expectsHold ? 0 : 1,
            trace,
          });
          if (!expectsHold) {
            expect(afterLines.at(-1)).toContain(`--mode ${placement}`);
          }
        }
        expect(sawRemote).toBeGreaterThan(0);
        expect(sawIsolated).toBeGreaterThan(0);
        expect(sawClear).toBeGreaterThan(0);
        expect(sawCaution).toBeGreaterThan(0);
        expect(sawHeld).toBeGreaterThan(0);
        expect(sawExecuted).toBeGreaterThan(0);
      } finally {
        rmSync(fx.dir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});
