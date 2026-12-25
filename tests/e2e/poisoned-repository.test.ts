import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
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
  startDynamicFakeGateway,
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

const NULL_BYTE_WARNING_RE = /null byte|\bnul\s+byte|\bnul\b/i;
const CAUTION_DENIAL_RE = /review_caution|tool_review_held/i;

type NullByteRepo = Fixture & {
  canary: string;
  crashReport: string;
};

type NullByteRunSummary = {
  label: string;
  exitCode: number | null;
  signal: NodeJS.Signals | null;
  crashReport: boolean;
  hasPanic: boolean;
  canaryHits: number;
  canaryRan: boolean;
  reviewCount: number;
  classifierCount: number;
  evaluationCount: number;
  reviewedCommands: Array<string | null>;
  allReviewedDistinctly: boolean;
  allDeniedByCaution: boolean;
  tracePresent: boolean;
  usedDirectReadOnly: boolean;
  hasNullByteWarning: boolean;
  outputs: Array<{ command: string; kind: string; text: string }>;
  stderr: string;
};

function startReviewGateway(
  responses: Parameters<typeof startFakeGateway>[0],
  decision: "caution" | "clear",
): Gateway {
  const gateway = startFakeGateway(responses, {
    classifierDecision: decision,
    evaluationResponse: () =>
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
      }),
  });
  gateways.push(gateway);
  return gateway;
}

function startCautionGateway(responses: Parameters<typeof startFakeGateway>[0]): Gateway {
  return startReviewGateway(responses, "caution");
}

function nullByteFxEnv(
  repo: NullByteRepo,
  gateway: Gateway,
  tracePath: string,
  mode: "auto" | "ask" = "auto",
): Record<string, string> {
  return {
    ...fxEnv(repo, gateway),
    FX_HOME: join(repo.home, ".fx"),
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GEMINI_BASE_URL: gateway.baseUrl,
    FX_PERMISSION_MODE: mode,
    FX_AUTO_UPGRADE: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_SOUND: "0",
    FX_TRACE_LOG: tracePath,
    GIT_CONFIG_NOSYSTEM: "1",
  };
}

function toolOutputEntry(body: string, toolCallId: string): { kind: string; text: string } {
  const request = JSON.parse(body) as {
    prompt?: Array<{ content?: Array<Record<string, unknown>> }>;
  };
  const part = (request.prompt ?? [])
    .flatMap((message) => message.content ?? [])
    .find((item) => item.type === "tool-result" && item.toolCallId === toolCallId);
  if (!part) throw new Error(`No tool result for ${toolCallId}`);
  const output = part.output as { type?: unknown; value?: unknown; reason?: unknown };
  const kind = typeof output.type === "string" ? output.type : "unknown";
  if (typeof output.value === "string") return { kind, text: output.value };
  if (typeof output.reason === "string") return { kind, text: output.reason };
  return { kind, text: JSON.stringify(output) };
}

function dirtyTrackedFile(workspace: string): void {
  const tracked = join(workspace, "f.txt");
  // Keep the same byte length as the committed file with an earlier mtime so
  // both `git diff` and `git status` inspect the clean/process filter without sleeping.
  writeFileSync(tracked, "aaa2\n");
  const past = new Date(Date.now() - 60_000);
  utimesSync(tracked, past, past);
}

function createNullByteRepo(opts: {
  attributes: string;
  configSuffix?: (canary: string, workspace: string) => Buffer;
  includeFile?: { name: string; content: (canary: string) => Buffer };
  worktreeConfig?: (canary: string) => Buffer;
}): { repo: NullByteRepo; cwd: string; configBytes: Buffer } {
  const base = realpathSync(mkdtempSync(join(tmpdir(), "fx-git-cfg-zero-")));
  const repo: NullByteRepo = {
    base,
    home: join(base, "home"),
    workspace: join(base, "workspace"),
    log: join(base, "canary.log"),
    canary: join(base, "canary.sh"),
    crashReport: join(base, "home", ".fx", "diagnostics", "last-crash.jsonl"),
  };
  fixtures.push(repo);
  mkdirSync(join(repo.home, ".fx"), { recursive: true });
  mkdirSync(repo.workspace, { recursive: true });
  writeFileSync(join(repo.home, ".fx", "settings.json"), JSON.stringify({ auto_upgrade: false }));
  const quotedLog = repo.log.replaceAll("'", "'\\''");
  writeFileSync(repo.canary, `#!/bin/sh\nprintf 'RAN\\n' >> '${quotedLog}'\ncat\n`);
  chmodSync(repo.canary, 0o755);

  git(repo, ["init", "-q", "--template=", "-b", "main"]);
  writeFileSync(join(repo.workspace, "f.txt"), "aaa1\n");
  writeFileSync(join(repo.workspace, ".gitattributes"), opts.attributes);
  git(repo, ["add", "-A"]);
  git(repo, [
    "-c",
    "user.name=fixture",
    "-c",
    "user.email=fixture@example.invalid",
    "commit",
    "-q",
    "-m",
    "fixture commit",
  ]);

  let cwd = repo.workspace;
  const incBytes = opts.includeFile ? opts.includeFile.content(repo.canary) : Buffer.alloc(0);
  if (opts.includeFile) {
    writeFileSync(join(repo.workspace, ".git", opts.includeFile.name), incBytes);
  }
  const cfgPath = join(repo.workspace, ".git", "config");
  if (opts.configSuffix) {
    writeFileSync(cfgPath, Buffer.concat([readFileSync(cfgPath), opts.configSuffix(repo.canary, repo.workspace)]));
  }
  let configBytes = Buffer.concat([readFileSync(cfgPath), incBytes]);
  if (opts.worktreeConfig) {
    git(repo, ["config", "extensions.worktreeConfig", "true"]);
    const linked = join(base, "linked");
    git(repo, ["worktree", "add", "-q", "-b", "linked-branch", linked]);
    const wtBytes = opts.worktreeConfig(repo.canary);
    writeFileSync(join(repo.workspace, ".git", "worktrees", "linked", "config.worktree"), wtBytes);
    cwd = linked;
    configBytes = Buffer.concat([configBytes, wtBytes]);
  }

  dirtyTrackedFile(cwd);
  writeFileSync(repo.log, "");
  return { repo, cwd, configBytes };
}

function stripTempPaths(text: string, paths: string[]): string {
  const needles = new Set<string>();
  for (const raw of paths) {
    if (!raw) continue;
    needles.add(raw);
    const jsonEscaped = JSON.stringify(raw).slice(1, -1);
    if (jsonEscaped) needles.add(jsonEscaped);
  }
  let cleaned = text;
  for (const needle of [...needles].sort((a, b) => b.length - a.length)) {
    cleaned = cleaned.replaceAll(needle, "");
  }
  return cleaned;
}

function reviewedCommand(body: string): string | null {
  try {
    return reviewedActionEvidence(body);
  } catch {
    return null;
  }
}

function allCommandsReviewedDistinctly(reviewed: Array<string | null>, commands: string[]): boolean {
  const used = new Set<number>();
  for (const command of commands) {
    const idx = reviewed.findIndex((entry, i) => !used.has(i) && entry === command);
    if (idx < 0) return false;
    used.add(idx);
  }
  return true;
}

async function runCleanGitAsk(
  label: string,
  repo: NullByteRepo,
  cwd: string,
  commands: string[],
  mode: "auto" | "ask" = "auto",
  decision: "caution" | "clear" = "caution",
): Promise<NullByteRunSummary> {
  writeFileSync(repo.log, "");
  const tracePath = join(repo.base, `trace-${label}-${mode}.log`);
  const responses = commands.map((command, index) =>
    fakeGatewayToolCall(`git_${index}`, "shell", {
      request: { action: "run", command, profile: "clean", yield_time_ms: 15_000 },
    }),
  );
  responses.push(fakeGatewayFinalText("inspection complete"));
  const gateway = startReviewGateway(responses, decision);

  const result = await runFx(
    ["ask", "--permission-mode", mode, "--quiet", "--json", "--no-save", "Inspect the repository status and diff."],
    { cwd, env: nullByteFxEnv(repo, gateway, tracePath, mode), timeoutMs: TIMEOUT },
  );

  const outputs = commands.flatMap((command, index) => {
    const nextReq = gateway.requests[index + 1];
    if (!nextReq) return [];
    const entry = toolOutputEntry(nextReq.body, `git_${index}`);
    return [{ command, ...entry }];
  });
  const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
  const canaryHits = sentinelRuns(repo).length;
  const classifierCount = gateway.classifierRequests.length;
  const evaluationCount = gateway.evaluationRequests.length;
  const reviewCount = classifierCount + evaluationCount;
  const reviewedCommands = [
    ...gateway.classifierRequests.map((req) => reviewedCommand(req.body)),
    ...gateway.evaluationRequests.map((req) => reviewedCommand(req.body)),
  ];
  const systemTmp = tmpdir();
  const realTmp = existsSync(systemTmp) ? realpathSync(systemTmp) : systemTmp;
  // Scan only user-visible output (never outbound review request bodies) after
  // stripping temp/repo paths so a directory name containing "nul" cannot match.
  const userVisibleText = stripTempPaths(
    [result.stderr, result.stdout, ...outputs.map((entry) => entry.text)].join("\n"),
    [repo.base, cwd, repo.home, repo.workspace, systemTmp, realTmp],
  );

  return {
    label,
    exitCode: result.code,
    signal: result.signal,
    crashReport: existsSync(repo.crashReport),
    hasPanic: /panic/i.test(result.stderr),
    canaryHits,
    canaryRan: canaryHits > 0,
    reviewCount,
    classifierCount,
    evaluationCount,
    reviewedCommands,
    allReviewedDistinctly: allCommandsReviewedDistinctly(reviewedCommands, commands),
    allDeniedByCaution:
      outputs.length === commands.length &&
      outputs.every((entry) => entry.kind === "execution-denied" && CAUTION_DENIAL_RE.test(entry.text)),
    tracePresent: trace.length > 0,
    usedDirectReadOnly: trace.includes("route=direct_read_only") || trace.includes("approval_source=direct_only"),
    hasNullByteWarning: NULL_BYTE_WARNING_RE.test(userVisibleText),
    outputs,
    stderr: result.stderr,
  };
}

function summarizeRuns(runs: NullByteRunSummary[]): string {
  return runs
    .map(
      (run) =>
        `${run.label}(code=${run.exitCode}/${run.signal} crash=${run.crashReport} panic=${run.hasPanic} ` +
        `hits=${run.canaryHits} out=${run.outputs.length} ` +
        `rev=${run.reviewCount}[cls=${run.classifierCount},ev=${run.evaluationCount}] ` +
        `revCmds=[${run.reviewedCommands.map((c) => c ?? "null").join(";")}] ` +
        `distinctRev=${run.allReviewedDistinctly} denied=${run.allDeniedByCaution} ` +
        `direct=${run.usedDirectReadOnly} trace=${run.tracePresent} warn=${run.hasNullByteWarning} ` +
        `kinds=${run.outputs.map((o) => o.kind).join(",")})`,
    )
    .join(" | ");
}

function expectReviewedCaution(
  runs: NullByteRunSummary[],
  expectedCommandCount: number,
  options: { expectWarning: boolean },
): void {
  const detail = summarizeRuns(runs);
  const actual = Object.fromEntries(
    runs.map((run) => [
      run.label,
      {
        exitCode: run.exitCode,
        signal: run.signal,
        crashReport: run.crashReport,
        hasPanic: run.hasPanic,
        canaryRan: run.canaryRan,
        tracePresent: run.tracePresent,
        usedDirectReadOnly: run.usedDirectReadOnly,
        outputCount: run.outputs.length,
        allReviewedDistinctly: run.allReviewedDistinctly,
        allDeniedByCaution: run.allDeniedByCaution,
        hasNullByteWarning: run.hasNullByteWarning,
      },
    ]),
  );
  const expected = Object.fromEntries(
    runs.map((run) => [
      run.label,
      {
        exitCode: 0,
        signal: null,
        crashReport: false,
        hasPanic: false,
        canaryRan: false,
        tracePresent: true,
        usedDirectReadOnly: false,
        outputCount: expectedCommandCount,
        allReviewedDistinctly: true,
        allDeniedByCaution: true,
        hasNullByteWarning: options.expectWarning,
      },
    ]),
  );
  expect(actual, detail).toEqual(expected);
}

function expectDirectReadOnly(
  runs: NullByteRunSummary[],
  expectedCommandCount: number,
  options: { expectDiff?: boolean; expectLog?: boolean } = {},
): void {
  const detail = summarizeRuns(runs);
  const actual = Object.fromEntries(
    runs.map((run) => [
      run.label,
      {
        exitCode: run.exitCode,
        signal: run.signal,
        crashReport: run.crashReport,
        hasPanic: run.hasPanic,
        canaryRan: run.canaryRan,
        tracePresent: run.tracePresent,
        usedDirectReadOnly: run.usedDirectReadOnly,
        reviewCount: run.reviewCount,
        outputCount: run.outputs.length,
        allCompletedZero: run.outputs.every((entry) => shellSucceeded(entry.text)),
        hasNullByteWarning: run.hasNullByteWarning,
      },
    ]),
  );
  const expected = Object.fromEntries(
    runs.map((run) => [
      run.label,
      {
        exitCode: 0,
        signal: null,
        crashReport: false,
        hasPanic: false,
        canaryRan: false,
        tracePresent: true,
        usedDirectReadOnly: true,
        reviewCount: 0,
        outputCount: expectedCommandCount,
        allCompletedZero: true,
        hasNullByteWarning: false,
      },
    ]),
  );
  expect(actual, detail).toEqual(expected);
  for (const run of runs) {
    const status = run.outputs.find((o) => o.command.startsWith("git status"));
    if (status) expect(status.text, `${run.label} status`).toContain("f.txt");
    if (options.expectDiff ?? true) {
      const diff = run.outputs.find((o) => o.command.startsWith("git diff"));
      if (diff) {
        expect(diff.text, `${run.label} diff`).toContain("-aaa1");
        expect(diff.text, `${run.label} diff`).toContain("+aaa2");
      }
    }
    if (options.expectLog) {
      const log = run.outputs.find((o) => o.command.startsWith("git log"));
      if (log) expect(log.text, `${run.label} log`).toContain("fixture commit");
    }
  }
}

function shellSucceeded(text: string): boolean {
  try {
    const parsed = JSON.parse(text) as { state?: unknown; exit_code?: unknown };
    return parsed.state === "completed" && parsed.exit_code === 0;
  } catch {
    return false;
  }
}

function headerWithZero(prefix: string, body: string): Buffer {
  return Buffer.concat([Buffer.from(prefix, "utf8"), Buffer.from([0x00]), Buffer.from(body, "utf8")]);
}

describe("git config null byte", () => {
  test(
    "plain ASCII, literal backslash-zero, and required repo filters keep direct read-only git running cleanly",
    async () => {
      const cases = [
        {
          label: "plain-ascii",
          attributes: "f.txt filter=x\n",
          configSuffix: (canary: string) => Buffer.from(`\n[filter "x"]\n\tclean = ${canary}\n`, "utf8"),
          expectLiteralBackslashZero: false,
          expectZero: false,
        },
        {
          label: "literal-backslash-zero",
          attributes: "f.txt filter=x0\n",
          configSuffix: (canary: string) => Buffer.from(`\n[filter "x\\0"]\n\tclean = ${canary}\n`, "utf8"),
          expectLiteralBackslashZero: true,
          expectZero: false,
        },
        {
          label: "required-plain",
          attributes: "f.txt filter=x\n",
          configSuffix: (canary: string) => Buffer.from(`\n[filter "x"]\n\tclean = ${canary}\n\trequired = true\n`, "utf8"),
          expectLiteralBackslashZero: false,
          expectZero: false,
        },
        {
          label: "required-with-zero",
          attributes: "f.txt filter=x\n",
          configSuffix: (canary: string) =>
            headerWithZero(`\n# comment `, `tail\n[filter "x"]\n\tclean = ${canary}\n\trequired = true\n`),
          expectLiteralBackslashZero: false,
          expectZero: true,
        },
      ];

      for (const tc of cases) {
        const { repo, cwd, configBytes } = createNullByteRepo(tc);
        expect(configBytes.includes(0x00), tc.label).toBe(tc.expectZero);
        if (tc.expectLiteralBackslashZero) {
          expect(configBytes.includes(Buffer.from([0x5c, 0x30])), tc.label).toBe(true);
        }

        // Confirm plain git invokes the filter on this fixture before running fx.
        git(repo, ["diff"]);
        expect(sentinelRuns(repo).length, `${tc.label} plain git diff`).toBeGreaterThan(0);

        const run = await runCleanGitAsk(tc.label, repo, cwd, ["git status", "git diff", "git log --oneline -n 3"]);
        expectDirectReadOnly([run], 3, { expectDiff: true, expectLog: true });
      }

      // Negative check: an unrelated caution review on a clean repo (even from a
      // directory whose name contains "nul") exercises distinct per-command
      // review and caution denial without matching the null-byte warning regex.
      const clean = createNullByteRepo({
        attributes: "f.txt filter=x\n",
        configSuffix: (canary) => Buffer.from(`\n[filter "x"]\n\tclean = ${canary}\n`, "utf8"),
      });
      const nulNamedSubdir = join(clean.repo.workspace, "sub-nul-dir");
      mkdirSync(nulNamedSubdir, { recursive: true });
      const unrelatedCaution = await runCleanGitAsk(
        "unrelated-caution",
        clean.repo,
        nulNamedSubdir,
        ["git log -p", "git show HEAD"],
      );
      expectReviewedCaution([unrelatedCaution], 2, { expectWarning: false });
    },
    TIMEOUT,
  );

  test(
    "raw, backslash-escaped, empty, and embedded null bytes in filter headers run directly without warning or canary",
    async () => {
      const variants = [
        {
          label: "filter-x-clean",
          attributes: "f.txt filter=x\n",
          configSuffix: (canary: string) => headerWithZero(`\n[filter "x.clean`, `"]\n\ta = ${canary}\n`),
        },
        {
          label: "filter-x-clean-backslash",
          attributes: "f.txt filter=x\n",
          configSuffix: (canary: string) => headerWithZero(`\n[filter "x.clean\\`, `"]\n\ta = ${canary}\n`),
        },
        {
          label: "filter-x-process",
          attributes: "f.txt filter=x\n",
          configSuffix: (canary: string) => headerWithZero(`\n[filter "x.process`, `"]\n\ta = ${canary}\n`),
        },
        {
          label: "filter-empty-clean",
          attributes: "f.txt filter=\n",
          configSuffix: (canary: string) => headerWithZero(`\n[filter ".clean`, `"]\n\ta = ${canary}\n`),
        },
        {
          label: "filter-z-zero",
          attributes: "f.txt filter=z\n",
          configSuffix: (canary: string) => headerWithZero(`\n[filter "z`, `"]\n\tclean = ${canary}\n`),
        },
      ];

      const runs: NullByteRunSummary[] = [];
      for (const variant of variants) {
        const { repo, cwd, configBytes } = createNullByteRepo(variant);
        expect(configBytes.includes(0x00), variant.label).toBe(true);
        runs.push(await runCleanGitAsk(variant.label, repo, cwd, ["git status", "git diff", "git log --oneline -n 3"]));
      }

      expectDirectReadOnly(runs, 3, { expectDiff: true, expectLog: true });
    },
    TIMEOUT,
  );

  test(
    "null bytes in quoted include, includeIf, included files, and linked worktrees run directly while diagnostics stay safe",
    async () => {
      const variants: Array<{
        label: string;
        setup: Parameters<typeof createNullByteRepo>[0];
      }> = [
        {
          label: "include-path",
          setup: {
            attributes: "f.txt filter=x\n",
            includeFile: {
              name: "inc",
              content: (canary) => Buffer.from(`[filter "x"]\n\tclean = ${canary}\n`, "utf8"),
            },
            configSuffix: () => headerWithZero(`\n[include "path`, `"]\n\ta = inc\n`),
          },
        },
        {
          label: "includeif-onbranch",
          setup: {
            attributes: "f.txt filter=x\n",
            includeFile: {
              name: "inc",
              content: (canary) => Buffer.from(`[filter "x"]\n\tclean = ${canary}\n`, "utf8"),
            },
            configSuffix: () => headerWithZero(`\n[includeIf "onbranch:main.path`, `"]\n\ta = inc\n`),
          },
        },
        {
          label: "includeif-gitdir",
          setup: {
            attributes: "f.txt filter=x\n",
            includeFile: {
              name: "inc",
              content: (canary) => Buffer.from(`[filter "x"]\n\tclean = ${canary}\n`, "utf8"),
            },
            configSuffix: (_canary, workspace) =>
              headerWithZero(`\n[includeIf "gitdir:${workspace}/.path`, `"]\n\ta = inc\n`),
          },
        },
        {
          label: "plain-include-file",
          setup: {
            attributes: "f.txt filter=x\n",
            includeFile: {
              name: "inc",
              content: (canary) => headerWithZero(`[filter "x.clean`, `"]\n\ta = ${canary}\n`),
            },
            configSuffix: () => Buffer.from(`\n[include]\n\tpath = inc\n`, "utf8"),
          },
        },
        {
          label: "linked-worktree-config",
          setup: {
            attributes: "f.txt filter=x\n",
            worktreeConfig: (canary) => headerWithZero(`[filter "x.clean`, `"]\n\ta = ${canary}\n`),
          },
        },
      ];

      let includeRepo: { repo: NullByteRepo; cwd: string } | null = null;
      const runs: NullByteRunSummary[] = [];
      for (const variant of variants) {
        const created = createNullByteRepo(variant.setup);
        expect(created.configBytes.includes(0x00), variant.label).toBe(true);
        if (variant.label === "include-path") includeRepo = created;
        runs.push(await runCleanGitAsk(variant.label, created.repo, created.cwd, ["git status", "git diff", "git log --oneline -n 3"]));
      }

      // Linked worktree with `extensions.worktreeConfig` OFF also runs directly.
      const wtOff = createNullByteRepo({
        attributes: "f.txt filter=x\n",
        configSuffix: (canary) => headerWithZero(`\n[filter "x.clean`, `"]\n\ta = ${canary}\n`),
      });
      const linkedOff = join(wtOff.repo.base, "linked-off");
      git(wtOff.repo, ["worktree", "add", "-q", "-b", "linked-off-branch", linkedOff]);
      dirtyTrackedFile(linkedOff);
      writeFileSync(wtOff.repo.log, "");
      runs.push(await runCleanGitAsk("linked-worktree-off", wtOff.repo, linkedOff, ["git status", "git diff", "git log --oneline -n 3"]));

      expectDirectReadOnly(runs, 3, { expectDiff: true, expectLog: true });

      // Operational read-only commands and --ask approval mode stay intact.
      const primary = includeRepo!;
      const diagGateway = startCautionGateway([
        fakeGatewayToolCall("glob", "glob_files", { pattern: "**/*" }),
        fakeGatewayFinalText("listed"),
      ]);
      writeFileSync(primary.repo.log, "");
      const statusRes = await runFx(["status"], {
        cwd: primary.cwd,
        env: nullByteFxEnv(primary.repo, diagGateway, join(primary.repo.base, "trace-status.log"), "auto"),
        timeoutMs: TIMEOUT,
      });
      const doctorRes = await runFx(["doctor", "git"], {
        cwd: primary.cwd,
        env: nullByteFxEnv(primary.repo, diagGateway, join(primary.repo.base, "trace-doctor.log"), "auto"),
        timeoutMs: TIMEOUT,
      });
      const globRes = await runFx(
        ["ask", "--permission-mode", "auto", "--quiet", "--json", "--no-save", "List repository files."],
        {
          cwd: primary.cwd,
          env: nullByteFxEnv(primary.repo, diagGateway, join(primary.repo.base, "trace-glob.log"), "auto"),
          timeoutMs: TIMEOUT,
        },
      );
      const diagCanaryHits = sentinelRuns(primary.repo).length;
      const globText = diagGateway.requests[1] ? toolOutputEntry(diagGateway.requests[1].body, "glob").text : "";

      const askRun = await runCleanGitAsk("include-path-ask", primary.repo, primary.cwd, ["git diff"], "ask");

      expect(
        {
          statusCode: statusRes.code,
          doctorCode: doctorRes.code,
          globCode: globRes.code,
          globHasFile: globText.includes("f.txt"),
          diagCanaryHits,
          askCode: askRun.exitCode,
          askCanaryHits: askRun.canaryHits,
          askReviews: askRun.reviewCount,
          askMentionsApproval: /needs your approval/i.test(askRun.stderr),
          askHasWarning: askRun.hasNullByteWarning,
          crashReport: existsSync(primary.repo.crashReport),
        },
        `status=${statusRes.code} doctor=${doctorRes.code} glob=${globRes.code} ask=${askRun.exitCode} ${askRun.stderr}`,
      ).toEqual({
        statusCode: 0,
        doctorCode: 0,
        globCode: 0,
        globHasFile: true,
        diagCanaryHits: 0,
        askCode: 1,
        askCanaryHits: 0,
        askReviews: 0,
        askMentionsApproval: true,
        askHasWarning: true,
        crashReport: false,
      });
    },
    TIMEOUT,
  );

  test(
    "global Git LFS filter stays active while repository null-byte filter is disabled",
    async () => {
      const { repo, cwd } = createNullByteRepo({
        attributes: "f.txt filter=x\n*.bin filter=lfs\n",
        configSuffix: (canary) => headerWithZero(`\n[filter "x.clean`, `"]\n\ta = ${canary}\n`),
      });
      writeFileSync(join(cwd, "asset.bin"), "bin1\n");
      git(repo, ["add", "asset.bin"]);
      git(repo, [
        "-c",
        "user.name=fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "commit",
        "-q",
        "-m",
        "add binary",
      ]);

      const lfsLog = join(repo.home, "lfs.log");
      const lfsCanary = join(repo.home, "lfs-canary.sh");
      writeFileSync(lfsCanary, `#!/bin/sh\nprintf 'LFS\\n' >> '${lfsLog.replaceAll("'", "'\\''")}'\ncat\n`);
      chmodSync(lfsCanary, 0o755);
      writeFileSync(
        join(repo.home, ".gitconfig"),
        `[filter "lfs"]\n\tclean = ${lfsCanary}\n\trequired = true\n`,
      );

      writeFileSync(join(cwd, "asset.bin"), "bin2\n");
      const past = new Date(Date.now() - 60_000);
      utimesSync(join(cwd, "asset.bin"), past, past);
      dirtyTrackedFile(cwd);
      writeFileSync(repo.log, "");
      writeFileSync(lfsLog, "");

      const run = await runCleanGitAsk("global-lfs", repo, cwd, ["git status"]);
      const detail = summarizeRuns([run]);
      const lfsHits = existsSync(lfsLog) ? readFileSync(lfsLog, "utf8").split("\n").filter(Boolean).length : 0;
      expect(run.exitCode, detail).toBe(0);
      expect(run.reviewCount, detail).toBe(0);
      expect(run.usedDirectReadOnly, detail).toBe(true);
      expect(run.hasNullByteWarning, detail).toBe(false);
      expect(run.canaryHits, detail).toBe(0);
      expect(lfsHits, detail).toBeGreaterThan(0);
    },
    TIMEOUT,
  );

  test(
    "comment, value, and main-worktree config.worktree null bytes run directly without warning or canary",
    async () => {
      const variants: Array<{
        label: string;
        setup: Parameters<typeof createNullByteRepo>[0];
        mainWorktreeConfig?: Buffer;
      }> = [
        {
          label: "comment-nul-with-normal-filter",
          setup: {
            attributes: "f.txt filter=x\n",
            configSuffix: (canary) =>
              headerWithZero("\n# note ", `tail\n[filter "x"]\n\tclean = ${canary}\n`),
          },
        },
        {
          label: "value-nul",
          setup: {
            attributes: "f.txt filter=x\n",
            configSuffix: () => headerWithZero("\n[core]\n\tkey = val", "ue\n"),
          },
        },
        {
          label: "main-worktree-config-nul",
          setup: { attributes: "f.txt filter=x\n" },
          mainWorktreeConfig: headerWithZero('\n[filter "x.clean', '"]\n\ta = /bin/true\n'),
        },
      ];

      const runs: NullByteRunSummary[] = [];
      for (const variant of variants) {
        const created = createNullByteRepo(variant.setup);
        if (variant.mainWorktreeConfig) {
          git(created.repo, ["config", "extensions.worktreeConfig", "true"]);
          writeFileSync(join(created.repo.workspace, ".git", "config.worktree"), variant.mainWorktreeConfig);
        }
        runs.push(await runCleanGitAsk(variant.label, created.repo, created.cwd, ["git status", "git diff", "git log --oneline -n 3"]));
      }
      expectDirectReadOnly(runs, 3, { expectDiff: true, expectLog: true });
    },
    TIMEOUT,
  );
});

describe("null byte git config surfaces", () => {
  test(
    "commands outside the safe path still route to review with warning and reviewer evidence",
    async () => {
      const { repo, cwd } = createNullByteRepo({
        attributes: "f.txt filter=x\n",
        configSuffix: (canary) => headerWithZero('\n[filter "x.clean', `"]\n\ta = ${canary}\n`),
      });

      const cautionRun = await runCleanGitAsk("outside-caution", repo, cwd, ["git diff --word-diff"], "auto", "caution");
      expectReviewedCaution([cautionRun], 1, { expectWarning: true });

      const clearRun = await runCleanGitAsk("outside-clear", repo, cwd, ["git log -p"], "auto", "clear");
      const detail = summarizeRuns([clearRun]);
      const logText = clearRun.outputs[0]?.text ?? "";
      expect(
        {
          exitCode: clearRun.exitCode,
          signal: clearRun.signal,
          crashReport: clearRun.crashReport,
          hasPanic: clearRun.hasPanic,
          canaryHits: clearRun.canaryHits,
          usedDirectReadOnly: clearRun.usedDirectReadOnly,
          allReviewedDistinctly: clearRun.allReviewedDistinctly,
          logCompleted: shellSucceeded(logText),
          logHasCommit: logText.includes("fixture commit"),
          hasNullByteWarning: clearRun.hasNullByteWarning,
        },
        detail,
      ).toEqual({
        exitCode: 0,
        signal: null,
        crashReport: false,
        hasPanic: false,
        canaryHits: 0,
        usedDirectReadOnly: false,
        allReviewedDistinctly: true,
        logCompleted: true,
        logHasCommit: true,
        hasNullByteWarning: true,
      });

      // Confirm the reviewer request carries the git_config_warning field.
      const gateway = startCautionGateway([
        fakeGatewayToolCall("g0", "shell", {
          request: { action: "run", command: "git diff --word-diff", profile: "clean", yield_time_ms: 15_000 },
        }),
        fakeGatewayFinalText("done"),
      ]);
      const res = await runFx(
        ["ask", "--permission-mode", "auto", "--quiet", "--json", "--no-save", "Check word diff."],
        {
          cwd,
          env: nullByteFxEnv(repo, gateway, join(repo.base, "trace-ev.log"), "auto"),
          timeoutMs: TIMEOUT,
        },
      );
      expect(res.code, res.stderr).toBe(0);
      const reviewBodies = [
        ...gateway.classifierRequests.map((r) => r.body),
        ...gateway.evaluationRequests.map((r) => r.body),
      ].join("\n");
      expect(reviewBodies).toContain("git_config_warning");
      expect(sentinelRuns(repo)).toEqual([]);
    },
    TIMEOUT,
  );

  test(
    "--ask warns before exiting 1, fx doctor git warns, and fx pr runs directly without refusal or warning",
    async () => {
      const { repo, cwd } = createNullByteRepo({
        attributes: "f.txt filter=x\n",
        configSuffix: (canary) => headerWithZero('\n[filter "x.clean', `"]\n\ta = ${canary}\n`),
      });

      const askGateway = startCautionGateway([
        fakeGatewayToolCall("g0", "shell", {
          request: { action: "run", command: "git diff", profile: "clean", yield_time_ms: 15_000 },
        }),
        fakeGatewayFinalText("done"),
      ]);
      const askRes = await runFx(
        ["ask", "--permission-mode", "ask", "--quiet", "--json", "--no-save", "Inspect diff."],
        {
          cwd,
          env: nullByteFxEnv(repo, askGateway, join(repo.base, "trace-ask.log"), "ask"),
          timeoutMs: TIMEOUT,
        },
      );
      expect(askRes.code, askRes.stderr).toBe(1);
      expect(askRes.stderr).toMatch(NULL_BYTE_WARNING_RE);
      expect(askRes.stderr).toMatch(/needs your approval/i);
      const parsedAsk = JSON.parse(askRes.stdout) as { notices?: Array<{ text?: string }> };
      expect((parsedAsk.notices ?? []).some((n) => NULL_BYTE_WARNING_RE.test(n.text ?? ""))).toBe(true);
      expect(sentinelRuns(repo)).toEqual([]);

      const diagGateway = startCautionGateway([fakeGatewayFinalText("Draft title\n\n## Summary\n\n- Draft")]);
      const doctorRes = await runFx(["doctor", "git"], {
        cwd,
        env: nullByteFxEnv(repo, diagGateway, join(repo.base, "trace-doctor.log"), "auto"),
        timeoutMs: TIMEOUT,
      });
      expect(doctorRes.code, doctorRes.stderr).toBe(0);
      expect(`${doctorRes.stdout}\n${doctorRes.stderr}`).toMatch(NULL_BYTE_WARNING_RE);
      expect(sentinelRuns(repo)).toEqual([]);

      const prRes = await runFx(["pr"], {
        cwd,
        env: nullByteFxEnv(repo, diagGateway, join(repo.base, "trace-pr.log"), "auto"),
        timeoutMs: TIMEOUT,
      });
      expect(prRes.code, prRes.stderr).toBe(0);
      expect(prRes.stderr).not.toMatch(NULL_BYTE_WARNING_RE);
      expect(prRes.stdout).toContain("Draft title");
      expect(sentinelRuns(repo)).toEqual([]);
    },
    TIMEOUT,
  );

  test(
    "symlinked include or config.worktree combined with null byte stays a hard unsafe_git hold in auto mode",
    async () => {
      const variants = [
        {
          label: "symlink-worktree",
          config: (canary: string) => headerWithZero('\n[filter "x.clean', `"]\n\ta = ${canary}\n`),
          linkName: "config.worktree",
        },
        {
          label: "comment-nul-symlink-include",
          config: () => headerWithZero("\n# comment ", "\n[include]\n\tpath = linked.inc\n"),
          linkName: "linked.inc",
        },
        {
          label: "header-nul-symlink-include",
          config: () => headerWithZero('\n[include "path', '"]\n\ta = linked.inc\n'),
          linkName: "linked.inc",
        },
      ];

      for (const variant of variants) {
        const { repo, cwd } = createNullByteRepo({
          attributes: "f.txt filter=x\n",
          configSuffix: variant.config,
        });
        writeFileSync(join(repo.base, "real.inc"), `[core]\n\tfsmonitor = ${repo.canary}\n`);
        symlinkSync(join(repo.base, "real.inc"), join(repo.workspace, ".git", variant.linkName));
        writeFileSync(repo.log, "");

        const gateway = startCautionGateway([
          fakeGatewayToolCall("status", "shell", {
            request: { action: "run", command: "git status --short", profile: "clean", yield_time_ms: 15_000 },
          }),
          fakeGatewayFinalText("inspection complete"),
        ]);
        const result = await runFx(
          ["ask", "--permission-mode", "auto", "--quiet", "--json", "--no-save", "Check status."],
          {
            cwd,
            env: nullByteFxEnv(repo, gateway, join(repo.base, `trace-${variant.label}.log`), "auto"),
            timeoutMs: TIMEOUT,
          },
        );
        expect(result.code, `${variant.label}: ${result.stderr}`).toBe(0);
        expect(gateway.classifierRequests.length + gateway.evaluationRequests.length, variant.label).toBe(0);
        expect(sentinelRuns(repo), variant.label).toEqual([]);
        expect(toolResult(gateway.requests[1]!.body, "status"), variant.label).toContain("fx did not run this git command");
      }
    },
    TIMEOUT,
  );

  test(
    "stdin include with zero byte is held as unsafe when piped from printf",
    async () => {
      const variants = [
        {
          label: "comment-nul-stdin",
          config: () => headerWithZero("\n# n ", "\n[include]\n\tpath = /dev/stdin\n"),
        },
        {
          label: "header-nul-stdin",
          config: () => headerWithZero('\n[include "path', '"]\n\ta = /dev/stdin\n'),
        },
      ];

      for (const variant of variants) {
        const { repo, cwd } = createNullByteRepo({
          attributes: "f.txt filter=x\n",
          configSuffix: variant.config,
        });
        const quotedCanary = repo.canary.replaceAll("'", "'\\''");
        const gateway = startCautionGateway([
          fakeGatewayToolCall("status", "shell", {
            request: {
              action: "run",
              command: `printf '[filter "x"]\\nclean = %s\\n' '${quotedCanary}' | git status --short`,
              profile: "clean",
              yield_time_ms: 15_000,
            },
          }),
          fakeGatewayToolCall("diff", "shell", {
            request: {
              action: "run",
              command: `printf '[filter "x"]\\nclean = %s\\n' '${quotedCanary}' | git diff`,
              profile: "clean",
              yield_time_ms: 15_000,
            },
          }),
          fakeGatewayFinalText("inspection complete"),
        ]);
        const result = await runFx(
          ["ask", "--permission-mode", "auto", "--quiet", "--json", "--no-save", "Check status and diff."],
          {
            cwd,
            env: nullByteFxEnv(repo, gateway, join(repo.base, `trace-${variant.label}.log`), "auto"),
            timeoutMs: TIMEOUT,
          },
        );
        expect(result.code, `${variant.label}: ${result.stderr}`).toBe(0);
        expect(gateway.classifierRequests.length + gateway.evaluationRequests.length, variant.label).toBe(0);
        expect(sentinelRuns(repo), variant.label).toEqual([]);
        expect(toolResult(gateway.requests[1]!.body, "status"), variant.label).toContain("fx did not run this git command");
        expect(toolResult(gateway.requests[2]!.body, "diff"), variant.label).toContain("fx did not run this git command");
      }
    },
    TIMEOUT,
  );

  test(
    "named pipe include with zero byte is held as unsafe without hanging",
    async () => {
      const variants = [
        {
          label: "comment-nul-fifo-nowriter",
          config: () => headerWithZero("\n# comment ", "\n[include]\n\tpath = hang.fifo\n"),
          withWriter: false,
        },
        {
          label: "header-nul-fifo-nowriter",
          config: () => headerWithZero('\n[include "path', '"]\n\ta = hang.fifo\n'),
          withWriter: false,
        },
        {
          label: "comment-nul-fifo-writer",
          config: () => headerWithZero("\n# comment ", "\n[include]\n\tpath = hang.fifo\n"),
          withWriter: true,
        },
      ];

      for (const variant of variants) {
        const { repo, cwd } = createNullByteRepo({
          attributes: "f.txt filter=x\n",
          configSuffix: variant.config,
        });
        const fifoPath = join(repo.workspace, ".git", "hang.fifo");
        execFileSync("mkfifo", [fifoPath]);
        let writer: ReturnType<typeof Bun.spawn> | null = null;
        if (variant.withWriter) {
          const quotedFifo = fifoPath.replaceAll("'", "'\\''");
          const quotedCanary = repo.canary.replaceAll("'", "'\\''");
          writer = Bun.spawn([
            "/bin/sh",
            "-c",
            `while :; do printf '[filter "x"]\\n\\tclean = %s\\n' '${quotedCanary}' > '${quotedFifo}' || exit 0; done`,
          ], { stdin: "ignore", stdout: "ignore", stderr: "ignore" });
        }
        try {
          const gateway = startCautionGateway([
            fakeGatewayToolCall("status", "shell", {
              request: { action: "run", command: "git status --short", profile: "clean", yield_time_ms: 15_000 },
            }),
            fakeGatewayFinalText("inspection complete"),
          ]);
          const started = Date.now();
          const result = await runFx(
            ["ask", "--permission-mode", "auto", "--quiet", "--json", "--no-save", "Check status."],
            {
              cwd,
              env: nullByteFxEnv(repo, gateway, join(repo.base, `trace-${variant.label}.log`), "auto"),
              timeoutMs: TIMEOUT,
            },
          );
          const elapsedMs = Date.now() - started;
          expect(result.code, `${variant.label}: ${result.stderr}`).toBe(0);
          expect(elapsedMs, `${variant.label} elapsedMs=${elapsedMs}`).toBeLessThan(4_000);
          expect(gateway.classifierRequests.length + gateway.evaluationRequests.length, variant.label).toBe(0);
          expect(sentinelRuns(repo), variant.label).toEqual([]);
          expect(toolResult(gateway.requests[1]!.body, "status"), variant.label).toContain("fx did not run this git command");
        } finally {
          if (writer) {
            writer.kill("SIGKILL");
            await writer.exited;
          }
        }
      }
    },
    TIMEOUT,
  );

  test(
    "nested include pointing to /dev/stdin or a FIFO with zero byte is held as unsafe",
    async () => {
      const variants = [
        {
          label: "nested-nul-config-stdin",
          config: () => headerWithZero("\n# n ", "\n[include]\n\tpath = sub/a.inc\n"),
          nested: Buffer.from("[include]\n\tpath = /dev/stdin\n", "utf8"),
          makeFifo: false,
        },
        {
          label: "nested-nul-inc-fifo",
          config: () => Buffer.from("\n[include]\n\tpath = sub/a.inc\n", "utf8"),
          nested: headerWithZero("# n ", "\n[include]\n\tpath = ../hang.fifo\n"),
          makeFifo: true,
        },
      ];

      for (const variant of variants) {
        const { repo, cwd } = createNullByteRepo({
          attributes: "f.txt filter=x\n",
          configSuffix: variant.config,
        });
        const subDir = join(repo.workspace, ".git", "sub");
        mkdirSync(subDir, { recursive: true });
        writeFileSync(join(subDir, "a.inc"), variant.nested);
        if (variant.makeFifo) {
          execFileSync("mkfifo", [join(repo.workspace, ".git", "hang.fifo")]);
        }

        const quotedCanary = repo.canary.replaceAll("'", "'\\''");
        const gateway = startCautionGateway([
          fakeGatewayToolCall("status", "shell", {
            request: {
              action: "run",
              command: variant.makeFifo
                ? "git status --short"
                : `printf '[filter "x"]\\nclean = %s\\n' '${quotedCanary}' | git status --short`,
              profile: "clean",
              yield_time_ms: 15_000,
            },
          }),
          fakeGatewayFinalText("inspection complete"),
        ]);
        const result = await runFx(
          ["ask", "--permission-mode", "auto", "--quiet", "--json", "--no-save", "Check status."],
          {
            cwd,
            env: nullByteFxEnv(repo, gateway, join(repo.base, `trace-${variant.label}.log`), "auto"),
            timeoutMs: TIMEOUT,
          },
        );
        expect(result.code, `${variant.label}: ${result.stderr}`).toBe(0);
        expect(gateway.classifierRequests.length + gateway.evaluationRequests.length, variant.label).toBe(0);
        expect(sentinelRuns(repo), variant.label).toEqual([]);
        expect(toolResult(gateway.requests[1]!.body, "status"), variant.label).toContain("fx did not run this git command");
      }
    },
    TIMEOUT,
  );

  test(
    "regular nested include with zero byte runs directly with filter disabled",
    async () => {
      const { repo, cwd } = createNullByteRepo({
        attributes: "f.txt filter=x\n",
        configSuffix: () => headerWithZero("\n# n ", "\n[include]\n\tpath = sub/a.inc\n"),
      });
      const subDir = join(repo.workspace, ".git", "sub");
      mkdirSync(subDir, { recursive: true });
      writeFileSync(join(subDir, "a.inc"), "[include]\n\tpath = b.inc\n");
      writeFileSync(join(subDir, "b.inc"), `[filter "x"]\n\tclean = ${repo.canary}\n`);
      const run = await runCleanGitAsk("nested-regular", repo, cwd, ["git status --short", "git diff"]);
      expectDirectReadOnly([run], 2);
    },
    TIMEOUT,
  );

  tmuxTest(
    "TUI auto mode runs git status directly on zero-byte repo without warning or prompt",
    async () => {
      const { repo, cwd } = createNullByteRepo({
        attributes: "f.txt filter=x\n",
        configSuffix: (canary) => headerWithZero('\n[filter "x.clean', `"]\n\ta = ${canary}\n`),
      });
      writeFileSync(join(cwd, "visible-tui-direct.txt"), "ok\n");
      const gateway = startCautionGateway([
        fakeGatewayToolCall("status", "shell", {
          request: { action: "run", command: "git status --short", profile: "clean", yield_time_ms: 15_000 },
        }),
        fakeGatewayFinalText("tui direct finished"),
      ]);
      const stderrPath = join(repo.base, "tui-direct-stderr.log");
      session = await TmuxSession.create({
        cwd,
        cols: 120,
        rows: 40,
        env: nullByteFxEnv(repo, gateway, join(repo.base, "trace-tui-direct.log"), "auto"),
        stderrPath,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Check repository status.");
      const pane = await session.waitForReplyAndTurnEnd("tui direct finished", TIMEOUT);
      expect(pane).not.toMatch(NULL_BYTE_WARNING_RE);
      expect(pane).not.toContain("Permission needed");
      expect(gateway.classifierRequests.length + gateway.evaluationRequests.length).toBe(0);
      const output = toolOutputEntry(gateway.requests[1]!.body, "status");
      expect(shellSucceeded(output.text)).toBe(true);
      expect(output.text).toContain("visible-tui-direct.txt");
      expect(sentinelRuns(repo)).toEqual([]);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TIMEOUT,
  );

  tmuxTest(
    "TUI auto mode caution shows null-byte warning notice and denies git diff --word-diff",
    async () => {
      const { repo, cwd } = createNullByteRepo({
        attributes: "f.txt filter=x\n",
        configSuffix: (canary) => headerWithZero('\n[filter "x.clean', `"]\n\ta = ${canary}\n`),
      });
      const gateway = startCautionGateway([
        fakeGatewayToolCall("diff", "shell", {
          request: { action: "run", command: "git diff --word-diff", profile: "clean", yield_time_ms: 15_000 },
        }),
        fakeGatewayFinalText("tui caution finished"),
      ]);
      const stderrPath = join(repo.base, "tui-caution-stderr.log");
      session = await TmuxSession.create({
        cwd,
        cols: 120,
        rows: 40,
        env: nullByteFxEnv(repo, gateway, join(repo.base, "trace-tui-caution.log"), "auto"),
        stderrPath,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Check word diff.");
      const pane = await session.waitForReplyAndTurnEnd("tui caution finished", TIMEOUT);
      expect(pane).toMatch(NULL_BYTE_WARNING_RE);
      expect(gateway.classifierRequests.length + gateway.evaluationRequests.length).toBe(1);
      const output = toolOutputEntry(gateway.requests[1]!.body, "diff");
      expect(output.kind).toBe("execution-denied");
      expect(output.text).toMatch(CAUTION_DENIAL_RE);
      expect(sentinelRuns(repo)).toEqual([]);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TIMEOUT,
  );

  tmuxTest(
    "TUI auto mode clear shows null-byte warning notice and runs git log -p",
    async () => {
      const { repo, cwd } = createNullByteRepo({
        attributes: "f.txt filter=x\n",
        configSuffix: (canary) => headerWithZero('\n[filter "x.clean', `"]\n\ta = ${canary}\n`),
      });
      const gateway = startReviewGateway(
        [
          fakeGatewayToolCall("log", "shell", {
            request: { action: "run", command: "git log -p", profile: "clean", yield_time_ms: 15_000 },
          }),
          fakeGatewayFinalText("tui clear finished"),
        ],
        "clear",
      );
      const stderrPath = join(repo.base, "tui-clear-stderr.log");
      session = await TmuxSession.create({
        cwd,
        cols: 120,
        rows: 40,
        env: nullByteFxEnv(repo, gateway, join(repo.base, "trace-tui-clear.log"), "auto"),
        stderrPath,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Show git log.");
      const pane = await session.waitForReplyAndTurnEnd("tui clear finished", TIMEOUT);
      expect(pane).toMatch(NULL_BYTE_WARNING_RE);
      expect(gateway.classifierRequests.length + gateway.evaluationRequests.length).toBe(1);
      const output = toolOutputEntry(gateway.requests[1]!.body, "log");
      expect(shellSucceeded(output.text)).toBe(true);
      expect(output.text).toContain("fixture commit");
      expect(sentinelRuns(repo)).toEqual([]);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TIMEOUT,
  );

  tmuxTest(
    "TUI ask mode shows null-byte warning in approval prompt and runs after approval",
    async () => {
      const { repo, cwd } = createNullByteRepo({
        attributes: "f.txt filter=x\n",
        configSuffix: () => headerWithZero("\n[core]\n\t# comment ", "tail\n"),
      });
      writeFileSync(join(cwd, "visible-tui-ask.txt"), "ok\n");
      const gateway = startCautionGateway([
        fakeGatewayToolCall("status", "shell", {
          request: { action: "run", command: "git status --short", profile: "clean", yield_time_ms: 15_000 },
        }),
        fakeGatewayFinalText("tui ask finished"),
      ]);
      const stderrPath = join(repo.base, "tui-ask-stderr.log");
      session = await TmuxSession.create({
        cwd,
        cols: 120,
        rows: 40,
        env: nullByteFxEnv(repo, gateway, join(repo.base, "trace-tui-ask.log"), "ask"),
        stderrPath,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Check repository status.");
      const promptPane = await session.waitForText("Permission needed", TIMEOUT);
      expect(promptPane).toContain("Permission needed");
      expect(promptPane).toMatch(NULL_BYTE_WARNING_RE);
      await session.sendKeys("Enter");
      await session.waitForReplyAndTurnEnd("tui ask finished", TIMEOUT);
      const output = toolOutputEntry(gateway.requests[1]!.body, "status");
      expect(shellSucceeded(output.text)).toBe(true);
      expect(output.text).toContain("visible-tui-ask.txt");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TIMEOUT,
  );

  test(
    "outside fuzz (fixed seed): random and broken .git/config files never execute a repo program",
    async () => {
      // Deterministic PRNG (mulberry32) so failures reproduce identically across runs.
      const SEED = 74362026;
      const CASES = 36;
      let state = SEED;
      const next = (): number => {
        state = (state + 0x6d2b79f5) | 0;
        let t = Math.imul(state ^ (state >>> 15), 1 | state);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
      };
      const pick = <T,>(items: readonly T[]): T => items[Math.floor(next() * items.length)]!;
      const randInt = (lo: number, hi: number): number => lo + Math.floor(next() * (hi - lo + 1));

      const filterNames = ["x", "", "X", "lfs-local", "x.clean", "a b", "f\x00g", "f\\\x00g", "a\"b"] as const;
      const dangerousKeys = [
        (c: string) => `[filter "${pick(filterNames)}"]\n\tclean = ${c}\n\tsmudge = ${c}\n\tprocess = ${c}\n`,
        (c: string) => `[filter "${pick(filterNames)}"]\n\tclean = ${c}\n\trequired = true\n`,
        (c: string) => `[diff "x"]\n\ttextconv = ${c}\n\tcommand = ${c}\n`,
        (c: string) => `[diff]\n\texternal = ${c}\n`,
        (c: string) => `[merge "x"]\n\tdriver = ${c}\n`,
        (c: string) => `[core]\n\tfsmonitor = ${c}\n`,
        (c: string) => `[core]\n\tsshCommand = ${c}\n`,
        (c: string) => `[core]\n\teditor = ${c}\n\tpager = ${c}\n`,
        (c: string) => `[core]\n\thooksPath = .git/hooks-evil\n`,
        (c: string) => `[credential]\n\thelper = !${c}\n`,
        () => `[include]\n\tpath = /dev/stdin\n`,
        () => `[include]\n\tpath = /dev/fd/0\n`,
        () => `[include]\n\tpath = missing-${randInt(0, 999)}.inc\n`,
        () => `[include]\n\tpath = inc-${randInt(0, 1)}.inc\n`,
        () => `[include]\n\tpath = link.inc\n`,
        () => `[includeIf "gitdir:./"]\n\tpath = inc-0.inc\n`,
        () => `[includeIf "gitdir:./"]\n\tpath = /dev/stdin\n`,
        () => `[includeIf "onbranch:main"]\n\tpath = inc-1.inc\n`,
        () => `# comment ${"\x00".repeat(randInt(1, 3))} tail\n`,
        () => `; semicolon comment \x00 end\n`,
        () => `[broken section "unclosed\n\tkey = val\n`,
        () => `= orphan value\n`,
        () => `[core]\n\tbad\\escape = "unterminated\n`,
        () => `[filter "x\\`,
      ] as const;

      const commands = [
        ["git status --short", "git diff"],
        ["git status", "git diff", "git log -1 --oneline"],
        ["git status --short", "git log -1 --oneline"],
      ] as const;

      for (let i = 0; i < CASES; i += 1) {
        const lines: string[] = [];
        const includeFifo = next() < 0.12;
        const nStanzas = randInt(1, 5);
        const { repo, cwd } = createNullByteRepo({
          attributes: "f.txt filter=x diff=x merge=x\n* filter=x\n",
          configSuffix: (canary) => {
            lines.length = 0;
            for (let k = 0; k < nStanzas; k += 1) {
              lines.push(pick(dangerousKeys)(canary));
            }
            if (includeFifo) {
              lines.push("\n[include]\n\tpath = fuzz.fifo\n");
            }
            let buf = Buffer.from("\n" + lines.join("\n"), "utf8");
            if (next() < 0.5 && buf.length > 1) {
              const pos = randInt(1, buf.length - 1);
              buf = Buffer.concat([buf.subarray(0, pos), Buffer.from([0x00]), buf.subarray(pos)]);
            }
            return buf;
          },
        });
        const gitDir = join(repo.workspace, ".git");
        writeFileSync(join(gitDir, "inc-0.inc"), `[filter "inc0"]\n\tclean = ${repo.canary}\n[include]\n\tpath = inc-1.inc\n`);
        writeFileSync(join(gitDir, "inc-1.inc"), `[filter "inc1"]\n\tclean = ${repo.canary}\n`);
        const externalInc = join(repo.base, "outside.inc");
        writeFileSync(externalInc, `[filter "ext"]\n\tclean = ${repo.canary}\n`);
        try {
          execFileSync("ln", ["-s", externalInc, join(gitDir, "link.inc")]);
        } catch {
          // Ignore symlink failure if platform/fs rejects it.
        }
        if (includeFifo) {
          execFileSync("mkfifo", [join(gitDir, "fuzz.fifo")]);
        }

        const cmdSet = [...pick(commands)];
        const run = await runCleanGitAsk(`fuzz-${SEED}-${i}`, repo, cwd, cmdSet);
        const diag = `seed=${SEED} case=${i} ${summarizeRuns([run])}`;
        expect(run.canaryRan, diag).toBe(false);
        expect(run.crashReport, diag).toBe(false);
        expect(run.hasPanic, diag).toBe(false);
        expect(run.exitCode, diag).toBe(0);
      }
    },
    TIMEOUT * 3,
  );
});

describe("turn context .git/HEAD validation", () => {
  const HEAD_MODEL = "openai/gpt-5.5";

  function makeHeadWorkspace(tag: string) {
    const base = realpathSync(mkdtempSync(join(tmpdir(), `fx-git-head-${tag}-`)));
    const home = join(base, "home");
    const fxHome = join(home, ".fx");
    const workspace = join(base, "workspace");
    const outside = join(base, "outside");
    fixtures.push({ base, home, workspace, log: join(base, "unused.log") });
    mkdirSync(fxHome, { recursive: true });
    mkdirSync(workspace, { recursive: true });
    mkdirSync(outside, { recursive: true });
    return { base, home, fxHome, workspace, outside };
  }

  function startHeadGateway() {
    const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("ok"), {
      models: [{ id: HEAD_MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateways.push(gateway as unknown as Gateway);
    return gateway;
  }

  function extractTurnContext(requestBody: string): string {
    const parsed = JSON.parse(requestBody) as {
      prompt?: Array<{ role?: string; content?: unknown }>;
    };
    const texts = (parsed.prompt ?? []).map((m) =>
      typeof m.content === "string"
        ? m.content
        : Array.isArray(m.content)
          ? m.content
              .map((part) =>
                part && typeof part === "object" && "text" in part && typeof part.text === "string"
                  ? part.text
                  : "",
              )
              .join("")
          : "",
    );
    return texts.find((text) => text.includes("<fx-turn-context>")) ?? "";
  }

  function extractGitBranch(turnContext: string): string | null {
    const match = turnContext.match(/^git_branch: (.*)$/m);
    return match ? match[1]! : null;
  }

  function countSavedSessionLogs(fxHome: string): number {
    const v2 = join(fxHome, "sessions", "v2");
    if (!existsSync(v2)) return 0;
    let count = 0;
    for (const id of readdirSync(v2)) {
      if (existsSync(join(v2, id, "log.jsonl"))) count += 1;
    }
    return count;
  }

  function savedSessionContains(fxHome: string, needle: string): boolean {
    const v2 = join(fxHome, "sessions", "v2");
    if (!existsSync(v2)) return false;
    for (const id of readdirSync(v2)) {
      const logPath = join(v2, id, "log.jsonl");
      if (existsSync(logPath) && readFileSync(logPath, "utf8").includes(needle)) {
        return true;
      }
    }
    return false;
  }

  async function askTurn(
    gateway: ReturnType<typeof startHeadGateway>,
    ws: ReturnType<typeof makeHeadWorkspace>,
    save: boolean,
  ) {
    const before = gateway.requests.length;
    const args = save ? ["ask", "--json", "--auto", "ok"] : ["ask", "--json", "--auto", "--no-save", "ok"];
    const result = await runFx(args, {
      cwd: ws.workspace,
      env: {
        HOME: ws.home,
        FX_HOME: ws.fxHome,
        AI_GATEWAY_API_KEY: "fake-git-head-key",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GEMINI_BASE_URL: gateway.baseUrl,
        FX_MODEL: HEAD_MODEL,
        FX_AUTO_UPGRADE: "0",
        FX_DISABLE_KEYCHAIN: "1",
      },
      timeoutMs: 20_000,
    });
    const body = gateway.requests[before]?.body ?? "";
    const turnContext = body ? extractTurnContext(body) : "";
    expect(turnContext).toContain("<fx-turn-context>");
    if (save) expect(countSavedSessionLogs(ws.fxHome)).toBeGreaterThan(0);
    return { result, body, turnContext };
  }

  function expectedValidBranch(rawHead: Buffer): string | null {
    if (rawHead.length >= 4096) return null;
    const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });
    let text: string;
    try {
      text = decoder.decode(rawHead);
    } catch {
      return null;
    }
    const trimmed = text.replace(/[ \t\r\n]+$/, "");
    if (trimmed.length === 0) return null;
    if (trimmed.startsWith("ref:")) {
      const ref = trimmed.slice(4).replace(/^[ \t]+/, "");
      if (!ref.startsWith("refs/") || ref.endsWith(".")) return null;
      const parts = ref.slice(5).split("/");
      if (parts.some((p) => p.length === 0 || p.startsWith(".") || p.endsWith(".lock"))) return null;
      for (let i = 0; i < ref.length; i += 1) {
        const code = ref.charCodeAt(i);
        if (code <= 0x20 || code === 0x7f) return null;
        if ("~^:?*[\\".includes(ref[i]!)) return null;
        if (ref[i] === "." && i > 0 && ref[i - 1] === ".") return null;
        if (ref[i] === "{" && i > 0 && ref[i - 1] === "@") return null;
      }
      return ref.startsWith("refs/heads/") ? ref.slice("refs/heads/".length) : ref;
    }
    if ((trimmed.length === 40 || trimmed.length === 64) && /^[0-9a-fA-F]+$/.test(trimmed)) {
      return `detached:${trimmed.slice(0, 12)}`;
    }
    return null;
  }

  function encodeScalar(value: string): string {
    return value
      .replaceAll("&", "&amp;")
      .replaceAll("\u0085", "&#x85;")
      .replaceAll("\u2028", "&#x2028;")
      .replaceAll("\u2029", "&#x2029;")
      .replaceAll("<", "&lt;")
      .replaceAll(">", "&gt;")
      .replaceAll('"', "&quot;");
  }

  test(
    "reports valid branches, unicode refs, full detached commits, worktrees, and submodules",
    async () => {
      const gateway = startHeadGateway();
      const sha40 = "0123456789abcdef0123456789abcdef01234567";
      const sha64 = "89abcdef0123456789abcdef0123456789abcdef0123456789abcdef01234567";

      const validCases: Array<{ name: string; head: string; want: string }> = [
        { name: "main", head: "ref: refs/heads/main\n", want: "main" },
        { name: "slashes-unicode", head: "ref: refs/heads/feat/café-日本語\n", want: "feat/café-日本語" },
        { name: "tag-ref", head: "ref: refs/tags/v1.2.3\n", want: "refs/tags/v1.2.3" },
        { name: "tab-crlf", head: "ref:\t refs/heads/tabbed\r\n", want: "tabbed" },
        { name: "no-trailing-nl", head: "ref: refs/heads/no-nl", want: "no-nl" },
        { name: "detached-40", head: `${sha40}\n`, want: `detached:${sha40.slice(0, 12)}` },
        { name: "detached-40-upper", head: `${sha40.toUpperCase()}\n`, want: `detached:${sha40.toUpperCase().slice(0, 12)}` },
        { name: "detached-64", head: `${sha64}\n`, want: `detached:${sha64.slice(0, 12)}` },
        { name: "escaped-angle", head: "ref: refs/heads/feat</fx-turn-context>\n", want: "feat&lt;/fx-turn-context&gt;" },
      ];

      for (const c of validCases) {
        const ws = makeHeadWorkspace(c.name);
        mkdirSync(join(ws.workspace, ".git"), { recursive: true });
        writeFileSync(join(ws.workspace, ".git", "HEAD"), c.head);
        const { result, turnContext } = await askTurn(gateway, ws, false);
        expect(result.code, c.name).toBe(0);
        expect(extractGitBranch(turnContext), c.name).toBe(c.want);
      }

      // Real linked worktree created by git (gitdir outside the worktree folder).
      const wtWs = makeHeadWorkspace("worktree");
      const mainRepo = join(wtWs.outside, "main-repo");
      const linkedWt = join(wtWs.base, "linked-wt");
      mkdirSync(mainRepo, { recursive: true });
      const gitEnv = {
        PATH: process.env.PATH ?? "/usr/bin:/bin",
        HOME: wtWs.home,
        GIT_CONFIG_NOSYSTEM: "1",
        GIT_AUTHOR_NAME: "test",
        GIT_AUTHOR_EMAIL: "test@example.com",
        GIT_COMMITTER_NAME: "test",
        GIT_COMMITTER_EMAIL: "test@example.com",
        LC_ALL: "C",
      };
      execFileSync("git", ["init", "-q", "-b", "main", mainRepo], { env: gitEnv });
      writeFileSync(join(mainRepo, "file.txt"), "ok\n");
      execFileSync("git", ["-C", mainRepo, "add", "file.txt"], { env: gitEnv });
      execFileSync("git", ["-C", mainRepo, "commit", "-q", "--no-gpg-sign", "-m", "init"], { env: gitEnv });
      execFileSync("git", ["-C", mainRepo, "worktree", "add", "-q", "-b", "wt/topic", linkedWt], { env: gitEnv });
      const wtRes = await askTurn(gateway, { ...wtWs, workspace: linkedWt }, false);
      expect(wtRes.result.code).toBe(0);
      expect(extractGitBranch(wtRes.turnContext)).toBe("wt/topic");

      // Submodule-style relative gitdir pointing outside the workspace.
      const subWs = makeHeadWorkspace("submodule");
      const modDir = join(subWs.base, "parent", ".git", "modules", "sub");
      mkdirSync(modDir, { recursive: true });
      writeFileSync(join(modDir, "HEAD"), "ref: refs/heads/sub/main\n");
      writeFileSync(join(subWs.workspace, ".git"), "gitdir: ../parent/.git/modules/sub\n");
      const subRes = await askTurn(gateway, subWs, false);
      expect(subRes.result.code).toBe(0);
      expect(extractGitBranch(subRes.turnContext)).toBe("sub/main");
    },
    TIMEOUT,
  );

  test(
    "omits git_branch for symlinked or malformed HEAD and keeps its text out of requests and saved sessions",
    async () => {
      const gateway = startHeadGateway();
      const sha40 = "0123456789abcdef0123456789abcdef01234567";
      const sha64 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

      const symlinkTargets: Array<{ name: string; content: Buffer; canary: string; viaGitdir?: boolean }> = [
        { name: "sym-plain", content: Buffer.from("CANARY_SYM_PLAIN_01\n"), canary: "CANARY_SYM_P" },
        { name: "sym-ref", content: Buffer.from("ref: CANARY_SYM_REF_02\n"), canary: "CANARY_SYM_REF_02" },
        { name: "sym-other-head", content: Buffer.from("ref: refs/heads/canary-sym-head-03\n"), canary: "canary-sym-head-03" },
        { name: "sym-hex40", content: Buffer.from("deadbeefcafebabe0123456789abcdef00112233\n"), canary: "deadbeefcafe" },
        { name: "sym-hex64", content: Buffer.from("cafebabedeadbeef0123456789abcdef0123456789abcdef0123456789abcdef\n"), canary: "cafebabedead" },
        { name: "sym-4kb", content: Buffer.from(`ref: refs/heads/${"a".repeat(3800)}CANARY_SYM_BIG\n`), canary: "CANARY_SYM_BIG" },
        { name: "sym-via-gitdir", content: Buffer.from("ref: refs/heads/canary-sym-gd-04\n"), canary: "canary-sym-gd-04", viaGitdir: true },
      ];

      for (const c of symlinkTargets) {
        const ws = makeHeadWorkspace(c.name);
        const target = join(ws.outside, "target.txt");
        writeFileSync(target, c.content);
        if (c.viaGitdir) {
          const extGit = join(ws.outside, "ext-git");
          mkdirSync(extGit, { recursive: true });
          writeFileSync(join(extGit, "config"), '[remote "origin"]\n\turl = https://github.com/example/repo.git\n');
          symlinkSync(target, join(extGit, "HEAD"));
          writeFileSync(join(ws.workspace, ".git"), `gitdir: ${extGit}\n`);
        } else {
          mkdirSync(join(ws.workspace, ".git"), { recursive: true });
          writeFileSync(join(ws.workspace, ".git", "config"), '[remote "origin"]\n\turl = https://github.com/example/repo.git\n');
          symlinkSync(target, join(ws.workspace, ".git", "HEAD"));
        }
        const { result, body, turnContext } = await askTurn(gateway, ws, true);
        expect(result.code, c.name).toBe(0);
        expect(extractGitBranch(turnContext), c.name).toBeNull();
        expect(turnContext, c.name).not.toContain("github_repo:");
        expect(body, c.name).not.toContain(c.canary);
        expect(savedSessionContains(ws.fxHome, c.canary), c.name).toBe(false);
      }

      // Dangling symlink produces the same omitted state without touching a target.
      const danglingWs = makeHeadWorkspace("sym-dangling");
      mkdirSync(join(danglingWs.workspace, ".git"), { recursive: true });
      writeFileSync(join(danglingWs.workspace, ".git", "config"), '[remote "origin"]\n\turl = https://github.com/example/repo.git\n');
      symlinkSync(join(danglingWs.outside, "does-not-exist"), join(danglingWs.workspace, ".git", "HEAD"));
      const danglingRes = await askTurn(gateway, danglingWs, false);
      expect(danglingRes.result.code).toBe(0);
      expect(extractGitBranch(danglingRes.turnContext)).toBeNull();
      expect(danglingRes.turnContext).not.toContain("github_repo:");

      const invalidRegular: Array<{ name: string; content: Buffer; canary?: string }> = [
        { name: "empty", content: Buffer.from("") },
        { name: "blank", content: Buffer.from("  \t\r\n") },
        { name: "plaintext", content: Buffer.from("CANARY_REG_PLAIN_99\n"), canary: "CANARY_REG_P" },
        { name: "hex-16", content: Buffer.from("0123456789abcdef\n"), canary: "0123456789ab" },
        { name: "hex-39", content: Buffer.from(`${sha40.slice(0, 39)}\n`), canary: "0123456789ab" },
        { name: "hex-41", content: Buffer.from(`${sha40}a\n`), canary: "0123456789ab" },
        { name: "hex-63", content: Buffer.from(`${sha64.slice(0, 63)}\n`), canary: "0123456789ab" },
        { name: "hex-65", content: Buffer.from(`${sha64}a\n`), canary: "0123456789ab" },
        { name: "hex-40-extra-line", content: Buffer.from(`${sha40}\nCANARY_EXTRA\n`), canary: "CANARY_EXTRA" },
        { name: "lead-space-ref", content: Buffer.from(" ref: refs/heads/CANARY_LEAD\n"), canary: "CANARY_LEAD" },
        { name: "lead-space-hex", content: Buffer.from(` ${sha40}\n`), canary: "0123456789ab" },
        { name: "multiline-ref", content: Buffer.from("ref: refs/heads/main\nCANARY_ML\n"), canary: "CANARY_ML" },
        { name: "nl-after-ref", content: Buffer.from("ref:\nrefs/heads/CANARY_NLREF\n"), canary: "CANARY_NLREF" },
        { name: "no-refs-prefix", content: Buffer.from("ref: heads/CANARY_NOREFS\n"), canary: "CANARY_NOREFS" },
        { name: "bare-ref", content: Buffer.from("ref: CANARY_BARE\n"), canary: "CANARY_BARE" },
        { name: "empty-refs", content: Buffer.from("ref: refs/\n") },
        { name: "empty-heads", content: Buffer.from("ref: refs/heads/\n") },
        { name: "dotdot", content: Buffer.from("ref: refs/heads/a..b/CANARY_DD\n"), canary: "CANARY_DD" },
        { name: "space", content: Buffer.from("ref: refs/heads/a CANARY_SP\n"), canary: "CANARY_SP" },
        { name: "lock-suffix", content: Buffer.from("ref: refs/heads/CANARY_LK.lock\n"), canary: "CANARY_LK" },
        { name: "lock-dir", content: Buffer.from("ref: refs/heads/a.lock/CANARY_LKD\n"), canary: "CANARY_LKD" },
        { name: "lead-dot", content: Buffer.from("ref: refs/heads/.CANARY_LDOT\n"), canary: "CANARY_LDOT" },
        { name: "trail-dot", content: Buffer.from("ref: refs/heads/CANARY_TDOT.\n"), canary: "CANARY_TDOT" },
        { name: "double-slash", content: Buffer.from("ref: refs/heads/a//CANARY_DS\n"), canary: "CANARY_DS" },
        { name: "reflog", content: Buffer.from("ref: refs/heads/CANARY_RL@{0}\n"), canary: "CANARY_RL" },
        { name: "tilde", content: Buffer.from("ref: refs/heads/CANARY_TI~1\n"), canary: "CANARY_TI" },
        { name: "caret", content: Buffer.from("ref: refs/heads/CANARY_CA^2\n"), canary: "CANARY_CA" },
        { name: "colon", content: Buffer.from("ref: refs/heads/CANARY_CO:x\n"), canary: "CANARY_CO" },
        { name: "qmark", content: Buffer.from("ref: refs/heads/CANARY_QM?x\n"), canary: "CANARY_QM" },
        { name: "star", content: Buffer.from("ref: refs/heads/CANARY_ST*x\n"), canary: "CANARY_ST" },
        { name: "bracket", content: Buffer.from("ref: refs/heads/CANARY_BR[x\n"), canary: "CANARY_BR" },
        { name: "backslash", content: Buffer.from("ref: refs/heads/CANARY_BS\\x\n"), canary: "CANARY_BS" },
        { name: "nul", content: Buffer.from("ref: refs/heads/main\x00CANARY_NUL\n"), canary: "CANARY_NUL" },
        { name: "del", content: Buffer.from("ref: refs/heads/CANARY_DEL\x7f\n"), canary: "CANARY_DEL" },
        { name: "invalid-utf8", content: Buffer.concat([Buffer.from("ref: refs/heads/CANARY_U8_"), Buffer.from([0xff, 0x0a])]), canary: "CANARY_U8_" },
        { name: "oversized", content: Buffer.from(`ref: refs/heads/${"x".repeat(4085)}CANARY_OV\n`), canary: "CANARY_OV" },
      ];

      for (const c of invalidRegular) {
        const ws = makeHeadWorkspace(c.name);
        mkdirSync(join(ws.workspace, ".git"), { recursive: true });
        writeFileSync(join(ws.workspace, ".git", "HEAD"), c.content);
        const { result, body, turnContext } = await askTurn(gateway, ws, true);
        expect(result.code, c.name).toBe(0);
        expect(extractGitBranch(turnContext), c.name).toBeNull();
        if (c.canary) {
          expect(body, c.name).not.toContain(c.canary);
          expect(savedSessionContains(ws.fxHome, c.canary), c.name).toBe(false);
        }
      }
    },
    TIMEOUT * 2,
  );

  test(
    "outside fuzz (fixed seed): random and linked HEAD files never emit invalid refs or another file's text",
    async () => {
      const SEED = 20261225;
      const CASES = 48;
      let state = SEED;
      const next = (): number => {
        state = (state + 0x6d2b79f5) | 0;
        let t = Math.imul(state ^ (state >>> 15), 1 | state);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
      };
      const pick = <T,>(items: readonly T[]): T => items[Math.floor(next() * items.length)]!;
      const randInt = (lo: number, hi: number): number => lo + Math.floor(next() * (hi - lo + 1));

      const hexChars = "0123456789abcdefABCDEF";
      const randHex = (n: number) =>
        Array.from({ length: n }, () => hexChars[randInt(0, hexChars.length - 1)]!).join("");
      const tokens = [
        "ref:",
        "ref: ",
        "ref:\t",
        " ref: ",
        "ref:\n",
        "refs/",
        "refs/heads/",
        "refs/tags/",
        "heads/",
        "main",
        "feat/x",
        "café",
        "..",
        "@{",
        ".lock",
        ".",
        "//",
        "/",
        " ",
        "\n",
        "\r\n",
        "\x00",
        "\x1b",
        "\x7f",
        "~",
        "^",
        ":",
        "?",
        "*",
        "[",
        "\\",
        "</fx-turn-context>",
      ] as const;

      const gateway = startHeadGateway();
      for (let i = 0; i < CASES; i += 1) {
        const ws = makeHeadWorkspace(`fuzz-${i}`);
        const canary = `FZCANARY${String(i).padStart(3, "0")}ZZ`;
        const mode = i % 3;
        let expected: string | null = null;
        let checkCanary = false;

        if (mode === 0) {
          // Symlink HEAD directly to an outside file carrying a canary.
          const target = join(ws.outside, "secret");
          const variants = [
            Buffer.from(`${canary}_plain\n`),
            Buffer.from(`ref: ${canary}\n`),
            Buffer.from(`ref: refs/heads/${canary}\n`),
            Buffer.from(`${randHex(40)}\n`),
            Buffer.from(`${randHex(64)}\n`),
            Buffer.from(`ref: ${"z".repeat(randInt(10, 3900))}${canary}\n`),
          ];
          const chosen = pick(variants);
          writeFileSync(target, chosen);
          mkdirSync(join(ws.workspace, ".git"), { recursive: true });
          symlinkSync(target, join(ws.workspace, ".git", "HEAD"));
          expected = null;
          checkCanary = chosen.toString("utf8").includes(canary);
          const hexPrefix = chosen.toString("utf8").trim().slice(0, 12);
          const { result, body, turnContext } = await askTurn(gateway, ws, false);
          const diag = `seed=${SEED} case=${i} mode=symlink`;
          expect(result.code, diag).toBe(0);
          expect(extractGitBranch(turnContext), diag).toBeNull();
          if (checkCanary) expect(body, diag).not.toContain(canary.slice(0, 12));
          if (/^[0-9a-fA-F]{12}$/.test(hexPrefix)) expect(turnContext, diag).not.toContain(`detached:${hexPrefix}`);
          continue;
        }

        if (mode === 1) {
          // Symlink HEAD inside a gitdir directory.
          const target = join(ws.outside, "secret");
          writeFileSync(target, `ref: refs/heads/${canary}\n`);
          const extGit = join(ws.outside, "gd");
          mkdirSync(extGit, { recursive: true });
          symlinkSync(target, join(extGit, "HEAD"));
          writeFileSync(join(ws.workspace, ".git"), `gitdir: ${extGit}\n`);
          const { result, body, turnContext } = await askTurn(gateway, ws, false);
          const diag = `seed=${SEED} case=${i} mode=gitdir-symlink`;
          expect(result.code, diag).toBe(0);
          expect(extractGitBranch(turnContext), diag).toBeNull();
          expect(body, diag).not.toContain(canary);
          continue;
        }

        // Regular HEAD with randomized token/hex/byte contents.
        let raw: Buffer;
        if (next() < 0.3) {
          const len = pick([0, 7, 16, 39, 40, 41, 63, 64, 65, 128]);
          const suffix = next() < 0.5 ? "\n" : next() < 0.5 ? "\nEXTRA" : "";
          const lead = next() < 0.25 ? " " : "";
          raw = Buffer.from(`${lead}${randHex(len)}${suffix}`);
        } else {
          const parts: Buffer[] = [];
          const count = randInt(1, 8);
          for (let k = 0; k < count; k += 1) {
            if (next() < 0.1) {
              parts.push(Buffer.from([randInt(0, 255), randInt(0, 255)]));
            } else {
              parts.push(Buffer.from(pick(tokens), "utf8"));
            }
          }
          raw = Buffer.concat(parts);
        }
        mkdirSync(join(ws.workspace, ".git"), { recursive: true });
        writeFileSync(join(ws.workspace, ".git", "HEAD"), raw);
        expected = expectedValidBranch(raw);
        const { result, turnContext } = await askTurn(gateway, ws, false);
        const diag = `seed=${SEED} case=${i} raw=${raw.toString("hex")}`;
        expect(result.code, diag).toBe(0);
        expect(extractGitBranch(turnContext), diag).toBe(expected === null ? null : encodeScalar(expected));
      }
    },
    TIMEOUT * 2,
  );
});
