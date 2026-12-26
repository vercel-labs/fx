// Model-backed eval helpers. Requires a built binary and AI_GATEWAY_API_KEY.
import { expect } from "bun:test";
import { execFileSync, execSync, spawn as nodeSpawn } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

export const FX_BIN = resolve(import.meta.dirname, "../../zig-out/bin/fx");
export const REPO_ROOT = resolve(import.meta.dirname, "../..");

/** The Codex and Grok client versions this build of fx sends, read from its source. */
export const pinnedClientVersions = (() => {
  const source = readFileSync(join(REPO_ROOT, "src/core/gateway/provider_versions.zig"), "utf8");
  const pinned = (name: string) => {
    const match = source.match(new RegExp(`pub const ${name} = "(\\d+\\.\\d+\\.\\d+)";`));
    if (!match) throw new Error(`no ${name} in src/core/gateway/provider_versions.zig`);
    return match[1];
  };
  return { codex: pinned("codex_client_version"), grok: pinned("grok_client_version") };
})();

export const EVAL_MODELS = [
  "anthropic/claude-sonnet-4.6",
  "xai/grok-4.20-multi-agent-beta",
] as const;

export const EVAL_MODEL: string = process.env.EVAL_MODEL ?? EVAL_MODELS[0];

function loadDotEnv(): Record<string, string> {
  const candidates = [join(REPO_ROOT, ".env"), join(REPO_ROOT, ".env.local")];
  const vars: Record<string, string> = {};
  for (const file of candidates) {
    if (!existsSync(file)) continue;
    const lines = readFileSync(file, "utf-8").split("\n");
    for (const line of lines) {
      const trimmed = line.trim();
      if (!trimmed || trimmed.startsWith("#")) continue;
      const eq = trimmed.indexOf("=");
      if (eq < 0) continue;
      const key = trimmed.slice(0, eq).trim();
      let value = trimmed.slice(eq + 1).trim();
      if (
        (value.startsWith('"') && value.endsWith('"')) ||
        (value.startsWith("'") && value.endsWith("'"))
      ) {
        value = value.slice(1, -1);
      }
      vars[key] = value;
    }
  }
  return vars;
}

export function shouldLoadDotEnv(
  environment: NodeJS.ProcessEnv = process.env,
): boolean {
  return environment.FX_E2E_DISABLE_DOTENV !== "1";
}

const dotEnvVars = shouldLoadDotEnv() ? loadDotEnv() : {};

for (const [k, v] of Object.entries(dotEnvVars)) {
  if (!process.env[k]) process.env[k] = v;
}

export interface HeadlessResult {
  output: string;
  final_output?: string;
  exit_code: number;
  model: string;
  session_id: string;
  steps: number;
  tool_calls: Array<{
    name: string;
    status: string;
    arguments?: Record<string, unknown> | null;
    command_result?: {
      kind?: string;
      command?: string;
      cwd?: string;
      exit_code?: number;
      signal?: string | null;
      timed_out?: boolean;
      stdout_bytes?: number;
      stderr_bytes?: number;
      truncated?: boolean;
    };
    question?: string;
  }>;
  error?: string;
}

export interface EvalResult {
  json: HeadlessResult;
  stdout: string;
  stderr: string;
  code: number | null;
  workDir: string;
}

export interface EvalOptions {
  /**
   * Wall-clock budget for the whole run. fx is stopped when it runs out, and
   * the same value is fx's default limit for shell commands.
   */
  timeoutSec?: number;
  cwd?: string;
  model?: string;
  setup?: (dir: string) => Promise<void>;
  /** Runs on the eval's fx home before fx starts, such as to write its MCP servers. */
  homeSetup?: (home: string) => Promise<void>;
  /** Replaces the built-in base prompt for this run, as `fx ask --system` does. */
  system?: string;
}

const PREFIX = "fx-eval-";
const HOME_PREFIX = "fx-eval-home-";
const TEST_HOME_PREFIX = "0-";
const SKILL_FIXTURE_PREFIX = /^[0-9-]*$/;

let digitTempDirSeq = 0;

/**
 * Creates a unique directory under `baseDir` with a short digit-and-hyphen
 * suffix (`<prefix><pid>-<seq>`, appending timestamp and attempt only on
 * collision). Unlike `mkdtempSync`, the generated name holds no random ASCII
 * letters so skill path search (`skillMatch` in
 * `src/core/skills/skill_runtime.zig`) cannot accidentally match it.
 */
function makeDigitTempDir(baseDir: string, prefix: string, resolveRealpath: boolean): string {
  const base = resolveRealpath ? realpathSync(baseDir) : baseDir;
  for (let attempt = 0; attempt < 64; attempt += 1) {
    const seq = ++digitTempDirSeq;
    const suffix = attempt === 0 ? `${process.pid}-${seq}` : `${process.pid}-${Date.now()}-${seq}-${attempt}`;
    const candidate = join(base, `${prefix}${suffix}`);
    try {
      mkdirSync(candidate, { mode: 0o700 });
      return resolveRealpath ? realpathSync(candidate) : candidate;
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "EEXIST") continue;
      throw error;
    }
  }
  throw new Error(`Could not create unique directory for ${prefix}`);
}

/**
 * Creates a unique temp root for fixtures that install `SKILL.md` files.
 *
 * Skill search also matches `Skill.path` (`skillMatch` in
 * `src/core/skills/skill_runtime.zig`), so both descriptive words in a prefix
 * (such as `fx-skills-menu-many-` holding `man`) and a random alphanumeric
 * `mkdtempSync` suffix (such as `hJfMaN` or `1InPuT`) can make a query match
 * unrelated fixture skills. Both prefix and suffix hold only digits and hyphens
 * so no alphabetic skill query can match the fixture folder's name.
 */
export function makeSkillFixtureRoot(prefix = "0-", baseDir = "/tmp"): string {
  if (!SKILL_FIXTURE_PREFIX.test(prefix)) {
    throw new Error(
      `makeSkillFixtureRoot prefix ${JSON.stringify(prefix)} must hold only digits and hyphens so skill path search cannot match it`,
    );
  }
  return makeDigitTempDir(baseDir, prefix, true);
}

export function createWorkDir(): string {
  return mkdtempSync(join(tmpdir(), PREFIX));
}

export function cleanupWorkDir(dir: string): void {
  try {
    nodeSpawn("rm", ["-rf", dir], { stdio: "ignore", detached: true }).unref();
  } catch {}
}

export function createIsolatedTestHome(): string {
  // Keep test homes under /tmp so the MCP owner socket stays within macOS's 103-byte Unix address limit.
  // Use digits and hyphens only so skill path search cannot match the home folder's name.
  return makeDigitTempDir("/tmp", TEST_HOME_PREFIX, false);
}

export function cleanupIsolatedTestHome(home: string): void {
  rmSync(home, { recursive: true, force: true });
}

/**
 * Runs cleanup steps in order, isolating each step so an earlier throw never
 * skips later steps (such as removing a temp root or killing a child). When
 * `bodyFailed` is true, teardown errors are logged and never replace the
 * original error; otherwise the first teardown error is rethrown after all
 * remaining steps finish.
 */
export async function runTeardown(
  steps: ReadonlyArray<readonly [label: string, fn: () => void | Promise<void>]>,
  bodyFailed = false,
): Promise<void> {
  let firstError: unknown;
  let hasError = false;
  for (const [label, fn] of steps) {
    try {
      await fn();
    } catch (err) {
      if (bodyFailed || hasError) {
        console.error(`teardown(${label}) failed:`, err);
      } else {
        firstError = err;
        hasError = true;
      }
    }
  }
  if (hasError) throw firstError;
}

/** Synchronous twin of `runTeardown` for sync helpers and `catch` blocks. */
export function runTeardownSync(
  steps: ReadonlyArray<readonly [label: string, fn: () => void]>,
  bodyFailed = false,
): void {
  let firstError: unknown;
  let hasError = false;
  for (const [label, fn] of steps) {
    try {
      fn();
    } catch (err) {
      if (bodyFailed || hasError) {
        console.error(`teardown(${label}) failed:`, err);
      } else {
        firstError = err;
        hasError = true;
      }
    }
  }
  if (hasError) throw firstError;
}

export function createEvalHome(): string {
  // Keep eval homes under /tmp so the MCP owner socket stays within macOS's 103-byte Unix address limit.
  const home = mkdtempSync(join("/tmp", HOME_PREFIX));
  try {
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    writeFileSync(
      join(home, ".fx", "settings.json"),
      JSON.stringify({
        permission_mode: "auto",
        permission: {
          bash: "allow",
          edit: "allow",
          read: "allow",
        },
      }) + "\n",
      { mode: 0o600 },
    );
    return home;
  } catch (err) {
    runTeardownSync([["cleanupEvalHome", () => cleanupEvalHome(home)]], true);
    throw err;
  }
}

export function cleanupEvalHome(home: string): void {
  rmSync(home, { recursive: true, force: true });
}

export function buildEvalProcessEnv(
  home: string,
  model: string,
  own: Record<string, string | undefined> = {},
): Record<string, string | undefined> {
  return fxChildEnv(
    {
      NO_COLOR: "1",
      HOME: home,
      PATH: process.env.PATH ?? "",
      FX_MODEL: model,
      ...own,
    },
    { keepCredentials: true, inherited: { ...dotEnvVars, ...process.env } },
  );
}

export function buildEvalArgs(prompt: string, timeoutSec: number, system?: string): string[] {
  // fx reads --timeout in seconds.
  return [
    "ask",
    "--auto",
    "--json",
    "--no-save",
    ...(system === undefined ? [] : ["--system", system]),
    "--timeout",
    String(timeoutSec),
    prompt,
  ];
}

export async function runEval(
  prompt: string,
  opts: EvalOptions = {},
): Promise<EvalResult> {
  const { timeoutSec = 300, model = EVAL_MODEL, setup, homeSetup, system } = opts;

  const workDir = opts.cwd ?? createWorkDir();
  let home: string | undefined;
  let bodyFailed = false;

  try {
    home = createEvalHome();
    if (homeSetup) {
      await homeSetup(home);
    }
    if (setup) {
      await setup(workDir);
    }

    if (!existsSync(FX_BIN)) {
      throw new Error(
        `fx binary not found at ${FX_BIN}. Run 'zig build' first.`,
      );
    }

    const args = buildEvalArgs(prompt, timeoutSec, system);
    const env = buildEvalProcessEnv(home, model);

    const result = await new Promise<{
      stdout: string;
      stderr: string;
      code: number | null;
      timedOut: boolean;
    }>((resolvePromise) => {
      const child = nodeSpawn(FX_BIN, args, {
        env: plainEnv(env),
        cwd: workDir,
        stdio: ["pipe", "pipe", "pipe"],
      });

      const stdoutBufs: Buffer[] = [];
      const stderrBufs: Buffer[] = [];
      child.stdout.on("data", (d: Buffer) => stdoutBufs.push(d));
      child.stderr.on("data", (d: Buffer) => stderrBufs.push(d));
      child.stdin.end();

      let timedOut = false;
      const timer = setTimeout(() => {
        // fx may have exited already with its close event still pending.
        timedOut =
          child.exitCode === null &&
          child.signalCode === null &&
          child.kill("SIGKILL");
      }, timeoutSec * 1000);

      child.on("close", (code: number | null) => {
        clearTimeout(timer);
        resolvePromise({
          stdout: Buffer.concat(stdoutBufs).toString(),
          stderr: Buffer.concat(stderrBufs).toString(),
          code,
          timedOut,
        });
      });
    });

    if (result.timedOut) {
      throw new Error(
        `fx ask did not finish within ${timeoutSec}s\nstderr: ${result.stderr.slice(-1000)}`,
      );
    }

    let json: HeadlessResult;
    try {
      json = JSON.parse(result.stdout.trim());
    } catch {
      throw new Error(
        `Failed to parse fx JSON output.\nstdout: ${result.stdout}\nstderr: ${result.stderr}`,
      );
    }

    console.log("\n--- eval result ---");
    console.log(`  exit code: ${result.code}`);
    console.log(`  json.exit_code: ${json.exit_code}`);
    console.log(`  json.model: ${json.model}`);
    console.log(`  json.steps: ${json.steps}`);
    console.log(`  json.tool_calls: ${json.tool_calls?.length ?? 0}`);
    console.log(`  json.output length: ${json.output.length}`);
    if (json.error) {
      console.log(`  json.error: ${json.error}`);
      console.log(`  json.output: ${json.output.slice(0, 500)}`);
    }
    if (result.stderr) {
      console.log(`  stderr (last 500): ${result.stderr.slice(-500)}`);
    }
    console.log("--- end eval result ---\n");

    if (json.error) {
      throw new Error(
        `fx returned error: ${json.error}\nstderr: ${result.stderr.slice(-1000)}`,
      );
    }

    return {
      json,
      stdout: result.stdout,
      stderr: result.stderr,
      code: result.code,
      workDir,
    };
  } catch (err) {
    bodyFailed = true;
    throw err;
  } finally {
    runTeardownSync(
      [["cleanupEvalHome", () => { if (home) cleanupEvalHome(home); }]],
      bodyFailed,
    );
  }
}

export function assertFileExists(dir: string, relativePath: string): void {
  const full = join(dir, relativePath);
  expect(existsSync(full)).toBe(true);
}

export function assertNoFile(dir: string, relativePath: string): void {
  const full = join(dir, relativePath);
  expect(existsSync(full)).toBe(false);
}

export function assertFileContains(
  dir: string,
  relativePath: string,
  pattern: string | RegExp,
): void {
  const full = join(dir, relativePath);
  expect(existsSync(full)).toBe(true);
  const content = readFileSync(full, "utf-8");
  if (typeof pattern === "string") {
    expect(content).toContain(pattern);
  } else {
    expect(content).toMatch(pattern);
  }
}

export function assertAnyFileContains(
  dir: string,
  extensions: string[],
  pattern: string,
): void {
  const extArgs = extensions.map((e) => `--include=*.${e}`).join(" ");
  try {
    execSync(`grep -r ${extArgs} -l ${JSON.stringify(pattern)} .`, {
      cwd: dir,
      stdio: "pipe",
    });
  } catch {
    throw new Error(
      `No file with extensions [${extensions.join(", ")}] in ${dir} contains "${pattern}"`,
    );
  }
}

export function assertCommandSucceeds(
  dir: string,
  cmd: string,
  timeoutMs = 120_000,
): void {
  try {
    execSync(cmd, { cwd: dir, stdio: "pipe", timeout: timeoutMs });
  } catch (e) {
    const stderr =
      e && typeof e === "object" && "stderr" in e
        ? (e as { stderr: Buffer }).stderr?.toString()
        : "";
    throw new Error(`Command failed in ${dir}: ${cmd}\n${stderr}`);
  }
}

export function assertAnyFileExists(
  dir: string,
  relativePaths: string[],
): void {
  const found = relativePaths.some((p) => existsSync(join(dir, p)));
  if (!found) {
    throw new Error(`None of [${relativePaths.join(", ")}] exist in ${dir}`);
  }
}

export function assertStepCount(
  result: EvalResult,
  bounds: { min?: number; max?: number },
): void {
  const { steps } = result.json;
  if (bounds.min !== undefined) {
    expect(steps).toBeGreaterThanOrEqual(bounds.min);
  }
  if (bounds.max !== undefined) {
    expect(steps).toBeLessThanOrEqual(bounds.max);
  }
}

export function assertToolUsed(
  result: EvalResult,
  toolName: string,
): void {
  const used = result.json.tool_calls?.some((tc) => tc.name === toolName);
  expect(used).toBe(true);
}

export function assertFirstToolIn(
  result: EvalResult,
  toolNames: readonly string[],
): void {
  const first = result.json.tool_calls?.[0]?.name;
  expect(first, `expected first tool to be one of ${toolNames.join(", ")}`).toBeDefined();
  expect(toolNames).toContain(first!);
}

export function assertToolNotUsed(
  result: EvalResult,
  toolName: string,
): void {
  const used = result.json.tool_calls?.some((tc) => tc.name === toolName);
  expect(used).toBe(false);
}

export function assertNoAskUserQuestionMatching(
  result: EvalResult,
  pattern: string | RegExp,
): void {
  const askCalls = result.json.tool_calls?.filter(
    (tc) => tc.name === "ask_user_question",
  ) ?? [];
  if (askCalls.length === 0) return;

  const matchingOrUninspectable = askCalls.some((tc) => {
    const question = tc.question;
    if (!question) return true;
    return typeof pattern === "string"
      ? question.includes(pattern)
      : pattern.test(question);
  });
  expect(matchingOrUninspectable).toBe(false);
}

export function assertTerminalExecMatches(
  result: EvalResult,
  pattern: RegExp,
): void {
  const matched = recordedTerminalExecCommands(result).some((command) => pattern.test(command));
  expect(matched).toBe(true);
}

export function assertNoTerminalExecMatches(
  result: EvalResult,
  pattern: RegExp,
): void {
  const matched = recordedTerminalExecCommands(result).some((command) => pattern.test(command));
  expect(matched).toBe(false);
}

function recordedTerminalExecCommands(result: EvalResult): string[] {
  const commands = new Set<string>();
  for (const tc of result.json.tool_calls ?? []) {
    if (tc.name !== "shell") continue;
    const command = tc.command_result?.command;
    if (command) commands.add(command);
  }
  for (const match of result.stderr.matchAll(/^Running (.+)$/gm)) {
    const command = match[1]?.trim();
    if (command) commands.add(command);
  }
  return [...commands];
}

export function assertFirstTerminalExecMatches(
  result: EvalResult,
  pattern: RegExp,
): void {
  const first = result.json.tool_calls?.[0];
  expect(first?.name).toBe("shell");
  expect(pattern.test(first?.command_result?.command ?? "")).toBe(true);
}

// Generic fx CLI runner for deterministic command coverage.

export interface FxRunResult {
  stdout: string;
  stderr: string;
  code: number | null;
  signal: NodeJS.Signals | null;
  timedOut: boolean;
  killSent: boolean;
  elapsedMs: number;
  pid: number | null;
  processStateAtTimeout: string;
  // Empty unless needsProcessSnapshot says to take it.
  processStateAfterClose: string;
}

// A system-wide ps can take seconds on a busy machine, so a plain nonzero
// exit, which many tests expect, skips it unless the caller asks for it.
export function needsProcessSnapshot(
  close: { code: number | null; signal: NodeJS.Signals | null; timedOut: boolean },
  requested = false,
): boolean {
  return close.timedOut || close.signal !== null || (requested && close.code !== 0);
}

function captureFxProcessState(): string {
  try {
    return execFileSync("ps", ["-ww", "-axo", "pid,ppid,stat,etime,command"], {
      encoding: "utf8",
      timeout: 10_000,
    }).split("\n").filter((line) =>
      line.includes("/zig-out/bin/fx") ||
      line.includes("mcp-modern-") ||
      line.includes("mcp-legacy-") ||
      line.includes("bun test")
    ).join("\n");
  } catch (error) {
    // A diagnostic for a failure already found, so it names why it has no
    // snapshot, such as a ps that timed out, and never throws over that failure.
    const { status, code, signal } = (error ?? {}) as { status?: number | null; code?: string; signal?: string | null };
    return `process snapshot unavailable: ps ${code === "ETIMEDOUT" ? "did not answer (ETIMEDOUT)" : signal ? `ended by ${signal}` : `failed (${code ?? `exit status ${status}`})`}`;
  }
}

/// The credentials fx reads from the environment.
export const CREDENTIAL_ENV_KEYS = [
  "AI_GATEWAY_API_KEY",
  "VERCEL_OIDC_TOKEN",
  "VERCEL_TOKEN",
] as const;

/// A name that fx never reads and no test sets. Every test process sets it
/// below, and fxChildEnv removes it with the rest of DEFAULT_UNSET_ENV_KEYS,
/// so an environment that carries it is a copy of process.env, which
/// TmuxSession refuses (buildTmuxLaunchCommand).
export const RUNNER_CANARY_ENV_KEY = "FX_TEST_RUNNER_CANARY";

/// Names that a developer's shell, or a long-lived tmux server, can hold and
/// that must reach a test's fx only when the test sets them itself.
export const DEFAULT_UNSET_ENV_KEYS = [
  ...CREDENTIAL_ENV_KEYS,
  "FX_TEST_GATEWAY_CHAT_URL",
  "FX_TEST_GATEWAY_MODELS_URL",
  "FX_TEST_GATEWAY_CREDITS_URL",
  "FX_TEST_UPGRADE_BASE_URL",
  "FX_TEST_UPGRADE_CHECK_INTERVAL_MS",
  "FX_TEST_UPGRADE_IDLE_QUIET_MS",
  "FX_TEST_VERCEL_API_URL",
  "FX_TEST_OAUTH_ISSUER_URL",
  "FX_TEST_CHATGPT_ISSUER_URL",
  "FX_TEST_CHATGPT_ORIGIN",
  "FX_TEST_CHATGPT_REVOKE_URL",
  "FX_TEST_CHATGPT_TOKEN_URL",
  "FX_TEST_GROK_ISSUER_URL",
  "FX_TEST_GROK_ORIGIN",
  "FX_TEST_GROK_REVOKE_URL",
  "FX_TEST_GROK_TOKEN_URL",
  "FX_TEST_GROK_USERINFO_URL",
  "FX_TEST_GEMINI_BASE_URL",
  "FX_TEST_GOOGLE_AUTH_URL",
  "FX_TEST_GOOGLE_CLIENT_ID",
  "FX_TEST_GOOGLE_CLIENT_SECRET",
  "FX_TEST_GOOGLE_REVOKE_URL",
  "FX_TEST_GOOGLE_TOKEN_URL",
  "FX_TEST_OPENAI_CODEX_MODELS_URL",
  "FX_TEST_OPENAI_CODEX_RESPONSES_URL",
  "FX_TEST_XAI_GROK_MODALITIES_URL",
  "FX_TEST_XAI_GROK_MODELS_URL",
  "FX_TEST_XAI_GROK_RESPONSES_URL",
  "FX_TEST_SLACK_ORIGIN",
  "FX_TEST_USAGE_CLOCK_FILE",
  "FX_PERMISSION_MODE",
  // A developer's provider choice would send a test to a login it did not set up.
  "FX_PROVIDER",
  // A developer's routing and reviewer model would beat the ones a test's
  // settings file sets.
  "FX_PROVIDER_ORDER",
  "FX_PROVIDER_STRICT",
  "FX_REVIEW_MODEL",
  // The same holds for every other setting fx reads from the environment
  // (`src/core/config/env_settings.zig`), except FX_SOUND, which
  // `fxChildEnv` sets to 0 itself.
  "FX_MODEL",
  "FX_MAX_AGENT_STEPS",
  "FX_ULTRAFAST",
  "FX_AUTO_COMPACT_PERCENT",
  "FX_THEME",
  "FX_AUTO_UPGRADE",
  "FX_HOME",
  // A developer's FX_SYNC_UPDATES=0 would turn off every test fx's
  // synchronized updates, which tests that read ESC[?2026h look for. A test
  // that needs a value sets it.
  "FX_SYNC_UPDATES",
  // A developer's terminal recording would start on every test's fx, and the
  // bridge of the fx session that started their tmux server would point
  // `fx mcp call` at that session.
  "FX_DEBUG_RECORD",
  "FX_DEBUG_RECORD_SILENT_BANNER",
  // A developer's review recording would save every test's safety reviews.
  "FX_DEBUG_REVIEW_RECORD",
  "FX_RECORD",
  "FX_RECORD_INPUT",
  "FX_MCP_CALL_SOCKET",
  "FX_MCP_CALL_TOKEN",
  "FX_SOCKET",
  "FX_TOKEN",
  // The fx session that started a developer's tmux server, the subagent in
  // it, the fx outside that one, or that fx's binary, would reach every
  // test's fx.
  "FX_SESSION_ID",
  "FX_AGENT",
  "FX_PARENT_SESSION_ID",
  "FX_BIN",
  // A terminal that supports program resume, such as Rex, gives each shell a
  // token, and every test's fx would then send resume reports with it.
  "OSC7577_TOKEN",
  // An update restart hands the next fx the status record the terminal holds,
  // and a test's fx that got one would skip its first status report.
  "FX_RELAUNCH_PROGRAM_STATUS",
  // A Rex tab gives each shell these, and a test's fx must never reach the
  // developer's Rex through them.
  "REX_BIN_DIR",
  "REX_BLOCK",
  "REX_SERVER",
  // Every other name fx reads, which the test "every FX_ name fx reads from
  // the environment is in DEFAULT_UNSET_ENV_KEYS, except the few the harness
  // passes on purpose" finds. A developer's traces would write to their files
  // and to every test's stderr, a bench run changes what starts, the sign-in,
  // search, skill, and hook switches change what a test's fx does, and libfx
  // reads its own settings from its host's environment.
  "FX_TRACE",
  "FX_TRACE_LOG",
  "FX_TRACE_SCOPES",
  "FX_TRACE_STDERR",
  "FX_BENCH",
  // Nightly fuzz-coverage test runner folder override; tests inherit the binary's baked-in folder.
  "FX_COVERAGE_DIR",
  "FX_UI_OBSERVE_DIR",
  "FX_AUTH_MODE",
  "FX_OAUTH_CLIENT_ID",
  "FX_NO_OPEN_BROWSER",
  "FX_WEB_SEARCH_BACKEND",
  "FX_SKILL_SYMLINK_AUTHORITIES",
  "FX_HERDR",
  "FX_EFFORT",
  "FX_FAST",
  "FX_CONFIGURED_PROVIDERS",
  "FX_GOOGLE_PLAN",
  // fx reads its test holds, fault injections, and timing overrides in release
  // builds, so a switch left in the outer shell would change every test's fx.
  // A test that sets one passes it explicitly.
  "FX_TEST_ACP_COMMIT_FAIL",
  "FX_TEST_APPROVAL_SCREEN_FAIL",
  "FX_TEST_AUTHORITATIVE_START_RELEASE",
  "FX_TEST_AUTH_LOCK_CONTENTION",
  "FX_TEST_CACHE_WARMING_TTL_MS",
  "FX_TEST_CLOSER_FINISH_HELD",
  "FX_TEST_CLOSER_FINISH_RELEASE",
  "FX_TEST_CANCEL_END_HELD",
  "FX_TEST_CANCEL_END_RELEASE",
  "FX_TEST_CANCEL_MARK_SYNCED",
  "FX_TEST_CANCEL_MARK_DEFERRED",
  "FX_TEST_COMMAND_INDETERMINATE_AFTER_EXIT",
  "FX_TEST_COMMAND_OUTPUT_INCOMPLETE_AFTER_EXIT",
  "FX_TEST_DOCTOR_DEADLINE_MS",
  "FX_TEST_DOCTOR_SESSIONS_HELD",
  "FX_TEST_DOCTOR_SESSIONS_RELEASE",
  "FX_TEST_FAIL_ON_DURABLE_MUTATION",
  "FX_TEST_SESSION_TOOL_CALLS_FAIL",
  "FX_TEST_INPUT_LOOP_NETWORK_GUARD",
  "FX_TEST_INSTANCES",
  "FX_TEST_MCP_CALL_ROOM_WAIT_MS",
  "FX_TEST_MCP_CALL_TURN_WAIT_MS",
  "FX_TEST_MCP_IDLE_MS",
  "FX_TEST_MCP_OWNER_BUILD",
  "FX_TEST_MONITOR_GAP_MS",
  "FX_TEST_MONITOR_EVERY_MS",
  "FX_TEST_MONITOR_RUN_TIMEOUT_MS",
  "FX_TEST_QUESTION_LIMIT_MS",
  "FX_TEST_RECOVERY_RETRY_BUDGET_MS",
  "FX_TEST_REPORT_DELIVERY_HELD",
  "FX_TEST_REPORT_DELIVERY_RELEASE",
  "FX_TEST_REVIEW_RETRY_BUDGET_MS",
  "FX_TEST_SESSION_FINALIZE_HELD",
  "FX_TEST_SESSION_FINALIZE_RELEASE",
  "FX_TEST_SESSION_OPEN_HELD",
  "FX_TEST_SESSION_OPEN_RELEASE",
  "FX_TEST_SESSION_WRITE_HELD",
  "FX_TEST_SESSION_WRITE_RELEASE",
  "FX_TEST_SHELL_QUIET_NOTICE_MS",
  "FX_TEST_SHELL_YIELD_HELD",
  "FX_TEST_SHELL_YIELD_RELEASE",
  "FX_TEST_SHUTDOWN_RELEASE_HELD",
  "FX_TEST_SHUTDOWN_RELEASE_RELEASE",
  "FX_TEST_SKIP_ONBOARDING",
  "FX_TEST_STEER_YIELD_GRACE_MS",
  "FX_TEST_SUBAGENT_CLOSE_HELD",
  "FX_TEST_SUBAGENT_CLOSE_RELEASE",
  "FX_TEST_SUBAGENT_END_HELD",
  "FX_TEST_SUBAGENT_END_RELEASE",
  "FX_TEST_SUBAGENT_PUBLISH_HELD",
  "FX_TEST_SUBAGENT_PUBLISH_RELEASE",
  "FX_TEST_SUBAGENT_SETTLE_HELD",
  "FX_TEST_SUBAGENT_SETTLE_RELEASE",
  "FX_TEST_SUBAGENT_START_FAIL",
  "FX_TEST_SUBAGENT_START_HELD",
  "FX_TEST_SUBAGENT_START_RELEASE",
  "FX_TEST_SUBAGENT_START_WAIT_MS",
  "FX_TEST_TERMINAL_BACKEND_CLEANUP_DELAY_MS",
  "FX_TEST_TERMINAL_COMMAND_BOUNDARY_DELAY_MS",
  "FX_TEST_TERMINAL_FAIL_CANCELLATION_OPEN",
  "FX_TEST_TERMINAL_FAIL_SIGNAL_STAGE",
  "FX_TEST_TERMINAL_WRITE_BARRIER_PATH",
  "FX_TEST_TERMINAL_WRITE_DELAY_MS",
  "FX_TEST_WORKSPACE_CAPTURE_START_HELD",
  "FX_TEST_WORKSPACE_CAPTURE_START_RELEASE",
  "FX_TEST_WEB_FETCH_DNS_READY",
  "FX_TEST_WEB_FETCH_DNS_RELEASE",
  "FX_TEST_GREP_RELEASE",
  "FX_TEST_HISTORY_SLICE_BYTES",
  "FX_TEST_HISTORY_FILL_RELEASE",
  "FX_TEST_ACP_PROMPT_TERMINAL_READY",
  "FX_TEST_ACP_PROMPT_REAP_READY",
  "FX_TEST_ACP_PROMPT_RELEASE",
  "FX_TEST_ACP_PERMISSION_READY",
  "FX_TEST_ACP_PERMISSION_RELEASE",
  RUNNER_CANARY_ENV_KEY,
  // The tmux server and pane of the shell that ran the tests. They change
  // how an fx started with them draws, and would point a tmux command it
  // ran at the developer's server.
  "TMUX",
  "TMUX_PANE",
  // SSH session variables from the host shell (such as a remote test runner).
  // They switch fx into remote-terminal clipboard, browser-open, and inline-
  // image modes; tests of SSH behavior set them explicitly.
  "SSH_CONNECTION",
  "SSH_CLIENT",
  "SSH_TTY",
] as const;

/// The names on `DEFAULT_UNSET_ENV_KEYS` that tmux sets for each pane it
/// starts, naming the pane's own server: a test's private one
/// (tests/e2e/tmux-helpers.ts TEST_TMUX_SERVER). A pane's command keeps them.
export const PANE_OWN_ENV_KEYS: readonly string[] = ["TMUX", "TMUX_PANE"];

process.env[RUNNER_CANARY_ENV_KEY] = "1";

/// Throws when `env`, which `door` (such as "TmuxSession") was given for fx,
/// carries `RUNNER_CANARY_ENV_KEY` at the value `inherited` holds. Only a copy
/// of this process's environment, such as `{ ...process.env }`, carries it,
/// since no test sets it. A door does not unset a name the test sets, so the
/// copy would hand fx every name on `DEFAULT_UNSET_ENV_KEYS` that the
/// developer's or the runner's shell holds. A test's own value of such a name
/// passes, even when the shell holds the same value. `advice` ends the error:
/// what the caller of `door` should pass instead.
export function refuseCopiedEnv(
  door: string,
  env: Record<string, string | undefined>,
  inherited: Record<string, string | undefined> = process.env,
  advice = "Build it with fxChildEnv(...), or set only the names the test needs.",
): void {
  const canary = inherited[RUNNER_CANARY_ENV_KEY];
  if (canary === undefined || env[RUNNER_CANARY_ENV_KEY] !== canary) return;
  throw new Error(`${door} env is a copy of process.env: it carries ${RUNNER_CANARY_ENV_KEY}. ${advice}`);
}

/// The key that marks the object fxChildEnv returns. It is an enumerable
/// symbol key, so a spread such as `{ ...fxChildEnv(...), NAME: value }` and
/// Object.assign keep it, while Object.keys, Object.entries, for...in, and
/// JSON ignore it. It is writable and configurable like any other key, so
/// Object.assign can copy one marked env onto another. Object.fromEntries and
/// structuredClone drop it. A child process does not ignore it: Bun.spawn and
/// Bun.spawnSync, and on some Bun versions node:child_process's spawnSync and
/// execFileSync, give the child a variable named by the symbol's description,
/// `fxChildEnv=true`. So each process start that gets fxChildEnv's output
/// passes `plainEnv(env)`: the fx-spawn.ts doors, TmuxSession's tmux client,
/// and the tests' other spawns.
const FX_CHILD_ENV_MARK = Symbol("fxChildEnv");

/// `env` with only its string keys, for a process start: no fxChildEnv mark
/// reaches the child as a variable.
export function plainEnv<Env extends Record<string, string | undefined>>(env: Env): Env {
  return Object.fromEntries(Object.entries(env)) as Env;
}

/// Whether `env` is fxChildEnv's output, or a spread of it.
export function isFxChildEnv(env: Record<string, string | undefined>): boolean {
  return Object.prototype.hasOwnProperty.call(env, FX_CHILD_ENV_MARK);
}

/// Refuses fxChildEnv's output for `door`, a door that builds the rest of
/// fx's environment itself: a copy of the whole shell environment there would
/// replace or keep names that the door decides. `advice` ends the error: what
/// the caller of `door` should pass instead.
export function refuseFxChildEnv(door: string, env: Record<string, string | undefined>, advice: string): void {
  if (!isFxChildEnv(env)) return;
  throw new Error(`${door} env is fxChildEnv(...) output, a copy of the whole shell environment. ${advice}`);
}

/// How a test changes the environment it starts fx with: each name of
/// `DEFAULT_UNSET_ENV_KEYS` removed, `FX_SOUND=0`, then `own` on top, so each
/// key the caller sets, even one on that list, reaches fx as given, and a key
/// it sets to `undefined` is removed. A test never plays sound unless it sets
/// `FX_SOUND` itself: fx plays host audio through afplay on macOS even when
/// its output goes to pipes. With `keepCredentials` the inherited credentials
/// stay, for runs on the developer's own key, such as evals and live tests.
/// `fxChildEnv` applies the changes to a process's environment, and
/// `fxPaneEnvArgs` writes them for a tmux pane's command.
export function fxEnvChanges(
  own: Record<string, string | undefined> = {},
  options: { keepCredentials?: boolean } = {},
): { unset: string[]; set: Record<string, string> } {
  return envChanges("fxEnvChanges", own, options, process.env);
}

/// `fxEnvChanges` for `door`, which refuses an `own` that is a copy of
/// `inherited` or `fxChildEnv`'s output: `own` is what the test sets on top of
/// the environment.
function envChanges(
  door: string,
  own: Record<string, string | undefined>,
  options: { keepCredentials?: boolean },
  inherited: Record<string, string | undefined>,
): { unset: string[]; set: Record<string, string> } {
  const advice = "Pass only the names the test sets on top of the environment that fx inherits.";
  refuseCopiedEnv(door, own, inherited, advice);
  refuseFxChildEnv(door, own, advice);
  const kept = new Set<string>(options.keepCredentials ? CREDENTIAL_ENV_KEYS : []);
  const set: Record<string, string> = { FX_SOUND: "0" };
  const unset = new Set<string>(DEFAULT_UNSET_ENV_KEYS.filter((key) => !kept.has(key)));
  for (const [key, value] of Object.entries(own)) {
    if (value === undefined) {
      delete set[key];
      unset.add(key);
    } else {
      set[key] = value;
      unset.delete(key);
    }
  }
  return { unset: [...unset], set };
}

/// The environment a test starts fx with: `inherited` with `fxEnvChanges`.
export function fxChildEnv(
  own: Record<string, string | undefined> = {},
  options: { keepCredentials?: boolean; inherited?: Record<string, string | undefined> } = {},
): Record<string, string | undefined> {
  const inherited = options.inherited ?? process.env;
  const env: Record<string, string | undefined> = { ...inherited };
  const changes = envChanges("fxChildEnv", own, options, inherited);
  for (const key of changes.unset) delete env[key];
  for (const key of Object.keys(own)) if (own[key] === undefined) env[key] = undefined;
  const built: Record<string, string | undefined> = { ...env, ...changes.set };
  Object.defineProperty(built, FX_CHILD_ENV_MARK, { value: true, enumerable: true, writable: true, configurable: true });
  return built;
}

/// `fxEnvChanges` as the arguments of `env` before a tmux pane's command,
/// `-u NAME ... NAME=value ...`, each one quoted for the shell. A pane starts
/// from the tmux server's environment, not from the client that asked for
/// it, so a server that runs already, such as a developer's with
/// `FX_SOUND=max`, would give the pane its own values without them.
export function fxPaneEnvArgs(own: Record<string, string | undefined> = {}): string[] {
  const changes = envChanges("fxPaneEnvArgs", own, {}, process.env);
  const kept = (key: string) => PANE_OWN_ENV_KEYS.includes(key) && !Object.prototype.hasOwnProperty.call(own, key);
  return [
    ...changes.unset.filter((key) => !kept(key)).flatMap((key) => ["-u", shellQuoteArg(key)]),
    ...Object.entries(changes.set).map(([key, value]) => shellQuoteArg(`${key}=${value}`)),
  ];
}

function shellQuoteArg(value: string): string {
  return `'${value.replaceAll("'", `'\\''`)}'`;
}

export async function runFx(
  args: string[],
  opts: {
    cwd?: string;
    env?: Record<string, string | undefined>;
    stdin?: string | Uint8Array;
    timeoutMs?: number;
    // Take the process snapshot on any nonzero exit, for a caller that
    // prints it when fx fails.
    processSnapshot?: boolean;
    // Another fx binary, such as a release build an eval compares with this one.
    bin?: string;
  } = {},
): Promise<FxRunResult> {
  refuseFxChildEnv(
    "runFx",
    opts.env ?? {},
    "runFx builds fx's environment itself, so the copy would replace its own names, such as NO_COLOR. " +
      "Pass only the names the test sets; runFx builds the rest.",
  );
  refuseCopiedEnv("runFx", opts.env ?? {}, process.env, "Pass only the names the test sets; runFx builds the rest.");
  const bin = opts.bin ?? FX_BIN;
  if (!existsSync(bin)) {
    throw new Error(`fx binary not found at ${bin}. Run 'zig build' first.`);
  }

  const { cwd, timeoutMs = 15_000 } = opts;

  return new Promise<FxRunResult>((resolvePromise) => {
    // Evals and live tests run on the developer's own key, so runFx keeps it.
    const env: Record<string, string | undefined> = fxChildEnv({
      NO_COLOR: "1",
      HOME: process.env.HOME ?? "",
      PATH: process.env.PATH ?? "",
    }, { keepCredentials: true, inherited: { ...dotEnvVars, ...process.env } });
    for (const [key, value] of Object.entries(opts.env ?? {})) {
      if (value === undefined) {
        delete env[key];
      } else {
        env[key] = value;
      }
    }
    const child = nodeSpawn(bin, args, {
      env: plainEnv(env),
      cwd: cwd ?? REPO_ROOT,
      stdio: ["pipe", "pipe", "pipe"],
    });

    const stdoutBufs: Buffer[] = [];
    const stderrBufs: Buffer[] = [];
    child.stdout.on("data", (d: Buffer) => stdoutBufs.push(d));
    child.stderr.on("data", (d: Buffer) => stderrBufs.push(d));
    child.stdin.end(opts.stdin);

    const startedAtMs = performance.now();
    let timedOut = false;
    let killSent = false;
    let processStateAtTimeout = "";
    const timer = setTimeout(() => {
      timedOut = true;
      processStateAtTimeout = captureFxProcessState();
      killSent = child.kill("SIGKILL");
    }, timeoutMs);

    child.on("close", (code: number | null, signal: NodeJS.Signals | null) => {
      clearTimeout(timer);
      resolvePromise({
        stdout: Buffer.concat(stdoutBufs).toString(),
        stderr: Buffer.concat(stderrBufs).toString(),
        code,
        signal,
        timedOut,
        killSent,
        elapsedMs: performance.now() - startedAtMs,
        pid: child.pid ?? null,
        processStateAtTimeout,
        processStateAfterClose: needsProcessSnapshot({ code, signal, timedOut }, opts.processSnapshot)
          ? captureFxProcessState()
          : "",
      });
    });
  });
}

export const HAS_API_KEY: boolean = !!(
  process.env.AI_GATEWAY_API_KEY || process.env.VERCEL_OIDC_TOKEN
);

export const DEFAULT_PROXY_FLUSH_TIMEOUT_MS = 10_000;

export async function awaitBoundedPending(
  pending: Promise<unknown>[],
  timeoutMs: number,
  onTimeout?: () => void,
): Promise<boolean> {
  if (pending.length === 0) return true;
  let timer: ReturnType<typeof setTimeout> | undefined;
  const settled = await Promise.race([
    Promise.allSettled(pending).then(() => true),
    new Promise<false>((resolve) => {
      timer = setTimeout(() => resolve(false), timeoutMs);
    }),
  ]);
  if (timer !== undefined) clearTimeout(timer);
  if (!settled) onTimeout?.();
  return settled;
}

export function tapTextStream(
  source: ReadableStream<Uint8Array>,
  onComplete: (text: string) => void,
): { stream: ReadableStream<Uint8Array>; done: Promise<void> } {
  const reader = source.getReader();
  const decoder = new TextDecoder();
  let text = "";
  let clientOpen = true;
  let controller!: ReadableStreamDefaultController<Uint8Array>;
  const stream = new ReadableStream<Uint8Array>({
    start(c) {
      controller = c;
    },
    cancel() {
      // Keep draining upstream until EOF or abort even if the client stops early.
      clientOpen = false;
    },
  });
  const done = (async () => {
    try {
      while (true) {
        const { done: finished, value } = await reader.read();
        if (finished) break;
        text += decoder.decode(value, { stream: true });
        if (clientOpen) {
          try {
            controller.enqueue(value);
          } catch {
            // Client closed concurrently; finish recording until upstream closes.
            clientOpen = false;
          }
        }
      }
      text += decoder.decode();
      onComplete(text);
      if (clientOpen) {
        try {
          controller.close();
        } catch {
          // Client closed concurrently.
        }
      }
    } catch (err) {
      if (clientOpen) {
        try {
          controller.error(err);
        } catch {
          // Client closed concurrently.
        }
      }
    }
  })();
  return { stream, done };
}

/** One tool call of a response stream, with the arguments the model wrote. */
export interface ResponseToolCall {
  id: string;
  name: string;
  inputRaw: string;
  providerExecuted: boolean;
}

/** JSON text with every object's keys sorted, or the text itself, trimmed, when it is not JSON. */
export function canonicalJson(raw: string): string {
  const sorted = (value: unknown): unknown =>
    Array.isArray(value)
      ? value.map(sorted)
      : value && typeof value === "object"
        ? Object.fromEntries(Object.keys(value).sort().map((key) => [key, sorted((value as Record<string, unknown>)[key])]))
        : value;
  try {
    return JSON.stringify(sorted(JSON.parse(raw)));
  } catch {
    return raw.trim();
  }
}

/**
 * The tool calls of one response stream, in order, with the arguments the
 * model wrote, before fx repairs them. It reads the parts as fx's Gateway
 * client does (`src/gateway/client.zig`): a `tool-call` part that leaves out
 * its input or tool takes them from the input parts with its id; one whose id
 * no input part used joins the ended input parts of the same tool and
 * arguments, which a provider streamed under a provisional id; and input
 * parts that never end in a `tool-call` part are a call of their own. A part
 * with the id of a call that a `tool-call` part already ended starts a new
 * call, which fx keeps under a new id.
 */
export function parseStreamToolCalls(stream: string): ResponseToolCall[] {
  const calls: Array<ResponseToolCall & { state: "open" | "ended" | "final" }> = [];
  const withId = (id: string) => calls.find((call) => call.id === id && call.state !== "final");
  for (const line of stream.split("\n")) {
    if (!line.startsWith("data: ") || !line.includes('"tool-')) continue;
    let part: Record<string, unknown>;
    try {
      part = JSON.parse(line.slice(6)) as Record<string, unknown>;
    } catch {
      continue;
    }
    const providerExecuted = part.providerExecuted === true;
    if (part.type === "tool-input-start" && typeof part.id === "string") {
      if (!withId(part.id)) calls.push({ id: part.id, name: String(part.toolName ?? ""), inputRaw: "", providerExecuted, state: "open" });
    } else if ((part.type === "tool-input-delta" || part.type === "tool-input-end") && typeof part.id === "string") {
      const call = withId(part.id);
      if (call?.state !== "open") continue;
      if (part.type === "tool-input-end") call.state = "ended";
      else if (typeof part.delta === "string") call.inputRaw += part.delta;
    } else if (part.type === "tool-call" && typeof part.toolCallId === "string") {
      const hasInput = part.input !== undefined;
      const inputRaw = typeof part.input === "string" ? part.input : JSON.stringify(part.input ?? null);
      const toolName = typeof part.toolName === "string" ? part.toolName : "";
      const streamed =
        withId(part.toolCallId) ??
        (hasInput && toolName ? calls.find((call) => call.state === "ended" && call.name === toolName && canonicalJson(call.inputRaw) === canonicalJson(inputRaw)) : undefined);
      const call = {
        id: part.toolCallId,
        name: part.toolName === undefined ? (streamed?.name ?? "") : toolName,
        inputRaw: hasInput ? inputRaw : (streamed?.inputRaw ?? "null"),
        providerExecuted,
        state: "final" as const,
      };
      if (streamed) Object.assign(streamed, call);
      else calls.push(call);
    }
  }
  return calls.map(({ state: _, ...call }) => call);
}

export type SubagentCall = {
  action?: string;
  agent?: string;
  agents?: string[];
  message?: string;
};

/** Subagent names targeted by a `close` call (singular `agent` or batch `agents`). */
export function closedSubagentNames(call: SubagentCall): string[] {
  // fx refuses the whole call when it sets both fields or any name is invalid.
  if (call.action !== "close" || (call.agent !== undefined && call.agents !== undefined)) return [];
  const names = call.agent !== undefined ? [call.agent] : Array.isArray(call.agents) ? call.agents : [];
  return names.every((name) => typeof name === "string" && name.length > 0 && name !== "parent") ? names : [];
}

/** Subagents still open after a sequence of `subagent` calls (ignoring `"parent"`). */
export function openSubagents(calls: readonly SubagentCall[]): string[] {
  const open = new Set<string>();
  for (const call of calls) {
    if (call.action === "message" && call.agent && call.agent !== "parent") {
      open.add(call.agent);
    } else if (call.action === "close") {
      for (const name of closedSubagentNames(call)) open.delete(name);
    }
  }
  return [...open];
}
