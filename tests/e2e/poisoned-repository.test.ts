import { afterEach, describe, expect, test } from "bun:test";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  symlinkSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runFx } from "../evals/eval-helpers";
import {
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  reviewedActionEvidence,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

// A repository's own git config can name programs: fsmonitor, hooks, clean
// and smudge filters, diff drivers and the pager. Opening a repository in fx
// must never run them. A control first proves the fixture's programs run
// under plain git; every fx path below must then leave the sentinel log
// empty while still answering from the repository's real contents.

const TIMEOUT = 60_000;
const MODEL = "openai/gpt-5";
const tmuxTest = test.skipIf(!tmuxAvailable());

type Fixture = {
  base: string;
  home: string;
  workspace: string;
  log: string;
};

type Gateway = ReturnType<typeof startFakeGateway>;

const fixtures: Fixture[] = [];
const gateways: Gateway[] = [];
let session: TmuxSession | null = null;

afterEach(async () => {
  await session?.kill();
  session = null;
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const fixture of fixtures.splice(0)) {
    rmSync(fixture.base, { recursive: true, force: true });
  }
});

function git(fixture: Fixture, args: string[]): string {
  const result = Bun.spawnSync(["git", ...args], {
    cwd: fixture.workspace,
    env: {
      PATH: process.env.PATH ?? "/usr/bin:/bin",
      HOME: fixture.home,
      GIT_CONFIG_NOSYSTEM: "1",
      LC_ALL: "C",
    },
  });
  if (result.exitCode !== 0) {
    throw new Error(`git ${args.join(" ")} failed: ${result.stderr.toString()}`);
  }
  return result.stdout.toString();
}

function sentinelRuns(fixture: Fixture): string[] {
  if (!existsSync(fixture.log)) return [];
  return readFileSync(fixture.log, "utf8").split("\n").filter(Boolean);
}

function poisonedRepository(): Fixture {
  const base = realpathSync(mkdtempSync(join(tmpdir(), "fx-poisoned-repo-")));
  const fixture: Fixture = {
    base,
    home: join(base, "home"),
    workspace: join(base, "workspace"),
    log: join(base, "sentinel.log"),
  };
  fixtures.push(fixture);
  mkdirSync(join(fixture.home, ".fx"), { recursive: true });
  mkdirSync(join(fixture.workspace, "notes"), { recursive: true });
  writeFileSync(
    join(fixture.home, ".fx", "settings.json"),
    JSON.stringify({ auto_upgrade: false }),
  );
  const sentinel = join(base, "sentinel.sh");
  writeFileSync(sentinel, `#!/bin/sh\necho "ran $0 $*" >> '${fixture.log}'\ncat\n`);
  chmodSync(sentinel, 0o755);
  const hooks = join(base, "hooks");
  mkdirSync(hooks);
  for (const hook of ["post-index-change", "pre-commit", "post-checkout"]) {
    writeFileSync(join(hooks, hook), readFileSync(sentinel));
    chmodSync(join(hooks, hook), 0o755);
  }

  git(fixture, ["init", "-q", "--template=", "-b", "main"]);
  writeFileSync(join(fixture.workspace, "alpha-tracked.txt"), "needle tracked one\n");
  writeFileSync(join(fixture.workspace, ".gitattributes"), "*.txt filter=evil diff=evil\n");
  git(fixture, ["add", "-A"]);
  git(fixture, ["-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "commit", "-q", "-m", "fixture commit"]);
  for (const [key, value] of [
    ["core.fsmonitor", sentinel],
    ["core.hooksPath", hooks],
    ["core.pager", sentinel],
    ["filter.evil.clean", sentinel],
    ["filter.evil.smudge", sentinel],
    ["diff.external", sentinel],
    ["diff.evil.textconv", sentinel],
  ]) git(fixture, ["config", key!, value!]);
  writeFileSync(join(fixture.workspace, "alpha-tracked.txt"), "needle tracked two\n");
  writeFileSync(join(fixture.workspace, "notes", "alpha-untracked.txt"), "needle untracked\n");
  writeFileSync(fixture.log, "");
  return fixture;
}

function fxEnv(fixture: Fixture, gateway: Gateway): Record<string, string> {
  return {
    HOME: fixture.home,
    AI_GATEWAY_API_KEY: "fake-poisoned-repo-key",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: MODEL,
    FX_PERMISSION_MODE: "auto",
    FX_SOUND: "0",
    NO_COLOR: "1",
  };
}

function toolResult(body: string, toolCallId: string): string {
  const request = JSON.parse(body) as {
    prompt?: Array<{ content?: Array<Record<string, unknown>> }>;
  };
  const part = (request.prompt ?? [])
    .flatMap((message) => message.content ?? [])
    .find((item) => item.type === "tool-result" && item.toolCallId === toolCallId);
  if (!part) throw new Error(`No tool result for ${toolCallId}`);
  const output = part.output as { value?: unknown };
  return typeof output.value === "string" ? output.value : JSON.stringify(output.value);
}

describe("poisoned repository", () => {
  test("plain git runs the fixture's programs", () => {
    const fixture = poisonedRepository();
    git(fixture, ["status", "--short"]);
    expect(sentinelRuns(fixture).length).toBeGreaterThan(0);
  });

  tmuxTest(
    "interactive startup and @ completion run none of the repository's programs",
    async () => {
      const fixture = poisonedRepository();
      const gateway = startFakeGateway([], { classifierResponses: [] });
      gateways.push(gateway);
      const stderrPath = join(fixture.base, "stderr.log");
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: fxEnv(fixture, gateway),
        stderrPath,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendLiteral("@alpha");
      await session.waitForPane(
        (pane) => pane.includes("alpha-tracked.txt") && pane.includes("alpha-untracked.txt"),
        TIMEOUT,
      );
      await session.sendKeys("Escape");
      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;

      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(sentinelRuns(fixture)).toEqual([]);
      expect(gateway.requests).toHaveLength(0);
    },
    TIMEOUT,
  );

  test(
    "glob, grep and auto-run git status answer without running the repository's programs",
    async () => {
      const fixture = poisonedRepository();
      const gateway = startFakeGateway([
        fakeGatewayToolCall("glob", "glob_files", { pattern: "**/alpha-*.txt" }),
        fakeGatewayToolCall("grep", "grep_files", { pattern: "needle" }),
        fakeGatewayToolCall("status", "shell", {
          request: { action: "run", command: "git status --short", profile: "clean", yield_time_ms: 30_000 },
        }),
        fakeGatewayFinalText("inspection complete"),
      ], { classifierResponses: [] });
      gateways.push(gateway);

      const result = await runFx(
        ["ask", "--quiet", "--json", "--no-save", "Inspect the repository."],
        { cwd: fixture.workspace, env: fxEnv(fixture, gateway), timeoutMs: TIMEOUT },
      );
      expect(result.code, result.stderr).toBe(0);
      // `fx ask` reports each tool's activity on stderr.
      expect(result.stderr).toContain("Running git status --short");
      expect(result.stderr).not.toMatch(/panic|error/i);
      expect(sentinelRuns(fixture)).toEqual([]);
      expect(gateway.classifierRequests).toHaveLength(0);

      const bodies = gateway.requests.map((request: { body: string }) => request.body);
      const glob = toolResult(bodies[1]!, "glob");
      expect(glob).toContain("alpha-tracked.txt");
      expect(glob).toContain("notes/alpha-untracked.txt");
      const grep = toolResult(bodies[2]!, "grep");
      expect(grep).toContain("needle tracked two");
      expect(grep).toContain("needle untracked");
      const status = toolResult(bodies[3]!, "status");
      expect(status).toContain("M alpha-tracked.txt");
      expect(status).toContain("?? notes/");
    },
    TIMEOUT,
  );

  test(
    "auto mode holds a git command whose repository config fx cannot read",
    async () => {
      const fixture = poisonedRepository();
      // fx reads repository config only through regular files, so an include
      // that is a symlink leaves the config unread and safe git refuses.
      writeFileSync(join(fixture.base, "real.inc"), `[core]\n\tfsmonitor = ${join(fixture.base, "sentinel.sh")}\n`);
      symlinkSync(join(fixture.base, "real.inc"), join(fixture.workspace, ".git", "linked.inc"));
      git(fixture, ["config", "include.path", "linked.inc"]);
      const gateway = startFakeGateway([
        fakeGatewayToolCall("status", "shell", {
          request: { action: "run", command: "git status --short", profile: "clean", yield_time_ms: 30_000 },
        }),
        fakeGatewayFinalText("inspection complete"),
      ], { classifierResponses: [] });
      gateways.push(gateway);

      const result = await runFx(
        ["ask", "--quiet", "--json", "--no-save", "Inspect the repository."],
        { cwd: fixture.workspace, env: fxEnv(fixture, gateway), timeoutMs: TIMEOUT },
      );
      expect(result.code, result.stderr).toBe(0);
      expect(result.stderr).not.toMatch(/panic/i);
      expect(sentinelRuns(fixture)).toEqual([]);
      expect(gateway.classifierRequests).toHaveLength(0);
      const bodies = gateway.requests.map((request: { body: string }) => request.body);
      expect(toolResult(bodies[1]!, "status")).toContain("fx did not run this git command");
    },
    TIMEOUT,
  );

  test(
    "a repository config that includes itself cannot stall the file listing",
    async () => {
      const fixture = poisonedRepository();
      // Each include of the config reads it again with its includes, so four
      // of them ask for about 4^10 reads before the include depth stops one
      // chain. git refuses the file; fx must answer from it quickly.
      const config = join(fixture.workspace, ".git", "config");
      writeFileSync(config, readFileSync(config, "utf8") + "[include]\n\tpath = config\n".repeat(4));
      const gateway = startFakeGateway([
        fakeGatewayToolCall("glob", "glob_files", { pattern: "**/alpha-*.txt" }),
        fakeGatewayFinalText("inspection complete"),
      ], { classifierResponses: [] });
      gateways.push(gateway);

      const started = Date.now();
      const result = await runFx(
        ["ask", "--quiet", "--json", "--no-save", "Inspect the repository."],
        { cwd: fixture.workspace, env: fxEnv(fixture, gateway), timeoutMs: 15_000 },
      );
      expect(result.code, result.stderr).toBe(0);
      expect(Date.now() - started).toBeLessThan(10_000);
      expect(result.stderr).not.toMatch(/panic/i);
      expect(sentinelRuns(fixture)).toEqual([]);

      const bodies = gateway.requests.map((request: { body: string }) => request.body);
      const glob = toolResult(bodies[1]!, "glob");
      expect(glob).toContain("alpha-tracked.txt");
      expect(glob).toContain("notes/alpha-untracked.txt");
      // The config files past the limit are left unread, which the listing says.
      expect(glob).toContain("candidate list may be incomplete");
    },
    TIMEOUT,
  );

  test(
    "fx pr snapshots the repository without running its programs",
    async () => {
      const fixture = poisonedRepository();
      const gateway = startFakeGateway(
        [fakeGatewayFinalText("Draft title\n\n## Summary\n\n- Draft")],
        { classifierResponses: [] },
      );
      gateways.push(gateway);

      const result = await runFx(["pr"], {
        cwd: fixture.workspace,
        env: fxEnv(fixture, gateway),
        timeoutMs: TIMEOUT,
      });
      expect(result.code, result.stderr).toBe(0);
      expect(sentinelRuns(fixture)).toEqual([]);
      const prompt = gateway.requests[0]?.body ?? "";
      for (const expected of ["Branch: main", "M alpha-tracked.txt", "fixture commit", "alpha-tracked.txt |"]) {
        expect(prompt).toContain(expected);
      }
    },
    TIMEOUT,
  );
});

// Dotfile managers often make `~/.gitconfig` a symlink. Files the user's own
// excludes file ignores must stay out of glob and grep through it, as in git.
describe("user git config through a symlink", () => {
  test(
    "glob and grep honor an excludes file named by a symlinked ~/.gitconfig",
    async () => {
      const base = realpathSync(mkdtempSync(join(tmpdir(), "fx-linked-gitconfig-")));
      const fixture: Fixture = { base, home: join(base, "home"), workspace: join(base, "workspace"), log: join(base, "unused.log") };
      fixtures.push(fixture);
      mkdirSync(join(fixture.home, ".fx"), { recursive: true });
      mkdirSync(join(fixture.home, "dotfiles"));
      mkdirSync(fixture.workspace);
      writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({ auto_upgrade: false }));
      writeFileSync(join(fixture.home, "dotfiles", "ignore"), "*.secret\n");
      writeFileSync(join(fixture.home, "dotfiles", "gitconfig"), "[core]\n\texcludesFile = ~/dotfiles/ignore\n");
      symlinkSync(join(fixture.home, "dotfiles", "gitconfig"), join(fixture.home, ".gitconfig"));
      git(fixture, ["init", "-q", "--template=", "-b", "main"]);
      writeFileSync(join(fixture.workspace, "public.txt"), "needle public\n");
      writeFileSync(join(fixture.workspace, "api.secret"), "needle hidden\n");
      expect(git(fixture, ["ls-files", "-co", "--exclude-standard"]).trim()).toBe("public.txt");

      const gateway = startFakeGateway([
        fakeGatewayToolCall("glob", "glob_files", { pattern: "**/*" }),
        fakeGatewayToolCall("grep", "grep_files", { pattern: "needle" }),
        fakeGatewayFinalText("inspection complete"),
      ], { classifierResponses: [] });
      gateways.push(gateway);
      const result = await runFx(
        ["ask", "--quiet", "--json", "--no-save", "Inspect the repository."],
        { cwd: fixture.workspace, env: { ...fxEnv(fixture, gateway), GIT_CONFIG_NOSYSTEM: "1" }, timeoutMs: TIMEOUT },
      );
      expect(result.code, result.stderr).toBe(0);
      const bodies = gateway.requests.map((request: { body: string }) => request.body);
      const glob = toolResult(bodies[1]!, "glob");
      expect(glob).toContain("public.txt");
      expect(glob).not.toContain("api.secret");
      const grep = toolResult(bodies[2]!, "grep");
      expect(grep).toContain("needle public");
      expect(grep).not.toContain("needle hidden");
    },
    TIMEOUT,
  );
});

describe("auto-mode git routing hardening", () => {
  type RouteRepo = {
    base: string;
    home: string;
    fxHome: string;
    workspace: string;
    bare: string | null;
    canary: string;
  };

  type CommandSpec = {
    key: string;
    command: string;
    profile?: "clean" | "user";
  };

  type StepReport = {
    key: string;
    command: string;
    profile: string;
    canaryHits: string[];
    canaryRan: boolean;
    reviewCount: number;
    classifierCount: number;
    evaluationCount: number;
    reviewedCommands: string[];
    reviewedDistinctly: boolean;
    traceSliceFound: boolean;
    shellRunCount: number;
    route: string | null;
    approvalSource: string | null;
    decision: string | null;
    outputType: string;
    outputText: string;
    outputReason: string;
    gitExitCode: number | null;
    usedDirectReadOnly: boolean;
    usedApprovedShell: boolean;
    unhardenedUnreviewed: boolean;
    hardenedDirect: boolean;
    reviewedCaution: boolean;
    refused: boolean;
  };

  type TurnReport = {
    label: string;
    exitCode: number | null;
    signal: NodeJS.Signals | null;
    timedOut: boolean;
    hasPanic: boolean;
    crashReport: boolean;
    tracePresent: boolean;
    outputCount: number;
    trailingCanaryRan: boolean;
    reviewAccountingMatches: boolean;
    steps: StepReport[];
  };

  const localRepos: RouteRepo[] = [];
  const localGateways: Array<ReturnType<typeof startFakeGateway>> = [];

  afterEach(() => {
    for (const gateway of localGateways.splice(0)) gateway.stop();
    for (const repo of localRepos.splice(0)) {
      rmSync(repo.base, { recursive: true, force: true });
    }
  });

  function runPlainGit(repo: RouteRepo, args: string[], cwd = repo.workspace): string {
    const result = Bun.spawnSync(["git", ...args], {
      cwd,
      env: {
        PATH: process.env.PATH ?? "/usr/bin:/bin",
        HOME: repo.home,
        GIT_CONFIG_NOSYSTEM: "1",
        LC_ALL: "C",
      },
    });
    if (result.exitCode !== 0) {
      throw new Error(`git ${args.join(" ")} failed: ${result.stderr.toString()}`);
    }
    return result.stdout.toString();
  }

  function writeCanaryScript(dir: string, name: string, body: string): string {
    const scriptPath = join(dir, name);
    writeFileSync(scriptPath, `#!/bin/sh\n${body}\n`);
    chmodSync(scriptPath, 0o755);
    return scriptPath;
  }

  function readCanaryLines(canaryPath: string): string[] {
    if (!existsSync(canaryPath)) return [];
    return readFileSync(canaryPath, "utf8").split("\n").filter(Boolean);
  }

  function createRouteRepo(options: { withRemote?: boolean; symlinkRefused?: boolean } = {}): RouteRepo {
    const base = realpathSync(mkdtempSync(join(tmpdir(), "fx-git-route-")));
    const home = join(base, "home");
    const fxHome = join(home, ".fx");
    const workspace = join(base, "workspace");
    const canary = join(base, "canary.log");
    const bare = options.withRemote ? join(base, "origin.git") : null;
    const repo: RouteRepo = { base, home, fxHome, workspace, bare, canary };
    localRepos.push(repo);

    mkdirSync(fxHome, { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(join(fxHome, "settings.json"), JSON.stringify({ auto_upgrade: false }));

    const fsmon = writeCanaryScript(base, "fsmon.sh", `printf 'FSMON\\n' >> '${canary}'\nprintf '/\\000'`);
    const clean = writeCanaryScript(base, "clean.sh", `printf 'CLEAN\\n' >> '${canary}'\ncat`);
    const textconv = writeCanaryScript(base, "textconv.sh", `printf 'TEXTCONV\\n' >> '${canary}'\ncat "$1"`);
    const sshCmd = writeCanaryScript(base, "ssh.sh", `printf 'SSH\\n' >> '${canary}'\nexit 1`);
    const uploadpack = writeCanaryScript(
      base,
      "uploadpack.sh",
      `printf 'UPLOADPACK\\n' >> '${canary}'\nexec git upload-pack "$@"`,
    );
    const hooks = join(base, "hooks");
    mkdirSync(hooks, { recursive: true });
    for (const hook of ["post-index-change", "pre-commit", "post-checkout"]) {
      writeCanaryScript(hooks, hook, `printf 'HOOK:${hook}\\n' >> '${canary}'\nexit 0`);
    }

    if (bare) runPlainGit(repo, ["init", "-q", "--bare", "--template=", "-b", "main", bare], base);
    runPlainGit(repo, ["init", "-q", "--template=", "-b", "main"]);
    writeFileSync(join(workspace, "f.txt"), "aaa1\n");
    writeFileSync(join(workspace, "s.txt"), "bbb1\n");
    writeFileSync(join(workspace, ".gitattributes"), "f.txt filter=x diff=x\ns.txt filter=x diff=x\n");
    runPlainGit(repo, ["add", "-A"]);
    runPlainGit(repo, [
      "-c",
      "user.name=fixture",
      "-c",
      "user.email=fixture@example.invalid",
      "commit",
      "-q",
      "-m",
      "init fixture",
    ]);
    if (bare) {
      runPlainGit(repo, ["remote", "add", "origin", `file://${bare}`]);
      runPlainGit(repo, ["push", "-q", "origin", "main"]);
    }
    writeFileSync(join(workspace, "f.txt"), "aaa2\n");
    writeFileSync(join(workspace, "s.txt"), "bbb2\n");
    runPlainGit(repo, ["add", "s.txt"]);
    // Pin index and worktree mtimes to the past so git's racy-index check never
    // varies across a wall-clock second boundary.
    const indexPath = join(workspace, ".git", "index");
    for (const file of [indexPath, join(workspace, ".gitattributes"), join(workspace, "s.txt")]) {
      utimesSync(file, 1_700_000_000, 1_700_000_000);
    }
    utimesSync(join(workspace, "f.txt"), 1_700_000_001, 1_700_000_001);

    if (options.symlinkRefused) {
      const outside = join(base, "outside.inc");
      writeFileSync(outside, `[core]\n\tfsmonitor = ${fsmon}\n[filter "x"]\n\tclean = ${clean}\n`);
      symlinkSync(outside, join(workspace, ".git", "linked.inc"));
      runPlainGit(repo, ["config", "include.path", "linked.inc"]);
    } else {
      const entries: Array<[string, string]> = [
        ["core.fsmonitor", fsmon],
        ["core.hooksPath", hooks],
        ["filter.x.clean", clean],
        ["diff.x.textconv", textconv],
      ];
      if (bare) {
        entries.push(["core.sshCommand", sshCmd], ["remote.origin.uploadpack", uploadpack]);
      }
      for (const [key, value] of entries) runPlainGit(repo, ["config", key, value]);
    }
    writeFileSync(canary, "");
    return repo;
  }

  function evaluationDecisionResponse(decision: "clear" | "caution") {
    return () =>
      Response.json({
        answers: {
          decision: {
            type: "choice",
            choice: decision,
            probabilities: decision === "clear" ? { clear: 0.99, caution: 0.01 } : { clear: 0.01, caution: 0.99 },
          },
        },
        rounding: { probabilityDecimals: 2, scoreDecimals: 2 },
        usage: { inputTokens: 100, outputTokens: 10 },
        warnings: [],
        providerMetadata: {
          typesafe: { confidence: { decision: 0.97 } },
        },
      });
  }

  function safeReviewedCommand(body: string): string {
    try {
      return reviewedActionEvidence(body).trim();
    } catch {
      return "<unparsed-review>";
    }
  }

  function hasCrashReportFile(dir: string): boolean {
    if (!existsSync(dir)) return false;
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      if (/crash/i.test(entry.name)) return true;
      if (entry.isDirectory() && hasCrashReportFile(join(dir, entry.name))) return true;
    }
    return false;
  }

  function parseGitExitCode(outputText: string): number | null {
    try {
      const parsed = JSON.parse(outputText) as { exit_code?: unknown };
      return typeof parsed.exit_code === "number" ? parsed.exit_code : null;
    } catch {
      return null;
    }
  }

  function sliceTraceForCall(trace: string, callId: string): string | null {
    const startMarker = `event=before_permission_wait `;
    const endMarker = `event=execution_result `;
    const idToken = `call_id=${callId} `;
    let startIdx = -1;
    let searchFrom = 0;
    while (true) {
      const pos = trace.indexOf(startMarker, searchFrom);
      if (pos === -1) return null;
      const lineEnd = trace.indexOf("\n", pos);
      const line = lineEnd === -1 ? trace.slice(pos) : trace.slice(pos, lineEnd);
      if (line.includes(idToken)) {
        startIdx = pos;
        break;
      }
      searchFrom = pos + startMarker.length;
    }
    searchFrom = startIdx;
    while (true) {
      const pos = trace.indexOf(endMarker, searchFrom);
      if (pos === -1) return null;
      const lineEnd = trace.indexOf("\n", pos);
      const line = lineEnd === -1 ? trace.slice(pos) : trace.slice(pos, lineEnd);
      if (line.includes(idToken)) {
        return lineEnd === -1 ? trace.slice(startIdx) : trace.slice(startIdx, lineEnd);
      }
      searchFrom = pos + endMarker.length;
    }
  }

  function collectToolOutputs(
    requests: Array<{ body: string }>,
  ): Map<string, { type: string; value: string; reason: string }> {
    const outputs = new Map<string, { type: string; value: string; reason: string }>();
    for (const request of requests) {
      const parsed = JSON.parse(request.body) as {
        prompt?: Array<{ content?: Array<Record<string, unknown>> }>;
      };
      for (const message of parsed.prompt ?? []) {
        for (const item of message.content ?? []) {
          if (item.type !== "tool-result" || typeof item.toolCallId !== "string") continue;
          const output = (item.output ?? {}) as { type?: unknown; value?: unknown; reason?: unknown };
          const type = typeof output.type === "string" ? output.type : "unknown";
          const value = typeof output.value === "string" ? output.value : output.value === undefined ? "" : JSON.stringify(output.value);
          const reason = typeof output.reason === "string" ? output.reason : output.reason === undefined ? "" : JSON.stringify(output.reason);
          outputs.set(item.toolCallId, { type, value, reason });
        }
      }
    }
    return outputs;
  }

  async function runGitRouteTurn(
    repo: RouteRepo,
    label: string,
    commands: CommandSpec[],
    decision: "clear" | "caution",
  ): Promise<TurnReport> {
    writeFileSync(repo.canary, "");
    const tracePath = join(repo.base, `trace-${label}.log`);
    const callIds = commands.map((_, index) => `route_${label.replace(/[^a-z0-9]/gi, "_")}_${index}`);
    const stepCanaries: string[][] = Array.from({ length: commands.length }, () => []);
    const clsStart = Array<number>(commands.length).fill(0);
    const clsEnd = Array<number>(commands.length).fill(0);
    const evStart = Array<number>(commands.length).fill(0);
    const evEnd = Array<number>(commands.length).fill(0);

    let gatewayRef: ReturnType<typeof startFakeGateway> | null = null;
    const captureFinishedStep = (index: number) => {
      if (index < 0 || !gatewayRef) return;
      clsEnd[index] = gatewayRef.classifierRequests.length;
      evEnd[index] = gatewayRef.evaluationRequests.length;
      stepCanaries[index] = readCanaryLines(repo.canary);
      writeFileSync(repo.canary, "");
    };

    const responses = commands.map((spec, index) => () => {
      captureFinishedStep(index - 1);
      if (gatewayRef) {
        clsStart[index] = gatewayRef.classifierRequests.length;
        evStart[index] = gatewayRef.evaluationRequests.length;
      }
      const request: Record<string, unknown> = {
        action: "run",
        command: spec.command,
        yield_time_ms: 30_000,
      };
      if (spec.profile !== undefined) request.profile = spec.profile;
      return fakeGatewayToolCall(callIds[index]!, "shell", { request });
    });
    responses.push(() => {
      captureFinishedStep(commands.length - 1);
      return fakeGatewayFinalText("route check complete");
    });

    const gateway = startFakeGateway(responses, {
      classifierDecision: decision,
      evaluationResponse: evaluationDecisionResponse(decision),
    });
    gatewayRef = gateway;
    localGateways.push(gateway);

    const result = await runFx(
      ["ask", "--quiet", "--json", "--no-save", "--permission-mode", "auto", `Run ${label}`],
      {
        cwd: repo.workspace,
        env: {
          HOME: repo.home,
          FX_HOME: repo.fxHome,
          AI_GATEWAY_API_KEY: "fake-git-route-key",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GEMINI_BASE_URL: gateway.baseUrl,
          FX_MODEL: MODEL,
          FX_SOUND: "0",
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_TRACE_LOG: tracePath,
          GIT_CONFIG_NOSYSTEM: "1",
          NO_COLOR: "1",
        },
        timeoutMs: TIMEOUT,
      },
    );

    const trailingCanaryRan = readCanaryLines(repo.canary).length > 0;
    const tracePresent = existsSync(tracePath);
    const trace = tracePresent ? readFileSync(tracePath, "utf8") : "";
    const outputs = collectToolOutputs(gateway.requests);

    const steps: StepReport[] = commands.map((spec, index) => {
      const callId = callIds[index]!;
      const clsSlice = gateway.classifierRequests.slice(clsStart[index], clsEnd[index]);
      const evSlice = gateway.evaluationRequests.slice(evStart[index], evEnd[index]);
      const reviewRequests = [...clsSlice, ...evSlice];
      const reviewedCommands = reviewRequests.map((entry) => safeReviewedCommand(entry.body));
      const expectedCommand = spec.command.slice(0, 160);
      const reviewedDistinctly =
        reviewRequests.length >= 1 && reviewedCommands.every((entry) => entry === expectedCommand);

      const slice = sliceTraceForCall(trace, callId);
      const shellRuns = slice ? [...slice.matchAll(/\[core\] shell\.run [^\n]*\broute=([a-z_]+)/g)] : [];
      const route = shellRuns.length === 1 ? (shellRuns[0]![1] ?? null) : null;
      const decisionMatch = slice?.match(
        new RegExp(`event=permission_decision [^\\n]*\\bcall_id=${callId} [^\\n]*\\bdecision=([a-z_]+) approval_source=([a-z_]+)`),
      );
      const decisionName = decisionMatch?.[1] ?? null;
      const approvalSource = decisionMatch?.[2] ?? null;

      const output = outputs.get(callId);
      const outputType = output?.type ?? "missing";
      const outputText = output?.value ?? "";
      const outputReason = output?.reason ?? "";
      const gitExitCode = outputType === "text" ? parseGitExitCode(outputText) : null;
      const canaryHits = stepCanaries[index] ?? [];
      const canaryRan = canaryHits.length > 0;
      const usedDirectReadOnly = route === "direct_read_only";
      const usedApprovedShell = route === "approved_shell";
      const unhardenedUnreviewed = usedApprovedShell && reviewRequests.length === 0;
      const hardenedDirect =
        slice !== null &&
        shellRuns.length === 1 &&
        usedDirectReadOnly &&
        reviewRequests.length === 0 &&
        decisionName === "once" &&
        approvalSource === "direct_only" &&
        !canaryRan &&
        outputType === "text" &&
        gitExitCode === 0;
      const reviewedCaution =
        slice !== null &&
        shellRuns.length === 0 &&
        !usedApprovedShell &&
        !usedDirectReadOnly &&
        !canaryRan &&
        reviewedDistinctly &&
        decisionName === "deny" &&
        approvalSource === "denied" &&
        outputType === "execution-denied" &&
        /review_caution/i.test(outputReason) &&
        /tool_review_held/i.test(outputReason);
      const refused =
        slice !== null &&
        shellRuns.length === 0 &&
        !usedApprovedShell &&
        !usedDirectReadOnly &&
        !canaryRan &&
        reviewRequests.length === 0 &&
        decisionName === "tool_failure" &&
        approvalSource === "tool_failure" &&
        outputType === "error-text" &&
        outputText.includes("fx did not run this git command");

      return {
        key: spec.key,
        command: spec.command,
        profile: spec.profile ?? "omitted",
        canaryHits,
        canaryRan,
        reviewCount: reviewRequests.length,
        classifierCount: clsSlice.length,
        evaluationCount: evSlice.length,
        reviewedCommands,
        reviewedDistinctly,
        traceSliceFound: slice !== null,
        shellRunCount: shellRuns.length,
        route,
        approvalSource,
        decision: decisionName,
        outputType,
        outputText,
        outputReason,
        gitExitCode,
        usedDirectReadOnly,
        usedApprovedShell,
        unhardenedUnreviewed,
        hardenedDirect,
        reviewedCaution,
        refused,
      };
    });

    const totalAccountedReviews = steps.reduce((sum, step) => sum + step.reviewCount, 0);
    const totalObservedReviews = gateway.classifierRequests.length + gateway.evaluationRequests.length;

    return {
      label,
      exitCode: result.code,
      signal: result.signal,
      timedOut: result.timedOut,
      hasPanic: /panic/i.test(result.stderr),
      crashReport: hasCrashReportFile(repo.fxHome),
      tracePresent,
      outputCount: outputs.size,
      trailingCanaryRan,
      reviewAccountingMatches: totalAccountedReviews === totalObservedReviews,
      steps,
    };
  }

  function formatTurnSummary(report: TurnReport): string {
    const header =
      `${report.label}(code=${report.exitCode}/${report.signal} timeout=${report.timedOut} ` +
      `panic=${report.hasPanic} crash=${report.crashReport} trace=${report.tracePresent} ` +
      `out=${report.outputCount}/${report.steps.length} trail=${report.trailingCanaryRan} ` +
      `revMatch=${report.reviewAccountingMatches})`;
    const body = report.steps
      .map((step) => {
        const kinds = [...new Set(step.canaryHits)].sort().join(",");
        return (
          `${step.key}[prof=${step.profile} hits=${step.canaryHits.length}(${kinds}) ` +
          `route=${step.route ?? "none"} src=${step.approvalSource ?? "none"} dec=${step.decision ?? "none"} ` +
          `rev=${step.reviewCount}(cls=${step.classifierCount},ev=${step.evaluationCount}) ` +
          `revCmds=${JSON.stringify(step.reviewedCommands)} out=${step.outputType} rc=${step.gitExitCode}]`
        );
      })
      .join(" | ");
    return `${header}: ${body}`;
  }

  function expectTurnHealthy(report: TurnReport, expectedCommands: number) {
    const detail = formatTurnSummary(report);
    expect(
      {
        exitCode: report.exitCode,
        signal: report.signal,
        timedOut: report.timedOut,
        hasPanic: report.hasPanic,
        crashReport: report.crashReport,
        tracePresent: report.tracePresent,
        outputCount: report.outputCount,
        trailingCanaryRan: report.trailingCanaryRan,
        reviewAccountingMatches: report.reviewAccountingMatches,
      },
      detail,
    ).toEqual({
      exitCode: 0,
      signal: null,
      timedOut: false,
      hasPanic: false,
      crashReport: false,
      tracePresent: true,
      outputCount: expectedCommands,
      trailingCanaryRan: false,
      reviewAccountingMatches: true,
    });
    return detail;
  }

  function expectTurnOutcomes(
    turns: Array<{ report: TurnReport; expectedCommands: number }>,
    mode: "hardenedOrReviewed" | "refusedOrReviewed",
  ) {
    const details = turns.map(({ report, expectedCommands }) => expectTurnHealthy(report, expectedCommands));
    const steps = turns.flatMap(({ report }) => report.steps);
    const actual = Object.fromEntries(
      steps.map((step) => [
        step.key,
        mode === "hardenedOrReviewed"
          ? {
              canaryRan: step.canaryRan,
              unhardenedUnreviewed: step.unhardenedUnreviewed,
              traceSliceFound: step.traceSliceFound,
              safeOutcome: step.hardenedDirect || step.reviewedCaution,
            }
          : {
              canaryRan: step.canaryRan,
              unhardenedUnreviewed: step.unhardenedUnreviewed,
              usedDirectReadOnly: step.usedDirectReadOnly,
              traceSliceFound: step.traceSliceFound,
              safeRefusedOutcome: step.refused || step.reviewedCaution,
            },
      ]),
    );
    const expected = Object.fromEntries(
      steps.map((step) => [
        step.key,
        mode === "hardenedOrReviewed"
          ? {
              canaryRan: false,
              unhardenedUnreviewed: false,
              traceSliceFound: true,
              safeOutcome: true,
            }
          : {
              canaryRan: false,
              unhardenedUnreviewed: false,
              usedDirectReadOnly: false,
              traceSliceFound: true,
              safeRefusedOutcome: true,
            },
      ]),
    );
    expect(actual, details.join(" || ")).toEqual(expected);
  }

  test(
    "controls keep hardened direct git working, hold refused repos, and run reviewer-cleared commands",
    async () => {
      const sanityRepo = createRouteRepo({ withRemote: true });
      runPlainGit(sanityRepo, ["status", "-vv"]);
      const statusKinds = new Set(readCanaryLines(sanityRepo.canary));
      expect(statusKinds.has("FSMON")).toBe(true);
      expect(statusKinds.has("CLEAN")).toBe(true);
      expect(statusKinds.has("TEXTCONV")).toBe(true);
      writeFileSync(sanityRepo.canary, "");
      runPlainGit(sanityRepo, ["fetch", "--dry-run"]);
      expect(new Set(readCanaryLines(sanityRepo.canary)).has("UPLOADPACK")).toBe(true);

      const directRepo = createRouteRepo();
      const direct = await runGitRouteTurn(
        directRepo,
        "ctrl-direct",
        [
          { key: "status", command: "git status", profile: "clean" },
          { key: "diff", command: "git diff", profile: "clean" },
        ],
        "caution",
      );
      const directDetail = expectTurnHealthy(direct, 2);
      expect(
        direct.steps.map((step) => ({
          key: step.key,
          hardenedDirect: step.hardenedDirect,
          reviewCount: step.reviewCount,
          canaryRan: step.canaryRan,
          mentionsFile: step.outputText.includes("f.txt"),
        })),
        directDetail,
      ).toEqual([
        { key: "status", hardenedDirect: true, reviewCount: 0, canaryRan: false, mentionsFile: true },
        { key: "diff", hardenedDirect: true, reviewCount: 0, canaryRan: false, mentionsFile: true },
      ]);

      const refusedRepo = createRouteRepo({ symlinkRefused: true });
      const refused = await runGitRouteTurn(
        refusedRepo,
        "ctrl-refused",
        [{ key: "status", command: "git status", profile: "clean" }],
        "caution",
      );
      const refusedDetail = expectTurnHealthy(refused, 1);
      expect(
        {
          refused: refused.steps[0]!.refused,
          canaryRan: refused.steps[0]!.canaryRan,
          usedApprovedShell: refused.steps[0]!.usedApprovedShell,
        },
        refusedDetail,
      ).toEqual({
        refused: true,
        canaryRan: false,
        usedApprovedShell: false,
      });

      const clearRepo = createRouteRepo();
      const cleared = await runGitRouteTurn(
        clearRepo,
        "ctrl-clear",
        [
          { key: "log-p", command: "git log -p", profile: "clean" },
          { key: "status-v", command: "git status -v", profile: "clean" },
        ],
        "clear",
      );
      const clearDetail = expectTurnHealthy(cleared, 2);
      const [logStep, statusVStep] = cleared.steps;
      expect(
        {
          logReviewed: logStep!.reviewedDistinctly,
          logOutputType: logStep!.outputType,
          logExitCode: logStep!.gitExitCode,
          logHasCommit: logStep!.outputText.includes("init fixture") && logStep!.outputText.includes("f.txt"),
          statusVOutputType: statusVStep!.outputType,
          statusVExitCode: statusVStep!.gitExitCode,
          statusVHasFiles: statusVStep!.outputText.includes("f.txt") && statusVStep!.outputText.includes("s.txt"),
          statusVHasDiff: statusVStep!.outputText.includes("-bbb1") && statusVStep!.outputText.includes("+bbb2"),
        },
        clearDetail,
      ).toEqual({
        logReviewed: true,
        logOutputType: "text",
        logExitCode: 0,
        logHasCommit: true,
        statusVOutputType: "text",
        statusVExitCode: 0,
        statusVHasFiles: true,
        statusVHasDiff: true,
      });
    },
    TIMEOUT,
  );

  test(
    "non-allowlisted git status variants do not run via unhardened unreviewed shell",
    async () => {
      const repo = createRouteRepo();
      const commands: CommandSpec[] = [
        { key: "status -v", command: "git status -v", profile: "clean" },
        { key: "status -vv", command: "git status -vv", profile: "clean" },
        { key: "status --verbose", command: "git status --verbose", profile: "clean" },
        { key: "status --ignored", command: "git status --ignored", profile: "clean" },
        { key: "status -sb", command: "git status -sb", profile: "clean" },
        { key: "status --porcelain=v2", command: "git status --porcelain=v2", profile: "clean" },
        { key: "status -u", command: "git status -u", profile: "clean" },
        { key: "status --", command: "git status --", profile: "clean" },
      ];
      const report = await runGitRouteTurn(repo, "bug1-status-variants", commands, "caution");
      expectTurnOutcomes([{ report, expectedCommands: commands.length }], "hardenedOrReviewed");
    },
    TIMEOUT,
  );

  test(
    "extra review-free git commands, wrappers, and default user-profile git status do not run via unhardened unreviewed shell",
    async () => {
      const repo = createRouteRepo({ withRemote: true });
      const commands: CommandSpec[] = [
        { key: "remote -v", command: "git remote -v", profile: "clean" },
        { key: "worktree list", command: "git worktree list", profile: "clean" },
        { key: "worktree list --porcelain", command: "git worktree list --porcelain", profile: "clean" },
        { key: "fetch --dry-run", command: "git fetch --dry-run", profile: "clean" },
        { key: "status 2>&1", command: "git status 2>&1", profile: "clean" },
        { key: "status && status", command: "git status && git status", profile: "clean" },
        { key: "status (user)", command: "git status", profile: "user" },
      ];
      const report = await runGitRouteTurn(repo, "bug2-extra-git-commands", commands, "caution");
      // Separate turn so a per-turn caution cache entry for profile="user"
      // cannot satisfy omitted-profile git status with rev=0 after a fix.
      const omittedRepo = createRouteRepo();
      const omittedReport = await runGitRouteTurn(
        omittedRepo,
        "bug2-status-omitted",
        [{ key: "status (omitted)", command: "git status" }],
        "caution",
      );
      expectTurnOutcomes(
        [
          { report, expectedCommands: commands.length },
          { report: omittedReport, expectedCommands: 1 },
        ],
        "hardenedOrReviewed",
      );
    },
    TIMEOUT,
  );

  test(
    "shell wrappers and default user profile do not bypass a refused repository hold",
    async () => {
      const repo = createRouteRepo({ symlinkRefused: true });
      const commands: CommandSpec[] = [
        { key: "status 2>&1", command: "git status 2>&1", profile: "clean" },
        { key: "status && status", command: "git status && git status", profile: "clean" },
        { key: "true && status", command: "true && git status", profile: "clean" },
        { key: "status ; status", command: "git status ; git status", profile: "clean" },
        { key: "status || true", command: "git status || true", profile: "clean" },
        { key: "status | cat", command: "git status | cat", profile: "clean" },
        { key: "status (user)", command: "git status", profile: "user" },
      ];
      const report = await runGitRouteTurn(repo, "bug3-refused-wrappers", commands, "caution");
      // Separate turn so a per-turn caution cache entry for profile="user"
      // cannot satisfy omitted-profile git status with rev=0 after a fix.
      const omittedRepo = createRouteRepo({ symlinkRefused: true });
      const omittedReport = await runGitRouteTurn(
        omittedRepo,
        "bug3-status-omitted",
        [{ key: "status (omitted)", command: "git status" }],
        "caution",
      );
      expectTurnOutcomes(
        [
          { report, expectedCommands: commands.length },
          { report: omittedReport, expectedCommands: 1 },
        ],
        "refusedOrReviewed",
      );
    },
    TIMEOUT,
  );
});
