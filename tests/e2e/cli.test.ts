import { describe, expect, test } from "bun:test";
import { parseToolResultJson } from "./tool-result-json";
import { spawnSync } from "node:child_process";
import { createHash, generateKeyPairSync } from "node:crypto";
import { createServer } from "node:net";
import {
  chmodSync,
  closeSync,
  constants,
  existsSync,
  linkSync,
  lstatSync,
  mkdtempSync,
  mkdirSync,
  openSync,
  readFileSync,
  readdirSync,
  realpathSync,
  renameSync,
  rmSync,
  symlinkSync,
  utimesSync,
  writeFileSync,
  writeSync,
} from "node:fs";
import { homedir, platform, tmpdir } from "node:os";
import { basename, dirname, join, sep } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  FX_BIN,
  fxChildEnv,
  plainEnv,
  HAS_API_KEY,
  makeSkillFixtureRoot,
  REPO_ROOT,
  runFx,
  runTeardown,
  runTeardownSync,
} from "../evals/eval-helpers";
import { loadsPreloadedLibraries } from "./preloaded-libraries";
import {
  buildChannel,
  expectedBuild,
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayRoutedFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  fakeShellRun,
  startDynamicFakeGateway,
  shellQuote,
  startFakeGateway,
  TITLE_GENERATION_MARKER,
  TmuxSession,
  tmuxAvailable,
  tokenPassCatalog,
  nonRepeatingText,
  tokenPassServedRouting,
  tokenPassUsedUpRouting,
} from "./tmux-helpers";
import { onlySessionId, saveAsOlderFx, savedSession, savedText, sessionDir, withoutConversionNotice } from "./saved-sessions";
import { PtySession } from "./pty-session";
import { startFakeIssuer } from "./fx-login-fakes";
import { anyFxLoginStored, fxLoginStoreSnapshot, lastFxLoginKey, oldFxRecord, signInKeyedFxLogin, storedFxLogin, storedKeyedFxLogin } from "./fx-login-store";
import { startRemoteSetupFixture } from "./remote-setup-fixture";
import {
  codexBreakdownBody,
  codexProfileBody,
  codexUsageBody,
  DAY_MS,
  googleUsageBody,
  grokBillingBody,
  grokSettingsBody,
  type ReportRow,
  tokenPassBase,
  tokenPassCreditsBody,
  USAGE_NOW_MS,
  usageEnv,
  usageFake,
  utcDate,
  writeChatGptLogin,
  writeGoogleLogin as writeGoogleUsageLogin,
  writeGrokLogin,
  writeUsageClock,
} from "./usage-fakes";
import { bunSpawnFx, spawnFxSync } from "./fx-spawn";
import { waitForCondition, waitForFileState, waitForPath } from "./fixtures/shared-helpers";
import { ISO_UTC_MS, SECRET_CUT_MARKER, expectShownFreeText, withoutCallDetails } from "./ask-tool-calls";
import { SeededRng } from "./net-sandbox/prng";

// The Linux revoked-terminal tests inject EIO through LD_PRELOAD.
const PRELOADS_LIBRARIES = loadsPreloadedLibraries(FX_BIN);

const TIMEOUT = 15_000;
const NO_GATEWAY_AUTH = {
  AI_GATEWAY_API_KEY: undefined,
  VERCEL_OIDC_TOKEN: undefined,
};

/** Keeps an fx login sign-out that an earlier logout or stopped login left at `issuerUrl`, as `pending_revocation.zig` writes it. Returns the record's path and text. */
function writeKeptFxLoginSignOut(home: string, issuerUrl: string): { path: string; text: string } {
  const fxDir = join(home, ".fx");
  mkdirSync(fxDir, { recursive: true, mode: 0o700 });
  chmodSync(fxDir, 0o700);
  const path = join(fxDir, "auth-revocations.json");
  const text = JSON.stringify({
    version: 1,
    entries: [{
      saved_at_ms: Date.now() - 60_000,
      refresh_token: "kept-refresh-token",
      access_token: "kept-access-token",
      issuer: issuerUrl,
      client_id: "test-client",
    }],
  }) + "\n";
  writeFileSync(path, text, { mode: 0o600 });
  chmodSync(path, 0o600);
  return { path, text };
}
// `fx config` shows these when they're set, so its tests clear them.
const NO_SETTING_ENV = Object.fromEntries(
  [
    "FX_PROVIDER", "FX_MODEL", "FX_ULTRAFAST", "FX_REVIEW_MODEL", "FX_PROVIDER_ORDER", "FX_PROVIDER_STRICT",
    "FX_PERMISSION_MODE", "FX_MAX_AGENT_STEPS", "FX_AUTO_COMPACT_PERCENT", "FX_THEME", "FX_SOUND", "FX_AUTO_UPGRADE",
  ].map((name) => [name, undefined]),
);
const MISSING_AUTH_MESSAGE =
  "fx needs access to Vercel AI Gateway. Run fx login to sign in, fx login vercel --api-key to use an API key, or set AI_GATEWAY_API_KEY.";
const MODERN_MCP_FIXTURE = join(
  import.meta.dirname,
  "fixtures",
  "mcp-modern-stdio.mjs",
);

const KEYCHAIN_SERVICE = "FX_AI_GATEWAY_API_KEY";

/** Resolves true once `path` exists, and fails with what is there when it does not appear within `waitForFileState`'s limit. */
/// Turns on `experimental.child_cooperation` in the profile at `home`, which
/// gives each command FX_SESSION_ID, FX_AGENT, FX_PARENT_SESSION_ID, and FX_BIN
/// and offers `fx session current`.
function enableChildCooperation(home: string): void {
  mkdirSync(join(home, ".fx"), { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ experimental: { child_cooperation: true } }));
}

async function fileAppears(path: string): Promise<boolean> {
  await waitForFileState(path, (state) => state !== null, { describe: "the file" });
  return true;
}

function maxLineWidth(text: string): number {
  return Math.max(...text.split(/\r?\n/).map((line) => Bun.stringWidth(line)));
}

function doctorSessionDiagnosticsLimit(): number {
  const source = readFileSync(
    join(REPO_ROOT, "src/core/cli/doctor_areas.zig"),
    "utf8",
  );
  const match = source.match(/pub const sessions_checked_max: usize = (\d+);/);
  if (!match) throw new Error("doctor session diagnostics limit not found");
  return Number(match[1]);
}

const SEEDED_GATEWAY_TOKEN = "seeded-access-token";

function writeSeededFxAuth(
  home: string,
  teamId?: string,
  issuer = "https://vercel.com",
  expiresAtMs = Date.now() + 60 * 60 * 1000,
): void {
  const fxDir = join(home, ".fx");
  mkdirSync(fxDir, { recursive: true, mode: 0o700 });
  chmodSync(fxDir, 0o700);
  const authPath = join(fxDir, "auth.json");
  const auth: Record<string, string | number> = {
    version: 1,
    issuer,
    client_id: "test-client",
    access_token: SEEDED_GATEWAY_TOKEN,
    refresh_token: "seeded-refresh-token",
    expires_at_ms: expiresAtMs,
    scope: "openid",
    token_type: "Bearer",
  };
  if (teamId) {
    auth.team_id = teamId;
    auth.team_slug = "vercel-labs";
  }
  writeFileSync(authPath, JSON.stringify(auth) + "\n", { mode: 0o600 });
  chmodSync(authPath, 0o600);
}

/// The login `writeSeededFxAuth` seeds, saved in the login store as a new fx
/// saves it, for a test that checks the profile's bytes with no old record
/// to move.
function writeSeededKeyedFxAuth(
  home: string,
  teamId?: string,
  issuer = "https://vercel.com",
  expiresAtMs = Date.now() + 60 * 60 * 1000,
): void {
  signInKeyedFxLogin(home, {
    issuer,
    client_id: "test-client",
    access_token: SEEDED_GATEWAY_TOKEN,
    refresh_token: "seeded-refresh-token",
    expires_at_ms: expiresAtMs,
    scope: "openid",
    token_type: "Bearer",
    ...(teamId ? { team_id: teamId, team_slug: "vercel-labs" } : {}),
  });
}

function startRequestCatcher() {
  const requests: Array<{ method: string; path: string }> = [];
  const server = Bun.serve({
    hostname: "0.0.0.0",
    port: 0,
    fetch(request) {
      const url = new URL(request.url);
      requests.push({ method: request.method, path: url.pathname });
      return Response.json({ revoked: true });
    },
  });
  return {
    issuerUrl: `http://127.0.0.1:${server.port}`,
    endpoint: `http://localhost.:${server.port}/oauth/revoke`,
    requests,
    stop() {
      server.stop(true);
    },
  };
}

function startLogoutIssuer(
  revokeStatuses: number[],
  authPath?: string,
  revocationEndpoint?: string | null,
) {
  const providerDetail = `provider rejected ${SEEDED_GATEWAY_TOKEN} and seeded-refresh-token`;
  const requests: Array<{
    method: string;
    path: string;
    tokenTypeHint?: string;
    validForm?: boolean;
    localSessionPresent?: boolean;
  }> = [];
  let revokeAttempt = 0;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const url = new URL(request.url);
      const issuerUrl = `http://127.0.0.1:${server.port}`;
      if (url.pathname === "/.well-known/openid-configuration") {
        requests.push({ method: request.method, path: url.pathname });
        return Response.json({
          issuer: issuerUrl,
          device_authorization_endpoint: `${issuerUrl}/oauth/device`,
          token_endpoint: `${issuerUrl}/oauth/token`,
          ...(revocationEndpoint === null
            ? {}
            : {
                revocation_endpoint:
                  revocationEndpoint ?? `${issuerUrl}/oauth/revoke`,
              }),
        });
      }
      if (url.pathname === "/oauth/revoke") {
        const form = await request.formData();
        const tokenTypeHint = form.get("token_type_hint");
        const expectedToken =
          tokenTypeHint === "refresh_token"
            ? "seeded-refresh-token"
            : tokenTypeHint === "access_token"
              ? SEEDED_GATEWAY_TOKEN
              : null;
        const validForm =
          form.get("client_id") === "test-client" &&
          expectedToken !== null &&
          form.get("token") === expectedToken;
        requests.push({
          method: request.method,
          path: url.pathname,
          tokenTypeHint:
            typeof tokenTypeHint === "string" ? tokenTypeHint : "missing",
          validForm,
          ...(authPath
            ? { localSessionPresent: anyFxLoginStored(dirname(dirname(authPath))) }
            : {}),
        });
        const configuredStatus = revokeStatuses[revokeAttempt] ?? 200;
        revokeAttempt += 1;
        const revokeStatus = validForm ? configuredStatus : 400;
        return Response.json(
          revokeStatus >= 400 ? { error: providerDetail } : { revoked: true },
          { status: revokeStatus },
        );
      }
      return new Response("not found", { status: 404 });
    },
  });
  return {
    issuerUrl: `http://127.0.0.1:${server.port}`,
    providerDetail,
    requests,
    stop() {
      server.stop(true);
    },
  };
}

// The v1 listing keeps a derived index of what it read, so a listing leaves
// every session file as it was and may add this one row file beside them.
const derivedSessionIndex = `sessions${sep}.resume-catalog`;

function snapshotSessionData(root: string): string[] {
  return (
    snapshotTree(root)
      .filter((entry) => !entry.startsWith(`${derivedSessionIndex}|`))
      // A directory's size counts its entries, so the index changes it. Its
      // mode and the entries beside it are what must not move.
      .map((entry) => entry.replace(/^(.*\|dir\|[^|]+)\|.*$/, "$1"))
  );
}

function snapshotTree(root: string): string[] {
  const entries: string[] = [];
  const visit = (path: string, relative: string): void => {
    const info = lstatSync(path);
    entries.push(
      `${relative}|${info.isDirectory() ? "dir" : "file"}|${info.mode & 0o777}|${info.size}`,
    );
    if (!info.isDirectory()) return;
    for (const name of readdirSync(path).sort()) {
      visit(join(path, name), relative ? join(relative, name) : name);
    }
  };
  visit(root, "");
  return entries;
}

/** `profileFiles` without the lock files, which every fx run takes on its login and holds no login. */
function profileFilesWithoutLocks(home: string): Record<string, string> {
  return Object.fromEntries(Object.entries(profileFiles(home)).filter(([path]) => !path.endsWith(".lock")));
}

/** Each file under `home`'s `.fx` with its text, to show that a run changed nothing in the profile. */
function profileFiles(home: string): Record<string, string> {
  const root = join(home, ".fx");
  const files: Record<string, string> = {};
  const visit = (dir: string): void => {
    for (const name of readdirSync(dir).sort()) {
      const path = join(dir, name);
      if (lstatSync(path).isDirectory()) visit(path);
      else files[path.slice(root.length + 1)] = readFileSync(path, "utf8");
    }
  };
  if (existsSync(root)) visit(root);
  return files;
}

// Resolves once `ready()` holds, and rejects after `timeoutMs` with what it
// waited for and the names in `dir`. It polls `ready()` rather than watch
// `dir`, because Bun can report a file's creation and no event for a write
// right after it. A `signal` that aborts ends the wait at its next step, as a
// test's `finally` does once the wait no longer matters.
async function pollUntil(dir: string, ready: () => boolean, timeoutMs: number, waitedFor: string, signal?: AbortSignal): Promise<void> {
  if (await waitForCondition(ready, timeoutMs, 25, signal)) return;
  const names = existsSync(dir) ? readdirSync(dir).sort().join(", ") : "(no folder)";
  throw new Error(`Timed out after ${timeoutMs} ms waiting for ${waitedFor}; ${dir} holds: ${names || "(nothing)"}`);
}

function writeLegacySession(
  home: string,
  workspaceRoot: string,
  sessionId: string,
  opts: {
    createdAtMs?: number;
    updatedAtMs?: number;
    historyLen?: number;
  } = {},
): void {
  const sessionDir = join(home, ".fx", "sessions", sessionId);
  mkdirSync(sessionDir, { recursive: true, mode: 0o700 });
  chmodSync(join(home, ".fx"), 0o700);
  chmodSync(join(home, ".fx", "sessions"), 0o700);
  chmodSync(sessionDir, 0o700);
  const historyLen = opts.historyLen ?? 0;
  writeFileSync(
    join(sessionDir, "session.json"),
    JSON.stringify({
      schema_version: 2,
      id: sessionId,
      created_at_ms: opts.createdAtMs ?? 1,
      updated_at_ms: opts.updatedAtMs ?? 2,
      workspace_root: workspaceRoot,
      conversation_language: "en",
      history_len: historyLen,
      history: historyLen > 0 ? [{ role: "user", content: "saved" }] : [],
      total_input_tokens: 0,
      total_output_tokens: 0,
    }) + "\n",
    { mode: 0o600 },
  );
}

function writeConversationSession(
  home: string,
  workspaceRoot: string,
  sessionId: string,
  opts: {
    createdAtMs?: number;
    updatedAtMs?: number;
    title?: string | null;
    conversationLanguage?: string;
    turns?: string[];
  } = {},
): void {
  const sessionDir = join(home, ".fx", "sessions", sessionId);
  mkdirSync(sessionDir, { recursive: true, mode: 0o700 });
  chmodSync(join(home, ".fx"), 0o700);
  chmodSync(join(home, ".fx", "sessions"), 0o700);
  chmodSync(sessionDir, 0o700);
  writeFileSync(
    join(sessionDir, "session.json"),
    JSON.stringify({
      schema_version: 4,
      id: sessionId,
      origin_workspace_root: workspaceRoot,
      workspace_root: workspaceRoot,
      created_at_ms: opts.createdAtMs ?? 1,
      updated_at_ms: opts.updatedAtMs ?? 2,
      conversation_language: opts.conversationLanguage ?? "en",
      provider: "gateway",
      model: FAKE_GATEWAY_MODEL,
      effort: "auto",
      fast_mode: false,
      title: opts.title ?? null,
      subagent_child: false,
    }) + "\n",
    { mode: 0o600 },
  );

  let seq = 0;
  const frames: string[] = [];
  for (const text of opts.turns ?? []) {
    const append = (event: object): void => {
      seq += 1;
      frames.push(JSON.stringify({
        schema_version: 1,
        seq,
        timestamp_ms: opts.updatedAtMs ?? 2,
        event,
      }));
    };
    append({ user: { text, images: [], work_id: null } });
    append({ assistant: { text: "done" } });
    append({ turn_completed: {} });
  }
  const eventsPath = join(sessionDir, "events.jsonl");
  writeFileSync(
    eventsPath,
    frames.length > 0 ? `${frames.join("\n")}\n` : "",
    { mode: 0o600 },
  );
  const updatedSeconds = (opts.updatedAtMs ?? 2) / 1000;
  utimesSync(eventsPath, updatedSeconds, updatedSeconds);
  writeFileSync(join(sessionDir, "session.lock"), "", { mode: 0o600 });
}

describe("cli: help", () => {
  test(
    "top-level help aliases render the same accurate navigation page",
    async () => {
      const outputs: string[] = [];
      for (const args of [["help"], ["--help"], ["-h"]]) {
        const result = await runFx(args);
        expect(result.code).toBe(0);
        expect(result.stderr).toBe("");
        outputs.push(result.stdout);
      }

      expect(outputs[1]).toBe(outputs[0]);
      expect(outputs[2]).toBe(outputs[0]);
      const stdout = outputs[0]!;
      expect(stdout).not.toContain("\x1b[");
      expect(stdout).not.toContain("\x1b]0;");
      expect(stdout).not.toContain("\x1b]2;");
      expect(stdout).not.toContain("\x1b]9;4;");
      expect(stdout).toStartWith(
        `𝒇x v${expectedBuild().version}\nFast, native coding agent for the terminal.\n`,
      );
      expect(stdout.match(/𝒇x/g) ?? []).toHaveLength(1);
      expect(stdout).toContain("fx starts an interactive session by default.");
      expect(stdout).toContain("Commands:\n");
      expect(stdout).toContain("Run one noninteractive request");
      expect(stdout).toContain("Sign in to a model provider");
      expect(stdout).toContain("Sign out of a model provider");
      expect(stdout).toContain("Choose the active model provider");
      // `fx login --api-key` replaced the removed `fx setup`.
      expect(stdout).not.toContain("Configure a Vercel AI Gateway API key");
      expect(stdout).toContain("login [provider] [--api-key]");
      expect(stdout).toContain("logout [provider] [--disconnect]");
      expect(stdout).toContain("Choose a Vercel AI Gateway team");
      expect(stdout).toContain("Show Vercel AI Gateway credits");
      expect(stdout).not.toContain("Sign in to Vercel or a selected provider");
      expect(stdout).toContain("credits|balance");
      expect(stdout).toContain("Flags:\n");
      expect(stdout).toContain("--context-limit <spec>");
      expect(stdout).toContain("Set name=bytes|off; repeatable");
      expect(stdout).toContain("--add-dir <path>");
      expect(stdout).toContain("-c, --continue");
      expect(stdout).toContain("-r, --resume [last|<id>|<folder>]");
      expect(stdout).toContain("Pick a saved session, or resume");
      expect(stdout).not.toContain("-c, -r, --continue");
      expect(stdout).toContain('fx [flags] "<prompt>"');
      expect(stdout).not.toContain("--resume-last");
      expect(stdout).not.toContain("--resume-<id>");
      expect(stdout).toContain("session resume [last|id|folder]");
      expect(stdout).toContain("-v, --version");
      expect(stdout).toContain("Print the fx version and exit");
      expect(stdout).not.toContain("Must appear before the command");
      expect(stdout).toContain("Examples:\n");
      expect(stdout).toContain("https://fx.sh/docs");
      expect(stdout).toContain("run `/feedback` inside fx");
      expect(stdout).toContain(
        "Run `fx <command> --help` for command-specific usage and options.",
      );
      expect(stdout).not.toContain("command-specific options and examples");
      expect(stdout).not.toContain("  Work      ");
      expect(stdout).not.toContain("\n\n\nRun `fx <command> --help`");
    },
    TIMEOUT,
  );

  test(
    "fx ask help renders documented options through both aliases",
    async () => {
      const env = {
        ...NO_GATEWAY_AUTH,
        FX_DISABLE_KEYCHAIN: "1",
      };
      const expected = `fx ask

Run one noninteractive request

Usage:
  fx ask [--permission-mode <mode>|--ask|--auto|--full-access] [--provider <name>] [--model <id>] [--effort <level>] [--fast|--no-fast] [--ultrafast|--no-ultrafast] [--provider-order <a,b,...>] [--provider-strict|--no-provider-strict] [--image PATH] [--system TEXT] [--json] [--stream-events] [--quiet] [--prompt-permissions] [--timeout <seconds>] [--config <key=value>] [--no-save] [--no-color] [--resume <last|<id>|<folder>>] [--] <prompt>

Options:
  --permission-mode <mode>       Set the permission mode for this request: ask, auto, or full-access
  --ask                          Ask before each action that needs permission
  --auto                         Automatically review unresolved permission requests
  --full-access                  Disable fx permission checks
  --yolo                         Alias for --full-access
  --provider <name>              Override the model provider for this request (gateway, google, codex, grok, or a configured name), and keep it for the session's later runs
  --model <id>                   Override the model for this request, and keep it for the session's later runs
  --effort <level>               Override the reasoning effort for this request, and keep it for the session's later runs
  --fast                         Enable Fast mode for this request when the model supports it, and keep it for the session's later runs
  --no-fast                      Disable Fast mode for this request, and keep it for the session's later runs
  --ultrafast                    Request Ultrafast mode for this request when the model supports it, and keep it for the session's later runs
  --no-ultrafast                 Disable Ultrafast mode for this request, and keep it for the session's later runs
  --provider-order <a,b,...>     Prefer these gateway providers in order for this request
  --provider-strict              Restrict this request to only the providers in --provider-order
  --no-provider-strict           Clear the provider restriction for this request
  --image PATH                   Attach an image file; repeat for multiple images
  --system TEXT                  Replace the built-in system prompt for this request
  --json                         Emit machine-readable JSON instead of text
  --stream-events                Stream JSON Lines lifecycle events on stdout as they happen
  --quiet                        Suppress assistant output
  --prompt-permissions           Prompt for Y/N permission approval when stdin is a TTY
  --timeout <seconds>            Time limit for each shell command the agent runs
  --config <key=value>           Override a setting for this request, with the keys fx config set takes; repeatable
  --no-save                      Do not save the session; incompatible with --resume
  --no-color                     Render TTY output without colors or hyperlinks; NO_COLOR or TERM=dumb also turns color off
  --resume <last|<id>|<folder>>  Continue the last session, a session by id, or a session's folder, in the folder that session last worked in
  --                             Treat every following argument as prompt text

The prompt may be passed as arguments or piped on stdin when no prompt args are given.
TTY stdout uses the Minimal transcript presentation; redirected stdout emits raw assistant Markdown.
Operational progress and diagnostics are written to stderr. JSON \`output\` keeps accumulated assistant Markdown; \`final_output\` joins completed final replies with a blank line, or is an empty string when absent. When a failed run produced partial text with no completed final response, \`partial\` is \`true\`.
JSON usage sums reported main-agent input_tokens and output_tokens, including with --no-save; unreported counts are null. cache_read_tokens and cache_write_tokens appear only when the provider reports them. Subagent usage and dollar spend are excluded.
JSON subagents appears only when a subagent did work in this request. It lists each one in the order it first ran, with its name, id, and usage in the same shape, counted for this request alone. fx session <session_id>/<name> reads one and prints the same id.
Each JSON tool_calls entry has its call_id, its arguments with secret-named keys masked and each string cut after 4096 bytes, started_at and ended_at in UTC, and duration_ms. result holds the first 4096 bytes of what the model read, masked, with its full size in bytes and whether it was truncated. Free text, such as result.text, a string argument, command_result.command, and a tool_start target, stops before its first line that names a secret, such as a line with api_key or token, and ends with a cut marker. --stream-events tool_start lines add arguments and started_at, and tool_end lines add ended_at and duration_ms.
--system replaces only the built-in base prompt for this request; tool, skill, project, and runtime context still apply.
With --prompt-permissions, JSON and quiet requests may prompt on stderr only when stdin is a TTY.
`;

      for (const alias of ["--help", "-h"]) {
        const result = await runFx(["ask", alias], { env });
        expect(result.code).toBe(0);
        expect(result.stderr).toBe("");
        expect(result.stdout).toBe(expected);
      }
    },
    TIMEOUT,
  );

  test(
    "fx session help documents inspect resume and recover, and current only with experimental.child_cooperation on",
    async () => {
      const home = realpathSync(createIsolatedTestHome());
      try {
        for (const experiment of buildChannel === "dev" ? [false, true] : [false]) {
          if (experiment) enableChildCooperation(home);
          for (const args of [
            ["session", "--help"],
            ["session", "resume", "--help"],
          ]) {
            const r = await runFx(args, { env: { HOME: home } });
            expect(r.code).toBe(0);
            expect(r.stderr).toBe("");
            expect(r.stdout).toContain("Inspect, resume, fork, or recover saved sessions");
            expect(r.stdout).toContain("session <last|id|id/agent>|--id <id> [--tail <1-1000>]");
            expect(r.stdout).toContain("session resume [last|<id>|<folder>]");
            expect(r.stdout).toContain("session fork <last|id>|--id <id>");
            expect(r.stdout).toContain("session recover <id>|--id <id>");
            // Sessions convert on open; there is nothing to migrate by hand.
            expect(r.stdout).not.toContain("migrate");
            expect(r.stdout).not.toContain("--allow-large");
            // Only the current row names the subcommand and its variables.
            expect({ experiment, row: /^\s+current\s+Inspect the session of the fx agent that runs this command, from FX_SESSION_ID and FX_AGENT$/m.test(r.stdout) }).toEqual({ experiment, row: experiment });
            expect({ experiment, named: r.stdout.includes("FX_SESSION_ID") }).toEqual({ experiment, named: experiment });
            expect({ experiment, row: /^\s+info \[--json\]\s+Ask the live fx session what this command runs in and what it may ask$/m.test(r.stdout) }).toEqual({ experiment, row: experiment });
            expect(/^\s+status TEXT\s+/m.test(r.stdout)).toBe(experiment);
          }
        }
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx acp help documents accepted options",
    async () => {
      for (const alias of ["--help", "-h"]) {
        const r = await runFx(["acp", alias]);
        expect(r.code).toBe(0);
        expect(r.stderr).toBe("");
        expect(r.stdout).toContain(
          "Usage:\n  fx acp [--permission-mode <mode>|--ask|--auto|--full-access] [--provider <name>] [--model <id>] [--effort <level>] [--fast|--no-fast] [--ultrafast|--no-ultrafast] [--log-file <path>] [login]",
        );
        expect(r.stdout).toContain("--model <id>");
        expect(r.stdout).toContain("--ultrafast");
        expect(r.stdout).toContain("--no-ultrafast");
        expect(r.stdout).toContain("--log-file <path>");
        expect(r.stdout).toContain(
          "With login, fx runs the sign-in an ACP client's terminal auth method starts, then exits.",
        );
      }
    },
    TIMEOUT,
  );

  test(
    "fx replay help describes golden output",
    async () => {
      const r = await runFx(["replay", "--help"]);
      expect(r.code).toBe(0);
      expect(r.stderr).toBe("");
      expect(r.stdout).toContain("--golden <path>");
      expect(r.stdout).toContain("Write the final rendered grid to a file");
      expect(r.stdout).toContain("Developer tool for reproducing terminal rendering bugs");
      expect(r.stdout).not.toContain("Compare output against a golden file");
    },
    TIMEOUT,
  );

  test(
    "fx acp rejects unknown options and missing option values",
    async () => {
      const cases: [string[], string][] = [
        [["--bogus"], "fx acp: unknown flag --bogus\n"],
        [["--model"], "fx acp: --model needs a value\n"],
        [["--log-file"], "fx acp: --log-file needs a value\n"],
        [["--effort", "high effort"], "fx acp: invalid value for --effort: high effort\n"],
        [["--permission-mode", "never"], "fx acp: --permission-mode accepts ask, auto, or full-access\n"],
        // ACP sessions don't apply gateway provider routing.
        [["--provider-order", "a"], "fx acp: unknown flag --provider-order\n"],
        [["--add-dir", "/tmp"], "fx acp: unknown flag --add-dir; it goes before the command: fx --add-dir <path> acp\n"],
      ];
      for (const [args, problem] of cases) {
        const result = await runFx(["acp", ...args]);
        expect(result.code).toBe(2);
        expect(result.stdout).toBe("");
        expect(result.stderr).toBe(
          problem +
            "usage: fx acp [--permission-mode <mode>|--ask|--auto|--full-access] [--provider <name>] [--model <id>] [--effort <level>] [--fast|--no-fast] [--ultrafast|--no-ultrafast] [--log-file <path>] [login]\n",
        );
      }
    },
    TIMEOUT,
  );

  test(
    "fx acp runs the login a client appends to the flags its editor starts fx acp with",
    async () => {
      // A host-managed profile answers the login at once, with no terminal.
      const env = { FX_AUTH_MODE: "host-managed" };
      const login = await runFx(["login"], { env });
      expect(login.code).toBe(0);
      expect(login.stdout).toContain("Authentication is managed by the host.");
      const configured: string[][] = [
        [],
        ["--full-access"],
        ["--model", "openai/gpt-5", "--effort", "high"],
        ["--log-file", join(tmpdir(), "fx-acp-login-unused.log")],
      ];
      for (const flags of configured) {
        const r = await runFx(["acp", ...flags, "login"], { env });
        expect([flags, r.code, r.stdout, r.stderr]).toEqual([flags, 0, login.stdout, login.stderr]);
      }
      // A flag the server would refuse is still a usage error.
      const refused = await runFx(["acp", "--bogus", "login"], { env });
      expect(refused.code).toBe(2);
      expect(refused.stdout).toBe("");
      expect(refused.stderr).toContain("fx acp: unknown flag --bogus\n");
    },
    TIMEOUT,
  );

  test(
    "a value an agent-run flag refuses gets the rule its global launch flag says",
    async () => {
      const providerOrderRule =
        "--provider-order accepts comma-separated provider slugs (letters, digits, '-'), at most 8, with no repeats";
      const cases: [string[], string][] = [
        [["--provider-order", ","], providerOrderRule],
        [["--provider-order", "a,b,c,d,e,f,g,h,i"], providerOrderRule],
        [["--permission-mode", "ful-access"], "--permission-mode accepts ask, auto, or full-access"],
      ];
      for (const [args, rule] of cases) {
        const global = await runFx([...args, "ask", "hello"]);
        expect([global.code, global.stdout, global.stderr.split("\n")[0]]).toEqual([2, "", `fx: ${rule}`]);
        for (const command of [["ask", ...args, "hello"], ["pr", ...args]]) {
          const result = await runFx(command);
          expect([result.code, result.stdout, result.stderr.split("\n")[0]]).toEqual([2, "", `fx ${command[0]}: ${rule}`]);
        }
      }
    },
    TIMEOUT,
  );

  for (const alias of ["help", "--help", "-h"]) {
    test(
      `fx ${alias} respects COLUMNS=60`,
      async () => {
        const r = await runFx([alias], { env: { COLUMNS: "60" } });
        expect(r.code).toBe(0);
        expect(r.stderr).toBe("");
        expect(r.stdout).toContain("Commands:");
        expect(r.stdout).toContain("ask");
        expect(r.stdout).toContain("login");
        expect(r.stdout).toContain("status");
        expect(r.stdout).toContain("doctor");
        expect(maxLineWidth(r.stdout)).toBeLessThanOrEqual(60);
      },
      TIMEOUT,
    );
  }

  for (const alias of ["help", "--help", "-h"]) {
    test(
      `fx ${alias} hides developer recording surfaces`,
      async () => {
        const r = await runFx([alias]);
        expect(r.code).toBe(0);
        expect(r.stdout).not.toContain("--record");
        expect(r.stdout).not.toContain("replay <tape>");
        expect(r.stderr).toBe("");
      },
      TIMEOUT,
    );
  }

  test(
    "fx rejects the removed record flag as unknown input",
    async () => {
      const r = await runFx(["--record"]);
      expect(r.code).toBe(2);
      expect(r.stderr).toContain("fx: unknown flag --record");
      expect(r.stderr).not.toContain("visual terminal capture:");
    },
    TIMEOUT,
  );
});

describe("cli: launch flags", () => {
  test("--instances says it applies only to interactive sessions", async () => {
    for (const args of [["--instances", "2", "ask", "hi"], ["--instances=1", "ask", "hi"]]) {
      const result = await runFx(args);
      expect(result.code).toBe(2);
      expect(result.stderr).toBe("fx: --instances applies to interactive sessions\n");
      expect(result.stdout).toBe("");
    }
  });

  test("--profile says it applies only to interactive sessions", async () => {
    for (const args of [["--profile", "reviewer", "ask", "hi"], ["--profile=reviewer", "status"]]) {
      const result = await runFx(args);
      expect(result.code).toBe(2);
      expect(result.stderr).toBe("fx: --profile applies to interactive sessions\n");
      expect(result.stdout).toBe("");
    }
  });
});

describe("cli: version", () => {
  for (const alias of ["--version", "-v"]) {
    test(
      `fx ${alias} prints the source version`,
      async () => {
        const r = await runFx([alias]);
        expect(r.code).toBe(0);
        expect(r.stdout).toBe(`${expectedBuild().cli}\n`);
        expect(r.stderr).toBe("");
      },
      TIMEOUT,
    );
  }
});

describe("cli: startup notes", () => {
  test("an ignored proxy variable is a warning on fx status, not a note", async () => {
    const root = mkdtempSync(join(tmpdir(), "fx-e2e-proxy-status-warning-"));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    mkdirSync(workspace);
    const gateway = startFakeGateway([]);

    try {
      const result = await runFx(["status"], {
        cwd: realpathSync(workspace),
        env: {
          HOME: realpathSync(home),
          AI_GATEWAY_API_KEY: "proxy-status-warning-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          HTTPS_PROXY: "socks5://127.0.0.1:1080",
          https_proxy: undefined,
          HTTP_PROXY: undefined,
          http_proxy: undefined,
          ALL_PROXY: undefined,
          all_proxy: undefined,
        },
      });

      expect(result.stderr.split("\n")).toContain(
        "fx: warning: HTTPS_PROXY names a socks5 proxy, which fx does not support, so fx connects directly. Use an http:// proxy URL.",
      );
    } finally {
      gateway.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, 60_000);
});

describe("cli: output errors", () => {
  test(
    "a command that can't write its output says so instead of naming a dropped connection",
    () => {
      const home = createIsolatedTestHome();
      const tracePath = join(home, "trace.log");
      try {
        for (const args of [["--version"], ["status"]]) {
          // `>&-` closes stdout, so every write to it fails.
          const result = spawnSync("sh", ["-c", 'exec "$0" "$@" >&-', FX_BIN, ...args], {
            encoding: "utf8",
            env: {
              PATH: process.env.PATH,
              HOME: home,
              FX_SOUND: "0",
              FX_AUTO_UPGRADE: "0",
              FX_DISABLE_KEYCHAIN: "1",
              FX_TRACE_LOG: tracePath,
              FX_TRACE_SCOPES: "core",
            },
          });
          expect(result.status, args.join(" ")).toBe(1);
          expect(result.stderr).toBe("fx: couldn't write the output\n");
        }
        // The raw name stays in the trace.
        const trace = readFileSync(tracePath, "utf8");
        expect(trace).toContain("command output write failed err=WriteFailed");
        expect(trace).toContain("command error err=OutputWriteFailed");
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  for (const [label, flags] of [["text", []], ["--json", ["--json"]]] as const) {
    test(
      `fx ask ${label} that can't write its answer fails and keeps the answer in the session`,
      async () => {
        const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-ask-closed-stdout-")));
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const tracePath = join(root, "trace.log");
        mkdirSync(home);
        mkdirSync(workspace);
        const gateway = startFakeGateway([fakeGatewayFinalText("ANSWER_KEPT_IN_SESSION")]);
        try {
          // `>&-` closes stdout, so the answer can't be written. The fake
          // gateway answers from this process, so fx runs asynchronously.
          const proc = Bun.spawn(["sh", "-c", 'exec "$0" "$@" >&-', FX_BIN, "ask", ...flags, "--auto", "Say the answer."], {
            cwd: workspace,
            stdin: "ignore",
            stdout: "ignore",
            stderr: "pipe",
            env: {
              PATH: process.env.PATH,
              HOME: home,
              AI_GATEWAY_API_KEY: "closed-stdout-key",
              FX_MODEL: FAKE_GATEWAY_MODEL,
              FX_DISABLE_KEYCHAIN: "1",
              FX_AUTO_UPGRADE: "0",
              FX_SOUND: "0",
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
              FX_TRACE_LOG: tracePath,
              FX_TRACE_SCOPES: "core",
            },
          });
          const stderr = await new Response(proc.stderr).text();
          expect(await proc.exited, stderr).toBe(1);
          expect(stderr).toBe("fx: couldn't write the output\n");
          const trace = readFileSync(tracePath, "utf8");
          expect(trace).toContain("ask output write failed err=");
          expect(trace).toContain("command error err=OutputWriteFailed");

          // No file fx opened took stdout's place, such as the store's lock.
          const lock = join(home, ".fx", "sessions", "v2", "index.lock");
          if (existsSync(lock)) expect(readFileSync(lock, "utf8")).not.toContain("ANSWER_KEPT_IN_SESSION");

          // The turn is saved, so the answer can still be read.
          const sessionId = onlySessionId(home);
          expect(savedText(home, sessionId)).toContain("ANSWER_KEPT_IN_SESSION");
          const detail = await runFx(["session", "--id", sessionId, "--json"], { cwd: workspace, env: { HOME: home } });
          expect(detail.code, detail.stderr).toBe(0);
          expect(JSON.parse(detail.stdout).history_len).toBe(1);
        } finally {
          gateway.stop();
          rmSync(root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }
});

describe("cli: closed output pipe", () => {
  // stdout is a pipe whose read end is closed before fx starts, as `| head`
  // leaves a pipe once it has read enough, so fx's first write always fails.
  // The runner prints fx's exit status as a shell does: 128 plus the signal
  // when a signal ended it.
  const readerGoneRunner = [
    "import os, subprocess, sys",
    "r, w = os.pipe()",
    "os.close(r)",
    "p = subprocess.run(sys.argv[1:], stdin=subprocess.DEVNULL, stdout=w)",
    "os.close(w)",
    "print(128 - p.returncode if p.returncode < 0 else p.returncode)",
  ].join("\n");

  async function runWithReaderGone(args: string[], env: Record<string, string | undefined>, cwd?: string) {
    const proc = Bun.spawn(["python3", "-c", readerGoneRunner, FX_BIN, ...args], {
      cwd,
      stdin: "ignore",
      stdout: "pipe",
      stderr: "pipe",
      env,
    });
    const [status, stderr] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text()]);
    expect(await proc.exited).toBe(0);
    return { status: Number(status.trim()), stderr };
  }

  test(
    "a command whose output reader went away ends quietly with SIGPIPE's status",
    async () => {
      const home = createIsolatedTestHome();
      try {
        const env = { PATH: process.env.PATH, HOME: home, FX_SOUND: "0", FX_AUTO_UPGRADE: "0", FX_DISABLE_KEYCHAIN: "1" };
        // `fx --version` ends before fx's I/O starts, so SIGPIPE ends it;
        // `fx status` gets the closed pipe as a failed write.
        for (const args of [["--version"], ["status"]]) {
          const result = await runWithReaderGone(args, env);
          expect(result.status, args.join(" ")).toBe(141);
          expect(result.stderr, args.join(" ")).toBe("");
        }
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  for (const [label, flags] of [["text", []], ["--json", ["--json"]]] as const) {
    test(
      `fx ask ${label} whose reader went away ends quietly and still saves the answer`,
      async () => {
        const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-ask-reader-gone-")));
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const gateway = startFakeGateway([fakeGatewayFinalText("ANSWER_SAVED_AFTER_READER_LEFT")]);
        try {
          const result = await runWithReaderGone(["ask", ...flags, "--auto", "Say the answer."], {
            PATH: process.env.PATH,
            HOME: home,
            AI_GATEWAY_API_KEY: "reader-gone-key",
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_DISABLE_KEYCHAIN: "1",
            FX_AUTO_UPGRADE: "0",
            FX_SOUND: "0",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          }, workspace);
          expect(result.status, result.stderr).toBe(141);
          expect(result.stderr).toBe("");
          // The turn finished and was saved, so a resume sees it whole.
          const sessionId = onlySessionId(home);
          expect(savedText(home, sessionId)).toContain("ANSWER_SAVED_AFTER_READER_LEFT");
          const detail = await runFx(["session", "--id", sessionId, "--json"], { cwd: workspace, env: { HOME: home } });
          expect(detail.code, detail.stderr).toBe(0);
          expect(JSON.parse(detail.stdout).history_len).toBe(1);
        } finally {
          gateway.stop();
          rmSync(root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }
});

describe("cli: closed terminal", () => {
  // How long the helper waits for fx to exit once it closed fx's terminal,
  // before it kills fx. fx exits within milliseconds of a hang-up, so only fx
  // that never ends reaches this, not a runner that stalls fx for a few
  // seconds, as a 2 s bound could. It is what is left of the test's
  // 15 s TIMEOUT after NEEDLE_BOUND_S, less 2 s to start and clean up, so a
  // real hang fails here with fx killed and its wait printed.
  const CHILD_EXIT_BOUND_S = 5;
  // How long the helper waits for a needle, or for `closeWhen`, before it
  // closes the terminal anyway. fx shows each needle here within about a
  // second, so a test whose close should follow an event names that event
  // with `closeWhen` and does not wait this long.
  const NEEDLE_BOUND_S = 8;
  const PTY_HELPER = [
    "import fcntl, json, os, pty, select, signal, struct, subprocess, sys, termios, time",
    "flags = sys.argv[1].split('+')[1:]",
    "ctty = 'ctty' in flags",
    "devnull_stdin = 'devnull_stdin' in flags",
    "close_on_stdin = 'close_on_stdin' in flags",
    "# stdout goes to a file, and stderr is the terminal that closes.",
    "stdout_file = 'stdout_file' in flags",
    "mode = sys.argv[1].split('+')[0]",
    "fx_bin = sys.argv[2]",
    "cwd = sys.argv[3]",
    "stderr_path = sys.argv[4]",
    "stdout_path = os.path.join(os.path.dirname(stderr_path), 'stdout.log')",
    "needle = sys.argv[5].encode('latin1')",
    "argv = sys.argv[6:]",
    "master, slave = pty.openpty()",
    "fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 80, 0, 0))",
    "err_master = err_slave = None",
    "if mode == 'separate_err':",
    "    err_master, err_slave = pty.openpty()",
    "def preexec():",
    "    # New session. Without TIOCSCTTY closing master sends no SIGHUP; with ctty it does, as a closed window does.",
    "    os.setsid()",
    "    if ctty: fcntl.ioctl(slave, termios.TIOCSCTTY, 0)",
    "    os.dup2(slave, 0)",
    "    if devnull_stdin:",
    "        null_fd = os.open('/dev/null', os.O_RDONLY)",
    "        os.dup2(null_fd, 0)",
    "        if null_fd > 2: os.close(null_fd)",
    "    if stdout_file:",
    "        out_fd = os.open(stdout_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)",
    "        os.dup2(out_fd, 1)",
    "        if out_fd > 2: os.close(out_fd)",
    "        os.dup2(slave, 2)",
    "    elif err_slave is not None:",
    "        os.dup2(slave, 1)",
    "        os.dup2(err_slave, 2)",
    "    else:",
    "        os.dup2(slave, 1)",
    "        err_fd = os.open(stderr_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)",
    "        os.dup2(err_fd, 2)",
    "        if err_fd > 2: os.close(err_fd)",
    "    if slave > 2: os.close(slave)",
    "    if mode != 'immediate': os.close(master)",
    "    if err_slave is not None and err_slave > 2: os.close(err_slave)",
    "    if err_master is not None: os.close(err_master)",
    "if mode == 'immediate':",
    "    os.close(master)",
    "proc = subprocess.Popen([fx_bin] + argv, cwd=cwd, preexec_fn=preexec, close_fds=False)",
    "os.close(slave)",
    "if err_slave is not None: os.close(err_slave)",
    "def drain(fd):",
    "    chunks = []",
    "    while True:",
    "        r, _, _ = select.select([fd], [], [], 0.05)",
    "        if not r: break",
    "        try:",
    "            d = os.read(fd, 4096)",
    "            if not d: break",
    "            chunks.append(d)",
    "        except OSError: break",
    "    return b''.join(chunks)",
    "buf = bytearray()",
    "if mode == 'immediate':",
    "    pass",
    "elif mode == 'open':",
    "    out = bytearray()",
    "    while proc.poll() is None:",
    "        r, _, _ = select.select([master], [], [], 0.05)",
    "        if r:",
    "            try: out.extend(os.read(master, 4096))",
    "            except OSError: break",
    "    out.extend(drain(master))",
    "    os.close(master)",
    "else:",
    "    watch_fd = err_master if err_master is not None else master",
    "    buf = bytearray()",
    "    sent_11 = False",
    "    sent_6n = False",
    "    # The test asked for the close, or the needle showed: the test hears when the terminal is closed.",
    "    tell_closed = False",
    `    deadline = time.monotonic() + ${NEEDLE_BOUND_S}`,
    "    while time.monotonic() < deadline:",
    "        r, _, _ = select.select([watch_fd] + ([0] if close_on_stdin else []), [], [], 0.1)",
    "        if close_on_stdin and 0 in r:",
    "            tell_closed = True",
    "            break",
    "        if r:",
    "            try: chunk = os.read(watch_fd, 4096)",
    "            except OSError: break",
    "            if not chunk: break",
    "            buf.extend(chunk)",
    "            if mode == 'ask_stream':",
    "                if not sent_11 and b'\\x1b]11;?' in buf:",
    "                    sent_11 = True",
    "                    os.write(master, b'\\x1b]11;rgb:0000/0000/0000\\x1b\\\\\\x1b[?1;2c')",
    "                if not sent_6n and b'\\x1b[6n' in buf:",
    "                    sent_6n = True",
    "                    os.write(master, b'\\x1b[1;1R')",
    "            if needle:",
    "                if needle in buf:",
    "                    tell_closed = True",
    "                    break",
    "            elif len(buf) > 0:",
    "                break",
    "    # Every way out of the wait closes the terminal, so fx that waits on it sees the hang-up:",
    "    # also a watched stderr that closed or failed before the needle.",
    "    os.close(master)",
    "    if tell_closed:",
    "        sys.stdout.write('PTY_CLOSED\\n')",
    "        sys.stdout.flush()",
    "closed_at = time.monotonic()",
    "killed = False",
    "try:",
    `    rc = proc.wait(timeout=${CHILD_EXIT_BOUND_S})`,
    "except subprocess.TimeoutExpired:",
    "    killed = True",
    "    try:",
    "        os.killpg(proc.pid, signal.SIGKILL)",
    "    except (ProcessLookupError, PermissionError):",
    "        try:",
    "            proc.kill()",
    "        except ProcessLookupError:",
    "            pass",
    "    rc = proc.wait(timeout=2.0)",
    "wait_ms = round((time.monotonic() - closed_at) * 1000)",
    "if err_master is not None:",
    "    stderr_txt = (bytes(buf) + drain(err_master)).decode('utf-8', 'replace')",
    "    os.close(err_master)",
    "elif stdout_file:",
    "    # Only what fx wrote before the terminal closed; nothing after can be read.",
    "    stderr_txt = bytes(buf).decode('utf-8', 'replace')",
    "else:",
    "    stderr_txt = open(stderr_path, encoding='utf-8', errors='replace').read()",
    "if ctty and rc < 0: rc = 128 - rc  # killed by a signal: the shell's 128 + signal",
    "result = {'status': rc, 'stderr': stderr_txt, 'wait_ms': wait_ms, 'killed': killed}",
    "if stdout_file: result['stdout'] = open(stdout_path, encoding='utf-8', errors='replace').read()",
    "print(json.dumps(result))",
  ].join("\n");

  async function runInPty(opts: {
    mode: "immediate" | "open" | "ask_stream" | "wait_needle" | "separate_err";
    argv: string[];
    cwd: string;
    env: Record<string, string | undefined>;
    needle?: string;
    onPtyClosed?: () => void;
    controllingTerminal?: boolean;
    /** Gives fx /dev/null as stdin, so only stdout is the terminal that hangs up. */
    stdinDevNull?: boolean;
    /** Closes the terminal when this settles, instead of at a needle or at NEEDLE_BOUND_S. */
    closeWhen?: Promise<unknown>;
    /**
     * Sends fx's stdout to a file, returned as `stdout`, and makes stderr the
     * terminal that closes. `stderr` then holds only what fx wrote before the close.
     */
    stdoutFile?: boolean;
    /** Runs this program in place of fx, for a test of the helper itself. */
    bin?: string;
  }): Promise<{ status: number; stderr: string; stdout?: string }> {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-pty-")));
    const stderrPath = join(root, "stderr.log");
    const env: Record<string, string> = {};
    for (const [k, v] of Object.entries(fxChildEnv(opts.env))) {
      if (v !== undefined) env[k] = v;
    }
    const proc = Bun.spawn(
      [
        "python3",
        "-c",
        PTY_HELPER,
        [
          opts.mode,
          ...(opts.controllingTerminal ? ["ctty"] : []),
          ...(opts.stdinDevNull ? ["devnull_stdin"] : []),
          ...(opts.closeWhen ? ["close_on_stdin"] : []),
          ...(opts.stdoutFile ? ["stdout_file"] : []),
        ].join("+"),
        opts.bin ?? FX_BIN,
        opts.cwd,
        stderrPath,
        opts.needle ?? "",
        ...opts.argv,
      ],
      { cwd: opts.cwd, env, ...(opts.closeWhen ? { stdin: "pipe" as const } : {}), stdout: "pipe", stderr: "pipe" },
    );
    if (opts.closeWhen) {
      const helperInput = proc.stdin as Bun.FileSink;
      opts.closeWhen.then(() => {
        helperInput.write("close\n");
        helperInput.flush();
      }, () => {});
    }
    const lines: string[] = [];
    const reader = proc.stdout.getReader();
    const decoder = new TextDecoder();
    let buf = "";
    try {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        buf += decoder.decode(value, { stream: true });
        let nl: number;
        while ((nl = buf.indexOf("\n")) >= 0) {
          const line = buf.slice(0, nl).trim();
          buf = buf.slice(nl + 1);
          if (line === "PTY_CLOSED") opts.onPtyClosed?.();
          else if (line) lines.push(line);
        }
      }
      if (buf.trim()) lines.push(buf.trim());
      const exitCode = await proc.exited;
      const helperErr = await new Response(proc.stderr).text();
      if (exitCode !== 0) throw new Error(`pty helper failed (${exitCode}): ${helperErr}`);
      const { wait_ms: waitMs, killed: wasKilled, ...observed } = JSON.parse(lines[lines.length - 1]!);
      // The helper says when it killed fx: with a controlling terminal it reports a signal as 128 plus its
      // number, and a wait can also hold time before the bound started.
      const killed = wasKilled ? `, killed: no exit within ${CHILD_EXIT_BOUND_S} s` : "";
      const command = [opts.bin ? basename(opts.bin) : "fx", ...opts.argv].join(" ");
      console.log(`cli: closed terminal: ${command} (${opts.mode}) ended ${observed.status} ${waitMs} ms after its terminal closed${killed}`);
      return observed;
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }

  // The helper's own wait: a watched stderr that closes before the needle ends
  // the wait, and the terminal closes then too, so the program ends on the
  // hang-up, not by the helper's kill CHILD_EXIT_BOUND_S later.
  test.skipIf(!Bun.which("python3"))(
    "the helper closes the terminal when the stderr it watches closes before the needle",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-pty-planted-")));
      try {
        // Its stderr has a terminal of its own, so closing it ends the wait. Only the closed stdin terminal ends its read.
        // macOS's /bin/sh, bash 3.2, takes the terminal as its controlling terminal, so the hang-up would end it
        // with SIGHUP before its read ends. It ignores SIGHUP, so only the closed terminal ends its read.
        const planted = join(root, "closes-stderr-then-reads");
        writeFileSync(planted, "#!/bin/sh\ntrap '' HUP\nexec 2>&-\nwhile read -r _; do :; done\nexit 3\n", { mode: 0o700 });
        let told = false;
        const result = await runInPty({
          mode: "separate_err",
          bin: planted,
          argv: [],
          cwd: root,
          env: {},
          needle: "READY",
          onPtyClosed: () => (told = true),
        });
        // PTY_CLOSED is only for a close the test asked for or a needle that showed.
        expect({ ...result, told }).toEqual({ status: 3, stderr: "", told: false });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  function writeSampleReplayTape(path: string) {
    const magic = Buffer.from("FXTP\x01", "latin1");
    const ver = Buffer.from("0.0.1", "latin1");
    const line = Buffer.from("HELLO_REPLAY_FRAME_" + "X".repeat(80) + "\r\n", "latin1");
    const header = Buffer.alloc(13);
    header.writeUInt16LE(80, 0);
    header.writeUInt16LE(24, 2);
    header.writeBigInt64LE(123456789n, 4);
    header.writeUInt8(ver.length, 12);
    const frameHeader = Buffer.alloc(9);
    frameHeader.writeInt32LE(1, 0);
    frameHeader.writeUInt8(1, 4);
    frameHeader.writeUInt32LE(line.length, 5);
    const frames = Buffer.concat(Array.from({ length: 1200 }, () => Buffer.concat([frameHeader, line])));
    writeFileSync(path, Buffer.concat([magic, header, ver, frames]));
  }

  test.skipIf(!Bun.which("python3"))(
    "fx ask in a terminal closing mid-stream exits 129 with empty stderr",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-ask-pty-stream-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const workspaceFile = join(workspace, "note.txt");
      writeFileSync(workspaceFile, "hello\n");
      let releaseTurn2!: () => void;
      const turn2Gate = new Promise<void>((resolve) => {
        releaseTurn2 = resolve;
      });
      const gateway = startDynamicFakeGateway(async (body) => {
        if (!body.includes("pty_call_1")) {
          return fakeGatewaySse([
            { type: "text-delta", id: "answer_1", delta: "First chunk paragraph." },
            {
              type: "tool-call",
              toolCallId: "pty_call_1",
              toolName: "read_file",
              input: { path: "note.txt" },
            },
            {
              type: "finish",
              finishReason: { unified: "tool-calls", raw: "tool-calls" },
              usage: { inputTokens: { total: 2 }, outputTokens: { total: 10 } },
            },
          ]);
        }
        await turn2Gate;
        return fakeGatewayFinalText("Second chunk after terminal closed.");
      });
      try {
        const result = await runInPty({
          mode: "ask_stream",
          argv: ["ask", "--auto", "Read note.txt and reply."],
          cwd: workspace,
          // The last word of the first step: fx paints a streamed line in
          // parts, so the whole line never shows in one write.
          needle: "paragraph.",
          onPtyClosed: () => releaseTurn2(),
          env: {
            HOME: home,
            TERM: "xterm-256color",
            AI_GATEWAY_API_KEY: "pty-hangup-key",
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_DISABLE_KEYCHAIN: "1",
            FX_AUTO_UPGRADE: "0",
            FX_SOUND: "0",
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          },
        });
        expect(result).toEqual({ status: 129, stderr: "" });
      } finally {
        releaseTurn2();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  /**
   * Runs `fx ask --auto "Say hi."` on a terminal against a local gateway that
   * refuses its key with a 401, as the real gateway refuses a key it does not
   * know, but only once the terminal has closed. So fx learns of the refusal,
   * if it asked at all, after its terminal is gone. The terminal closes at
   * fx's startup probe, or once fx sends its model request. `flags` go before
   * the prompt, such as `--json`.
   */
  async function askRefusedAfterHangUp(closeAt: "startup_probe" | "model_request", flags: string[] = []): Promise<{ status: number; stderr: string }> {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-ask-pty-refused-")));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const asked = settleable();
    const closed = settleable();
    const gateway = startDynamicFakeGateway(async () => {
      asked.settle();
      await closed.promise;
      return Response.json({ error: { message: "Invalid API key", type: "authentication_error" } }, { status: 401 });
    });
    try {
      return await runInPty({
        mode: "wait_needle",
        argv: ["ask", "--auto", ...flags, "Say hi."],
        cwd: workspace,
        needle: closeAt === "startup_probe" ? "\x1b[6n" : "NEVER-PRINTED",
        closeWhen: closeAt === "model_request" ? asked.promise : undefined,
        onPtyClosed: () => closed.settle(),
        env: {
          HOME: home,
          TERM: "xterm-256color",
          AI_GATEWAY_API_KEY: "pty-startup-key",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        },
      });
    } finally {
      closed.settle();
      gateway.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }

  test.skipIf(!Bun.which("python3"))(
    "fx ask in a terminal closing during the startup probe exits 129 with empty stderr",
    async () => {
      // fx usually ends before it asks the model; a slow runner can let it ask first.
      expect(await askRefusedAfterHangUp("startup_probe")).toEqual({ status: 129, stderr: "" });
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx ask whose terminal closes while its model request waits exits 129 with empty stderr when the key is then refused",
    async () => {
      expect(await askRefusedAfterHangUp("model_request")).toEqual({ status: 129, stderr: "" });
    },
    TIMEOUT,
  );

  // These modes draw nothing on stdout, the terminal, so no write finds the
  // hang-up before the refusal comes back; fx asks stdout itself. stderr is a file.
  for (const flag of ["--json", "--stream-events", "--quiet"]) {
    test.skipIf(!Bun.which("python3"))(
      `fx ask ${flag} whose terminal closes while its model request waits exits 129 with empty stderr when the key is then refused`,
      async () => {
        expect(await askRefusedAfterHangUp("model_request", [flag])).toEqual({ status: 129, stderr: "" });
      },
      TIMEOUT,
    );
  }

  test.skipIf(!Bun.which("python3"))(
    "fx ask whose terminal closes while a subagent runs stops the subagent and sends no request after the key is refused",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-ask-pty-refused-tree-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      // Every model request in order: main's and the writer's.
      const requests: string[] = [];
      const mainWaits = settleable();
      const writerWaits = settleable();
      const closed = settleable();
      const refused = settleable();
      const gateway = startDynamicFakeGateway(async (body: string) => {
        if (body.includes(TITLE_GENERATION_MARKER)) return fakeGatewayFinalText("Refused tree");
        if (body.includes("You are the subagent")) {
          requests.push(`child#${requests.filter((name) => name.startsWith("child#")).length + 1}`);
          writerWaits.settle();
          // The writer reports once main's refusal is on its way, so a report could wake main again.
          await refused.promise;
          return fakeGatewayFinalText("WRITER_DONE");
        }
        const main = requests.filter((name) => name.startsWith("main#")).length + 1;
        requests.push(`main#${main}`);
        if (main === 1) {
          return fakeGatewayToolCall("hangup_tree_call", "subagent", { request: { action: "message", agent: "writer", message: "Write the note." } });
        }
        if (main === 2) {
          mainWaits.settle();
          await closed.promise;
          refused.settle();
          return Response.json({ error: { message: "Invalid API key", type: "authentication_error" } }, { status: 401 });
        }
        return fakeGatewayFinalText("MAIN_AFTER_HANGUP");
      });
      try {
        const result = await runInPty({
          mode: "wait_needle",
          argv: ["ask", "--auto", "Start the writer."],
          cwd: workspace,
          needle: "NEVER-PRINTED",
          // The terminal closes while main's second request and the writer's request both wait.
          closeWhen: Promise.all([mainWaits.promise, writerWaits.promise]),
          onPtyClosed: () => closed.settle(),
          env: {
            HOME: home,
            TERM: "xterm-256color",
            AI_GATEWAY_API_KEY: "pty-tree-key",
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_DISABLE_KEYCHAIN: "1",
            FX_AUTO_UPGRADE: "0",
            FX_SOUND: "0",
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          },
        });
        // main#2 and child#1 may arrive in either order, so the requests are compared sorted.
        expect({ result, requests: [...requests].sort() }).toEqual({ result: { status: 129, stderr: "" }, requests: ["child#1", "main#1", "main#2"] });
      } finally {
        closed.settle();
        refused.settle();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx replay in a terminal closing mid-write exits 129 with empty stderr",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-replay-pty-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tapePath = join(root, "sample.fxtape");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeSampleReplayTape(tapePath);
      try {
        const result = await runInPty({
          mode: "wait_needle",
          argv: ["replay", tapePath, "--frames"],
          cwd: workspace,
          env: { HOME: home, TERM: "xterm-256color", FX_SOUND: "0", FX_AUTO_UPGRADE: "0" },
        });
        expect(result).toEqual({ status: 129, stderr: "" });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx status in a terminal closing at once exits 129 with empty stderr",
    async () => {
      const home = createIsolatedTestHome();
      try {
        const result = await runInPty({
          mode: "immediate",
          argv: ["status"],
          cwd: home,
          env: { HOME: home, TERM: "xterm-256color", FX_SOUND: "0", FX_AUTO_UPGRADE: "0", FX_DISABLE_KEYCHAIN: "1" },
        });
        expect(result).toEqual({ status: 129, stderr: "" });
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx login --api-key with stdin closed exits 129 with empty stderr",
    async () => {
      const home = createIsolatedTestHome();
      try {
        for (const argv of [["login", "--api-key"], ["login", "google", "--api-key"]]) {
          const result = await runInPty({
            mode: "separate_err",
            argv,
            cwd: home,
            needle: "input hidden",
            // macOS gives the pty a controlling terminal, as a real window does, so the Keychain prompt stays on it; a hang-up without SIGHUP is a known gap.
            controllingTerminal: process.platform === "darwin",
            env: {
              HOME: home,
              TERM: "xterm-256color",
              FX_SOUND: "0",
              FX_AUTO_UPGRADE: "0",
              ...(argv.includes("google") ? { FX_DISABLE_KEYCHAIN: "1" } : {}),
            },
          });
          const afterPrompt = result.stderr.split("input hidden): ").slice(1).join("");
          expect({ status: result.status, afterPrompt }, argv.join(" ")).toEqual({ status: 129, afterPrompt: "" });
        }
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx login google with stdin closed exits 129 with empty stderr without hanging",
    async () => {
      const home = createIsolatedTestHome();
      const google = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch() {
          return new Response("not found", { status: 404 });
        },
      });
      try {
        const result = await runInPty({
          mode: "wait_needle",
          argv: ["login", "google"],
          cwd: home,
          needle: "Paste the full callback URL",
          env: {
            HOME: home,
            TERM: "xterm-256color",
            FX_SOUND: "0",
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_NO_OPEN_BROWSER: "1",
            FX_TEST_GOOGLE_AUTH_URL: `http://127.0.0.1:${google.port}/o/oauth2/v2/auth`,
            FX_TEST_GOOGLE_TOKEN_URL: `http://127.0.0.1:${google.port}/token`,
            FX_TEST_GOOGLE_REVOKE_URL: `http://127.0.0.1:${google.port}/revoke`,
            FX_TEST_GOOGLE_CLIENT_ID: "test-client-id",
            FX_TEST_GOOGLE_CLIENT_SECRET: "test-client-secret",
          },
        });
        expect(result).toEqual({ status: 129, stderr: "" });
      } finally {
        google.stop(true);
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx login grok with stdin closed exits 129 with empty stderr without hanging",
    async () => {
      const home = createIsolatedTestHome();
      const grokIssuer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch() {
          return Response.json({
            authorization_endpoint: `http://127.0.0.1:${grokIssuer.port}/authorize`,
            token_endpoint: `http://127.0.0.1:${grokIssuer.port}/token`,
          });
        },
      });
      try {
        const result = await runInPty({
          mode: "wait_needle",
          argv: ["login", "grok"],
          cwd: home,
          needle: "Paste the code",
          env: {
            HOME: home,
            TERM: "xterm-256color",
            FX_SOUND: "0",
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_NO_OPEN_BROWSER: "1",
            FX_TEST_GROK_ISSUER_URL: `http://127.0.0.1:${grokIssuer.port}`,
          },
        });
        expect(result).toEqual({ status: 129, stderr: "" });
      } finally {
        grokIssuer.stop(true);
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx login codex with the terminal closed while it waits for browser authorization exits 129 with empty stderr",
    async () => {
      const home = createIsolatedTestHome();
      const issuer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch() {
          return new Response("not found", { status: 404 });
        },
      });
      try {
        const result = await runInPty({
          mode: "wait_needle",
          argv: ["login", "codex"],
          cwd: home,
          needle: "Waiting for browser authorization",
          env: {
            HOME: home,
            TERM: "xterm-256color",
            FX_SOUND: "0",
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_NO_OPEN_BROWSER: "1",
            FX_TEST_CHATGPT_ISSUER_URL: `http://127.0.0.1:${issuer.port}`,
            FX_TEST_CHATGPT_TOKEN_URL: `http://127.0.0.1:${issuer.port}/token`,
            FX_TEST_CHATGPT_REVOKE_URL: `http://127.0.0.1:${issuer.port}/revoke`,
          },
        });
        expect(result).toEqual({ status: 129, stderr: "" });
      } finally {
        issuer.stop(true);
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx login codex whose terminal closes while its model list hangs exits 129 and keeps the login",
    async () => {
      const home = createIsolatedTestHome();
      let release!: () => void;
      const held = new Promise<void>((resolve) => { release = resolve; });
      let modelsAsked!: () => void;
      const asked = new Promise<void>((resolve) => { modelsAsked = resolve; });
      const claims = Buffer.from(JSON.stringify({
        "https://api.openai.com/auth": { chatgpt_account_id: "acct_codex_cli" },
      })).toString("base64url");
      const codex = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const url = new URL(request.url);
          if (url.pathname === "/oauth/authorize") {
            const callback = new URL(url.searchParams.get("redirect_uri")!.replace("localhost", "127.0.0.1"));
            callback.searchParams.set("code", "codex-code");
            callback.searchParams.set("state", url.searchParams.get("state")!);
            return Response.redirect(callback.toString(), 302);
          }
          if (url.pathname === "/token") {
            return Response.json({ access_token: `header.${claims}.signature`, refresh_token: "codex-refresh", expires_in: 3600 });
          }
          if (url.pathname === "/models") {
            // The login is saved; the model list waits while the terminal closes.
            modelsAsked();
            await held;
            return Response.json({ models: [] });
          }
          return new Response("not found", { status: 404 });
        },
      });
      const base = `http://127.0.0.1:${codex.port}`;
      // fx opens the sign-in page with `open` or `xdg-open`; these log it.
      const bin = join(home, "opener-bin");
      mkdirSync(bin, { recursive: true });
      const opened = join(home, "opened.log");
      for (const name of ["open", "xdg-open"]) {
        writeFileSync(join(bin, name), `#!/bin/sh\nprintf '%s\\n' "$1" >> '${opened}'\nexit 0\n`);
        chmodSync(join(bin, name), 0o700);
      }
      try {
        // The terminal closes once fx asks for the model list, after the login
        // is saved, while that answer is held.
        const run = runInPty({
          mode: "wait_needle",
          argv: ["login", "codex"],
          cwd: home,
          needle: "NEVER-PRINTED",
          closeWhen: asked,
          stdinDevNull: true,
          env: {
            HOME: home,
            PATH: `${bin}:${process.env.PATH ?? ""}`,
            TERM: "xterm-256color",
            FX_SOUND: "0",
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_NO_OPEN_BROWSER: undefined,
            FX_TEST_CHATGPT_ISSUER_URL: base,
            FX_TEST_CHATGPT_TOKEN_URL: `${base}/token`,
            FX_TEST_CHATGPT_REVOKE_URL: `${base}/revoke`,
            FX_TEST_OPENAI_CODEX_MODELS_URL: `${base}/models`,
          },
        });
        const openedLine = () => existsSync(opened) && readFileSync(opened, "utf8").includes("\n");
        await pollUntil(home, openedLine, 6000, "fx to open the Codex sign-in page");
        // The browser follows the page to fx's callback.
        fetch(readFileSync(opened, "utf8").split("\n")[0]!, { redirect: "follow" }).catch(() => {});
        const first = await Promise.race([asked.then(() => "models"), run.then(() => "exit")]);
        expect(first).toBe("models");
        const result = await run;
        expect(result).toEqual({ status: 129, stderr: "" });
        expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(true);
        // The provider switch never finished, so the saved provider is not Codex.
        const settingsPath = join(home, ".fx", "settings.json");
        const settings = existsSync(settingsPath) ? JSON.parse(readFileSync(settingsPath, "utf8")) : {};
        expect(settings.provider).not.toBe("codex");
      } finally {
        release();
        codex.stop(true);
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  /** Points every Vercel and AI Gateway address fx can use at the local fake `base`. */
  function localVercelEnv(home: string, base: string): Record<string, string | undefined> {
    return {
      HOME: home,
      TERM: "xterm-256color",
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_NO_OPEN_BROWSER: "1",
      VERCEL_OIDC_TOKEN: undefined,
      FX_TEST_OAUTH_ISSUER_URL: base,
      FX_GATEWAY_BASE_URL: base,
      FX_TEST_GATEWAY_CHAT_URL: `${base}/chat`,
      FX_TEST_GATEWAY_MODELS_URL: `${base}/models`,
      FX_TEST_GATEWAY_CREDITS_URL: `${base}/credits`,
    };
  }

  test.skipIf(!Bun.which("python3"))(
    "fx models whose terminal closes while its model list hangs exits 129 quietly",
    async () => {
      const home = createIsolatedTestHome();
      let release!: () => void;
      const held = new Promise<void>((resolve) => { release = resolve; });
      let modelsAsked!: () => void;
      const asked = new Promise<void>((resolve) => { modelsAsked = resolve; });
      const gateway = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          if (new URL(request.url).pathname === "/models") {
            // The model list waits while the terminal closes.
            modelsAsked();
            await held;
            return Response.json({ data: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
          }
          return new Response("not found", { status: 404 });
        },
      });
      try {
        const before = profileFiles(home);
        // The terminal closes once fx asks for the model list, while that
        // answer is held.
        const run = runInPty({
          mode: "wait_needle",
          argv: ["models"],
          cwd: home,
          needle: "NEVER-PRINTED",
          closeWhen: asked,
          stdinDevNull: true,
          env: { ...localVercelEnv(home, `http://127.0.0.1:${gateway.port}`), AI_GATEWAY_API_KEY: "models-fake-key" },
        });
        const first = await Promise.race([asked.then(() => "models"), run.then(() => "exit")]);
        expect(first).toBe("models");
        const result = await run;
        expect(result).toEqual({ status: 129, stderr: "" });
        expect(profileFiles(home)).toEqual(before);
      } finally {
        release();
        gateway.stop(true);
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx credits whose terminal closes while its credits lookup hangs exits 129 quietly",
    async () => {
      const home = createIsolatedTestHome();
      let release!: () => void;
      const held = new Promise<void>((resolve) => { release = resolve; });
      let creditsAsked!: () => void;
      const asked = new Promise<void>((resolve) => { creditsAsked = resolve; });
      const gateway = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          if (new URL(request.url).pathname === "/credits") {
            // The credits lookup waits while the terminal closes.
            creditsAsked();
            await held;
            return Response.json({ balance: "12.50", total_used: "4.50" });
          }
          return new Response("not found", { status: 404 });
        },
      });
      try {
        const before = profileFiles(home);
        // The terminal closes once fx asks for the credits, while that answer
        // is held.
        const run = runInPty({
          mode: "wait_needle",
          argv: ["credits"],
          cwd: home,
          needle: "NEVER-PRINTED",
          closeWhen: asked,
          stdinDevNull: true,
          env: { ...localVercelEnv(home, `http://127.0.0.1:${gateway.port}`), AI_GATEWAY_API_KEY: "credits-fake-key" },
        });
        const first = await Promise.race([asked.then(() => "credits"), run.then(() => "exit")]);
        expect(first).toBe("credits");
        const result = await run;
        expect(result).toEqual({ status: 129, stderr: "" });
        expect(profileFiles(home)).toEqual(before);
      } finally {
        release();
        gateway.stop(true);
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx teams whose terminal closes while the picked team's check hangs exits 129 and keeps the old team",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-teams-pty-check-hangup-")));
      let release!: () => void;
      const held = new Promise<void>((resolve) => { release = resolve; });
      let pickChecked!: () => void;
      const asked = new Promise<void>((resolve) => { pickChecked = resolve; });
      let modelRequests = 0;
      const vercel = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const url = new URL(request.url);
          if (url.pathname === "/v2/teams") {
            // One team, so fx picks it without asking.
            return Response.json({ teams: [{ id: "team_new", slug: "team-new", name: "Team New" }] });
          }
          if (url.pathname === "/models") {
            modelRequests += 1;
            // The first request is the list's check of each team; the second
            // is the pick's own check, which waits while the terminal closes.
            if (modelRequests > 1) {
              pickChecked();
              await held;
            }
            return Response.json({ data: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
          }
          return new Response("not found", { status: 404 });
        },
      });
      const base = `http://127.0.0.1:${vercel.port}`;
      try {
        writeSeededKeyedFxAuth(home, "team_old", base);
        const before = profileFilesWithoutLocks(home);
        // The terminal closes once fx sends the pick's own check, while that
        // answer is held.
        const run = runInPty({
          mode: "wait_needle",
          argv: ["teams"],
          cwd: home,
          needle: "NEVER-PRINTED",
          closeWhen: asked,
          stdinDevNull: true,
          env: { ...localVercelEnv(home, base), AI_GATEWAY_API_KEY: undefined },
        });
        const first = await Promise.race([asked.then(() => "pick check"), run.then(() => "exit")]);
        expect(first).toBe("pick check");
        const result = await run;
        expect(result).toEqual({ status: 129, stderr: "" });
        expect(modelRequests).toBe(2);
        // No new team is saved: auth.json still names team_old. The lock file
        // is the one every fx teams run takes on the login.
        const after = profileFilesWithoutLocks(home);
        expect(after).toEqual(before);
      } finally {
        release();
        vercel.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  /** A promise and the call that settles it, so a fake can tell the test a request arrived. */
  function settleable(): { promise: Promise<void>; settle: () => void } {
    let settle!: () => void;
    const promise = new Promise<void>((resolve) => { settle = resolve; });
    return { promise, settle };
  }

  /**
   * Runs `fx <argv>` on a terminal with an fx login that expired, holds the
   * refresh's first request, closes the terminal, and expects a quiet 129
   * with no later request and no change to the profile.
   */
  async function expectQuietExitWhileLoginRefreshHangs(argv: string[]): Promise<void> {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-pty-refresh-hangup-")));
    const held = settleable();
    const discoveryAsked = settleable();
    const paths: string[] = [];
    const vercel = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      async fetch(request) {
        const path = new URL(request.url).pathname;
        paths.push(path);
        if (path === "/.well-known/openid-configuration") {
          // The refresh's first request waits while the terminal closes.
          discoveryAsked.settle();
          await held.promise;
        }
        return new Response("not found", { status: 404 });
      },
    });
    const base = `http://127.0.0.1:${vercel.port}`;
    try {
      writeSeededKeyedFxAuth(home, "team_old", base, Date.now() - 60_000);
      const before = profileFilesWithoutLocks(home);
      const run = runInPty({
        mode: "wait_needle",
        argv,
        cwd: home,
        needle: "NEVER-PRINTED",
        stdinDevNull: true,
        closeWhen: discoveryAsked.promise,
        env: { ...localVercelEnv(home, base), AI_GATEWAY_API_KEY: undefined },
      });
      const first = await Promise.race([discoveryAsked.promise.then(() => "refresh"), run.then(() => "exit")]);
      expect(first).toBe("refresh");
      expect(await run).toEqual({ status: 129, stderr: "" });
      // Nothing after the hang-up: no token request and no list or lookup.
      expect(paths).toEqual(["/.well-known/openid-configuration"]);
      const after = profileFilesWithoutLocks(home);
      expect(after).toEqual(before);
    } finally {
      held.settle();
      vercel.stop(true);
      rmSync(home, { recursive: true, force: true });
    }
  }

  test.skipIf(!Bun.which("python3"))(
    "fx models whose terminal closes while its login refresh hangs exits 129 quietly",
    () => expectQuietExitWhileLoginRefreshHangs(["models"]),
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx credits whose terminal closes while its login refresh hangs exits 129 quietly",
    () => expectQuietExitWhileLoginRefreshHangs(["credits"]),
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx teams whose terminal closes while its login refresh hangs exits 129 and keeps the old login",
    () => expectQuietExitWhileLoginRefreshHangs(["teams"]),
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx provider whose terminal closes while its login refresh hangs exits 129 and keeps the provider",
    () => expectQuietExitWhileLoginRefreshHangs(["provider", "gateway"]),
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx usage whose terminal closes while its login refresh hangs exits 129 quietly",
    () => expectQuietExitWhileLoginRefreshHangs(["usage"]),
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx usage whose terminal closes while the usage report hangs exits 129 and caches nothing",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-usage-pty-report-hangup-")));
      const held = settleable();
      const reportAsked = settleable();
      const paths: string[] = [];
      const vercel = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const path = new URL(request.url).pathname;
          paths.push(path);
          if (path === "/v1/report") {
            // The first usage request waits while the terminal closes.
            reportAsked.settle();
            await held.promise;
            return Response.json({ results: [] });
          }
          return new Response("not found", { status: 404 });
        },
      });
      const base = `http://127.0.0.1:${vercel.port}`;
      try {
        writeSeededKeyedFxAuth(home, "team_old", base);
        const before = profileFilesWithoutLocks(home);
        const run = runInPty({
          mode: "wait_needle",
          argv: ["usage"],
          cwd: home,
          needle: "NEVER-PRINTED",
          stdinDevNull: true,
          closeWhen: reportAsked.promise,
          env: { ...localVercelEnv(home, base), AI_GATEWAY_API_KEY: undefined },
        });
        const first = await Promise.race([reportAsked.promise.then(() => "report"), run.then(() => "exit")]);
        expect(first).toBe("report");
        expect(await run).toEqual({ status: 129, stderr: "" });
        // The Token Pass request, then the fetch stopped at its first report
        // request, and nothing was cached.
        expect(paths).toEqual(["/coding-agent/v1/credits", "/v1/report"]);
        const after = profileFilesWithoutLocks(home);
        expect(after).toEqual(before);
      } finally {
        held.settle();
        vercel.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx usage whose terminal closes while the Token Pass request hangs exits 129 and asks nothing more",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-usage-pty-token-pass-hangup-")));
      const held = settleable();
      const creditsAsked = settleable();
      const paths: string[] = [];
      const vercel = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const path = new URL(request.url).pathname;
          paths.push(path);
          if (path === "/coding-agent/v1/credits") {
            // The fetch's first request waits while the terminal closes.
            creditsAsked.settle();
            await held.promise;
            return Response.json({ token_pass: null });
          }
          if (path === "/v1/report") return Response.json(usageRows);
          return new Response("not found", { status: 404 });
        },
      });
      const base = `http://127.0.0.1:${vercel.port}`;
      try {
        writeSeededKeyedFxAuth(home, "team_old", base);
        const before = profileFilesWithoutLocks(home);
        const run = runInPty({
          mode: "wait_needle",
          argv: ["usage"],
          cwd: home,
          needle: "NEVER-PRINTED",
          stdinDevNull: true,
          closeWhen: creditsAsked.promise,
          env: { ...localVercelEnv(home, base), AI_GATEWAY_API_KEY: undefined },
        });
        const first = await Promise.race([creditsAsked.promise.then(() => "credits"), run.then(() => "exit")]);
        expect(first).toBe("credits");
        expect(await run).toEqual({ status: 129, stderr: "" });
        // The cancel stopped the whole fetch: no report request, nothing cached.
        expect(paths).toEqual(["/coding-agent/v1/credits"]);
        expect(profileFilesWithoutLocks(home)).toEqual(before);
      } finally {
        held.settle();
        vercel.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx doctor whose terminal closes while its provider check hangs exits 129 with no report",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-doctor-pty-catalog-hangup-")));
      const held = settleable();
      const modelsAsked = settleable();
      const paths: string[] = [];
      const vercel = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const path = new URL(request.url).pathname;
          paths.push(path);
          if (path === "/models") {
            // The provider check waits while the terminal closes.
            modelsAsked.settle();
            await held.promise;
            return Response.json({ data: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
          }
          return new Response("not found", { status: 404 });
        },
      });
      const base = `http://127.0.0.1:${vercel.port}`;
      try {
        writeSeededKeyedFxAuth(home, "team_old", base);
        const before = profileFilesWithoutLocks(home);
        const run = runInPty({
          mode: "wait_needle",
          argv: ["doctor", "auth"],
          cwd: home,
          needle: "NEVER-PRINTED",
          stdinDevNull: true,
          closeWhen: modelsAsked.promise,
          // Far past the helper's wait after the close, so only the
          // hang-up can end doctor's wait in time.
          env: { ...localVercelEnv(home, base), AI_GATEWAY_API_KEY: undefined, FX_TEST_DOCTOR_DEADLINE_MS: "60000" },
        });
        const first = await Promise.race([modelsAsked.promise.then(() => "provider check"), run.then(() => "exit")]);
        expect(first).toBe("provider check");
        const outcome = await run;
        expect(outcome.status).toBe(129);
        // Plain progress may be written before stdout closes; never an error or report after.
        expect(["", "checking AI Gateway (up to 60 s)...\n"]).toContain(outcome.stderr);
        expect(paths).toEqual(["/models"]);
        const after = profileFilesWithoutLocks(home);
        expect(after).toEqual(before);
      } finally {
        held.settle();
        vercel.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  const usageRows = { results: [{ model: FAKE_GATEWAY_MODEL, request_count: 2, total_cost: 0.42, input_tokens: 100, output_tokens: 50 }] };

  test.skipIf(!Bun.which("python3"))(
    "fx usage whose terminal closes while the budget request hangs exits 129 and caches nothing",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-usage-pty-budget-hangup-")));
      const held = settleable();
      const budgetAsked = settleable();
      const paths: string[] = [];
      const vercel = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const path = new URL(request.url).pathname;
          paths.push(path);
          if (path === "/v1/report") return Response.json(usageRows);
          if (path === "/ai-gateway/usage-report") {
            // The budget, the fetch's last request, waits while the terminal closes.
            budgetAsked.settle();
            await held.promise;
            return Response.json({});
          }
          return new Response("not found", { status: 404 });
        },
      });
      const base = `http://127.0.0.1:${vercel.port}`;
      try {
        writeSeededKeyedFxAuth(home, "team_old", base);
        const before = profileFilesWithoutLocks(home);
        const run = runInPty({
          mode: "wait_needle",
          argv: ["usage"],
          cwd: home,
          needle: "NEVER-PRINTED",
          stdinDevNull: true,
          closeWhen: budgetAsked.promise,
          env: { ...localVercelEnv(home, base), AI_GATEWAY_API_KEY: undefined },
        });
        const first = await Promise.race([budgetAsked.promise.then(() => "budget"), run.then(() => "exit")]);
        expect(first).toBe("budget");
        expect(await run).toEqual({ status: 129, stderr: "" });
        // The Token Pass, today, the finished week and month, then the cancelled budget.
        expect(paths).toEqual(["/coding-agent/v1/credits", "/v1/report", "/v1/report", "/v1/report", "/ai-gateway/usage-report"]);
        expect(existsSync(join(home, ".fx", "usage-cache"))).toBe(false);
        const after = profileFilesWithoutLocks(home);
        expect(after).toEqual(before);
      } finally {
        held.settle();
        vercel.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx usage on a working terminal caches what it fetched",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-usage-pty-open-")));
      const vercel = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch(request) {
          const path = new URL(request.url).pathname;
          if (path === "/v1/report") return Response.json(usageRows);
          if (path === "/ai-gateway/usage-report") return Response.json({});
          return new Response("not found", { status: 404 });
        },
      });
      const base = `http://127.0.0.1:${vercel.port}`;
      try {
        writeSeededFxAuth(home, "team_old", base);
        const result = await runInPty({
          mode: "open",
          argv: ["usage"],
          cwd: home,
          env: { ...localVercelEnv(home, base), AI_GATEWAY_API_KEY: undefined },
        });
        expect(result).toEqual({ status: 0, stderr: "" });
        expect(readdirSync(join(home, ".fx", "usage-cache")).filter((name) => name.endsWith(".json")).length).toBe(1);
      } finally {
        vercel.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  /** Old side folders whose session is gone, one in each root `fx doctor sessions --fix` sweeps. */
  function writeOrphanFolders(home: string): string[] {
    const twoDaysAgo = (Date.now() - 2 * 24 * 3600 * 1000) / 1000;
    const orphans = [join(home, ".fx", "terminal", "OldOrphan0001"), join(home, ".fx", "session-files", "OldOrphan0002")];
    for (const dir of orphans) {
      mkdirSync(dir, { recursive: true, mode: 0o700 });
      chmodSync(dirname(dir), 0o700);
      utimesSync(dir, twoDaysAgo, twoDaysAgo);
    }
    return orphans;
  }

  for (const argv of [["doctor", "auth", "sessions", "--fix"], ["doctor", "auth", "sessions", "--deep", "--fix"]]) {
    test.skipIf(!Bun.which("python3"))(
      `fx ${argv.join(" ")} whose terminal closed before it started exits 129 and removes nothing`,
      async () => {
        const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-doctor-pty-fix-hangup-")));
        const held = settleable();
        const paths: string[] = [];
        const vercel = Bun.serve({
          hostname: "127.0.0.1",
          port: 0,
          async fetch(request) {
            const path = new URL(request.url).pathname;
            paths.push(path);
            // A provider check that never answers: only the hang-up ends doctor.
            if (path === "/models") await held.promise;
            return new Response("not found", { status: 404 });
          },
        });
        const base = `http://127.0.0.1:${vercel.port}`;
        try {
          writeSeededFxAuth(home, "team_old", base);
          const orphans = writeOrphanFolders(home);
          const result = await runInPty({
            mode: "immediate",
            argv,
            cwd: home,
            stdinDevNull: true,
            env: { ...localVercelEnv(home, base), AI_GATEWAY_API_KEY: undefined, FX_TEST_DOCTOR_DEADLINE_MS: "60000" },
          });
          expect(result).toEqual({ status: 129, stderr: "" });
          for (const dir of orphans) expect(existsSync(dir)).toBe(true);
          // Doctor saw the hang-up before its first check.
          expect(paths).toEqual([]);
        } finally {
          held.settle();
          vercel.stop(true);
          rmSync(home, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  test.skipIf(!Bun.which("python3"))(
    "fx doctor sessions --fix on a working terminal removes old side folders whose session is gone",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-doctor-pty-fix-open-")));
      const vercel = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch(request) {
          const path = new URL(request.url).pathname;
          if (path === "/models") return Response.json({ data: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
          return new Response("not found", { status: 404 });
        },
      });
      const base = `http://127.0.0.1:${vercel.port}`;
      try {
        writeSeededFxAuth(home, "team_old", base);
        const orphans = writeOrphanFolders(home);
        const result = await runInPty({
          mode: "open",
          argv: ["doctor", "sessions", "--fix"],
          cwd: home,
          env: { ...localVercelEnv(home, base), AI_GATEWAY_API_KEY: undefined },
        });
        expect([0, 1]).toContain(result.status);
        for (const dir of orphans) expect(existsSync(dir)).toBe(false);
      } finally {
        vercel.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx doctor sessions --fix whose terminal closes just before its session check exits 129 and removes nothing",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-doctor-pty-fix-held-")));
      const vercel = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch(request) {
          const path = new URL(request.url).pathname;
          if (path === "/models") return Response.json({ data: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
          return new Response("not found", { status: 404 });
        },
      });
      const base = `http://127.0.0.1:${vercel.port}`;
      const held = join(home, "doctor-sessions-held");
      const release = join(home, "doctor-sessions-release");
      // The test's end stops the wait, so it does not poll a removed folder.
      const stopHeldWait = new AbortController();
      try {
        const heldWait = pollUntil(home, () => existsSync(held), 10_000, "doctor to hold before its session check", stopHeldWait.signal);
        // Stopped before the run takes it, the wait's rejection is not a failure.
        heldWait.catch(() => {});
        writeSeededFxAuth(home, "team_old", base);
        const orphans = writeOrphanFolders(home);
        const run = runInPty({
          mode: "wait_needle",
          argv: ["doctor", "sessions", "--fix"],
          cwd: home,
          needle: "NEVER-PRINTED",
          stdinDevNull: true,
          closeWhen: heldWait,
          // Doctor goes on the moment the terminal is closed, before the
          // stdout watch's next look, so only doctor's own look sees it.
          onPtyClosed: () => writeFileSync(release, ""),
          env: {
            ...localVercelEnv(home, base),
            AI_GATEWAY_API_KEY: undefined,
            FX_TEST_DOCTOR_DEADLINE_MS: "60000",
            FX_TEST_DOCTOR_SESSIONS_HELD: held,
            FX_TEST_DOCTOR_SESSIONS_RELEASE: release,
          },
        });
        expect(await run).toEqual({ status: 129, stderr: "" });
        expect(existsSync(held)).toBe(true);
        for (const dir of orphans) expect(existsSync(dir)).toBe(true);
      } finally {
        stopHeldWait.abort();
        writeFileSync(release, "");
        vercel.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  /**
   * Turns Google on and saves a Google AI Ultra plan sign-in whose refresh
   * token is `refresh`, as `fx login google` saves it with the keychain off.
   * Returns the sign-in's path.
   */
  function writeGoogleLogin(home: string, refresh: string): string {
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    const { privateKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
    const nowS = Math.floor(Date.now() / 1000);
    const sub = "10769150350006150715113082367";
    const path = join(home, ".fx", "google-auth.json");
    writeFileSync(path, JSON.stringify({
      schema_version: 1,
      active_account_sub: sub,
      accounts: {
        [sub]: {
          subject: sub,
          email: "user@example.com",
          client_id: "test-client",
          refresh_token: refresh,
          refresh_token_expires_at_s: nowS + 86400,
          access_token: "ya29.google-access",
          access_token_expires_at_s: nowS + 3600,
          dpop_private_key: privateKey.export({ format: "jwk" }).d,
          granted_scopes: ["https://www.googleapis.com/auth/generative-language.peruserquota"],
        },
      },
    }) + "\n", { mode: 0o600 });
    return path;
  }

  // As `fx logout codex` above: each revocation is refused the moment the
  // terminal closes, inside the stdout watch's poll interval.
  for (const { what, argv, heldPath, setup, login, kept, token } of [
    {
      what: "fx logout grok",
      argv: ["logout", "grok"],
      heldPath: "/revoke",
      setup: (home: string, _base: string) => writeGrokLogin(home),
      login: "grok-auth.json",
      kept: "grok-revocations.json",
      token: "grok-refresh",
    },
    {
      what: "fx logout",
      argv: ["logout"],
      heldPath: "/.well-known/openid-configuration",
      setup: (home: string, base: string) => writeSeededFxAuth(home, "team_old", base),
      login: "auth.json",
      kept: "auth-revocations.json",
      token: "seeded-refresh-token",
    },
    {
      what: "fx logout google --disconnect",
      argv: ["logout", "google", "--disconnect"],
      heldPath: "/revoke",
      setup: (home: string, _base: string) => {
        writeGoogleLogin(home, "1//google-race-refresh");
      },
      login: "google-auth.json",
      kept: "google-revocations.json",
      token: "1//google-race-refresh",
    },
  ]) {
    test.skipIf(!Bun.which("python3"))(
      `${what} whose terminal closes just before its revocation is refused exits 129 quietly and keeps the sign-out`,
      async () => {
        const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-logout-pty-500-race-")));
        try {
          const paths = await expectQuietExitWhileHeld({
            argv,
            cwd: home,
            heldPath,
            setup: (base) => setup(home, base),
            answerOnClose: () => new Response("boom", { status: 500 }),
            env: (base) => ({ ...localVercelEnv(home, base), ...localSubscriptionEnv(home, base), AI_GATEWAY_API_KEY: undefined }),
          });
          expect(paths).toEqual([heldPath]);
          expect(existsSync(join(home, ".fx", login))).toBe(false);
          expect(readFileSync(join(home, ".fx", kept), "utf8")).toContain(token);
        } finally {
          rmSync(home, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  test.skipIf(!Bun.which("python3"))(
    "fx teams whose terminal closes while the team list hangs exits 129 and keeps the old team",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-teams-pty-list-hangup-")));
      const held = settleable();
      const listAsked = settleable();
      let modelRequests = 0;
      const vercel = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const url = new URL(request.url);
          if (url.pathname === "/v2/teams") {
            // The team list waits while the terminal closes.
            listAsked.settle();
            await held.promise;
            return Response.json({ teams: [{ id: "team_new", slug: "team-new", name: "Team New" }] });
          }
          if (url.pathname === "/models") {
            modelRequests += 1;
            return Response.json({ data: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
          }
          return new Response("not found", { status: 404 });
        },
      });
      const base = `http://127.0.0.1:${vercel.port}`;
      try {
        writeSeededKeyedFxAuth(home, "team_old", base);
        const before = profileFilesWithoutLocks(home);
        const run = runInPty({
          mode: "wait_needle",
          argv: ["teams"],
          cwd: home,
          needle: "NEVER-PRINTED",
          stdinDevNull: true,
          closeWhen: listAsked.promise,
          env: { ...localVercelEnv(home, base), AI_GATEWAY_API_KEY: undefined },
        });
        const first = await Promise.race([listAsked.promise.then(() => "team list"), run.then(() => "exit")]);
        expect(first).toBe("team list");
        expect(await run).toEqual({ status: 129, stderr: "" });
        // No team was checked after the hang-up.
        expect(modelRequests).toBe(0);
        const after = profileFilesWithoutLocks(home);
        expect(after).toEqual(before);
      } finally {
        held.settle();
        vercel.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx teams whose terminal closes just before its team list returns exits 129 and checks no team",
    async () => {
      // The watch looks at stdout every 50 ms; the list here returns the
      // moment the terminal is closed, inside that interval. Before, fx then
      // sent the teams' checks, since only the watch's flag stopped them.
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-teams-pty-list-race-")));
      const held = settleable();
      const listAsked = settleable();
      let modelRequests = 0;
      const vercel = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const url = new URL(request.url);
          if (url.pathname === "/v2/teams") {
            listAsked.settle();
            await held.promise;
            return Response.json({ teams: [{ id: "team_new", slug: "team-new", name: "Team New" }] });
          }
          if (url.pathname === "/models") {
            modelRequests += 1;
            return Response.json({ data: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
          }
          return new Response("not found", { status: 404 });
        },
      });
      const base = `http://127.0.0.1:${vercel.port}`;
      try {
        writeSeededKeyedFxAuth(home, "team_old", base);
        const before = profileFilesWithoutLocks(home);
        const run = runInPty({
          mode: "wait_needle",
          argv: ["teams"],
          cwd: home,
          needle: "NEVER-PRINTED",
          stdinDevNull: true,
          closeWhen: listAsked.promise,
          onPtyClosed: () => held.settle(),
          env: { ...localVercelEnv(home, base), AI_GATEWAY_API_KEY: undefined },
        });
        const first = await Promise.race([listAsked.promise.then(() => "team list"), run.then(() => "exit")]);
        expect(first).toBe("team list");
        expect(await run).toEqual({ status: 129, stderr: "" });
        expect(modelRequests).toBe(0);
        const after = profileFilesWithoutLocks(home);
        expect(after).toEqual(before);
      } finally {
        held.settle();
        vercel.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx teams whose terminal closes while a team's check hangs exits 129 without the pick's check",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-teams-pty-team-check-hangup-")));
      const held = settleable();
      const checkAsked = settleable();
      let modelRequests = 0;
      const vercel = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const url = new URL(request.url);
          if (url.pathname === "/v2/teams") {
            return Response.json({ teams: [{ id: "team_new", slug: "team-new", name: "Team New" }] });
          }
          if (url.pathname === "/models") {
            modelRequests += 1;
            // The list's check of the team waits while the terminal closes.
            checkAsked.settle();
            await held.promise;
            return Response.json({ data: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
          }
          return new Response("not found", { status: 404 });
        },
      });
      const base = `http://127.0.0.1:${vercel.port}`;
      try {
        writeSeededKeyedFxAuth(home, "team_old", base);
        const before = profileFilesWithoutLocks(home);
        const run = runInPty({
          mode: "wait_needle",
          argv: ["teams"],
          cwd: home,
          needle: "NEVER-PRINTED",
          stdinDevNull: true,
          closeWhen: checkAsked.promise,
          env: { ...localVercelEnv(home, base), AI_GATEWAY_API_KEY: undefined },
        });
        const first = await Promise.race([checkAsked.promise.then(() => "team check"), run.then(() => "exit")]);
        expect(first).toBe("team check");
        expect(await run).toEqual({ status: 129, stderr: "" });
        // fx stopped at the team's check and never sent the pick's check.
        expect(modelRequests).toBe(1);
        const after = profileFilesWithoutLocks(home);
        expect(after).toEqual(before);
      } finally {
        held.settle();
        vercel.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx teams whose terminal closes while the team's credits wait exits 129",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-teams-pty-credits-hangup-")));
      const held = settleable();
      const creditsAsked = settleable();
      const vercel = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const url = new URL(request.url);
          if (url.pathname === "/v2/teams") {
            return Response.json({ teams: [{ id: "team_new", slug: "team-new", name: "Team New" }] });
          }
          if (url.pathname === "/models") {
            return Response.json({ data: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
          }
          if (url.pathname === "/credits") {
            // The team's credits never answer, and the terminal closes.
            creditsAsked.settle();
            await held.promise;
            return new Response("not found", { status: 404 });
          }
          return new Response("not found", { status: 404 });
        },
      });
      const base = `http://127.0.0.1:${vercel.port}`;
      try {
        writeSeededFxAuth(home, "team_old", base);
        const run = runInPty({
          mode: "wait_needle",
          argv: ["teams"],
          cwd: home,
          needle: "NEVER-PRINTED",
          stdinDevNull: true,
          closeWhen: creditsAsked.promise,
          env: { ...localVercelEnv(home, base), AI_GATEWAY_API_KEY: undefined },
        });
        const first = await Promise.race([creditsAsked.promise.then(() => "credits"), run.then(() => "exit")]);
        expect(first).toBe("credits");
        // Without the hang-up check, fx waits out its credits budget
        // (`auth_runtime.default_team_credits_wait_ms`) and reports success.
        expect(await run).toEqual({ status: 129, stderr: "" });
      } finally {
        held.settle();
        vercel.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  /**
   * Keeps one sign-out in `~/.fx/<file>`, as `pending_revocation.zig` writes
   * it, with `entry`'s fields, and `dropped` sign-outs fx dropped before it
   * could revoke them and has not told of yet. Returns the record's path.
   */
  function writeKeptSignOuts(home: string, file: string, entry: Record<string, string>, dropped = 0): string {
    const fxDir = join(home, ".fx");
    mkdirSync(fxDir, { recursive: true, mode: 0o700 });
    chmodSync(fxDir, 0o700);
    const path = join(fxDir, file);
    const record = { version: 1, entries: [{ saved_at_ms: Date.now() - 60_000, ...entry }], ...(dropped ? { dropped } : {}) };
    writeFileSync(path, JSON.stringify(record) + "\n", { mode: 0o600 });
    chmodSync(path, 0o600);
    return path;
  }

  /**
   * Checks the record at `path` after the 200 to a kept sign-out's revocation
   * raced the terminal's close. fx forgets the sign-out only once it reads
   * that 200. A revocation that the hang-up stopped first leaves the sign-out
   * kept, for the next `fx login` or `fx logout` to send again
   * (`src/core/auth/pending_revocation.zig`). Either way nobody was told of
   * the dropped ones, so their count stays.
   */
  function expectRacedSignOutRecord(path: string, refreshToken: string, dropped: number): void {
    const record = JSON.parse(readFileSync(path, "utf8"));
    const left = (record.entries ?? []).map((entry: { refresh_token: string }) => entry.refresh_token);
    const outcome = left.length === 0 ? "was confirmed before fx saw the hang-up" : "was stopped by the hang-up and stays kept";
    console.log(`cli: closed terminal: the kept sign-out's revocation ${outcome}`);
    expect([[], [refreshToken]]).toContainEqual(left);
    expect(record.dropped).toBe(dropped);
  }

  /**
   * Runs `fx <argv>` on a terminal against a local fake that holds the first
   * request to `heldPath`, closes the terminal once that request arrives, and
   * expects a quiet 129. Returns every path the fake was asked for, in order.
   * With `answerOnClose`, the held request gets that answer the moment the
   * terminal is closed, inside the stdout watch's poll interval. With
   * `stdoutFile`, stdout is a file that must stay empty and only stderr is the
   * terminal; what fx wrote to it before the close, such as a wait line, is not checked.
   */
  async function expectQuietExitWhileHeld(opts: {
    argv: string[];
    cwd: string;
    heldPath: string;
    env: (base: string) => Record<string, string | undefined>;
    setup?: (base: string) => void;
    answerOnClose?: () => Response;
    stdoutFile?: boolean;
  }): Promise<string[]> {
    const held = settleable();
    const asked = settleable();
    const paths: string[] = [];
    const fake = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      async fetch(request) {
        const path = new URL(request.url).pathname;
        paths.push(path);
        if (path === opts.heldPath) {
          // The request waits while the terminal closes.
          asked.settle();
          await held.promise;
          if (opts.answerOnClose) return opts.answerOnClose();
        }
        return new Response("not found", { status: 404 });
      },
    });
    const base = `http://127.0.0.1:${fake.port}`;
    try {
      opts.setup?.(base);
      const run = runInPty({
        mode: "wait_needle",
        argv: opts.argv,
        cwd: opts.cwd,
        needle: "NEVER-PRINTED",
        stdinDevNull: true,
        closeWhen: asked.promise,
        onPtyClosed: opts.answerOnClose ? () => held.settle() : undefined,
        env: opts.env(base),
        stdoutFile: opts.stdoutFile,
      });
      const first = await Promise.race([asked.promise.then(() => "held"), run.then(() => "exit")]);
      expect(first).toBe("held");
      const result = await run;
      if (opts.stdoutFile) expect({ status: result.status, stdout: result.stdout }).toEqual({ status: 129, stdout: "" });
      else expect(result).toEqual({ status: 129, stderr: "" });
      return paths;
    } finally {
      held.settle();
      fake.stop(true);
    }
  }

  test.skipIf(!Bun.which("python3"))(
    "fx login vercel whose terminal closes while a kept sign-out's revocation hangs exits 129 and keeps it",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-login-pty-kept-hangup-")));
      try {
        let kept = "";
        const paths = await expectQuietExitWhileHeld({
          argv: ["login", "vercel"],
          cwd: home,
          heldPath: "/.well-known/openid-configuration",
          setup: (base) => {
            const tokens = { refresh_token: "kept-refresh-token", access_token: "kept-access-token", issuer: base, client_id: "test-client" };
            kept = writeKeptSignOuts(home, "auth-revocations.json", tokens, 2);
          },
          env: (base) => ({ ...localVercelEnv(home, base), AI_GATEWAY_API_KEY: undefined, FX_OAUTH_CLIENT_ID: "test-client" }),
        });
        // The kept sign-out's issuer lookup, and no sign-in after it.
        expect(paths).toEqual(["/.well-known/openid-configuration"]);
        const record = JSON.parse(readFileSync(kept, "utf8"));
        expect(record.entries.map((entry: { refresh_token: string }) => entry.refresh_token)).toEqual(["kept-refresh-token"]);
        // Nobody was told of the dropped sign-outs, so the next retry still tells.
        expect(record.dropped).toBe(2);
        expect(anyFxLoginStored(home)).toBe(false);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  /** Points the Codex, Grok, and Google sign-in addresses at the local fake `base`. */
  function localSubscriptionEnv(home: string, base: string): Record<string, string | undefined> {
    return {
      HOME: home,
      TERM: "xterm-256color",
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_NO_OPEN_BROWSER: "1",
      ...NO_GATEWAY_AUTH,
      FX_TEST_CHATGPT_ISSUER_URL: base,
      FX_TEST_CHATGPT_TOKEN_URL: `${base}/token`,
      FX_TEST_CHATGPT_REVOKE_URL: `${base}/revoke`,
      FX_TEST_OPENAI_CODEX_MODELS_URL: `${base}/models`,
      FX_TEST_GROK_ISSUER_URL: base,
      FX_TEST_GROK_TOKEN_URL: `${base}/token`,
      FX_TEST_GROK_REVOKE_URL: `${base}/revoke`,
      FX_TEST_GOOGLE_REVOKE_URL: `${base}/revoke`,
    };
  }

  test.skipIf(!Bun.which("python3"))(
    "fx provider codex whose terminal closes while a kept sign-out's revocation hangs exits 129 and keeps it",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-provider-pty-kept-hangup-")));
      try {
        const kept = writeKeptSignOuts(home, "chatgpt-revocations.json", { refresh_token: "kept-codex-refresh" });
        const paths = await expectQuietExitWhileHeld({
          argv: ["provider", "codex"],
          cwd: home,
          heldPath: "/revoke",
          env: (base) => localSubscriptionEnv(home, base),
        });
        // No sign-in starts after the hang-up.
        expect(paths).toEqual(["/revoke"]);
        expect(readFileSync(kept, "utf8")).toContain("kept-codex-refresh");
        expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(false);
        const settingsPath = join(home, ".fx", "settings.json");
        const settings = existsSync(settingsPath) ? JSON.parse(readFileSync(settingsPath, "utf8")) : {};
        expect(settings.provider).not.toBe("codex");
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx provider codex whose terminal closes just before its model list returns exits 129 quietly",
    async () => {
      // The watch polls stdout every 50 ms, so a list that returns in that
      // window after the hang-up must not print an activation error and exit
      // 1. The list here returns the moment the terminal is closed.
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-provider-pty-list-race-")));
      const asked = settleable();
      const held = settleable();
      const claims = Buffer.from(JSON.stringify({
        "https://api.openai.com/auth": { chatgpt_account_id: "acct_codex_race" },
      })).toString("base64url");
      const fake = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          if (new URL(request.url).pathname === "/models") {
            asked.settle();
            await held.promise;
            // A list fx cannot read: on main this reaches the error path.
            return Response.json({ models: [{ slug: "gpt-race", visibility: "list" }] });
          }
          return new Response("not found", { status: 404 });
        },
      });
      const base = `http://127.0.0.1:${fake.port}`;
      try {
        mkdirSync(join(home, ".fx"), { recursive: true });
        writeFileSync(join(home, ".fx", "chatgpt-auth.json"), JSON.stringify({
          version: 1,
          access_token: `header.${claims}.signature`,
          refresh_token: "codex-refresh",
          expires_at_ms: Date.now() + 3_600_000,
          account_id: "acct_codex_race",
        }), { mode: 0o600 });
        const run = runInPty({
          mode: "wait_needle",
          argv: ["provider", "codex"],
          cwd: home,
          needle: "NEVER-PRINTED",
          stdinDevNull: true,
          closeWhen: asked.promise,
          onPtyClosed: () => held.settle(),
          env: localSubscriptionEnv(home, base),
        });
        const first = await Promise.race([asked.promise.then(() => "models"), run.then(() => "exit")]);
        expect(first).toBe("models");
        expect(await run).toEqual({ status: 129, stderr: "" });
        expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(true);
        const settingsPath = join(home, ".fx", "settings.json");
        const settings = existsSync(settingsPath) ? JSON.parse(readFileSync(settingsPath, "utf8")) : {};
        expect(settings.provider).not.toBe("codex");
      } finally {
        held.settle();
        fake.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx logout whose terminal closes while its revocation hangs exits 129 and keeps the sign-out",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-logout-pty-hangup-")));
      try {
        const paths = await expectQuietExitWhileHeld({
          argv: ["logout"],
          cwd: home,
          heldPath: "/.well-known/openid-configuration",
          setup: (base) => writeSeededFxAuth(home, "team_old", base),
          env: (base) => ({ ...localVercelEnv(home, base), AI_GATEWAY_API_KEY: undefined }),
        });
        expect(paths).toEqual(["/.well-known/openid-configuration"]);
        // The login is removed first; its unconfirmed sign-out stays kept for a later retry.
        expect(anyFxLoginStored(home)).toBe(false);
        expect(readFileSync(join(home, ".fx", "auth-revocations.json"), "utf8")).toContain("seeded-refresh-token");
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  for (const { provider, writeLogin, login, kept, token } of [
    { provider: "codex", writeLogin: writeChatGptLogin, login: "chatgpt-auth.json", kept: "chatgpt-revocations.json", token: "chatgpt-refresh" },
    { provider: "grok", writeLogin: writeGrokLogin, login: "grok-auth.json", kept: "grok-revocations.json", token: "grok-refresh" },
  ]) {
    test.skipIf(!Bun.which("python3"))(
      `fx logout ${provider} whose terminal closes while its revocation hangs exits 129 and keeps the sign-out`,
      async () => {
        const home = realpathSync(mkdtempSync(join(tmpdir(), `fx-logout-${provider}-pty-hangup-`)));
        try {
          writeLogin(home);
          const paths = await expectQuietExitWhileHeld({
            argv: ["logout", provider],
            cwd: home,
            heldPath: "/revoke",
            env: (base) => localSubscriptionEnv(home, base),
          });
          expect(paths).toEqual(["/revoke"]);
          expect(existsSync(join(home, ".fx", login))).toBe(false);
          expect(readFileSync(join(home, ".fx", kept), "utf8")).toContain(token);
        } finally {
          rmSync(home, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  test.skipIf(!Bun.which("python3"))(
    "fx logout google whose terminal closes while a kept sign-out's revocation hangs exits 129 and keeps it",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-logout-google-pty-kept-hangup-")));
      try {
        const kept = writeKeptSignOuts(home, "google-revocations.json", { refresh_token: "kept-google-refresh" });
        const paths = await expectQuietExitWhileHeld({
          argv: ["logout", "google"],
          cwd: home,
          heldPath: "/revoke",
          env: (base) => localSubscriptionEnv(home, base),
        });
        expect(paths).toEqual(["/revoke"]);
        expect(readFileSync(kept, "utf8")).toContain("kept-google-refresh");
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx slack install whose terminal closes while its setup request hangs exits 129 and saves nothing",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-slack-pty-hangup-")));
      try {
        const paths = await expectQuietExitWhileHeld({
          argv: ["slack", "install"],
          cwd: home,
          heldPath: "/api/slack/install/config",
          env: (base) => ({ ...localSubscriptionEnv(home, base), FX_TEST_SLACK_ORIGIN: base }),
        });
        expect(paths).toEqual(["/api/slack/install/config"]);
        expect(existsSync(join(home, ".fx", "slack", "installation.json"))).toBe(false);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx mcp logout whose terminal closes while a kept sign-out's revocation hangs exits 129 and keeps it",
    async () => {
      // Under /tmp, so the MCP owner socket stays within macOS's Unix address limit.
      const home = realpathSync(mkdtempSync(join("/tmp", "fx-mcp-pty-kept-")));
      try {
        let kept = "";
        const paths = await expectQuietExitWhileHeld({
          argv: ["mcp", "logout", "fixture"],
          cwd: home,
          heldPath: "/revoke",
          setup: (base) => {
            kept = writeKeptSignOuts(home, "mcp-revocations.json", {
              refresh_token: "kept-mcp-refresh",
              token_type_hint: "refresh_token",
              revocation_endpoint: `${base}/revoke`,
              client_id: "fx-mcp-test-client",
              client_auth: "none",
              server_url: `${base}/mcp`,
            }, 2);
            writeFileSync(join(home, ".fx", "settings.json"), "{}\n");
            writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({ mcp: { fixture: { type: "http", url: `${base}/mcp` } } }));
          },
          env: (base) => localSubscriptionEnv(home, base),
        });
        expect(paths.filter((path) => path === "/revoke")).toEqual(["/revoke"]);
        const record = JSON.parse(readFileSync(kept, "utf8"));
        expect(record.entries.map((entry: { refresh_token: string }) => entry.refresh_token)).toEqual(["kept-mcp-refresh"]);
        // Nobody was told of the dropped sign-outs, so the next retry still tells.
        expect(record.dropped).toBe(2);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  /**
   * Runs `fx <argv>` on a terminal that is fx's controlling terminal, as a
   * shell window's is, against a local fake whose first `/revoke` waits, and
   * closes the window while it waits: the kernel's SIGHUP ends fx at once,
   * before it can tell anything. Then runs `fx <argv>` again on a working
   * terminal against the same fake, which confirms each revocation. `setup`
   * writes the kept sign-outs and returns the record's path.
   */
  async function closeWindowWhileRevokeHeldThenRunAgain(opts: {
    argv: string[];
    cwd: string;
    setup: (base: string) => string;
    env: (base: string) => Record<string, string | undefined>;
  }) {
    const asked = settleable();
    const held = settleable();
    let revocations = 0;
    const fake = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      async fetch(request) {
        if (new URL(request.url).pathname !== "/revoke") return new Response("not found", { status: 404 });
        revocations += 1;
        if (revocations === 1) {
          // The first revocation waits while the window closes.
          asked.settle();
          await held.promise;
        }
        return new Response("", { status: 200 });
      },
    });
    const base = `http://127.0.0.1:${fake.port}`;
    try {
      const record = opts.setup(base);
      const closed = await runInPty({
        mode: "wait_needle",
        argv: opts.argv,
        cwd: opts.cwd,
        needle: "NEVER-PRINTED",
        stdinDevNull: true,
        closeWhen: asked.promise,
        controllingTerminal: true,
        env: opts.env(base),
      });
      const afterClose = JSON.parse(readFileSync(record, "utf8"));
      held.settle();
      const again = await runInPty({ mode: "open", argv: opts.argv, cwd: opts.cwd, stdinDevNull: true, env: opts.env(base) });
      return { closed, afterClose, again, revocations, recordLeft: existsSync(record) };
    } finally {
      held.settle();
      fake.stop(true);
    }
  }

  test.skipIf(!Bun.which("python3"))(
    "fx mcp logout that a closed window's SIGHUP ends while a kept sign-out's revocation hangs keeps the dropped count for the next logout to tell once",
    async () => {
      // Under /tmp, so the MCP owner socket stays within macOS's Unix address limit.
      const home = realpathSync(mkdtempSync(join("/tmp", "fx-mcp-ctty-kept-")));
      try {
        const run = await closeWindowWhileRevokeHeldThenRunAgain({
          argv: ["mcp", "logout", "fixture"],
          cwd: home,
          setup: (base) => writeKeptMcpSignOut(home, base, 2),
          env: (base) => localSubscriptionEnv(home, base),
        });
        // Killed by SIGHUP: the shell's 128 + 1, with nothing said.
        expect(run.closed).toEqual({ status: 129, stderr: "" });
        expect(run.afterClose.entries.map((entry: { refresh_token: string }) => entry.refresh_token)).toEqual(["kept-mcp-refresh"]);
        // fx died before it told the person, so the record still counts them.
        expect(run.afterClose.dropped).toBe(2);
        expect(run.again).toEqual({
          status: 0,
          stderr: "fx: 2 earlier MCP sign-outs were dropped before fx could revoke them; they may stay active until they expire.\n",
        });
        // The kept sign-out went again, and nothing is left to tell.
        expect(run.revocations).toBe(2);
        expect(run.recordLeft).toBe(false);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  for (const [provider, label, file] of [["codex", "Codex", "chatgpt-revocations.json"], ["grok", "Grok", "grok-revocations.json"]] as const) {
    test.skipIf(!Bun.which("python3"))(
      `fx logout ${provider} that a closed window's SIGHUP ends while a kept sign-out's revocation hangs keeps the dropped count for the next logout to tell once`,
      async () => {
        const home = realpathSync(mkdtempSync(join(tmpdir(), `fx-logout-${provider}-ctty-kept-`)));
        try {
          const run = await closeWindowWhileRevokeHeldThenRunAgain({
            argv: ["logout", provider],
            cwd: home,
            setup: () => writeKeptSignOuts(home, file, { refresh_token: `kept-${provider}-refresh` }, 2),
            env: (base) => localSubscriptionEnv(home, base),
          });
          expect(run.closed).toEqual({ status: 129, stderr: "" });
          expect(run.afterClose.entries.map((entry: { refresh_token: string }) => entry.refresh_token)).toEqual([`kept-${provider}-refresh`]);
          expect(run.afterClose.dropped).toBe(2);
          expect(run.again).toEqual({
            status: 0,
            stderr: `fx: 2 earlier ${label} sign-outs were dropped before fx could revoke them; they may stay active until they expire.\n`,
          });
          expect(run.revocations).toBe(2);
          expect(run.recordLeft).toBe(false);
        } finally {
          rmSync(home, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  // The watch looks at stdout every 50 ms. In each test below the held request
  // answers the moment the terminal closes, inside that interval: before the
  // fix, fx took the normal path, wrote to stderr, and lost the dropped count.

  test.skipIf(!Bun.which("python3"))(
    "fx slack install whose terminal closes just before its setup request fails exits 129 quietly",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-slack-pty-500-race-")));
      try {
        const paths = await expectQuietExitWhileHeld({
          argv: ["slack", "install"],
          cwd: home,
          heldPath: "/api/slack/install/config",
          answerOnClose: () => new Response("boom", { status: 500 }),
          env: (base) => ({ ...localSubscriptionEnv(home, base), FX_TEST_SLACK_ORIGIN: base }),
        });
        expect(paths).toEqual(["/api/slack/install/config"]);
        expect(existsSync(join(home, ".fx", "slack", "installation.json"))).toBe(false);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx logout codex whose terminal closes just before its revocation is refused exits 129 quietly and keeps the sign-out",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-logout-codex-pty-500-race-")));
      try {
        writeChatGptLogin(home);
        const paths = await expectQuietExitWhileHeld({
          argv: ["logout", "codex"],
          cwd: home,
          heldPath: "/revoke",
          answerOnClose: () => new Response("boom", { status: 500 }),
          env: (base) => localSubscriptionEnv(home, base),
        });
        expect(paths).toEqual(["/revoke"]);
        expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(false);
        expect(readFileSync(join(home, ".fx", "chatgpt-revocations.json"), "utf8")).toContain("chatgpt-refresh");
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx login codex whose terminal closes just before a kept sign-out's revocation is confirmed exits 129 and keeps the dropped count",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-login-codex-pty-kept-race-")));
      try {
        const kept = writeKeptSignOuts(home, "chatgpt-revocations.json", { refresh_token: "kept-codex-refresh" }, 2);
        const paths = await expectQuietExitWhileHeld({
          argv: ["login", "codex"],
          cwd: home,
          heldPath: "/revoke",
          answerOnClose: () => new Response("", { status: 200 }),
          env: (base) => localSubscriptionEnv(home, base),
        });
        // The kept sign-out's revocation, and no sign-in after it.
        expect(paths).toEqual(["/revoke"]);
        expectRacedSignOutRecord(kept, "kept-codex-refresh", 2);
        expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(false);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  /** A kept MCP sign-out of the server `fixture` at the local fake `base`, with `dropped` untold, and that server's config. */
  function writeKeptMcpSignOut(home: string, base: string, dropped: number): string {
    const kept = writeKeptSignOuts(home, "mcp-revocations.json", {
      refresh_token: "kept-mcp-refresh",
      token_type_hint: "refresh_token",
      revocation_endpoint: `${base}/revoke`,
      client_id: "fx-mcp-test-client",
      client_auth: "none",
      server_url: `${base}/mcp`,
    }, dropped);
    writeFileSync(join(home, ".fx", "settings.json"), "{}\n");
    writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({ mcp: { fixture: { type: "http", url: `${base}/mcp` } } }));
    return kept;
  }

  test.skipIf(!Bun.which("python3"))(
    "fx mcp logout whose terminal closes just before a kept sign-out's revocation is confirmed exits 129 and keeps the dropped count",
    async () => {
      // Under /tmp, so the MCP owner socket stays within macOS's Unix address limit.
      const home = realpathSync(mkdtempSync(join("/tmp", "fx-mcp-pty-kept-race-")));
      try {
        let kept = "";
        const paths = await expectQuietExitWhileHeld({
          argv: ["mcp", "logout", "fixture"],
          cwd: home,
          heldPath: "/revoke",
          answerOnClose: () => new Response("", { status: 200 }),
          setup: (base) => {
            kept = writeKeptMcpSignOut(home, base, 2);
          },
          env: (base) => localSubscriptionEnv(home, base),
        });
        expect(paths.filter((path) => path === "/revoke")).toEqual(["/revoke"]);
        expectRacedSignOutRecord(kept, "kept-mcp-refresh", 2);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx models with a custom connection whose terminal closes just before its model list fails exits 129 without the fallback notice",
    async () => {
      // A failed list of a custom connection falls back to the models in
      // settings with a notice on stderr; after a hang-up fx must not write it.
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-models-pty-fallback-race-")));
      try {
        const paths = await expectQuietExitWhileHeld({
          argv: ["models"],
          cwd: home,
          heldPath: "/v1/models",
          answerOnClose: () => new Response("down", { status: 500 }),
          setup: (base) => {
            mkdirSync(join(home, ".fx"), { recursive: true });
            writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({
              provider: "local",
              auto_upgrade: false,
              providers: {
                local: {
                  protocol: "openai-chat-completions",
                  base_url: `${base}/v1`,
                  auth: { type: "none" },
                  fetch_models: true,
                  model_metadata: { "local-model": { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true } },
                },
              },
              models: { local: "local-model" },
            }));
          },
          env: (base) => localSubscriptionEnv(home, base),
        });
        expect(paths).toEqual(["/v1/models"]);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx teams whose terminal closes just before the pick's check answers exits 129 and keeps the old team",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-teams-pty-pick-race-")));
      const held = settleable();
      const pickAsked = settleable();
      let modelRequests = 0;
      const vercel = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const url = new URL(request.url);
          if (url.pathname === "/v2/teams") {
            return Response.json({ teams: [{ id: "team_new", slug: "team-new", name: "Team New" }] });
          }
          if (url.pathname === "/models") {
            modelRequests += 1;
            // The first request is the list's check of the team; the second,
            // the pick's check, answers the moment the terminal closes.
            if (modelRequests === 2) {
              pickAsked.settle();
              await held.promise;
            }
            return Response.json({ data: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
          }
          return new Response("not found", { status: 404 });
        },
      });
      const base = `http://127.0.0.1:${vercel.port}`;
      try {
        writeSeededKeyedFxAuth(home, "team_old", base);
        const before = profileFilesWithoutLocks(home);
        const run = runInPty({
          mode: "wait_needle",
          argv: ["teams"],
          cwd: home,
          needle: "NEVER-PRINTED",
          stdinDevNull: true,
          closeWhen: pickAsked.promise,
          onPtyClosed: () => held.settle(),
          env: { ...localVercelEnv(home, base), AI_GATEWAY_API_KEY: undefined },
        });
        const first = await Promise.race([pickAsked.promise.then(() => "pick check"), run.then(() => "exit")]);
        expect(first).toBe("pick check");
        expect(await run).toEqual({ status: 129, stderr: "" });
        expect(modelRequests).toBe(2);
        // The pick was not saved after the hang-up.
        const after = profileFilesWithoutLocks(home);
        expect(after).toEqual(before);
      } finally {
        held.settle();
        vercel.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx logout codex whose stderr terminal closes just before a kept sign-out's revocation is confirmed exits 129 and keeps the dropped count",
    async () => {
      // stdout is a file, so only the dropped sign-outs' notice on stderr can
      // see the hang-up.
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-logout-codex-stderr-pty-race-")));
      try {
        const kept = writeKeptSignOuts(home, "chatgpt-revocations.json", { refresh_token: "kept-codex-refresh" }, 2);
        const paths = await expectQuietExitWhileHeld({
          argv: ["logout", "codex"],
          cwd: home,
          heldPath: "/revoke",
          answerOnClose: () => new Response("", { status: 200 }),
          stdoutFile: true,
          env: (base) => localSubscriptionEnv(home, base),
        });
        expect(paths).toEqual(["/revoke"]);
        expectRacedSignOutRecord(kept, "kept-codex-refresh", 2);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx mcp login whose stderr terminal closes just before a kept sign-out's revocation is confirmed exits 129 and starts no sign-in",
    async () => {
      // Under /tmp, so the MCP owner socket stays within macOS's Unix address limit.
      const home = realpathSync(mkdtempSync(join("/tmp", "fx-mcp-login-stderr-pty-race-")));
      try {
        let kept = "";
        const paths = await expectQuietExitWhileHeld({
          argv: ["mcp", "login", "fixture", "--no-browser"],
          cwd: home,
          heldPath: "/revoke",
          answerOnClose: () => new Response("", { status: 200 }),
          stdoutFile: true,
          setup: (base) => {
            kept = writeKeptMcpSignOut(home, base, 2);
          },
          env: (base) => localSubscriptionEnv(home, base),
        });
        // The kept sign-out's revocation, and no sign-in discovery after it.
        expect(paths.slice(paths.indexOf("/revoke"))).toEqual(["/revoke"]);
        expectRacedSignOutRecord(kept, "kept-mcp-refresh", 2);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx mcp logout whose terminal closes with no dropped kept sign-outs asks for no Keychain on its way out",
    async () => {
      // With nothing dropped, the hang-up has no count to put back, so it must
      // not look for the store first: on macOS that starts
      // `/usr/bin/security default-keychain`, which delays the exit (RULES P2). In
      // a temporary HOME that command finds no default Keychain, so fx keeps
      // the file store and traces each look as `availability unavailable`.
      // Linux has no Keychain, so there the trace has no such line at all.
      const home = realpathSync(mkdtempSync(join("/tmp", "fx-mcp-pty-kept-no-keychain-")));
      const tracePath = join(home, "trace.log");
      try {
        let kept = "";
        await expectQuietExitWhileHeld({
          argv: ["mcp", "logout", "fixture"],
          cwd: home,
          heldPath: "/revoke",
          answerOnClose: () => new Response("", { status: 200 }),
          setup: (base) => {
            kept = writeKeptMcpSignOut(home, base, 0);
          },
          env: (base) => ({
            ...localSubscriptionEnv(home, base),
            FX_DISABLE_KEYCHAIN: "0",
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "mcp,keychain",
          }),
        });
        expect(existsSync(kept) ? JSON.parse(readFileSync(kept, "utf8")).dropped ?? 0 : 0).toBe(0);
        const lines = readFileSync(tracePath, "utf8").split("\n");
        const retried = lines.findIndex((line) => line.includes("MCP kept sign-outs retried"));
        expect(retried).toBeGreaterThanOrEqual(0);
        const looks = (part: string[]) => part.filter((line) => line.includes("availability"));
        // macOS looked for the Keychain to find the kept sign-out, so a look is seen when it happens.
        if (process.platform === "darwin") expect(looks(lines.slice(0, retried)).length).toBeGreaterThan(0);
        expect(looks(lines.slice(retried + 1))).toEqual([]);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  /**
   * A Vercel issuer for `fx login vercel`: discovery, a device code, a token
   * poll that grants a login at once, and a one-team list. The first request
   * to `heldPath` waits; with `answerOnClose` it gets that answer the moment
   * the terminal closes, else it waits until the test ends.
   */
  function startHeldVercelSignIn(heldPath: string, answerOnClose?: () => Response) {
    const asked = settleable();
    const closed = settleable();
    const paths: string[] = [];
    let held = false;
    const server = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      async fetch(request) {
        const path = new URL(request.url).pathname;
        paths.push(path);
        const base = `http://127.0.0.1:${server.port}`;
        if (path === heldPath && !held) {
          held = true;
          // The request waits while the terminal closes.
          asked.settle();
          await closed.promise;
          if (answerOnClose) return answerOnClose();
        }
        if (path === "/.well-known/openid-configuration") {
          return Response.json({
            issuer: base,
            device_authorization_endpoint: `${base}/oauth/device`,
            token_endpoint: `${base}/oauth/token`,
            revocation_endpoint: `${base}/oauth/revoke`,
          });
        }
        if (path === "/oauth/device") {
          return Response.json({
            device_code: "device-code",
            user_code: "TEST-CODE",
            verification_uri: `${base}/verify`,
            verification_uri_complete: `${base}/verify?code=TEST-CODE`,
            expires_in: 300,
            interval: 1,
          });
        }
        if (path === "/oauth/token") {
          return Response.json({
            access_token: "granted-access",
            refresh_token: "granted-refresh",
            expires_in: 3600,
            scope: "openid offline_access use:ai-gateway",
            token_type: "Bearer",
          });
        }
        if (path === "/v2/teams") return Response.json({ teams: [{ id: "team_new", slug: "new-team", name: "New Team" }] });
        return new Response("not found", { status: 404 });
      },
    });
    return {
      base: `http://127.0.0.1:${server.port}`,
      paths,
      asked: asked.promise,
      answerOnClose: answerOnClose ? () => closed.settle() : undefined,
      stop: () => {
        closed.settle();
        server.stop(true);
      },
    };
  }

  /**
   * Runs `fx login vercel` on a terminal against `issuer`, closes the
   * terminal once its held request arrives, and expects a quiet 129.
   */
  async function expectQuietVercelSignInHangUp(home: string, issuer: ReturnType<typeof startHeldVercelSignIn>): Promise<void> {
    const run = runInPty({
      mode: "wait_needle",
      argv: ["login", "vercel"],
      cwd: home,
      needle: "NEVER-PRINTED",
      stdinDevNull: true,
      closeWhen: issuer.asked,
      onPtyClosed: issuer.answerOnClose,
      env: { ...localVercelEnv(home, issuer.base), AI_GATEWAY_API_KEY: undefined, FX_OAUTH_CLIENT_ID: "test-client" },
    });
    const first = await Promise.race([issuer.asked.then(() => "held"), run.then(() => "exit")]);
    expect(first).toBe("held");
    expect(await run).toEqual({ status: 129, stderr: "" });
  }

  const deviceSignInPaths = ["/.well-known/openid-configuration", "/oauth/device"];
  for (const { what, heldPath, paths } of [
    { what: "its device code request", heldPath: "/oauth/device", paths: deviceSignInPaths },
    { what: "a token poll", heldPath: "/oauth/token", paths: [...deviceSignInPaths, "/oauth/token"] },
  ]) {
    test.skipIf(!Bun.which("python3"))(
      `fx login vercel whose terminal closes while ${what} hangs exits 129 and saves nothing`,
      async () => {
        const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-login-vercel-pty-hangup-")));
        const issuer = startHeldVercelSignIn(heldPath);
        try {
          await expectQuietVercelSignInHangUp(home, issuer);
          // The watch stopped the request in flight; nothing came after it.
          expect(issuer.paths).toEqual(paths);
          expect(anyFxLoginStored(home)).toBe(false);
          // No login was granted, so none is kept to revoke.
          expect(existsSync(join(home, ".fx", "auth-revocations.json"))).toBe(false);
        } finally {
          issuer.stop();
          rmSync(home, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  for (const { what, answerOnClose } of [
    { what: "while its team list hangs", answerOnClose: undefined },
    { what: "just before its team list fails", answerOnClose: () => new Response("boom", { status: 500 }) },
  ]) {
    test.skipIf(!Bun.which("python3"))(
      `fx login vercel whose terminal closes ${what} after the grant exits 129 and keeps the login to revoke`,
      async () => {
        const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-login-vercel-pty-teams-")));
        const issuer = startHeldVercelSignIn("/v2/teams", answerOnClose);
        try {
          await expectQuietVercelSignInHangUp(home, issuer);
          expect(issuer.paths).toEqual([...deviceSignInPaths, "/oauth/token", "/v2/teams"]);
          // No partial sign-in is saved; the granted login stays kept for the
          // next fx login, fx logout, or start to revoke.
          expect(anyFxLoginStored(home)).toBe(false);
          expect(readFileSync(join(home, ".fx", "auth-revocations.json"), "utf8")).toContain("granted-refresh");
        } finally {
          issuer.stop();
          rmSync(home, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  /**
   * Runs `fx login <provider>` on a terminal whose browser, an `open` and an
   * `xdg-open` that log the address, follows the sign-in page back to fx.
   * The code exchange waits, and fails the moment the terminal closes, inside
   * the stdout watch's poll interval. Returns the paths the fake was asked for.
   */
  async function expectQuietExitWhenBrowserSignInFailsAtHangUp(
    provider: string,
    home: string,
    env: (base: string) => Record<string, string | undefined>,
  ): Promise<string[]> {
    const asked = settleable();
    const closed = settleable();
    const paths: string[] = [];
    const fake = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      async fetch(request) {
        const url = new URL(request.url);
        paths.push(url.pathname);
        if (url.pathname.endsWith("/authorize") || url.pathname.endsWith("/auth")) {
          const callback = new URL(url.searchParams.get("redirect_uri")!);
          callback.hostname = "127.0.0.1";
          callback.searchParams.set("code", "browser-code");
          callback.searchParams.set("state", url.searchParams.get("state")!);
          return Response.redirect(callback.toString(), 302);
        }
        if (url.pathname === "/token") {
          asked.settle();
          await closed.promise;
          return new Response("boom", { status: 500 });
        }
        return new Response("not found", { status: 404 });
      },
    });
    const base = `http://127.0.0.1:${fake.port}`;
    const bin = join(home, "opener-bin");
    mkdirSync(bin, { recursive: true });
    const opened = join(home, "opened.log");
    for (const name of ["open", "xdg-open"]) {
      writeFileSync(join(bin, name), `#!/bin/sh\nprintf '%s\\n' "$1" >> '${opened}'\nexit 0\n`);
      chmodSync(join(bin, name), 0o700);
    }
    try {
      const run = runInPty({
        mode: "wait_needle",
        argv: ["login", provider],
        cwd: home,
        needle: "NEVER-PRINTED",
        stdinDevNull: true,
        closeWhen: asked.promise,
        onPtyClosed: () => closed.settle(),
        env: { ...env(base), PATH: `${bin}:${process.env.PATH ?? ""}`, FX_NO_OPEN_BROWSER: undefined },
      });
      const openedLine = () => existsSync(opened) && readFileSync(opened, "utf8").includes("\n");
      await pollUntil(home, openedLine, 6000, `fx to open the ${provider} sign-in page`);
      // The browser follows the page to fx's callback; its answer can wait.
      fetch(readFileSync(opened, "utf8").split("\n")[0]!, { redirect: "follow" }).catch(() => {});
      const first = await Promise.race([asked.promise.then(() => "exchange"), run.then(() => "exit")]);
      expect(first).toBe("exchange");
      expect(await run).toEqual({ status: 129, stderr: "" });
      return paths;
    } finally {
      closed.settle();
      fake.stop(true);
    }
  }

  test.skipIf(!Bun.which("python3"))(
    "fx login codex whose terminal closes just before its code exchange fails exits 129 quietly",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-login-codex-pty-exchange-race-")));
      try {
        const paths = await expectQuietExitWhenBrowserSignInFailsAtHangUp("codex", home, (base) => localSubscriptionEnv(home, base));
        expect(paths.filter((path) => path === "/token")).toEqual(["/token"]);
        expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(false);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx login google whose terminal closes just before its code exchange fails exits 129 quietly",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-login-google-pty-exchange-race-")));
      try {
        const paths = await expectQuietExitWhenBrowserSignInFailsAtHangUp("google", home, (base) => ({
          ...localSubscriptionEnv(home, base),
          FX_TEST_GOOGLE_AUTH_URL: `${base}/o/oauth2/v2/auth`,
          FX_TEST_GOOGLE_TOKEN_URL: `${base}/token`,
          FX_TEST_GOOGLE_CLIENT_ID: "test-client-id",
          FX_TEST_GOOGLE_CLIENT_SECRET: "test-client-secret",
        }));
        expect(paths.filter((path) => path === "/token")).toEqual(["/token"]);
        expect(existsSync(join(home, ".fx", "google-auth.json"))).toBe(false);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx slack refresh whose terminal closes while its token rotation is in flight saves the rotated token and exits 129 quietly",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-slack-pty-refresh-")));
      const asked = settleable();
      const closed = settleable();
      const paths: string[] = [];
      const fake = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const path = new URL(request.url).pathname;
          paths.push(path);
          if (path === "/api/slack/install/config") {
            return Response.json({ client_id: "123.456", app_id: "AFX", team_id: "TVERCEL", scope: "app_mentions:read", redirect_uri: "https://fx.sh/api/slack/oauth/callback" });
          }
          if (path === "/api/oauth.v2.access") {
            // Slack has rotated the refresh token once it got this request,
            // so its answer comes after the terminal closed, and fx saves it.
            asked.settle();
            await closed.promise;
            return Response.json({ ok: true, access_token: "xoxb-rotated-access", refresh_token: "xoxe-rotated-refresh", expires_in: 43200 });
          }
          if (path === "/api/auth.test") return Response.json({ ok: true, team_id: "TVERCEL", user_id: "WBOT", bot_id: "BBOT" });
          return new Response("not found", { status: 404 });
        },
      });
      const base = `http://127.0.0.1:${fake.port}`;
      try {
        const slackDir = join(home, ".fx", "slack");
        mkdirSync(slackDir, { recursive: true, mode: 0o700 });
        chmodSync(join(home, ".fx"), 0o700);
        chmodSync(slackDir, 0o700);
        const installation = join(slackDir, "installation.json");
        writeFileSync(installation, JSON.stringify({
          version: 1,
          bridge_origin: base,
          client_id: "123.456",
          app_id: "AFX",
          team_id: "TVERCEL",
          bot_user_id: "WBOT",
          bot_id: "BBOT",
          installed_by: "UINSTALLER",
          scope: "app_mentions:read",
          access_token: "xoxb-old-access",
          refresh_token: "xoxe-old-refresh",
          expires_at_ms: Date.now() - 10_000,
          refresh_expires_at_ms: Date.now() + 86_400_000,
        }), { mode: 0o600 });
        const run = runInPty({
          mode: "wait_needle",
          argv: ["slack", "refresh"],
          cwd: home,
          needle: "NEVER-PRINTED",
          stdinDevNull: true,
          closeWhen: asked.promise,
          onPtyClosed: () => closed.settle(),
          env: { ...localSubscriptionEnv(home, base), FX_TEST_SLACK_ORIGIN: base },
        });
        const first = await Promise.race([asked.promise.then(() => "rotation"), run.then(() => "exit")]);
        expect(first).toBe("rotation");
        expect(await run).toEqual({ status: 129, stderr: "" });
        // The rotation and the identity check after it ran to their end.
        expect(paths).toEqual(["/api/slack/install/config", "/api/oauth.v2.access", "/api/auth.test"]);
        expect(JSON.parse(readFileSync(installation, "utf8"))).toMatchObject({ access_token: "xoxb-rotated-access", refresh_token: "xoxe-rotated-refresh" });
      } finally {
        closed.settle();
        fake.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx logout google --disconnect whose terminal closes while its revocation hangs exits 129 and keeps the sign-out",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-logout-google-disconnect-pty-")));
      try {
        const auth = writeGoogleLogin(home, "1//google-disconnect-refresh");
        const paths = await expectQuietExitWhileHeld({
          argv: ["logout", "google", "--disconnect"],
          cwd: home,
          heldPath: "/revoke",
          env: (base) => localSubscriptionEnv(home, base),
        });
        expect(paths).toEqual(["/revoke"]);
        // The session goes first; its unconfirmed revocation stays kept.
        expect(existsSync(auth)).toBe(false);
        expect(readFileSync(join(home, ".fx", "google-revocations.json"), "utf8")).toContain("1//google-disconnect-refresh");
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  for (const { verb, argv, env } of [
    { verb: "login", argv: (_base: string) => ["mcp", "login", "fixture"], env: {} },
    // `add` signs in to the new server only when it can open a browser
    // (`canOpenBrowser` in src/core/mcp_host/verbs.zig). `fxChildEnv` already
    // unsets ambient SSH variables; declare a display and clear
    // FX_NO_OPEN_BROWSER so the run always opens the fake browser.
    {
      verb: "add",
      argv: (base: string) => ["mcp", "add", "fresh", `${base}/fresh/mcp`],
      env: { DISPLAY: ":0", FX_NO_OPEN_BROWSER: undefined },
    },
  ]) {
    test.skipIf(!Bun.which("python3"))(
      `fx mcp ${verb} whose terminal closes while a kept sign-out's revocation hangs exits 129 before it signs in`,
      async () => {
        // Under /tmp, so the MCP owner socket stays within macOS's Unix address limit.
        const home = realpathSync(mkdtempSync(join("/tmp", `fx-mcp-${verb}-pty-kept-`)));
        const asked = settleable();
        const held = settleable();
        const paths: string[] = [];
        const fake = Bun.serve({
          hostname: "127.0.0.1",
          port: 0,
          async fetch(request) {
            const path = new URL(request.url).pathname;
            paths.push(path);
            if (path === "/revoke") {
              asked.settle();
              await held.promise;
            }
            // The new server needs a login.
            if (path === "/fresh/mcp") return new Response("", { status: 401, headers: { "www-authenticate": "Bearer" } });
            return new Response("not found", { status: 404 });
          },
        });
        const base = `http://127.0.0.1:${fake.port}`;
        try {
          const kept = writeKeptMcpSignOut(home, base, 2);
          const run = runInPty({
            mode: "wait_needle",
            argv: argv(base),
            cwd: home,
            needle: "NEVER-PRINTED",
            stdinDevNull: true,
            closeWhen: asked.promise,
            env: { ...localSubscriptionEnv(home, base), ...env },
          });
          const first = await Promise.race([asked.promise.then(() => "held"), run.then(() => "exit")]);
          expect(first).toBe("held");
          expect(await run).toEqual({ status: 129, stderr: "" });
          // No sign-in starts after the hang-up.
          expect(paths.slice(paths.indexOf("/revoke"))).toEqual(["/revoke"]);
          const record = JSON.parse(readFileSync(kept, "utf8"));
          expect(record.entries.map((entry: { refresh_token: string }) => entry.refresh_token)).toEqual(["kept-mcp-refresh"]);
          expect(record.dropped).toBe(2);
        } finally {
          held.settle();
          fake.stop(true);
          rmSync(home, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  /** A saved MCP login of the server `fixture` at `base`, whose sign-out fx revokes at `base`/revoke. */
  function writeSavedMcpLogin(home: string, base: string): void {
    const directory = join(home, ".fx", "mcp-credentials");
    mkdirSync(directory, { recursive: true, mode: 0o700 });
    const credential = JSON.stringify({
      access: "saved-mcp-access", refresh: "saved-mcp-refresh", expires_at_ms: null, skew_ms: 30_000,
      token_endpoint: `${base}/token`, revocation_endpoint: `${base}/revoke`,
      resource: `${base}/mcp`, client_id: "fx-mcp-test-client", client_secret: null, method: "none",
    });
    writeFileSync(join(directory, "credentials-v3.json"), JSON.stringify({ version: 1, servers: [{ name: "fixture", url: `${base}/mcp`, credential }] }), { mode: 0o600 });
    writeFileSync(join(home, ".fx", "settings.json"), "{}\n");
    writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({ mcp: { fixture: { type: "http", url: `${base}/mcp` } } }));
  }

  test.skipIf(!Bun.which("python3"))(
    "fx mcp logout whose terminal closes while its server's revocation hangs exits 129 at once and keeps the sign-out",
    async () => {
      // Under /tmp, so the MCP owner socket stays within macOS's Unix address limit.
      const home = realpathSync(mkdtempSync(join("/tmp", "fx-mcp-logout-pty-revoke-")));
      const asked = settleable();
      const held = settleable();
      const paths: string[] = [];
      let closedAt = 0;
      const fake = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const path = new URL(request.url).pathname;
          paths.push(path);
          if (path === "/revoke") {
            asked.settle();
            await held.promise;
          }
          return new Response("not found", { status: 404 });
        },
      });
      const base = `http://127.0.0.1:${fake.port}`;
      try {
        writeSavedMcpLogin(home, base);
        const run = runInPty({
          mode: "wait_needle",
          argv: ["mcp", "logout", "fixture"],
          cwd: home,
          needle: "NEVER-PRINTED",
          stdinDevNull: true,
          closeWhen: asked.promise,
          onPtyClosed: () => {
            closedAt = Date.now();
          },
          env: localSubscriptionEnv(home, base),
        });
        const first = await Promise.race([asked.promise.then(() => "held"), run.then(() => "exit")]);
        expect(first).toBe("held");
        expect(await run).toEqual({ status: 129, stderr: "" });
        // The logout stops waiting at the hang-up, well before the
        // revocation's own wait of 2 s, which is all that ended it before.
        expect(Date.now() - closedAt).toBeLessThan(1_000);
        expect(paths.filter((path) => path === "/revoke")).toEqual(["/revoke"]);
        // Signed out here; the unconfirmed revocation stays kept for a later retry.
        expect(readFileSync(join(home, ".fx", "mcp-credentials", "credentials-v3.json"), "utf8")).not.toContain("saved-mcp-access");
        expect(readFileSync(join(home, ".fx", "mcp-revocations.json"), "utf8")).toContain("saved-mcp-refresh");
      } finally {
        held.settle();
        fake.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx mcp show whose terminal closes while its server hangs exits 129 at once",
    async () => {
      // Under /tmp, so the MCP owner socket stays within macOS's Unix address limit.
      const home = realpathSync(mkdtempSync(join("/tmp", "fx-mcp-show-pty-hangup-")));
      const asked = settleable();
      const held = settleable();
      const fake = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch() {
          // The server never answers fx's first request.
          asked.settle();
          await held.promise;
          return new Response("not found", { status: 404 });
        },
      });
      const base = `http://127.0.0.1:${fake.port}`;
      try {
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        writeFileSync(join(home, ".fx", "settings.json"), "{}\n");
        writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({ mcp: { fixture: { type: "http", url: `${base}/mcp` } } }));
        const run = runInPty({
          mode: "wait_needle",
          argv: ["mcp", "show", "fixture"],
          cwd: home,
          needle: "NEVER-PRINTED",
          stdinDevNull: true,
          closeWhen: asked.promise,
          env: localSubscriptionEnv(home, base),
        });
        const first = await Promise.race([asked.promise.then(() => "held"), run.then(() => "exit")]);
        expect(first).toBe("held");
        expect(await run).toEqual({ status: 129, stderr: "" });
      } finally {
        held.settle();
        fake.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  /**
   * Runs `fx <argv>` with stdout on a pipe and stderr on /dev/full, where
   * every write fails, against a local fake that answers `/revoke` with 200.
   */
  async function runWithFullStderr(argv: string[], cwd: string, env: Record<string, string | undefined>): Promise<{ status: number; stdout: string }> {
    const childEnv: Record<string, string> = {};
    for (const [k, v] of Object.entries(fxChildEnv(env))) {
      if (v !== undefined) childEnv[k] = v;
    }
    const stderrFd = openSync("/dev/full", "w");
    try {
      const proc = bunSpawnFx(argv, { cwd, env: childEnv, stdin: "ignore", stdout: "pipe", stderr: stderrFd });
      const stdout = await new Response(proc.stdout).text();
      return { status: await proc.exited, stdout };
    } finally {
      closeSync(stderrFd);
    }
  }

  /** A fake whose `/revoke` confirms every revocation at once. */
  function startConfirmingRevoke(): { base: string; stop: () => void } {
    const fake = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch(request) {
        if (new URL(request.url).pathname === "/revoke") return new Response("", { status: 200 });
        return new Response("not found", { status: 404 });
      },
    });
    return { base: `http://127.0.0.1:${fake.port}`, stop: () => fake.stop(true) };
  }

  test.skipIf(!existsSync("/dev/full"))(
    "fx logout codex whose stderr cannot take the dropped kept sign-outs notice keeps the count and ends as usual",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-logout-codex-full-stderr-")));
      const fake = startConfirmingRevoke();
      try {
        const kept = writeKeptSignOuts(home, "chatgpt-revocations.json", { refresh_token: "kept-codex-refresh" }, 2);
        const result = await runWithFullStderr(["logout", "codex"], home, localSubscriptionEnv(home, fake.base));
        // No terminal hung up, so no 129: the logout ends as it would.
        expect(result).toEqual({ status: 0, stdout: "No Codex login session found.\n" });
        // Nobody read the notice, so the next retry tells it.
        expect(JSON.parse(readFileSync(kept, "utf8")).dropped).toBe(2);
      } finally {
        fake.stop();
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!existsSync("/dev/full"))(
    "fx mcp logout whose stderr cannot take the dropped kept sign-outs notice keeps the count and ends as usual",
    async () => {
      const home = realpathSync(mkdtempSync(join("/tmp", "fx-mcp-full-stderr-")));
      const fake = startConfirmingRevoke();
      try {
        const kept = writeKeptMcpSignOut(home, fake.base, 2);
        const result = await runWithFullStderr(["mcp", "logout", "fixture"], home, localSubscriptionEnv(home, fake.base));
        expect(result).toEqual({ status: 0, stdout: "fixture wasn't signed in.\n" });
        expect(JSON.parse(readFileSync(kept, "utf8")).dropped).toBe(2);
      } finally {
        fake.stop();
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  /**
   * Runs `fx <argv>` on a working terminal, which stays open until fx exits,
   * against a local fake that answers each request with `reply`.
   */
  async function runOnWorkingTerminal(opts: {
    argv: string[];
    cwd: string;
    reply: (path: string) => Response;
    env: (base: string) => Record<string, string | undefined>;
    setup?: (base: string) => void;
  }): Promise<{ result: { status: number; stderr: string }; paths: string[] }> {
    const paths: string[] = [];
    const fake = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch(request) {
        const path = new URL(request.url).pathname;
        paths.push(path);
        return opts.reply(path);
      },
    });
    const base = `http://127.0.0.1:${fake.port}`;
    try {
      opts.setup?.(base);
      const result = await runInPty({ mode: "open", argv: opts.argv, cwd: opts.cwd, stdinDevNull: true, env: opts.env(base) });
      return { result, paths };
    } finally {
      fake.stop(true);
    }
  }

  test.skipIf(!Bun.which("python3"))(
    "fx slack install on a working terminal whose setup request fails reports it and exits 1",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-slack-pty-open-500-")));
      try {
        const { result, paths } = await runOnWorkingTerminal({
          argv: ["slack", "install"],
          cwd: home,
          reply: () => new Response("boom", { status: 500 }),
          env: (base) => ({ ...localSubscriptionEnv(home, base), FX_TEST_SLACK_ORIGIN: base }),
        });
        expect(result).toEqual({ status: 1, stderr: "fx: slack request failed\n" });
        expect(paths).toEqual(["/api/slack/install/config"]);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx logout codex on a working terminal whose revocation is refused warns and keeps the sign-out",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-logout-codex-pty-open-500-")));
      try {
        writeChatGptLogin(home);
        const { result, paths } = await runOnWorkingTerminal({
          argv: ["logout", "codex"],
          cwd: home,
          reply: () => new Response("boom", { status: 500 }),
          env: (base) => localSubscriptionEnv(home, base),
        });
        expect(result).toEqual({
          status: 0,
          stderr: "fx logout: local Codex session removed, but remote revocation could not be confirmed; fx will try again later\n",
        });
        expect(paths).toEqual(["/revoke"]);
        expect(readFileSync(join(home, ".fx", "chatgpt-revocations.json"), "utf8")).toContain("chatgpt-refresh");
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx logout codex on a working terminal tells the dropped kept sign-outs once and clears the count",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-logout-codex-pty-open-kept-")));
      try {
        const kept = writeKeptSignOuts(home, "chatgpt-revocations.json", { refresh_token: "kept-codex-refresh" }, 2);
        const { result, paths } = await runOnWorkingTerminal({
          argv: ["logout", "codex"],
          cwd: home,
          reply: () => new Response("", { status: 200 }),
          env: (base) => localSubscriptionEnv(home, base),
        });
        expect(result).toEqual({
          status: 0,
          stderr: "fx: 2 earlier Codex sign-outs were dropped before fx could revoke them; they may stay active until they expire.\n",
        });
        expect(paths).toEqual(["/revoke"]);
        expect(existsSync(kept)).toBe(false);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx mcp logout on a working terminal tells the dropped kept sign-outs once and clears the count",
    async () => {
      const home = realpathSync(mkdtempSync(join("/tmp", "fx-mcp-pty-open-kept-")));
      try {
        let kept = "";
        const { result, paths } = await runOnWorkingTerminal({
          argv: ["mcp", "logout", "fixture"],
          cwd: home,
          reply: () => new Response("", { status: 200 }),
          setup: (base) => {
            kept = writeKeptMcpSignOut(home, base, 2);
          },
          env: (base) => localSubscriptionEnv(home, base),
        });
        expect(result).toEqual({
          status: 0,
          stderr: "fx: 2 earlier MCP sign-outs were dropped before fx could revoke them; they may stay active until they expire.\n",
        });
        expect(paths.filter((path) => path === "/revoke")).toEqual(["/revoke"]);
        expect(existsSync(kept)).toBe(false);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx doctor whose terminal closes while MCP server checks run exits 129 and leaves no server running",
    async () => {
      const home = realpathSync(mkdtempSync(join("/tmp", "fx-doctor-pty-mcp-")));
      const pids = join(home, "pids");
      mkdirSync(pids);
      mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
      // More servers than doctor checks at once, so some wait their turn.
      const servers: Record<string, unknown> = {};
      for (let index = 1; index <= 6; index++) {
        const pid = join(pids, `s${index}`);
        // Each server writes its PID, then waits and never answers.
        servers[`s${index}`] = { command: ["/bin/sh", "-c", `echo $$ > '${pid}.tmp' && mv '${pid}.tmp' '${pid}.pid'; exec /bin/sleep 600`] };
      }
      writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({ mcp: servers }));
      const vercel = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch(request) {
          if (new URL(request.url).pathname === "/models") {
            return Response.json({ data: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
          }
          return new Response("not found", { status: 404 });
        },
      });
      // A server's PID file appears only by its rename, once its whole PID is written.
      // The test's end stops the wait, so it does not poll a removed folder.
      const stopWaiting = new AbortController();
      const childStarted = waitForFileState(pids, (names) => (names ?? "").split("\n").some((name) => name.endsWith(".pid")), {
        timeoutMs: 10_000,
        describe: "a server's .pid file",
        signal: stopWaiting.signal,
      }).then(() => {});
      // Stopped before the run takes it, the wait's rejection is not a failure.
      childStarted.catch(() => {});
      const base = `http://127.0.0.1:${vercel.port}`;
      try {
        writeSeededFxAuth(home, "team_old", base);
        const run = runInPty({
          mode: "wait_needle",
          argv: ["doctor", "mcp"],
          cwd: home,
          needle: "NEVER-PRINTED",
          stdinDevNull: true,
          closeWhen: childStarted,
          // Far past the helper's wait after the close, so only the
          // hang-up can end doctor's wait in time.
          env: { ...localVercelEnv(home, base), AI_GATEWAY_API_KEY: undefined, FX_TEST_DOCTOR_DEADLINE_MS: "60000" },
        });
        const first = await Promise.race([childStarted.then(() => "server"), run.then(() => "exit")]);
        expect(first).toBe("server");
        const outcome = await run;
        expect(outcome.status).toBe(129);
        // Plain progress may be written before stdout closes; never an error or report after.
        expect(["", "checking 6 MCP servers (up to 60 s)...\n"]).toContain(outcome.stderr);
        const started = readdirSync(pids).filter((name) => name.endsWith(".pid"));
        expect(started.length).toBeGreaterThan(0);
        // Doctor stopped and reaped every server it started before it exited.
        for (const name of started) {
          const pid = Number(readFileSync(join(pids, name), "utf8").trim());
          expect(() => process.kill(pid, 0)).toThrow();
        }
      } finally {
        stopWaiting.abort();
        vercel.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx login vercel with the terminal closed while it waits for authentication exits 129 with empty stderr",
    async () => {
      const home = createIsolatedTestHome();
      const issuer = startFakeIssuer({ pendingDeviceSignIn: true });
      try {
        const result = await runInPty({
          mode: "wait_needle",
          argv: ["login", "vercel"],
          cwd: home,
          needle: "Waiting for authentication",
          env: {
            HOME: home,
            TERM: "xterm-256color",
            FX_SOUND: "0",
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_NO_OPEN_BROWSER: "1",
            FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          },
        });
        expect(result).toEqual({ status: 129, stderr: "" });
      } finally {
        issuer.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  // RULES.md S3: a redirect's body is not the issuer's answer, so an
  // authorization_pending in it must not make fx send the device code again.
  test(
    "fx login vercel stops at its first device code poll when the token endpoint answers with a redirect",
    async () => {
      const home = createIsolatedTestHome();
      const polls: string[] = [];
      const reachedTarget: string[] = [];
      const issuer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const url = new URL(request.url);
          const base = `http://127.0.0.1:${issuer.port}`;
          if (url.pathname === "/.well-known/openid-configuration") {
            return Response.json({ issuer: base, device_authorization_endpoint: `${base}/oauth/device`, token_endpoint: `${base}/oauth/token` });
          }
          if (url.pathname === "/oauth/device") {
            return Response.json({ device_code: "device-code", user_code: "TEST-CODE", verification_uri: `${base}/verify`, expires_in: 5, interval: 1 });
          }
          if (url.pathname === "/oauth/token") {
            polls.push(await request.text());
            return Response.json({ error: "authorization_pending" }, { status: 307, headers: { location: `${base}/elsewhere` } });
          }
          if (url.pathname === "/elsewhere") reachedTarget.push(await request.text());
          return new Response("not found", { status: 404 });
        },
      });
      try {
        const fx = bunSpawnFx(["login", "vercel"], {
          cwd: home,
          env: {
            HOME: home,
            PATH: "/usr/bin:/bin",
            TERM: "xterm-256color",
            FX_SOUND: "0",
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_NO_OPEN_BROWSER: "1",
            FX_TEST_OAUTH_ISSUER_URL: `http://127.0.0.1:${issuer.port}`,
          },
          stdin: new Response(""),
          stdout: "pipe",
          stderr: "pipe",
        });
        const code = await fx.exited;
        expect({ code, polls: polls.length, reachedTarget: reachedTarget.length }).toEqual({ code: 1, polls: 1, reachedTarget: 0 });
        expect(anyFxLoginStored(home)).toBe(false);
      } finally {
        issuer.stop(true);
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  // The hang-up check comes before the kept sign-outs go out
  // (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
  test.skipIf(!Bun.which("python3"))(
    "fx login vercel on a hung-up terminal exits 129 before it sends the sign-outs earlier logins kept",
    async () => {
      const home = createIsolatedTestHome();
      const requests: string[] = [];
      const issuer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch(request) {
          const url = new URL(request.url);
          requests.push(url.pathname);
          const base = `http://127.0.0.1:${issuer.port}`;
          if (url.pathname === "/.well-known/openid-configuration") {
            return Response.json({
              issuer: base,
              device_authorization_endpoint: `${base}/oauth/device`,
              token_endpoint: `${base}/oauth/token`,
              revocation_endpoint: `${base}/oauth/revoke`,
            });
          }
          return new Response(null, { status: 200 });
        },
      });
      const issuerUrl = `http://127.0.0.1:${issuer.port}`;
      const kept = writeKeptFxLoginSignOut(home, issuerUrl);
      try {
        const result = await runInPty({
          mode: "immediate",
          argv: ["login", "vercel"],
          cwd: home,
          env: {
            HOME: home,
            TERM: "xterm-256color",
            FX_SOUND: "0",
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_NO_OPEN_BROWSER: "1",
            FX_OAUTH_CLIENT_ID: "test-client",
            FX_TEST_OAUTH_ISSUER_URL: issuerUrl,
          },
        });
        expect(result).toEqual({ status: 129, stderr: "" });
        expect(requests.filter((path) => path === "/oauth/revoke")).toEqual([]);
        expect(requests).toEqual([]);
        // The sign-out stays kept, untouched, for the next fx login, fx logout, or start.
        expect(readFileSync(kept.path, "utf8")).toBe(kept.text);
      } finally {
        issuer.stop(true);
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx login google with stdin at end of file and the terminal closed while it waits exits 129 with empty stderr",
    async () => {
      const home = createIsolatedTestHome();
      const google = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch() {
          return new Response("not found", { status: 404 });
        },
      });
      try {
        const result = await runInPty({
          mode: "wait_needle",
          argv: ["login", "google"],
          cwd: home,
          needle: "Paste the full callback URL",
          stdinDevNull: true,
          env: {
            HOME: home,
            TERM: "xterm-256color",
            FX_SOUND: "0",
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_NO_OPEN_BROWSER: "1",
            FX_TEST_GOOGLE_AUTH_URL: `http://127.0.0.1:${google.port}/o/oauth2/v2/auth`,
            FX_TEST_GOOGLE_TOKEN_URL: `http://127.0.0.1:${google.port}/token`,
            FX_TEST_GOOGLE_REVOKE_URL: `http://127.0.0.1:${google.port}/revoke`,
            FX_TEST_GOOGLE_CLIENT_ID: "test-client-id",
            FX_TEST_GOOGLE_CLIENT_SECRET: "test-client-secret",
          },
        });
        expect(result).toEqual({ status: 129, stderr: "" });
      } finally {
        google.stop(true);
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx login grok with stdin at end of file and the terminal closed while it waits exits 129 with empty stderr",
    async () => {
      const home = createIsolatedTestHome();
      const grokIssuer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch() {
          return Response.json({
            authorization_endpoint: `http://127.0.0.1:${grokIssuer.port}/authorize`,
            token_endpoint: `http://127.0.0.1:${grokIssuer.port}/token`,
          });
        },
      });
      try {
        const result = await runInPty({
          mode: "wait_needle",
          argv: ["login", "grok"],
          cwd: home,
          needle: "Paste the code",
          stdinDevNull: true,
          env: {
            HOME: home,
            TERM: "xterm-256color",
            FX_SOUND: "0",
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_NO_OPEN_BROWSER: "1",
            FX_TEST_GROK_ISSUER_URL: `http://127.0.0.1:${grokIssuer.port}`,
          },
        });
        expect(result).toEqual({ status: 129, stderr: "" });
      } finally {
        grokIssuer.stop(true);
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx login grok whose terminal closes after the grant keeps the tokens for the next start to revoke",
    async () => {
      const home = createIsolatedTestHome();
      let release!: () => void;
      const held = new Promise<void>((resolve) => { release = resolve; });
      let userinfoAsked!: () => void;
      const asked = new Promise<void>((resolve) => { userinfoAsked = resolve; });
      const grok = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const url = new URL(request.url);
          const base = `http://127.0.0.1:${grok.port}`;
          // fx builds the sign-in page from the issuer: /oauth2/authorize.
          if (url.pathname.endsWith("/authorize")) {
            const callback = new URL(url.searchParams.get("redirect_uri")!);
            callback.searchParams.set("code", "grok-code");
            callback.searchParams.set("state", url.searchParams.get("state")!);
            return Response.redirect(callback.toString(), 302);
          }
          if (url.pathname === "/token") {
            return Response.json({ access_token: "grok-granted-access", refresh_token: "grok-granted-refresh", expires_in: 3600 });
          }
          if (url.pathname === "/userinfo") {
            // xAI granted the tokens; fx asks for the account while its terminal closes.
            userinfoAsked();
            await held;
            return Response.json({ sub: "acct_grok_cli" });
          }
          return Response.json({ authorization_endpoint: `${base}/authorize`, token_endpoint: `${base}/token` });
        },
      });
      // fx opens the sign-in page with `open` or `xdg-open`; these log it.
      const bin = join(home, "opener-bin");
      mkdirSync(bin, { recursive: true });
      const opened = join(home, "opened.log");
      for (const name of ["open", "xdg-open"]) {
        writeFileSync(join(bin, name), `#!/bin/sh\nprintf '%s\\n' "$1" >> '${opened}'\nexit 0\n`);
        chmodSync(join(bin, name), 0o700);
      }
      try {
        // The terminal closes once fx asks for the account, after the grant,
        // while that answer is held.
        const run = runInPty({
          mode: "wait_needle",
          argv: ["login", "grok"],
          cwd: home,
          needle: "NEVER-PRINTED",
          closeWhen: asked,
          stdinDevNull: true,
          env: {
            HOME: home,
            PATH: `${bin}:${process.env.PATH ?? ""}`,
            TERM: "xterm-256color",
            FX_SOUND: "0",
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_NO_OPEN_BROWSER: undefined,
            FX_TEST_GROK_ISSUER_URL: `http://127.0.0.1:${grok.port}`,
            FX_TEST_GROK_TOKEN_URL: `http://127.0.0.1:${grok.port}/token`,
            FX_TEST_GROK_USERINFO_URL: `http://127.0.0.1:${grok.port}/userinfo`,
          },
        });
        const openedLine = () => existsSync(opened) && readFileSync(opened, "utf8").includes("\n");
        await pollUntil(home, openedLine, 6000, "fx to open the Grok sign-in page");
        // The browser follows the page to fx's callback; its answer can wait.
        fetch(readFileSync(opened, "utf8").split("\n")[0]!, { redirect: "follow" }).catch(() => {});
        // fx must ask for the account before its terminal closes.
        const first = await Promise.race([asked.then(() => "userinfo"), run.then(() => "exit")]);
        expect(first).toBe("userinfo");
        const result = await run;
        expect(result).toEqual({ status: 129, stderr: "" });
        expect(existsSync(join(home, ".fx", "grok-auth.json"))).toBe(false);
        // The granted refresh token stays kept, for the next fx login, fx logout, or start to revoke.
        expect(readFileSync(join(home, ".fx", "grok-revocations.json"), "utf8")).toContain("grok-granted-refresh");
      } finally {
        release();
        grok.stop(true);
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx login grok whose account lookup fails after the grant keeps the tokens for the next start to revoke",
    async () => {
      const home = createIsolatedTestHome();
      const grok = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch(request) {
          const url = new URL(request.url);
          const base = `http://127.0.0.1:${grok.port}`;
          if (url.pathname.endsWith("/authorize")) {
            const callback = new URL(url.searchParams.get("redirect_uri")!);
            callback.searchParams.set("code", "grok-code");
            callback.searchParams.set("state", url.searchParams.get("state")!);
            return Response.redirect(callback.toString(), 302);
          }
          if (url.pathname === "/token") {
            return Response.json({ access_token: "grok-granted-access", refresh_token: "grok-granted-refresh", expires_in: 3600 });
          }
          // xAI granted the tokens, but the account lookup fails.
          if (url.pathname === "/userinfo") return new Response("unavailable", { status: 500 });
          return Response.json({ authorization_endpoint: `${base}/authorize`, token_endpoint: `${base}/token` });
        },
      });
      // fx opens the sign-in page with `open` or `xdg-open`; these log it.
      const bin = join(home, "opener-bin");
      mkdirSync(bin, { recursive: true });
      const opened = join(home, "opened.log");
      for (const name of ["open", "xdg-open"]) {
        writeFileSync(join(bin, name), `#!/bin/sh\nprintf '%s\\n' "$1" >> '${opened}'\nexit 0\n`);
        chmodSync(join(bin, name), 0o700);
      }
      const env: Record<string, string> = {};
      const own = {
        HOME: home,
        PATH: `${bin}:${process.env.PATH ?? ""}`,
        TERM: "xterm-256color",
        FX_SOUND: "0",
        FX_AUTO_UPGRADE: "0",
        FX_DISABLE_KEYCHAIN: "1",
        FX_NO_OPEN_BROWSER: undefined,
        FX_TEST_GROK_ISSUER_URL: `http://127.0.0.1:${grok.port}`,
        FX_TEST_GROK_TOKEN_URL: `http://127.0.0.1:${grok.port}/token`,
        FX_TEST_GROK_USERINFO_URL: `http://127.0.0.1:${grok.port}/userinfo`,
      };
      for (const [key, value] of Object.entries(fxChildEnv(own))) {
        if (value !== undefined) env[key] = value;
      }
      const fx = bunSpawnFx(["login", "grok"], { cwd: home, env, stdin: "pipe", stdout: "pipe", stderr: "pipe" });
      try {
        const openedLine = () => existsSync(opened) && readFileSync(opened, "utf8").includes("\n");
        await pollUntil(home, openedLine, 6000, "fx to open the Grok sign-in page");
        // The browser follows the page to fx's callback.
        await fetch(readFileSync(opened, "utf8").split("\n")[0]!, { redirect: "follow" }).catch(() => {});
        const [code] = await Promise.all([fx.exited, new Response(fx.stdout).text(), new Response(fx.stderr).text()]);
        expect(code).toBe(1);
        expect(existsSync(join(home, ".fx", "grok-auth.json"))).toBe(false);
        // The granted refresh token stays kept, for the next fx login, fx logout, or start to revoke.
        expect(readFileSync(join(home, ".fx", "grok-revocations.json"), "utf8")).toContain("grok-granted-refresh");
      } finally {
        fx.kill("SIGKILL");
        grok.stop(true);
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  // A terminal whose paste mode is on sends a pasted code between
  // its markers; fx reads the code without them.
  test(
    "fx login grok signs in with a pasted code that came between paste markers",
    async () => {
      const home = createIsolatedTestHome();
      const codes: string[] = [];
      const grok = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const url = new URL(request.url);
          const base = `http://127.0.0.1:${grok.port}`;
          if (url.pathname === "/token") {
            codes.push(new URLSearchParams(await request.text()).get("code") ?? "");
            return Response.json({ access_token: "grok-granted-access", refresh_token: "grok-granted-refresh", expires_in: 3600 });
          }
          if (url.pathname === "/userinfo") return Response.json({ sub: "acct_grok_cli" });
          if (url.pathname === "/models") {
            return Response.json({ data: [{ id: "grok-4.20", model: "grok-4.20", api_backend: "responses", context_window: 1_000_000, supports_reasoning_effort: false, reasoning_efforts: [] }] });
          }
          if (url.pathname === "/modalities") {
            return Response.json({ models: [{ id: "grok-4.20", input_modalities: ["text"], output_modalities: ["text"] }] });
          }
          return Response.json({ authorization_endpoint: `${base}/authorize`, token_endpoint: `${base}/token` });
        },
      });
      const env: Record<string, string> = {};
      const own = {
        HOME: home,
        TERM: "xterm-256color",
        FX_SOUND: "0",
        FX_AUTO_UPGRADE: "0",
        FX_DISABLE_KEYCHAIN: "1",
        FX_NO_OPEN_BROWSER: "1",
        FX_TEST_GROK_ISSUER_URL: `http://127.0.0.1:${grok.port}`,
        FX_TEST_GROK_TOKEN_URL: `http://127.0.0.1:${grok.port}/token`,
        FX_TEST_GROK_USERINFO_URL: `http://127.0.0.1:${grok.port}/userinfo`,
        FX_TEST_XAI_GROK_MODELS_URL: `http://127.0.0.1:${grok.port}/models`,
        FX_TEST_XAI_GROK_MODALITIES_URL: `http://127.0.0.1:${grok.port}/modalities`,
      };
      for (const [key, value] of Object.entries(fxChildEnv(own))) {
        if (value !== undefined) env[key] = value;
      }
      const fx = bunSpawnFx(["login", "grok"], { cwd: home, env, stdin: "pipe", stdout: "pipe", stderr: "pipe" });
      let stdout = "";
      const stdoutDone = (async () => {
        const decoder = new TextDecoder();
        for await (const chunk of fx.stdout) stdout += decoder.decode(chunk, { stream: true });
      })();
      try {
        await pollUntil(home, () => stdout.includes("/authorize?"), 6000, "fx to show the Grok sign-in page");
        fx.stdin.write("\x1b[200~grok-pasted-code\x1b[201~\n");
        await fx.stdin.flush();
        const [code, stderr] = await Promise.all([fx.exited, new Response(fx.stderr).text(), stdoutDone]);
        expect({ code, stderr }).toEqual({ code: 0, stderr: "" });
        expect(codes).toEqual(["grok-pasted-code"]);
        expect(existsSync(join(home, ".fx", "grok-auth.json"))).toBe(true);
      } finally {
        fx.kill("SIGKILL");
        grok.stop(true);
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "fx teams with stdin closed exits 129 with empty stderr and does not pick a team",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-teams-pty-hangup-")));
      const issuer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch(request) {
          const url = new URL(request.url);
          if (url.pathname === "/v2/teams") {
            return Response.json({
              teams: [
                { id: "team_one", slug: "team-one", name: "Team One" },
                { id: "team_two", slug: "team-two", name: "Team Two" },
              ],
            });
          }
          return new Response("not found", { status: 404 });
        },
      });
      try {
        writeSeededFxAuth(home, "team_old", `http://127.0.0.1:${issuer.port}`);
        const result = await runInPty({
          mode: "wait_needle",
          argv: ["teams"],
          cwd: home,
          needle: "Select a Vercel team",
          env: {
            HOME: home,
            TERM: "xterm-256color",
            AI_GATEWAY_API_KEY: undefined,
            VERCEL_OIDC_TOKEN: undefined,
            FX_SOUND: "0",
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_OAUTH_ISSUER_URL: `http://127.0.0.1:${issuer.port}`,
          },
        });
        expect(result).toEqual({ status: 129, stderr: "" });
        const persisted = storedFxLogin(home) ?? {};
        expect(persisted.team_id).toBe("team_old");
      } finally {
        issuer.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test("fx replay with a missing tape still reports its file error and exits 1", async () => {
    const root = mkdtempSync(join(tmpdir(), "fx-replay-missing-guard-"));
    try {
      const r = await runFx(["replay", join(root, "does-not-exist.fxtape")], { cwd: root });
      expect(r.code).toBe(1);
      expect(r.stderr).toContain("cannot open");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test.skipIf(!Bun.which("python3"))(
    "fx status on an open terminal still exits 0 with empty stderr",
    async () => {
      const home = createIsolatedTestHome();
      try {
        const result = await runInPty({
          mode: "open",
          argv: ["status"],
          cwd: home,
          env: { HOME: home, TERM: "xterm-256color", FX_SOUND: "0", FX_AUTO_UPGRADE: "0", FX_DISABLE_KEYCHAIN: "1" },
        });
        expect(result).toEqual({ status: 0, stderr: "" });
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test.skipIf(!Bun.which("python3"))(
    "PTY helper strips ambient DEFAULT_UNSET_ENV_KEYS switches from fx",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-pty-env-isolation-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const gateway = startDynamicFakeGateway(async () => fakeGatewayFinalText("PTY_CLEAN_OK"));
      const prevDurableFail = process.env.FX_TEST_FAIL_ON_DURABLE_MUTATION;
      process.env.FX_TEST_FAIL_ON_DURABLE_MUTATION = "1";
      try {
        const result = await runInPty({
          mode: "open",
          argv: ["ask", "--json", "--auto", "Say hi."],
          cwd: workspace,
          env: {
            HOME: home,
            TERM: "xterm-256color",
            AI_GATEWAY_API_KEY: "pty-env-key",
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_DISABLE_KEYCHAIN: "1",
            FX_AUTO_UPGRADE: "0",
            FX_SOUND: "0",
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          },
        });
        expect(result).toEqual({ status: 0, stderr: "" });
      } finally {
        if (prevDurableFail === undefined) delete process.env.FX_TEST_FAIL_ON_DURABLE_MUTATION;
        else process.env.FX_TEST_FAIL_ON_DURABLE_MUTATION = prevDurableFail;
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: status", () => {
  // A refused FX_GATEWAY_BASE_URL is a warning on every surface (`ConfigDiagnostic.isWarning`), as `fx ask` and the
  // TUI show it, and the JSON on stdout stays clean.
  test("status labels a refused FX_GATEWAY_BASE_URL as a warning on stderr", async () => {
    const root = mkdtempSync(join(tmpdir(), "fx-e2e-status-base-url-warning-"));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    mkdirSync(workspace);
    try {
      const env = {
        HOME: realpathSync(home),
        AI_GATEWAY_API_KEY: "status-base-url-warning-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_GATEWAY_BASE_URL: "https://example.com/v1",
        FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits",
        FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:9/coding-agent/v1/models",
      };
      const cwd = realpathSync(workspace);
      for (const args of [["status"], ["status", "--json"]]) {
        const result = await runFx(args, { cwd, env });
        expect(result.code).toBe(0);
        const lines = result.stderr.split("\n").filter((line) => line.includes("FX_GATEWAY_BASE_URL="));
        expect(lines).toEqual([
          "fx: warning: FX_GATEWAY_BASE_URL=https://example.com/v1 is ignored: it is not an http:// address. fx uses the default gateway; this variable takes only a loopback http:// address with a port, such as http://127.0.0.1:8080.",
        ]);
        if (args.includes("--json")) expect(JSON.parse(result.stdout).kind).toBe("status");
      }
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test(
    "status and doctor expose the MCP profile error that blocks ask startup",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-mcp-config-diagnostic-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const fxDir = join(home, ".fx");
      mkdirSync(fxDir, { recursive: true, mode: 0o700 });
      mkdirSync(workspace);
      writeFileSync(join(fxDir, "mcp.json"), "{invalid json", { mode: 0o600 });
      const gateway = startFakeGateway([]);

      try {
        const env = {
          HOME: realpathSync(home),
          AI_GATEWAY_API_KEY: "mcp-config-diagnostic-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };
        const cwd = realpathSync(workspace);
        const before = snapshotTree(home);

        const statusText = await runFx(["status"], { cwd, env });
        const statusJsonResult = await runFx(["status", "--json"], { cwd, env });
        const doctorText = await runFx(["doctor", "mcp"], { cwd, env });
        // The whole report, so its fail count says the MCP error is the only failure.
        const doctorJsonResult = await runFx(["doctor", "--all", "--json"], { cwd, env });
        const ask = await runFx(
          ["ask", "--json", "--no-save", "Do nothing."],
          { cwd, env },
        );

        for (const result of [statusText, statusJsonResult, doctorText, doctorJsonResult]) {
          expect(result.code).toBe(result === doctorText || result === doctorJsonResult ? 1 : 0);
          expect(result.stderr).toBe("");
        }
        expect(statusText.stdout).toContain(
          "[status] mcp_config_error=McpConfigInvalidJson\n",
        );
        expect(JSON.parse(statusJsonResult.stdout)).toMatchObject({
          kind: "status",
          mcp_config_error: "McpConfigInvalidJson",
        });
        expect(doctorText.stdout).toContain(
          "MCP servers\n  \u2717 mcp_config failed to load ~/.fx/mcp.json: it is not valid JSON\n",
        );
        const doctorJson = JSON.parse(doctorJsonResult.stdout);
        expect(doctorJson.fail_count).toBe(1);
        expect(
          doctorJson.checks.filter(
            (check: { name: string }) => check.name === "mcp_config",
          ),
        ).toEqual([
          {
            name: "mcp_config",
            area: "mcp",
            status: "fail",
            detail: "failed to load ~/.fx/mcp.json: it is not valid JSON",
            fix: "fix or remove ~/.fx/mcp.json, then run fx doctor mcp again",
          },
        ]);
        expect(ask.code).toBe(1);
        expect(ask.stderr).toBe("");
        expect(JSON.parse(ask.stdout)).toMatchObject({
          exit_code: 1,
          error: "McpConfigInvalidJson",
        });
        expect(gateway.requestCount()).toBe(0);
        expect(snapshotTree(home)).toEqual(before);

        writeFileSync(
          join(fxDir, "mcp.json"),
          JSON.stringify({
            "MCP-Servers": { fixture: { command: "node" } },
          }) + "\n",
          { mode: 0o600 },
        );
        const warningStatus = await runFx(["status", "--json"], { cwd, env });
        const warningDoctor = await runFx(["doctor", "mcp", "--json"], { cwd, env });
        expect(JSON.parse(warningStatus.stdout)).toMatchObject({
          mcp_config_warning: {
            cause: "suspicious_server_key",
            key: "MCP-Servers",
            additional_matches: 0,
          },
        });
        expect(
          JSON.parse(warningDoctor.stdout).checks.find(
            (check: { name: string }) => check.name === "mcp_config",
          ),
        ).toMatchObject({ status: "warn" });

        writeFileSync(join(fxDir, "mcp.json"), '{"mcp":{}}\n', { mode: 0o600 });
        const validBefore = snapshotTree(home);
        const validStatus = await runFx(["status", "--json"], { cwd, env });
        const validDoctor = await runFx(["doctor", "mcp", "--json"], { cwd, env });
        expect(validStatus.code).toBe(0);
        expect(validDoctor.code).toBe(0);
        expect(JSON.parse(validStatus.stdout)).not.toHaveProperty("mcp_config_error");
        // A named area always gets a line: with no server configured, its one line is ok.
        expect(
          JSON.parse(validDoctor.stdout).checks.filter(
            (check: { name: string }) => check.name === "mcp_config",
          ),
        ).toEqual([{ name: "mcp_config", area: "mcp", status: "ok", detail: "no MCP server is configured" }]);
        expect(gateway.requestCount()).toBe(0);
        expect(snapshotTree(home)).toEqual(validBefore);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "status, status --json and doctor name why fx skips a plain-http server of .mcp.json that is not local",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-mcp-url-reason-")));
      const gateway = startFakeGateway([]);
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(
          join(workspace, ".mcp.json"),
          JSON.stringify({
            mcpServers: {
              web: { type: "http", url: "http://example.com/mcp" },
              odd: { type: "http", url: "not a url" },
            },
          }) + "\n",
        );
        const env = {
          HOME: home,
          AI_GATEWAY_API_KEY: "mcp-url-reason-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };
        const statusText = await runFx(["status"], { cwd: workspace, env });
        const statusJson = await runFx(["status", "--json"], { cwd: workspace, env });
        const doctorText = await runFx(["doctor", "mcp"], { cwd: workspace, env });
        const doctorJson = await runFx(["doctor", "mcp", "--json"], { cwd: workspace, env });

        // The reason is the URL's own, so a person knows what to change. Another URL fault keeps the generic words.
        const web = ".mcp.json server 'web' was skipped: fx uses plain http only for localhost, 127.0.0.1 and [::1]; use https.";
        const odd = ".mcp.json server 'odd' was skipped: its \"url\" isn't valid.";
        const fix = "\n               fix: fix .mcp.json, then run fx doctor mcp again\n";

        expect(statusText.code, statusText.stderr).toBe(0);
        expect(statusText.stdout).toContain(`[status] mcp_configuration_issue=${web}\n`);
        expect(statusText.stdout).toContain(`[status] mcp_configuration_issue=${odd}\n`);

        expect(statusJson.code, statusJson.stderr).toBe(0);
        expect(JSON.parse(statusJson.stdout).mcp.configuration_issues).toEqual([web, odd]);

        expect(doctorText.code, doctorText.stderr).toBe(1);
        expect(doctorText.stdout).toContain(`  \u2717 mcp_config ${web}${fix}`);
        expect(doctorText.stdout).toContain(`  \u2717 mcp_config ${odd}${fix}`);

        const doctorChecks = JSON.parse(doctorJson.stdout);
        expect(doctorJson.code, doctorJson.stderr).toBe(1);
        expect(doctorChecks.mcp.configuration_issues).toEqual([web, odd]);
        expect(
          doctorChecks.checks.filter((check: { name: string }) => check.name === "mcp_config").map((check: { detail: string }) => check.detail),
        ).toEqual([web, odd]);
        expect(gateway.requestCount()).toBe(0);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "status and doctor skip one bad entry of ~/.fx/mcp.json with a note, and still show its good entry and the project's server",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-mcp-profile-entry-")));
      const gateway = startFakeGateway([]);
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        // Disabled, so doctor makes no connection: both still show, as configured.
        writeFileSync(
          join(home, ".fx", "mcp.json"),
          JSON.stringify({
            mcp: {
              bad: { type: "http", url: "http://example.com/mcp" },
              good: { type: "http", url: "http://127.0.0.1:1/mcp", enabled: false },
            },
          }) + "\n",
          { mode: 0o600 },
        );
        writeFileSync(join(workspace, ".mcp.json"), JSON.stringify({ mcpServers: { project: { type: "http", url: "http://127.0.0.1:2/mcp", enabled: false } } }) + "\n");
        const env = {
          HOME: home,
          AI_GATEWAY_API_KEY: "mcp-profile-entry-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };
        const statusText = await runFx(["status"], { cwd: workspace, env });
        const statusJson = await runFx(["status", "--json"], { cwd: workspace, env });
        const doctorText = await runFx(["doctor", "mcp"], { cwd: workspace, env });
        const doctorJson = await runFx(["doctor", "mcp", "--json"], { cwd: workspace, env });

        const note = "~/.fx/mcp.json server 'bad' was skipped: fx uses plain http only for localhost, 127.0.0.1 and [::1]; use https.";
        const fix = "fix ~/.fx/mcp.json, then run fx doctor mcp again";
        const named = (stdout: string) =>
          (JSON.parse(stdout).mcp.servers as { name: string; source: string }[]).map((server) => `${server.source}:${server.name}`).sort();

        expect(statusText.code, statusText.stderr).toBe(0);
        expect(statusText.stderr).toBe("");
        expect(statusText.stdout).not.toContain("mcp_config_error");
        expect(statusText.stdout).toContain(`[status] mcp_configuration_issue=${note}\n`);
        expect(statusText.stdout).toContain("[status] mcp_servers=2 mcp_configuration_issues=1\n");

        expect(statusJson.code, statusJson.stderr).toBe(0);
        const status = JSON.parse(statusJson.stdout);
        expect(status).not.toHaveProperty("mcp_config_error");
        expect(status.mcp.servers.map((server: { source: string }) => server.source).sort()).toEqual(["profile", "workspace"]);
        expect(named(statusJson.stdout)).toEqual(["profile:good", "workspace:project"]);
        expect(status.mcp.configuration_issues).toEqual([note]);
        expect(status.mcp.inspection_error).toBeNull();
        expect(status.mcp.connection_check).toBe("not_checked");

        const doctor = JSON.parse(doctorJson.stdout);
        expect(doctor.mcp.connection_check).toBe("checked");
        expect(named(doctorJson.stdout)).toEqual(["profile:good", "workspace:project"]);
        expect(doctor.mcp.configuration_issues).toEqual([note]);
        expect(doctor.mcp.inspection_error).toBeNull();
        const configChecks = doctor.checks.filter((check: { name: string }) => check.name === "mcp_config");
        expect(configChecks).toEqual([{ name: "mcp_config", area: "mcp", status: "fail", detail: note, fix }]);
        expect(doctorJson.code, doctorJson.stderr).toBe(1);
        expect(doctorText.stdout).toContain(`  \u2717 mcp_config ${note}\n               fix: ${fix}\n`);
        expect(doctorText.stdout).not.toContain("failed to load");
        expect(gateway.requestCount()).toBe(0);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "status lists a plain http loopback entry with no port, and reports no configuration issue",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-mcp-loopback-no-port-")));
      const gateway = startFakeGateway([]);
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        // Disabled, so status makes no connection: the entry shows as configured.
        writeFileSync(
          join(home, ".fx", "mcp.json"),
          JSON.stringify({ mcp: { local: { type: "http", url: "http://localhost/mcp", enabled: false } } }) + "\n",
          { mode: 0o600 },
        );
        const env = {
          HOME: home,
          AI_GATEWAY_API_KEY: "mcp-loopback-no-port-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };
        const statusText = await runFx(["status"], { cwd: workspace, env });
        const statusJson = await runFx(["status", "--json"], { cwd: workspace, env });

        expect(statusText.code, statusText.stderr).toBe(0);
        expect(statusText.stderr).toBe("");
        expect(statusText.stdout).toContain("[status] mcp_servers=1 mcp_configuration_issues=0\n");
        expect(statusText.stdout).not.toContain("mcp_configuration_issue=");

        expect(statusJson.code, statusJson.stderr).toBe(0);
        const status = JSON.parse(statusJson.stdout);
        expect(status.mcp.servers.map((server: { source: string; name: string }) => `${server.source}:${server.name}`)).toEqual([
          "profile:local",
        ]);
        expect(status.mcp.configuration_issues).toEqual([]);
        expect(status.mcp.inspection_error).toBeNull();
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "doctor names unknown settings keys while status stays quiet",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-unknown-settings-")));
      try {
        const home = join(root, "home");
        const cwd = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(cwd);
        writeFileSync(
          join(home, ".fx", "settings.json"),
          JSON.stringify({
            $schema: "https://fx.sh/schemas/settings.json",
            fast_mdoe: true,
            statusLine: { contxt: true },
            status_line: { context: true },
            maxxing_mode: 1,
            workspaces: { [cwd]: { efort: "low" } },
          }) + "\n",
          { mode: 0o600 },
        );
        writeFileSync(join(cwd, ".fx.json"), JSON.stringify({ $schema: "https://fx.sh/schemas/fx.json", max_agent_step: 5 }) + "\n");
        const env = { ...NO_GATEWAY_AUTH, HOME: home, FX_DISABLE_KEYCHAIN: "1" };

        // No credential here, so the auth check fails.
        const doctor = await runFx(["doctor", "config", "auth", "--json"], { cwd, env });
        expect(doctor.code).toBe(1);
        const warnings = JSON.parse(doctor.stdout)
          .checks.filter((check: { name: string; status: string }) => check.name === "config" && check.status === "warn")
          .map((check: { detail: string }) => check.detail);
        // `statusLine` is the older name of `status_line`, so only its mistyped
        // child is unknown.
        expect(warnings).toEqual([
          "unknown setting fast_mdoe in ~/.fx/settings.json (did you mean fast_mode?)",
          "unknown setting statusLine.contxt in ~/.fx/settings.json (did you mean statusLine.context?)",
          `unknown setting efort in ~/.fx/settings.json for workspace ${cwd} (did you mean effort?)`,
          "unknown setting max_agent_step in .fx.json (did you mean max_agent_steps?)",
        ]);

        const status = await runFx(["status"], { cwd, env });
        expect(status.code).toBe(0);
        expect(status.stderr).toBe("");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx config schema prints the settings.json and .fx.json schemas",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-config-schema-")));
      try {
        const env = { ...NO_GATEWAY_AUTH, HOME: home };
        const profile = await runFx(["config", "schema"], { env });
        expect(profile.code).toBe(0);
        expect(profile.stderr).toBe("");
        const schema = JSON.parse(profile.stdout);
        expect(schema.$id).toBe("https://fx.sh/schemas/settings.json");
        expect(schema.additionalProperties).toBe(false);
        expect(schema.properties.fast_mode).toEqual({ description: "Use faster inference when the model supports it", type: "boolean" });
        expect(schema.properties.provider.description).toBe("The service for model requests: gateway, google, codex, grok, or a name under providers");
        expect(schema.properties.permission_mode.enum).toEqual(["ask", "auto", "full-access", "yolo"]);
        expect(schema.properties.auto_compact_percent).toMatchObject({ type: "integer", minimum: 10, maximum: 80 });
        expect(schema.properties.statusLine).toMatchObject({ description: "Older name of status_line", deprecated: true });
        expect(schema.properties.status_line).toMatchObject({ description: "What the footer shows" });
        expect(schema.properties.workspaces.additionalProperties).toEqual({ $ref: "#/$defs/workspace" });
        expect(schema.properties.additional_directories).toBeUndefined();
        expect(schema.$defs.workspace.properties.additional_directories.type).toBe("array");
        expect(schema.$defs.workspace.properties.providers).toBeUndefined();

        const project = await runFx(["config", "schema", "--project"], { env });
        expect(project.code).toBe(0);
        const projectSchema = JSON.parse(project.stdout);
        expect(projectSchema.$id).toBe("https://fx.sh/schemas/fx.json");
        expect(Object.keys(projectSchema.properties)).toEqual([
          "$schema",
          "context",
          "max_agent_steps",
          "max_tool_result_bytes",
        ]);

        const misplaced = await runFx(["config", "list", "--project"], { env });
        expect(misplaced.code).toBe(2);
        expect(misplaced.stdout).toBe("");
        expect(misplaced.stderr).toContain("usage: fx config [list|get <key>|set <key> <value>|unset <key>|schema [--project]]");
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx config lists settings in precedence order and gets the value fx uses",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-config-")));
      try {
        const home = join(root, "home");
        const cwd = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(cwd);
        const settingsPath = join(home, ".fx", "settings.json");
        writeFileSync(
          settingsPath,
          JSON.stringify({
            fast_mode: true,
            fast_mdoe: 1,
            status_line: { context: true },
            models: { codex: "gpt-5.5" },
            provider_order: ["a", "b"],
            workspaces: { [cwd]: { fast_mode: false } },
          }) + "\n",
          { mode: 0o600 },
        );
        writeFileSync(join(cwd, ".fx.json"), JSON.stringify({ max_agent_steps: 7, model: "ignored/here" }) + "\n");
        const env = { ...NO_GATEWAY_AUTH, ...NO_SETTING_ENV, HOME: home, FX_DISABLE_KEYCHAIN: "1" };
        const before = readFileSync(settingsPath, "utf8");

        const list = await runFx(["config", "list", "--show-origin"], { cwd, env });
        expect(list.code).toBe(0);
        expect(list.stdout).toBe(
          [
            "file:.fx.json\tmax_agent_steps=7",
            "file:~/.fx/settings.json\tfast_mode=true",
            "file:~/.fx/settings.json\tstatus_line.context=true",
            "file:~/.fx/settings.json\tmodels.codex=gpt-5.5",
            'file:~/.fx/settings.json\tprovider_order=["a","b"]',
            `workspace:${cwd}\tfast_mode=false`,
            "",
          ].join("\n"),
        );
        expect(list.stderr).toBe("fx config: unknown setting fast_mdoe in ~/.fx/settings.json (did you mean fast_mode?)\n");

        // get reads the settings the runtime resolves, so it gives the same
        // warnings a run does: this .fx.json sets a profile-only key.
        const projectWarning = "fx: .fx.json: model is ignored, since only ~/.fx/settings.json can set it\n";
        const get = await runFx(["config", "get", "fast_mode"], { cwd, env });
        expect([get.code, get.stdout, get.stderr]).toEqual([0, "false\n", projectWarning]);
        const global = await runFx(["config", "get", "fast_mode", "--global"], { cwd, env });
        expect([global.code, global.stdout]).toEqual([0, "true\n"]);
        const unset = await runFx(["config", "get", "theme"], { cwd, env });
        expect([unset.code, unset.stdout, unset.stderr]).toEqual([1, "", projectWarning]);
        // FX_THEME reads as the screen reads it: trimmed, and blank is unset.
        const paddedTheme = await runFx(["config", "get", "theme"], { cwd, env: { ...env, FX_THEME: " dark " } });
        expect([paddedTheme.code, paddedTheme.stdout]).toEqual([0, "dark\n"]);
        const blankTheme = await runFx(["config", "get", "theme"], { cwd, env: { ...env, FX_THEME: " " } });
        expect([blankTheme.code, blankTheme.stdout]).toEqual([1, ""]);
        // A key nothing sets gives the value fx uses, labeled default.
        const fallback = await runFx(["config", "get", "--show-origin", "permission_mode"], { cwd, env });
        expect([fallback.code, fallback.stdout]).toEqual([0, "default\tauto\n"]);

        const typo = await runFx(["config", "get", "fast_mdoe"], { cwd, env });
        expect(typo.code).toBe(2);
        expect(typo.stderr).toStartWith("fx config: unknown setting fast_mdoe (did you mean fast_mode?)\nusage: fx config");

        // Documented FX_* overrides come last, as fx applies them; an ignored value doesn't show.
        const withEnv = { ...env, FX_MAX_AGENT_STEPS: "20", FX_SOUND: "off" };
        const fromEnv = await runFx(["config", "list", "--show-origin"], { cwd, env: withEnv });
        expect(fromEnv.stdout.trimEnd().split("\n").slice(-4)).toEqual([
          "env:FX_MAX_AGENT_STEPS\tmax_agent_steps=20",
          "env:FX_SOUND\tsound.turn_end=false",
          "env:FX_SOUND\tsound.attention_required=false",
          "env:FX_SOUND\tsound.max=false",
        ]);
        const envGet = await runFx(["config", "get", "max_agent_steps"], { cwd, env: withEnv });
        expect([envGet.code, envGet.stdout]).toEqual([0, "20\n"]);
        const ignored = await runFx(["config", "get", "max_agent_steps"], { cwd, env: { ...env, FX_MAX_AGENT_STEPS: "many" } });
        expect([ignored.code, ignored.stdout]).toEqual([0, "7\n"]);
        const scoped = await runFx(["config", "list", "--global", "--show-origin"], { cwd, env: withEnv });
        expect(scoped.stdout).not.toContain("env:");

        const json = await runFx(["config", "--workspace", "--json"], { cwd, env });
        expect(json.code).toBe(0);
        expect(JSON.parse(json.stdout)).toEqual({
          kind: "config",
          entries: [{ key: "fast_mode", value: false, origin: "workspace", file: "~/.fx/settings.json", workspace: cwd }],
          unknown: [],
        });

        expect(readFileSync(settingsPath, "utf8")).toBe(before);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a renamed settings key is read under its current name and renamed at the next save",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-renamed-settings-")));
      try {
        const home = join(root, "home");
        const cwd = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(cwd);
        const settingsPath = join(home, ".fx", "settings.json");
        const env = { ...NO_GATEWAY_AUTH, ...NO_SETTING_ENV, HOME: home, FX_DISABLE_KEYCHAIN: "1" };
        const settings = () => JSON.parse(readFileSync(settingsPath, "utf8"));
        const backupTexts = () => {
          const dir = join(home, ".fx", "backups");
          if (!existsSync(dir)) return [];
          return readdirSync(dir)
            .filter((name) => name.startsWith("settings.json.backup."))
            .map((name) => readFileSync(join(dir, name), "utf8"));
        };
        const get = async (key: string) => {
          const result = await runFx(["config", "get", key], { cwd, env });
          return [result.code, result.stdout, result.stderr];
        };
        const renameNotices = async () => {
          const doctor = await runFx(["doctor", "config", "--json"], { cwd, env });
          const checks = JSON.parse(doctor.stdout).checks.filter((check: { name: string }) => check.name === "config");
          expect(checks.filter((check: { status: string }) => check.status === "warn")).toEqual([]);
          return checks
            .filter((check: { detail: string }) => check.detail.startsWith("fx reads "))
            .map((check: { status: string; detail: string }) => [check.status, check.detail]);
        };

        // Only the old names: fx reads them as the current ones.
        const older = JSON.stringify({ statusLine: { context: true }, notifications: { max: true } }) + "\n";
        writeFileSync(settingsPath, older, { mode: 0o600 });
        expect(await get("status_line.context")).toEqual([0, "true\n", ""]);
        expect(await get("sound.max")).toEqual([0, "true\n", ""]);
        expect(await get("statusLine.context")).toEqual([0, "true\n", ""]);
        const json = await runFx(["config", "get", "status_line.context", "--json"], { cwd, env });
        expect(json.code).toBe(0);
        expect(JSON.parse(json.stdout).entries.map((entry: { key: string; value: unknown }) => [entry.key, entry.value])).toEqual([
          ["status_line.context", true],
        ]);
        const list = await runFx(["config", "list", "--global"], { cwd, env });
        expect([list.code, list.stdout, list.stderr]).toEqual([0, "status_line.context=true\nsound.max=true\n", ""]);
        expect(await renameNotices()).toEqual([
          ["ok", "fx reads notifications in ~/.fx/settings.json as sound and renames it at its next save"],
          ["ok", "fx reads statusLine in ~/.fx/settings.json as status_line and renames it at its next save"],
        ]);
        // Reading never rewrites the file.
        expect(readFileSync(settingsPath, "utf8")).toBe(older);

        // The next save writes the current names and backs up the old text.
        const set = await runFx(["config", "set", "fast_mode", "true"], { cwd, env });
        expect([set.code, set.stderr]).toEqual([0, ""]);
        expect(settings()).toEqual({ status_line: { context: true }, sound: { max: true }, fast_mode: true });
        expect(backupTexts()).toEqual([older]);
        expect(await renameNotices()).toEqual([]);

        // Both names set: the current one wins, and the old one fills its gaps.
        const both =
          JSON.stringify({
            statusLine: { context: false, session: true },
            status_line: { context: true },
            notifications: { max: false, turn_end: true },
            sound: { max: true },
            workspaces: { [cwd]: { notifications: { attention_required: true } } },
          }) + "\n";
        writeFileSync(settingsPath, both, { mode: 0o600 });
        expect(await get("status_line.context")).toEqual([0, "true\n", ""]);
        expect(await get("status_line.session")).toEqual([0, "true\n", ""]);
        expect(await get("sound.max")).toEqual([0, "true\n", ""]);
        expect(await get("sound.turn_end")).toEqual([0, "true\n", ""]);
        expect(await get("sound.attention_required")).toEqual([0, "true\n", ""]);
        expect(await renameNotices()).toEqual([
          ["ok", "fx reads notifications in ~/.fx/settings.json as sound and renames it at its next save; sound wins where both set a value"],
          ["ok", "fx reads statusLine in ~/.fx/settings.json as status_line and renames it at its next save; status_line wins where both set a value"],
          ["ok", `fx reads notifications in ~/.fx/settings.json for workspace ${cwd} as sound and renames it at its next save`],
        ]);
        const setBoth = await runFx(["config", "set", "fast_mode", "false"], { cwd, env });
        expect([setBoth.code, setBoth.stderr]).toEqual([0, ""]);
        expect(settings()).toEqual({
          status_line: { context: true, session: true },
          sound: { max: true, turn_end: true },
          workspaces: { [cwd]: { sound: { attention_required: true } } },
          fast_mode: false,
        });
        expect(backupTexts()).toContain(both);

        // Removing a value under its current name also removes it from the old
        // group, so it does not come back.
        writeFileSync(settingsPath, JSON.stringify({ statusLine: { context: true, session: true } }) + "\n", { mode: 0o600 });
        const unset = await runFx(["config", "unset", "status_line.context"], { cwd, env });
        expect([unset.code, unset.stderr]).toEqual([0, ""]);
        expect(settings()).toEqual({ status_line: { session: true } });
        expect(await get("status_line.context")).toEqual([0, "false\n", ""]);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a bad value under a renamed settings key is ignored, not the whole file",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-renamed-bad-")));
      try {
        const home = join(root, "home");
        const cwd = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(cwd);
        const settingsPath = join(home, ".fx", "settings.json");
        const env = { ...NO_GATEWAY_AUTH, ...NO_SETTING_ENV, HOME: home, FX_DISABLE_KEYCHAIN: "1" };
        const get = async (key: string) => {
          const result = await runFx(["config", "get", key], { cwd, env });
          return [result.code, result.stdout, result.stderr];
        };
        const configChecks = async () => {
          const doctor = await runFx(["doctor", "config", "--json"], { cwd, env });
          expect(doctor.stdout).not.toContain("malformed_settings");
          return JSON.parse(doctor.stdout)
            .checks.filter((check: { name: string; status: string }) => check.name === "config" && check.status !== "ok")
            .map((check: { status: string; detail: string; fix?: string }) => [check.status, check.detail, check.fix]);
        };

        // The current group sets the child, so the older bad value is never read.
        writeFileSync(settingsPath, JSON.stringify({ status_line: { context: true }, statusLine: { context: 1 } }) + "\n", { mode: 0o600 });
        expect(await get("status_line.context")).toEqual([0, "true\n", ""]);
        expect(await configChecks()).toEqual([]);

        // The older group alone holds a bad value: fx ignores that child, keeps
        // the rest of the file, and doctor says so.
        writeFileSync(settingsPath, JSON.stringify({ statusLine: { context: "yes" }, fast_mode: true }) + "\n", { mode: 0o600 });
        expect(await get("fast_mode")).toEqual([0, "true\n", ""]);
        expect(await get("status_line.context")).toEqual([0, "false\n", ""]);
        expect(await configChecks()).toEqual([
          [
            "warn",
            "statusLine.context in ~/.fx/settings.json is text, not true or false; fx ignores it and drops it at its next save",
            "set status_line.context to true or false in ~/.fx/settings.json",
          ],
        ]);

        // The next save drops the bad child, so the renamed file still loads.
        const set = await runFx(["config", "set", "theme", "dark"], { cwd, env });
        expect([set.code, set.stderr]).toEqual([0, ""]);
        expect(JSON.parse(readFileSync(settingsPath, "utf8"))).toEqual({ fast_mode: true, theme: "dark" });
        expect(await get("fast_mode")).toEqual([0, "true\n", ""]);
        expect(await configChecks()).toEqual([]);

        // A bad value under the current name still makes fx refuse the file.
        writeFileSync(settingsPath, JSON.stringify({ status_line: { context: "yes" }, fast_mode: true }) + "\n", { mode: 0o600 });
        const refused = await runFx(["config", "get", "fast_mode"], { cwd, env });
        expect([refused.code, refused.stdout]).toEqual([0, "false\n"]);
        expect(refused.stderr).toContain("~/.fx/settings.json is ignored: fx can't read it as settings");
        expect(refused.stderr).not.toContain("malformed_settings");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a mistyped settings key suggests the current name, never a renamed one",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-renamed-typo-")));
      try {
        const home = join(root, "home");
        const cwd = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(cwd);
        const settingsPath = join(home, ".fx", "settings.json");
        const env = { ...NO_GATEWAY_AUTH, ...NO_SETTING_ENV, HOME: home, FX_DISABLE_KEYCHAIN: "1" };

        for (const [typo, current] of [
          ["statusLin", "status_line"],
          ["notifictions", "sound"],
          ["statusLin.context", "status_line"],
        ]) {
          const typed = await runFx(["config", "get", typo], { cwd, env });
          expect(typed.code).toBe(2);
          expect(typed.stderr).toStartWith(`fx config: unknown setting ${typo.split(".")[0]} (did you mean ${current}?)\n`);
        }

        // The same suggestion for a key found in the file.
        writeFileSync(settingsPath, JSON.stringify({ statusLin: { context: true } }) + "\n", { mode: 0o600 });
        const list = await runFx(["config", "list", "--json"], { cwd, env });
        expect(list.code).toBe(0);
        expect(JSON.parse(list.stdout).unknown).toEqual([{ key: "statusLin", file: "~/.fx/settings.json", workspace: null, suggestion: "status_line" }]);
        const doctor = await runFx(["doctor", "config", "--json"], { cwd, env });
        const details = JSON.parse(doctor.stdout).checks.map((check: { detail: string }) => check.detail);
        expect(details).toContain("unknown setting statusLin in ~/.fx/settings.json (did you mean status_line?)");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx config unset clears a bad value saved under a renamed settings key",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-renamed-unset-")));
      try {
        const home = join(root, "home");
        const cwd = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(cwd);
        const settingsPath = join(home, ".fx", "settings.json");
        const env = { ...NO_GATEWAY_AUTH, ...NO_SETTING_ENV, HOME: home, FX_DISABLE_KEYCHAIN: "1" };
        const warnings = async () => {
          const doctor = await runFx(["doctor", "config", "--json"], { cwd, env });
          return JSON.parse(doctor.stdout)
            .checks.filter((check: { name: string; status: string }) => check.name === "config" && check.status === "warn")
            .map((check: { detail: string }) => check.detail)
            .filter((detail: string) => detail.includes("not true or false"));
        };

        for (const [saved, key] of [
          [{ statusLine: { context: "yes" } }, "status_line.context"],
          [{ workspaces: { [cwd]: { statusLine: { context: "yes" } } }, theme: "dark" }, "status_line.context"],
          [{ workspaces: { [cwd]: { notifications: { max: 1 } } } }, "sound.max"],
        ] as const) {
          writeFileSync(settingsPath, JSON.stringify(saved) + "\n", { mode: 0o600 });
          expect((await warnings()).length).toBe(1);
          const unset = await runFx(["config", "unset", key], { cwd, env });
          expect([unset.code, unset.stdout, unset.stderr]).toEqual([0, `${key} removed from ~/.fx/settings.json.\n`, ""]);
          const after = JSON.parse(readFileSync(settingsPath, "utf8"));
          expect(JSON.stringify(after)).not.toMatch(/statusLine|notifications|status_line|"sound"/);
          expect(await warnings()).toEqual([]);
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx config set sound removes the workspace copies, so the value takes effect",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-config-sound-")));
      try {
        const home = join(root, "home");
        const cwd = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(cwd);
        const settingsPath = join(home, ".fx", "settings.json");
        const env = { ...NO_GATEWAY_AUTH, ...NO_SETTING_ENV, HOME: home, FX_DISABLE_KEYCHAIN: "1" };

        for (const group of ["notifications", "sound"]) {
          const saved = { workspaces: { [cwd]: { [group]: { max: true, turn_end: true }, fast_mode: true } } };
          writeFileSync(settingsPath, JSON.stringify(saved) + "\n", { mode: 0o600 });
          const set = await runFx(["config", "set", "sound.max", "false"], { cwd, env });
          expect([set.code, set.stdout, set.stderr]).toEqual([0, "sound.max set to false in ~/.fx/settings.json.\n", ""]);
          const get = await runFx(["config", "get", "sound.max"], { cwd, env });
          expect([get.code, get.stdout]).toEqual([0, "false\n"]);
          // Only the key fx config wrote leaves the workspace entry.
          expect(JSON.parse(readFileSync(settingsPath, "utf8"))).toEqual({
            workspaces: { [cwd]: { sound: { turn_end: true }, fast_mode: true } },
            sound: { max: false },
          });
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx config set and unset change plain preferences and refuse the rest",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-config-set-")));
      try {
        const home = join(root, "home");
        const cwd = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(cwd);
        const settingsPath = join(home, ".fx", "settings.json");
        writeFileSync(settingsPath, JSON.stringify({ status_line: { session: true } }) + "\n", { mode: 0o600 });
        const env = { ...NO_GATEWAY_AUTH, ...NO_SETTING_ENV, HOME: home, FX_DISABLE_KEYCHAIN: "1" };
        const settings = () => JSON.parse(readFileSync(settingsPath, "utf8"));

        const set = await runFx(["config", "set", "fast_mode", "on"], { cwd, env });
        expect([set.code, set.stdout, set.stderr]).toEqual([0, "fast_mode set to true in ~/.fx/settings.json.\n", ""]);
        const again = await runFx(["config", "set", "fast_mode", "true"], { cwd, env });
        expect([again.code, again.stdout]).toEqual([0, "fast_mode is already true.\n"]);
        const steps = await runFx(["config", "set", "max_agent_steps", "40", "--json"], { cwd, env });
        expect(steps.code).toBe(0);
        expect(JSON.parse(steps.stdout)).toEqual({
          kind: "config",
          action: "set",
          key: "max_agent_steps",
          value: 40,
          changed: true,
          file: "~/.fx/settings.json",
        });
        const unset = await runFx(["config", "unset", "status_line.session"], { cwd, env });
        expect([unset.code, unset.stdout]).toEqual([0, "status_line.session removed from ~/.fx/settings.json.\n"]);
        expect(settings()).toEqual({ fast_mode: true, max_agent_steps: 40 });
        const get = await runFx(["config", "get", "max_agent_steps"], { cwd, env });
        expect([get.code, get.stdout]).toEqual([0, "40\n"]);

        const before = readFileSync(settingsPath, "utf8");
        const refusals: Array<[string[], string]> = [
          [
            ["config", "set", "permission_mode", "full-access"],
            "fx config: can't change permission_mode with fx config; use /permissions in a session, or --permission-mode for one run\n",
          ],
          [["config", "set", "fast_mode", "maybe"], "fx config: invalid value for fast_mode: maybe (use true or false)\n"],
          [["config", "set", "models.codex", "gpt-5.5"], "fx config: can't change models.codex with fx config; use /model in a session\n"],
          [
            ["config", "set", "experimental", "true"],
            buildChannel === "dev"
              ? "fx config: can't change experimental with fx config; set experimental.hooks, experimental.intercom, experimental.monitor, experimental.respond_style_short, or experimental.sandbox_execution\n"
              : "fx config: unknown setting experimental\nusage: fx config [list|get <key>|set <key> <value>|unset <key>|schema [--project]] [--global|--workspace] [--show-origin] [--json]\n",
          ],
          [
            ["config", "set", "sound", "true"],
            "fx config: can't change sound with fx config; set sound.attention_required, sound.max, or sound.turn_end\n",
          ],
          [
            ["config", "set", "status_line", "true"],
            "fx config: can't change status_line with fx config; set status_line.context, status_line.session, or status_line.workspace\n",
          ],
          [["config", "set", "prompt_history", "true"], "fx config: can't change prompt_history with fx config; set prompt_history.enabled\n"],
        ];
        for (const [args, stderr] of refusals) {
          const result = await runFx(args, { cwd, env });
          expect([result.code, result.stdout, result.stderr]).toEqual([2, "", stderr]);
        }
        const workspace = await runFx(["config", "set", "--workspace", "fast_mode", "off"], { cwd, env });
        expect(workspace.code).toBe(2);
        expect(workspace.stderr).toStartWith(
          "fx config: preferences apply to every workspace, so set and unset don't take --workspace\nusage: fx config",
        );
        expect(readFileSync(settingsPath, "utf8")).toBe(before);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx config set theme takes off, fx, and the themes /theme lists, and says why it refuses the rest",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-config-theme-")));
      try {
        const home = join(root, "home");
        const cwd = join(root, "workspace");
        const themesDir = join(home, ".fx", "themes");
        mkdirSync(themesDir, { recursive: true });
        mkdirSync(cwd);
        writeFileSync(join(themesDir, "mine.json"), JSON.stringify({ type: "dark", colors: { hint: "#E0A040" } }));
        writeFileSync(join(themesDir, "half.json"), '{ "type": "dark", "colors": ');
        const settingsPath = join(home, ".fx", "settings.json");
        const env = { ...NO_GATEWAY_AUTH, ...NO_SETTING_ENV, HOME: home, FX_DISABLE_KEYCHAIN: "1" };
        const savedTheme = () => JSON.parse(readFileSync(settingsPath, "utf8")).theme;

        for (const [value, saved] of [["OFF", "off"], ["fx", "fx"], ["mine", "mine"], ["geist", "geist"]]) {
          const result = await runFx(["config", "set", "theme", value], { cwd, env });
          expect([result.code, result.stdout, result.stderr]).toEqual([0, `theme set to ${saved} in ~/.fx/settings.json.\n`, ""]);
          expect(savedTheme()).toBe(saved);
        }

        const refusals: [string, string][] = [
          ["nope", "fx config: invalid value for theme: nope (use off, fx, light, dark, geist, breadbin, dotmatrix, beige, or mine)\n"],
          ["half", "fx config: invalid value for theme: half (~/.fx/themes/half.json is not valid JSON; fx theme check half says where, or use another theme)\n"],
        ];
        for (const [value, stderr] of refusals) {
          const result = await runFx(["config", "set", "theme", value], { cwd, env });
          expect([result.code, result.stdout, result.stderr]).toEqual([2, "", stderr]);
          expect(savedTheme()).toBe("geist");
        }

        const doctor = await runFx(["doctor", "themes"], { cwd, env });
        expect(doctor.stdout).toContain("~/.fx/themes/half.json is not valid JSON, so /theme can't use it");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test("shortcut edits use key identity and preserve unrelated bindings", async () => {
    const home = mkdtempSync(join(tmpdir(), "fx-shortcut-identity-"));
    try {
      const profile = join(home, ".fx");
      mkdirSync(profile);
      const file = join(profile, "settings.json");
      writeFileSync(file, JSON.stringify({ theme: "light", shortcuts: { "Alt+Ctrl+K": "/model", F8: "/model" } }));
      const config = (...args: string[]) => runFx(["config", ...args], {
        cwd: home, env: { ...NO_GATEWAY_AUTH, ...NO_SETTING_ENV, HOME: home, FX_HOME: profile },
      });
      const original = readFileSync(file, "utf8");
      const restricted = await config("set", "shortcuts.f9", "/permissions ask");
      expect(restricted.code).toBe(2);
      expect(restricted.stderr).toContain("not available from shortcuts");
      expect(readFileSync(file, "utf8")).toBe(original);
      const reserved = await config("set", "shortcuts.ctrl+c", "/fast");
      expect(reserved.code).toBe(2);
      expect(reserved.stderr).toContain("ctrl+c is reserved for fx: interrupts a running turn and exits");
      expect(reserved.stderr).not.toContain("use a key chord");
      expect(readFileSync(file, "utf8")).toBe(original);
      const key = "shortcuts.ctrl+alt+k";
      expect((await config("get", key)).code).toBe(0);
      const alias = await config("get", "shortcuts.CTRL+ALT+k");
      expect([alias.code, alias.stdout.trim()]).toEqual([0, "/model"]);
      const before = readFileSync(file, "utf8");
      const occupied = await config("set", key, "/fast");
      expect(occupied.code).toBe(1);
      expect(occupied.stderr).toContain("already has a shortcut");
      expect(readFileSync(file, "utf8")).toBe(before);
      expect((await config("unset", key)).code).toBe(0);
      expect((await config("get", key)).code).toBe(1);
      expect((await config("set", key, "/fast")).code).toBe(0);
      expect(JSON.parse(readFileSync(file, "utf8"))).toEqual({
        theme: "light", shortcuts: { F8: "/model", "ctrl+alt+k": "/fast" },
      });
      const preset = JSON.stringify({ provider: "gateway", model: "openai/gpt-5", effort: "high", fast_mode: true });
      expect((await config("set", "shortcuts.ctrl+1", preset)).code).toBe(0);
      expect((await config("get", "shortcuts.ctrl+1.model")).stdout.trim()).toBe("openai/gpt-5");
      expect((await config("unset", "shortcuts.ctrl+1")).code).toBe(0);
      expect((await config("unset", key)).code).toBe(0);
      expect((await config("unset", "shortcuts.F8")).code).toBe(0);
      expect(JSON.parse(readFileSync(file, "utf8"))).toEqual({ theme: "light" });
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("a hand-written refused shortcut is named at load and keeps the rest of the profile", async () => {
    const home = mkdtempSync(join(tmpdir(), "fx-shortcut-refused-load-"));
    try {
      const profile = join(home, ".fx");
      mkdirSync(profile);
      const file = join(profile, "settings.json");
      writeFileSync(file, JSON.stringify({ theme: "light", shortcuts: { "ctrl+u": "/permissions ask", "alt+m": "/model" } }));
      const config = (...args: string[]) => runFx(["config", ...args], {
        cwd: home, env: { ...NO_GATEWAY_AUTH, ...NO_SETTING_ENV, HOME: home, FX_HOME: profile },
      });
      const theme = await config("get", "theme");
      expect([theme.code, theme.stdout.trim()]).toEqual([0, "light"]);
      // FX_HOME moves the profile, so the line names the file by it.
      expect(theme.stderr).toContain("fx: $FX_HOME/settings.json: the shortcuts map is ignored, and other settings still load; shortcuts.ctrl+u: /permissions ask is not available from shortcuts; bind each key");
      expect((await config("get", "shortcuts.alt+m")).code).toBe(1);
      expect((await config("unset", "shortcuts.ctrl+u")).code).toBe(0);
      expect(JSON.parse(readFileSync(file, "utf8"))).toEqual({ theme: "light", shortcuts: { "alt+m": "/model" } });
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test(
    "tool placement moves built-in tools through fx config and --tool-placement",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-tool-placement-")));
      try {
        const home = join(root, "home");
        const cwd = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(cwd);
        const settingsPath = join(home, ".fx", "settings.json");
        writeFileSync(settingsPath, "{}\n", { mode: 0o600 });
        const env = { ...NO_GATEWAY_AUTH, ...NO_SETTING_ENV, HOME: home, FX_DISABLE_KEYCHAIN: "1" };
        const settings = () => JSON.parse(readFileSync(settingsPath, "utf8"));

        const help = await runFx(["--help"], { cwd, env });
        expect(help.stdout).toContain("--tool-placement <spec>");
        expect(help.stdout).toContain("Offer a built-in tool always or on");
        expect(help.stdout).not.toContain("toolbox");

        const defaults = await runFx(["config", "get", "tool_placement.install_skill"], { cwd, env });
        expect([defaults.code, defaults.stdout, defaults.stderr]).toEqual([0, "on_demand\n", ""]);
        const monitorDefault = await runFx(["config", "get", "tool_placement.monitor"], { cwd, env });
        expect([monitorDefault.code, monitorDefault.stdout]).toEqual(buildChannel === "dev" ? [0, "on_demand\n"] : [1, ""]);
        const shellDefault = await runFx(["config", "get", "tool_placement.shell"], { cwd, env });
        expect([shellDefault.code, shellDefault.stdout]).toEqual([0, "always\n"]);
        const set = await runFx(["config", "set", "tool_placement.web_search", "On_Demand"], { cwd, env });
        expect([set.code, set.stdout, set.stderr]).toEqual([0, "tool_placement.web_search set to on_demand in ~/.fx/settings.json.\n", ""]);
        const always = await runFx(["config", "set", "tool_placement.install_skill", "always", "--json"], { cwd, env });
        expect([always.code, always.stderr]).toEqual([0, ""]);
        expect(JSON.parse(always.stdout)).toMatchObject({ key: "tool_placement.install_skill", value: "always", changed: true });
        expect(settings()).toEqual({ tool_placement: { web_search: "on_demand", install_skill: "always" } });
        const origin = await runFx(["config", "get", "tool_placement.web_search", "--show-origin"], { cwd, env });
        expect(origin.stdout).toBe("file:~/.fx/settings.json\ton_demand\n");
        const unset = await runFx(["config", "unset", "tool_placement.web_search"], { cwd, env });
        expect([unset.code, unset.stdout]).toEqual([0, "tool_placement.web_search removed from ~/.fx/settings.json.\n"]);
        expect(settings()).toEqual({ tool_placement: { install_skill: "always" } });

        // vision stays where fx puts it, and a placement is always or on_demand.
        const fixed = await runFx(["config", "set", "tool_placement.vision", "on_demand"], { cwd, env });
        expect(fixed.code).toBe(2);
        expect(fixed.stderr).toContain("set tool_placement.<tool> to always or on_demand, for one of glob_files,");
        const value = await runFx(["config", "set", "tool_placement.shell", "hidden"], { cwd, env });
        expect([value.code, value.stderr]).toEqual([2, "fx config: invalid value for tool_placement.shell: hidden (use always or on_demand)\n"]);
        expect(settings()).toEqual({ tool_placement: { install_skill: "always" } });

        const flag = await runFx(["--tool-placement", "web_search=on_demand", "--tool-placement=shell=always", "help"], { cwd, env });
        expect([flag.code, flag.stderr]).toEqual([0, ""]);
        const badTool = await runFx(["--tool-placement", "vision=on_demand", "help"], { cwd, env });
        expect(badTool.code).toBe(2);
        expect(badTool.stderr).toStartWith("fx: --tool-placement names a built-in tool that can move: glob_files,");
        const badSpec = await runFx(["--tool-placement", "shell", "help"], { cwd, env });
        expect(badSpec.stderr).toStartWith("fx: --tool-placement takes <tool>=always or <tool>=on_demand\n");
        const badValue = await runFx(["--tool-placement", "shell=hidden", "help"], { cwd, env });
        expect([badValue.code, badValue.stderr.split("\n")[0]]).toEqual([2, "fx: --tool-placement takes always or on_demand after the tool's name"]);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "older tool placement words keep working: the command line warns once, and a settings file keeps them with one note",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-tool-placement-older-")));
      try {
        const home = join(root, "home");
        const cwd = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(cwd);
        const settingsPath = join(home, ".fx", "settings.json");
        writeFileSync(settingsPath, "{}\n", { mode: 0o600 });
        const env = { ...NO_GATEWAY_AUTH, ...NO_SETTING_ENV, HOME: home, FX_DISABLE_KEYCHAIN: "1" };
        const settings = () => JSON.parse(readFileSync(settingsPath, "utf8"));

        // fx config set saves an older word as written, so an older fx, which
        // refuses the new words and with them the whole file, still reads it.
        // It warns with the new word, and leaves the other entries alone.
        writeFileSync(settingsPath, JSON.stringify({ theme: "light", tool_placement: { monitor: "always" } }), { mode: 0o600 });
        const set = await runFx(["config", "set", "tool_placement.web_search", "Toolbox"], { cwd, env });
        expect([set.code, set.stdout, set.stderr]).toEqual([
          0,
          "tool_placement.web_search set to toolbox in ~/.fx/settings.json.\n",
          "fx config: toolbox is now on_demand; fx 0.0.24 stops taking the older word\n",
        ]);
        expect(settings()).toEqual({ theme: "light", tool_placement: { monitor: "always", web_search: "toolbox" } });
        const json = await runFx(["config", "set", "tool_placement.shell", "direct", "--json"], { cwd, env });
        expect(JSON.parse(json.stdout)).toMatchObject({ key: "tool_placement.shell", value: "direct", changed: true });
        expect(json.stderr).toBe("fx config: direct is now always; fx 0.0.24 stops taking the older word\n");
        expect(settings()).toEqual({ theme: "light", tool_placement: { monitor: "always", web_search: "toolbox", shell: "direct" } });
        // A new word is saved as the new word, with no warning.
        const current = await runFx(["config", "set", "tool_placement.web_search", "on_demand"], { cwd, env });
        expect([current.code, current.stdout, current.stderr]).toEqual([0, "tool_placement.web_search set to on_demand in ~/.fx/settings.json.\n", ""]);
        expect(settings()).toEqual({ theme: "light", tool_placement: { monitor: "always", web_search: "on_demand", shell: "direct" } });
        const shown = await runFx(["config", "get", "tool_placement.shell"], { cwd, env });
        expect(shown.stdout).toBe("always\n");

        // --tool-placement takes them with one warning for the whole run.
        const flags = await runFx(["--tool-placement", "shell=direct", "--tool-placement", "web_fetch=toolbox", "--tool-placement", "glob_files=TOOLBOX", "help"], { cwd, env });
        expect([flags.code, flags.stderr]).toEqual([
          0,
          "fx: --tool-placement: toolbox is now on_demand, and direct is now always; fx 0.0.24 stops taking the older words\n",
        ]);

        // A settings file keeps its older words: each reads as the new word,
        // with one note a run, and fx never rewrites them on its own.
        const older = { theme: "light", tool_placement: { web_search: "toolbox", shell: "direct" } };
        writeFileSync(settingsPath, JSON.stringify(older), { mode: 0o600 });
        const note =
          "fx: note: In ~/.fx/settings.json, tool_placement uses older words: web_search is toolbox, now called on_demand; " +
          "shell is direct, now called always. They work the same, and keep working\n";
        const get = await runFx(["config", "get", "tool_placement.web_search"], { cwd, env });
        expect([get.code, get.stdout, get.stderr]).toEqual([0, "on_demand\n", note]);
        const getJson = await runFx(["config", "get", "tool_placement.shell", "--json"], { cwd, env });
        expect(JSON.parse(getJson.stdout).entries).toEqual([
          { key: "tool_placement.shell", value: "always", origin: "global", file: "~/.fx/settings.json" },
        ]);
        const list = await runFx(["config", "list"], { cwd, env });
        expect(list.stdout).toContain("tool_placement.web_search=toolbox\n");
        expect(list.stdout).toContain("tool_placement.shell=direct\n");
        // list shows the files as written, so it has nothing to note.
        expect(list.stderr).toBe("");
        expect(settings()).toEqual(older);

        // A set changes only its own entry, so an older fx still reads the rest.
        const monitor = await runFx(["config", "set", "tool_placement.monitor", "always"], { cwd, env });
        expect(monitor.code).toBe(buildChannel === "dev" ? 0 : 2);
        expect(settings()).toEqual(buildChannel === "dev" ? { ...older, tool_placement: { ...older.tool_placement, monitor: "always" } } : older);

        const doctor = await runFx(["doctor", "config"], { cwd, env });
        expect(doctor.code).toBe(0);
        expect(doctor.stdout).toContain("tool_placement uses older words: web_search is toolbox, now called on_demand");
        expect(doctor.stdout).toContain("fix: change toolbox to on_demand and direct to always in ~/.fx/settings.json");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "config get names as an origin only a layer the loader merged for the key: the top level and the workspace entry apart",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-config-origin-applied-")));
      try {
        const home = join(root, "home");
        const cwd = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(cwd);
        const settingsPath = join(home, ".fx", "settings.json");
        const env = { ...NO_GATEWAY_AUTH, ...NO_SETTING_ENV, HOME: home, FX_DISABLE_KEYCHAIN: "1" };
        const file = "~/.fx/settings.json";
        type Origin = "default" | "global" | "workspace";
        const rows: Array<{ settings: object; key: string; value: string | number; origin: Origin }> = [
          // A top level refused for its permission_mode gives nothing, in every spelling...
          { settings: { effort: null, permission_mode: "bogus" }, key: "effort", value: "auto", origin: "default" },
          { settings: { first_call_tool_choice: " Auto ", permission_mode: "bogus" }, key: "first_call_tool_choice", value: "auto", origin: "default" },
          { settings: { update_channel: "STABLE", permission_mode: "bogus" }, key: "update_channel", value: "stable", origin: "default" },
          // ...but its provider, which the loader salvages, and its own workspace entry, which the loader merges.
          { settings: { provider: "GATEWAY", permission_mode: "bogus" }, key: "provider", value: "gateway", origin: "global" },
          { settings: { provider: "gateway", permission_mode: "bogus" }, key: "provider", value: "gateway", origin: "global" },
          { settings: { permission_mode: "bogus", workspaces: { [cwd]: { effort: "high" } } }, key: "effort", value: "high", origin: "workspace" },
          { settings: { permission_mode: "bogus", workspaces: { [cwd]: { max_agent_steps: 7 } } }, key: "max_agent_steps", value: 7, origin: "workspace" },
          // A refused workspace entry gives only its salvaged provider; the merged top level keeps its values.
          { settings: { workspaces: { [cwd]: { provider: "GATEWAY", permission_mode: "bogus" } } }, key: "provider", value: "gateway", origin: "workspace" },
          { settings: { max_agent_steps: 7, workspaces: { [cwd]: { max_agent_steps: 9, permission_mode: "bogus" } } }, key: "max_agent_steps", value: 7, origin: "global" },
          // A workspace entry never sets update_channel.
          { settings: { workspaces: { [cwd]: { update_channel: "STABLE" } } }, key: "update_channel", value: "stable", origin: "default" },
          { settings: { workspaces: { [cwd]: { update_channel: "stable" } } }, key: "update_channel", value: "stable", origin: "default" },
          { settings: { workspaces: { [cwd]: { provider: "GATEWAY" } } }, key: "provider", value: "gateway", origin: "workspace" },
        ];
        for (const row of rows) {
          writeFileSync(settingsPath, JSON.stringify(row.settings), { mode: 0o600 });
          const get = await runFx(["config", "get", row.key, "--json"], { cwd, env });
          expect([JSON.stringify(row.settings), get.code]).toEqual([JSON.stringify(row.settings), 0]);
          const where = row.origin === "default" ? {} : row.origin === "global" ? { file } : { file, workspace: cwd };
          expect([JSON.stringify(row.settings), JSON.parse(get.stdout).entries]).toEqual([
            JSON.stringify(row.settings),
            [{ key: row.key, value: row.value, origin: row.origin, ...where }],
          ]);
          const text = await runFx(["config", "get", "--show-origin", row.key], { cwd, env });
          const label = row.origin === "default" ? "default" : row.origin === "global" ? `file:${file}` : `workspace:${cwd}`;
          expect([JSON.stringify(row.settings), text.stdout]).toEqual([JSON.stringify(row.settings), `${label}\t${row.value}\n`]);
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "config get names the settings file as the origin of a value fx reads in another case, with spaces, or as null",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-config-origin-read-")));
      try {
        const home = join(root, "home");
        const cwd = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(cwd);
        const settingsPath = join(home, ".fx", "settings.json");
        const written = {
          provider: "GATEWAY",
          first_call_tool_choice: " None ",
          update_channel: "DEV",
          review_model: " openai/gpt-5 ",
          effort: null,
        };
        writeFileSync(settingsPath, JSON.stringify(written), { mode: 0o600 });
        const env = { ...NO_GATEWAY_AUTH, ...NO_SETTING_ENV, HOME: home, FX_DISABLE_KEYCHAIN: "1" };
        for (const [key, value] of [
          ["provider", "gateway"],
          ["first_call_tool_choice", "none"],
          ["update_channel", "dev"],
          ["review_model", "openai/gpt-5"],
          ["effort", "auto"],
        ]) {
          const get = await runFx(["config", "get", key, "--json"], { cwd, env });
          expect([key, get.code, get.stderr]).toEqual([key, 0, ""]);
          expect(JSON.parse(get.stdout).entries).toEqual([{ key, value, origin: "global", file: "~/.fx/settings.json" }]);
          const text = await runFx(["config", "get", "--show-origin", key], { cwd, env });
          expect(text.stdout).toBe(`file:~/.fx/settings.json\t${value}\n`);
        }
        expect(JSON.parse(readFileSync(settingsPath, "utf8"))).toEqual(written);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "status and doctor share the missing auth snapshot",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-status-noauth-"));
      try {
        const env = {
          ...NO_GATEWAY_AUTH,
          HOME: realpathSync(root),
          FX_DISABLE_KEYCHAIN: "1",
        };
        const status = await runFx(["status", "--json"], { env });
        const doctor = await runFx(["doctor", "auth", "--json"], { env });

        expect(status.code).toBe(0);
        expect(doctor.code).toBe(1);
        const statusJson = JSON.parse(status.stdout.trim());
        const doctorJson = JSON.parse(doctor.stdout.trim());
        expect(statusJson).toMatchObject({
          auth: "missing",
          auth_refreshable: false,
          auth_help: MISSING_AUTH_MESSAGE,
        });
        expect(statusJson).not.toHaveProperty("sandbox");
        expect(doctorJson).toMatchObject({
          auth: "missing",
          auth_refreshable: false,
        });
        expect(doctorJson.checks).toContainEqual({
          name: "auth",
          area: "auth",
          status: "fail",
          detail: MISSING_AUTH_MESSAGE,
          fix: "fx login",
        });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  for (const scenario of [
    { name: "automatic Gateway", provider: "gateway", source: undefined, help: MISSING_AUTH_MESSAGE },
    { name: "Gateway with a stale Codex preference", provider: "gateway", source: "chatgpt_subscription", help: MISSING_AUTH_MESSAGE },
    { name: "Gateway with a stale Grok preference", provider: "gateway", source: "grok_subscription", help: MISSING_AUTH_MESSAGE },
    { name: "an exact Gateway login", provider: "gateway", source: "fx_login", help: "fx login is selected but unavailable. Run fx login to reconnect; no other credential was selected." },
    { name: "an exact OIDC token", provider: "gateway", source: "vercel_oidc_token", help: "VERCEL_OIDC_TOKEN is selected but unavailable. Set VERCEL_OIDC_TOKEN before starting fx; no other credential was selected." },
    { name: "an exact environment key", provider: "gateway", source: "ai_gateway_api_key", help: "AI_GATEWAY_API_KEY is selected but unavailable. Set AI_GATEWAY_API_KEY before starting fx; no other credential was selected." },
    { name: "an exact stored key", provider: "gateway", source: "stored_key", help: "A stored API key is selected but unavailable. Start fx and open /provider to choose an available credential; no other credential was selected." },
    { name: "Codex", provider: "codex", source: undefined, help: "fx needs a Codex subscription login for this model. Run fx login codex.", fix: "fx login codex" },
    { name: "Grok", provider: "grok", source: undefined, help: "fx needs a Grok subscription login for this model. Run fx login grok.", fix: "fx login grok" },
  ] as Array<{ name: string; provider: string; source: string | undefined; help: string; fix?: string }>) {
    test(
      `status and doctor respect ${scenario.name} when credentials are missing`,
      async () => {
        const root = mkdtempSync(join(tmpdir(), "fx-e2e-provider-diagnostics-"));
        try {
          const home = join(root, "home");
          const workspace = join(root, "workspace");
          mkdirSync(join(home, ".fx"), { recursive: true });
          mkdirSync(workspace);
          const settingsPath = join(home, ".fx", "settings.json");
          const settings = JSON.stringify({
            provider: scenario.provider,
            models: { [scenario.provider]: "test-model" },
            credential_source: scenario.source,
          });
          writeFileSync(settingsPath, settings);
          const options = {
            cwd: realpathSync(workspace),
            env: { ...NO_GATEWAY_AUTH, HOME: realpathSync(home), FX_DISABLE_KEYCHAIN: "1" },
          };

          for (const command of ["status", "doctor"]) {
            const argv = command === "doctor" ? ["doctor", "auth"] : [command];
            const text = await runFx(argv, options);
            const json = await runFx([...argv, "--json"], options);
            expect(text.code).toBe(command === "doctor" ? 1 : 0);
            expect(json.code).toBe(command === "doctor" ? 1 : 0);
            expect(text.stderr).toBe("");
            expect(json.stderr).toBe("");
            expect(text.stdout).toContain(scenario.help);
            const value = JSON.parse(json.stdout);
            expect(value.auth).toBe("missing");
            expect(value.auth_refreshable).toBe(false);
            if (command === "status") {
              expect(value.auth_help).toBe(scenario.help);
            } else {
              expect(value.checks).toContainEqual({
                name: "auth", area: "auth", status: "fail", detail: scenario.help, fix: scenario.fix ?? "fx login",
              });
            }
          }

          const ask = await runFx(["ask", "--json", "--no-save", "Say hello."], options);
          expect(ask.code).toBe(1);
          expect(JSON.parse(ask.stdout).error).toBe("MissingCredentials");
          expect(ask.stderr).toContain(scenario.help);
          expect(readFileSync(settingsPath, "utf8")).toBe(settings);
        } finally {
          rmSync(root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  test("FX_HOME under a symlinked folder reads its own skills folder", async () => {
    // fx resolves a symlinked folder above FX_HOME, such as macOS's $TMPDIR,
    // and reads the profile's skills folder at its real path.
    const root = makeSkillFixtureRoot();
    try {
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const real = join(root, "real");
      mkdirSync(home);
      mkdirSync(workspace);
      mkdirSync(real);
      symlinkSync(real, join(root, "link"));
      const options = {
        cwd: workspace,
        env: {
          HOME: home,
          FX_HOME: join(root, "link", "profile"),
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
        },
      };
      const skillChecks = async () => {
        const doctor = await runFx(["doctor", "skills", "--json"], options);
        expect(doctor.stderr).toBe("");
        return JSON.parse(doctor.stdout).checks.filter((check: { name: string }) => check.name === "skills");
      };
      const skills = join(real, "profile", "skills");
      const allLoad = [{ name: "skills", area: "skills", status: "ok", detail: "every skill file loads" }];

      // A new profile has no skills folder yet, and that is not a problem.
      expect(await skillChecks()).toEqual(allLoad);

      // A skill in the profile's own folder loads without a warning.
      mkdirSync(join(skills, "linked-home"), { recursive: true });
      writeFileSync(
        join(skills, "linked-home", "SKILL.md"),
        "---\nname: linked-home\ndescription: skill under a linked FX_HOME\n---\n\nBody\n",
      );
      expect(await skillChecks()).toEqual(allLoad);

      // A skills path fx cannot read still warns, and names the resolved path.
      rmSync(skills, { recursive: true });
      writeFileSync(skills, "not a folder\n");
      expect(await skillChecks()).toEqual([
        {
          name: "skills",
          area: "skills",
          status: "warn",
          detail: `${skills} could not be read, so some skills may be missing`,
          fix: "fix access to that folder",
        },
      ]);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("FX_HOME holds settings and sessions in place of ~/.fx", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-home-")));
    const gateway = startFakeGateway([fakeGatewayFinalText("SAVED_UNDER_FX_HOME")]);
    try {
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const fxHome = join(root, "profile");
      mkdirSync(home);
      mkdirSync(workspace);
      const options = {
        cwd: workspace,
        env: {
          HOME: home,
          FX_HOME: fxHome,
          AI_GATEWAY_API_KEY: "fx-home-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        },
      };

      const set = await runFx(["config", "set", "theme", "light"], options);
      expect(set.code).toBe(0);
      expect(set.stdout).toBe("theme set to light in $FX_HOME/settings.json.\n");
      expect(JSON.parse(readFileSync(join(fxHome, "settings.json"), "utf8")).theme).toBe("light");

      const status = await runFx(["status", "--json"], options);
      expect(status.code).toBe(0);
      expect(JSON.parse(status.stdout).fx_home).toBe(fxHome);

      const asked = await runFx(["ask", "--json", "Say something."], options);
      expect(asked.code).toBe(0);
      const sessionId = JSON.parse(asked.stdout).session_id;
      expect(existsSync(join(fxHome, "sessions"))).toBe(true);
      const sessions = await runFx(["sessions", "--json"], options);
      expect(sessions.stdout).toContain(sessionId);

      expect(existsSync(join(home, ".fx"))).toBe(false);

      const relative = await runFx(["status"], { ...options, env: { ...options.env, FX_HOME: "profile" } });
      expect(relative.code).toBe(1);
      expect(relative.stderr).toBe("fx: FX_HOME must be an absolute path\n");

      // A relative HOME counts as unset, so with FX_HOME unset fx has no
      // folder of its own, and status names none.
      const relativeHome = await runFx(["status", "--json"], {
        ...options,
        env: { ...options.env, HOME: "relative/home", FX_HOME: undefined },
      });
      expect(relativeHome.code).toBe(0);
      expect(JSON.parse(relativeHome.stdout).fx_home).toBeUndefined();

      // With FX_HOME set, a relative HOME counts as unset the same way, so
      // FX_HOME still holds fx's files.
      const relativeWithFxHome = { ...options, env: { ...options.env, HOME: "relative/home" } };
      const statusWithFxHome = await runFx(["status", "--json"], relativeWithFxHome);
      expect(statusWithFxHome.code).toBe(0);
      expect(JSON.parse(statusWithFxHome.stdout).fx_home).toBe(fxHome);
      const added = await runFx(["mcp", "add", "probe", "--", "/bin/echo", "hi"], relativeWithFxHome);
      expect(added.code).toBe(0);
      expect(added.stdout).toBe("Added probe to $FX_HOME/mcp.json.\n");
      expect(existsSync(join(workspace, "relative"))).toBe(false);
    } finally {
      gateway.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("FX_HOME rejects root, home, ancestors, and symlinks to them without changing permissions", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-home-guard-")));
    const modeOf = (p: string) => lstatSync(p).mode & 0o777;
    try {
      chmodSync(root, 0o755);
      const home = join(root, "home");
      const sub = join(home, "sub");
      const workspace = join(root, "workspace");
      const traceLog = join(workspace, "trace.log");
      const linkToHome = join(root, "link-to-home");
      const linkToRoot = join(root, "link-to-root");
      const linkToRootFs = join(root, "link-to-root-fs");
      const realOther = join(root, "real-other");
      const linkToOther = join(root, "link-to-other");
      mkdirSync(sub, { recursive: true, mode: 0o755 });
      mkdirSync(workspace, { mode: 0o755 });
      mkdirSync(realOther, { mode: 0o755 });
      chmodSync(home, 0o755);
      chmodSync(sub, 0o755);
      chmodSync(realOther, 0o755);
      symlinkSync(home, linkToHome);
      symlinkSync(root, linkToRoot);
      symlinkSync("/", linkToRootFs);
      symlinkSync(realOther, linkToOther);

      const baseEnv = {
        ...NO_GATEWAY_AUTH,
        ...NO_SETTING_ENV,
        HOME: home,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TRACE_LOG: traceLog,
      };
      const homeErr = "fx: FX_HOME can't be your home folder or a folder above it; fx keeps its folder private\n";
      const rootErr = "fx: FX_HOME can't be the root folder\n";
      const unresolvableErr = "fx: can't find the folder in FX_HOME; check the path\n";
      const homeEntriesBefore = readdirSync(home).sort();

      const loopLink = join(root, "loop");
      symlinkSync("loop", loopLink);

      const rejected: Array<[string, string]> = [
        [`${home}/.`, homeErr],
        [`${home}/sub/..`, homeErr],
        [`${home}/missing/..`, homeErr],
        [`${home}/..`, homeErr],
        [root, homeErr],
        ["/.", rootErr],
        [linkToHome, homeErr],
        [`${linkToHome}/.`, homeErr],
        [`${linkToHome}/missing/..`, homeErr],
        [`${linkToRoot}/home`, homeErr],
        [linkToRoot, homeErr],
        [linkToRootFs, rootErr],
        [loopLink, unresolvableErr],
      ];

      for (const [fxHome, expectedErr] of rejected) {
        for (const args of [
          ["status"],
          ["mcp", "add", "probe", "--", "/bin/echo", "hi"],
          ["config", "set", "theme", "light"],
        ]) {
          const res = await runFx(args, { cwd: workspace, env: { ...baseEnv, FX_HOME: fxHome } });
          expect({ fxHome, args, code: res.code, stderr: res.stderr }).toEqual({
            fxHome,
            args,
            code: 1,
            stderr: expectedErr,
          });
          expect(modeOf(home)).toBe(0o755);
          expect(modeOf(root)).toBe(0o755);
          expect(readdirSync(home).sort()).toEqual(homeEntriesBefore);
          expect(existsSync(join(root, "mcp.json"))).toBe(false);
          expect(existsSync(join(root, "settings.json"))).toBe(false);
          expect(existsSync(traceLog)).toBe(false);
        }
      }

      // Symlinked HOME matches real home and its ancestors too.
      const viaLinkedHome = await runFx(["status"], {
        cwd: workspace,
        env: { ...baseEnv, HOME: linkToHome, FX_HOME: home },
      });
      expect(viaLinkedHome.code).toBe(1);
      expect(viaLinkedHome.stderr).toBe(homeErr);

      // Trailing "/." on a symlinked custom profile normalizes to the symlink, so it is refused.
      const linkedLeaf = await runFx(["config", "set", "theme", "light"], {
        cwd: workspace,
        env: { ...baseEnv, FX_HOME: `${linkToOther}/.` },
      });
      expect(linkedLeaf.code).toBe(1);
      expect(modeOf(realOther)).toBe(0o755);

      // Allowed: sibling prefix, child under symlinked parent, and normalized child with "/.".
      const sibling = join(root, "home-other");
      const viaLink = join(linkToRoot, "home-fx");
      const withDotBase = join(home, "my-fx");
      for (const [fxHome, expectedDisplay] of [
        [sibling, sibling],
        [viaLink, viaLink],
        [`${withDotBase}/.`, withDotBase],
      ] as const) {
        const st = await runFx(["status", "--json"], { cwd: workspace, env: { ...baseEnv, FX_HOME: fxHome } });
        expect(st.code).toBe(0);
        expect(JSON.parse(st.stdout).fx_home).toBe(expectedDisplay);
        const add = await runFx(["mcp", "add", "probe", "--", "/bin/echo", "hi"], {
          cwd: workspace,
          env: { ...baseEnv, FX_HOME: fxHome },
        });
        expect(add.code).toBe(0);
      }

      // Unset HOME with a valid FX_HOME remains allowed.
      const noHomeFx = join(root, "no-home-fx");
      const noHomeSt = await runFx(["status", "--json"], {
        cwd: workspace,
        env: { ...baseEnv, HOME: undefined, FX_HOME: noHomeFx },
      });
      expect(noHomeSt.code).toBe(0);
      expect(JSON.parse(noHomeSt.stdout).fx_home).toBe(noHomeFx);

      if (platform() === "darwin") {
        const dataHome = `/System/Volumes/Data${home}`;
        const dataRoot = `/System/Volumes/Data${root}`;
        const dataLink = join(root, "fl");
        symlinkSync(dataRoot, dataLink);
        for (const [envHome, fxHome] of [
          [home, dataHome],
          [home, `${dataHome}/.`],
          [home, `${dataHome}/missing/..`],
          [home, dataRoot],
          [dataHome, home],
          [home, join(dataLink, "home")],
        ] as const) {
          const res = await runFx(["config", "set", "theme", "light"], {
            cwd: workspace,
            env: { ...baseEnv, HOME: envHome, FX_HOME: fxHome },
          });
          expect({ envHome, fxHome, code: res.code, stderr: res.stderr }).toEqual({
            envHome,
            fxHome,
            code: 1,
            stderr: homeErr,
          });
          expect(modeOf(home)).toBe(0o755);
          expect(modeOf(root)).toBe(0o755);
        }

        const dataOk = `/System/Volumes/Data${join(root, "data-ok")}`;
        const dataOkSt = await runFx(["status", "--json"], {
          cwd: workspace,
          env: { ...baseEnv, FX_HOME: dataOk },
        });
        expect(dataOkSt.code).toBe(0);

        // Exact PATH_MAX (1024 B) path fails closed both directly and through a short symlink.
        let cur = root;
        const targetCurLen = 1022;
        while (cur.length < targetCurLen) {
          const rem = targetCurLen - cur.length;
          const segLen = rem <= 65 ? rem - 1 : rem === 66 ? 63 : 64;
          cur = join(cur, "d".repeat(segLen));
        }
        mkdirSync(cur, { recursive: true, mode: 0o755 });
        const shortDeep = join(root, "s");
        symlinkSync(cur, shortDeep);
        const mk = spawnSync("/bin/mkdir", ["-m", "755", "h"], { cwd: cur, encoding: "utf8" });
        expect(mk.status).toBe(0);
        const deepHomeViaLink = join(shortDeep, "h");
        const deepMode = () => spawnSync("/usr/bin/stat", ["-f", "%Lp", "h"], { cwd: cur, encoding: "utf8" }).stdout.trim();
        try {
          for (const [envHome, fxHome] of [
            [`${cur}/h`, `${cur}/H`],
            [deepHomeViaLink, join(shortDeep, "H")],
          ] as const) {
            const res = await runFx(["config", "set", "theme", "light"], {
              cwd: workspace,
              env: { ...baseEnv, HOME: envHome, FX_HOME: fxHome },
            });
            expect({ envHome, fxHome, code: res.code, stderr: res.stderr }).toEqual({
              envHome,
              fxHome,
              code: 1,
              stderr: unresolvableErr,
            });
            expect(deepMode()).toBe("755");
          }
        } finally {
          spawnSync("/bin/rm", ["-rf", "h"], { cwd: cur });
        }
      }

      expect(modeOf(home)).toBe(0o755);
      expect(modeOf(root)).toBe(0o755);
    } finally {
      chmodSync(root, 0o755);
      if (existsSync(join(root, "home"))) chmodSync(join(root, "home"), 0o755);
      rmSync(root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("FX_HOME and ~/.fx preserve 0.0.21 saved profiles with 0755 folder mode", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-home-compat-")));
    try {
      for (const kind of ["default", "custom"] as const) {
        const caseRoot = join(root, kind);
        const home = join(caseRoot, "home");
        const workspace = join(caseRoot, "workspace");
        const profileDir = kind === "default" ? join(home, ".fx") : join(caseRoot, "custom-021");
        mkdirSync(home, { recursive: true, mode: 0o755 });
        mkdirSync(workspace, { recursive: true, mode: 0o755 });
        mkdirSync(profileDir, { recursive: true, mode: 0o755 });
        chmodSync(profileDir, 0o755);

        const authBytes =
          JSON.stringify({
            version: 1,
            issuer: "https://vercel.com",
            client_id: "test-client",
            access_token: SEEDED_GATEWAY_TOKEN,
            refresh_token: "seeded-refresh-token",
            expires_at_ms: Date.now() + 60 * 60 * 1000,
            scope: "openid",
            token_type: "Bearer",
          }) + "\n";
        const apiKeyBytes = "fx-compat-api-key\n";
        const geminiKeyBytes = "fx-compat-gemini-key\n";
        const settingsBytes = JSON.stringify({ theme: "dark" }) + "\n";
        writeFileSync(join(profileDir, "auth.json"), authBytes, { mode: 0o600 });
        writeFileSync(join(profileDir, "api-key"), apiKeyBytes, { mode: 0o600 });
        writeFileSync(join(profileDir, "gemini-api-key"), geminiKeyBytes, { mode: 0o600 });
        writeFileSync(join(profileDir, "settings.json"), settingsBytes, { mode: 0o600 });
        for (const name of ["auth.json", "api-key", "gemini-api-key", "settings.json"]) {
          chmodSync(join(profileDir, name), 0o600);
        }

        const env = {
          ...NO_GATEWAY_AUTH,
          ...NO_SETTING_ENV,
          HOME: home,
          FX_HOME: kind === "custom" ? profileDir : undefined,
          FX_DISABLE_KEYCHAIN: "1",
        };
        const st = await runFx(["status", "--json"], { cwd: workspace, env });
        expect(st.code).toBe(0);
        expect(JSON.parse(st.stdout).fx_home).toBe(profileDir);

        const add = await runFx(["mcp", "add", "probe", "--", "/bin/echo", "hi"], { cwd: workspace, env });
        expect(add.code).toBe(0);
        expect(lstatSync(profileDir).mode & 0o777).toBe(0o700);
        expect(readFileSync(join(profileDir, "auth.json"), "utf8")).toBe(authBytes);
        expect(readFileSync(join(profileDir, "api-key"), "utf8")).toBe(apiKeyBytes);
        expect(readFileSync(join(profileDir, "gemini-api-key"), "utf8")).toBe(geminiKeyBytes);
        expect(readFileSync(join(profileDir, "settings.json"), "utf8")).toBe(settingsBytes);
      }
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("FX_HOME fixed-seed fuzz never changes home or ancestor permissions", async () => {
    const outer = realpathSync(mkdtempSync(join(tmpdir(), "fx-home-fuzz-")));
    const root = join(outer, "a", "b", "r");
    const seed = 0x2026_1230;
    let state = seed >>> 0;
    const next = () => {
      state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
      return state;
    };
    const steps: string[] = [];
    try {
      const home = join(root, "home");
      const workspace = join(outer, "workspace");
      mkdirSync(join(home, "sub"), { recursive: true, mode: 0o755 });
      mkdirSync(workspace, { mode: 0o755 });
      chmodSync(outer, 0o755);
      chmodSync(root, 0o755);
      chmodSync(home, 0o755);
      symlinkSync(home, join(root, "lh"));
      symlinkSync(root, join(root, "lr"));

      const bases = [home, root, join(root, "lh"), join(root, "lr"), join(root, "home-sib")];
      const parts = [".", "..", "sub", "missing", "home", "fx", "home-sib", ""];
      for (let i = 0; i < 24; i++) {
        let candidate = bases[next() % bases.length];
        const depth = next() % 3;
        for (let d = 0; d < depth; d++) {
          const sepStr = next() % 3 === 0 ? "//" : "/";
          candidate += sepStr + parts[next() % parts.length];
        }
        steps.push(candidate);
        await runFx(["config", "set", "theme", "light"], {
          cwd: workspace,
          env: {
            ...NO_GATEWAY_AUTH,
            ...NO_SETTING_ENV,
            HOME: home,
            FX_HOME: candidate,
            FX_DISABLE_KEYCHAIN: "1",
          },
        });
        expect(lstatSync(home).mode & 0o777).toBe(0o755);
        expect(lstatSync(root).mode & 0o777).toBe(0o755);
      }
    } catch (err) {
      throw new Error(`seed=0x${seed.toString(16)} steps=${JSON.stringify(steps)}`, { cause: err });
    } finally {
      chmodSync(outer, 0o755);
      if (existsSync(root)) chmodSync(root, 0o755);
      if (existsSync(join(root, "home"))) chmodSync(join(root, "home"), 0o755);
      rmSync(outer, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("fresh and resumed asks retain an unavailable exact login with an environment key", async () => {
    const root = mkdtempSync(join(tmpdir(), "fx-ask-exact-source-"));
    const gateway = startFakeGateway([
      fakeGatewayFinalText("SESSION_SEEDED"),
      fakeGatewayFinalText("AUTOMATIC_KEY_WORKS"),
    ]);
    try {
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      const settingsPath = join(home, ".fx", "settings.json");
      const settings = { provider: "gateway", models: { gateway: FAKE_GATEWAY_MODEL } };
      writeFileSync(settingsPath, JSON.stringify(settings));
      const options = {
        cwd: realpathSync(workspace),
        env: {
          HOME: realpathSync(home),
          AI_GATEWAY_API_KEY: "exact-source-control-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        },
      };
      const seeded = await runFx(["ask", "--json", "Create a short greeting."], options);
      expect(seeded.code).toBe(0);
      const sessionId = JSON.parse(seeded.stdout).session_id;
      expect(sessionId.length).toBeGreaterThan(0);
      expect(gateway.requests).toHaveLength(1);

      const pinned = JSON.stringify({ ...settings, credential_source: "fx_login" });
      writeFileSync(settingsPath, pinned);
      const status = await runFx(["status", "--json"], options);
      const help = JSON.parse(status.stdout).auth_help;
      expect(help).toContain("fx login is selected but unavailable");
      for (const resumed of [false, true]) {
        for (const json of [false, true]) {
          const result = await runFx([
            "ask", ...(json ? ["--json"] : []),
            ...(resumed ? ["--resume", sessionId] : ["--no-save"]),
            "Continue with a greeting.",
          ], options);
          expect(result.code).toBe(1);
          expect(result.stderr).toContain(help);
          expect(result.stderr).not.toContain("set AI_GATEWAY_API_KEY");
          if (json) expect(JSON.parse(result.stdout).error).toBe("MissingCredentials");
          expect(readFileSync(settingsPath, "utf8")).toBe(pinned);
          expect(gateway.requests).toHaveLength(1);
        }
      }

      writeFileSync(settingsPath, JSON.stringify(settings));
      const automatic = await runFx(["ask", "--json", "--no-save", "Give a greeting."], options);
      expect(automatic.code).toBe(0);
      expect(JSON.parse(automatic.stdout).output).toContain("AUTOMATIC_KEY_WORKS");
      expect(gateway.requests).toHaveLength(2);
    } finally {
      gateway.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test(
    "status and doctor share fx login source, team, and refreshability",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-status-auth-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        writeSeededFxAuth(home, "team_123");
        const env = {
          ...NO_GATEWAY_AUTH,
          HOME: realpathSync(home),
          FX_DISABLE_KEYCHAIN: "1",
          // Doctor asks the provider; a refused local port keeps it offline.
          FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:9/coding-agent/v1/models",
        };
        const cwd = realpathSync(workspace);

        const statusText = await runFx(["status"], { cwd, env });
        const statusJsonResult = await runFx(["status", "--json"], { cwd, env });
        const doctorText = await runFx(["doctor", "auth"], { cwd, env });
        const doctorJsonResult = await runFx(["doctor", "auth", "--json"], { cwd, env });

        expect(statusText.code).toBe(0);
        expect(statusJsonResult.code).toBe(0);
        expect(doctorText.code).toBe(1);
        expect(doctorJsonResult.code).toBe(1);
        const expectedAuth = {
          auth: "fx login",
          auth_refreshable: true,
          team: "vercel-labs",
        };
        expect(JSON.parse(statusJsonResult.stdout.trim())).toMatchObject(expectedAuth);
        expect(JSON.parse(doctorJsonResult.stdout.trim())).toMatchObject(expectedAuth);
        expect(statusText.stdout).toContain("auth=fx login");
        expect(statusText.stdout).toContain("auth_refreshable=true");
        expect(statusText.stdout).toContain("team=vercel-labs");
        expect(doctorText.stdout).toContain("  Auth         fx login \u00b7 team vercel-labs\n");
        for (const output of [
          statusText.stdout,
          statusJsonResult.stdout,
          doctorText.stdout,
          doctorJsonResult.stdout,
        ]) {
          expect(output).not.toContain(SEEDED_GATEWAY_TOKEN);
          expect(output).not.toContain("seeded-refresh-token");
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "status and doctor inspect an expired login without refreshing it",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-status-expired-auth-"));
      const requestCatcher = startRequestCatcher();
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        writeSeededFxAuth(
          home,
          "team_123",
          requestCatcher.issuerUrl,
          Date.now() - 60_000,
        );
        const env = {
          ...NO_GATEWAY_AUTH,
          HOME: realpathSync(home),
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_OAUTH_ISSUER_URL: requestCatcher.issuerUrl,
        };
        const cwd = realpathSync(workspace);

        const status = await runFx(["status", "--json"], { cwd, env });
        const doctor = await runFx(["doctor", "auth", "--json"], { cwd, env });

        expect(status.code).toBe(0);
        expect(doctor.code).toBe(0);
        const expectedAuth = {
          auth: "fx login",
          auth_refreshable: true,
          team: "vercel-labs",
        };
        expect(JSON.parse(status.stdout.trim())).toMatchObject(expectedAuth);
        expect(JSON.parse(doctor.stdout.trim())).toMatchObject(expectedAuth);
        expect(requestCatcher.requests).toEqual([]);
      } finally {
        requestCatcher.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a new status process keeps normal credential precedence",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-status-precedence-"));
      try {
        writeSeededFxAuth(root, "team_123");
        const envToken = "preferred-environment-token";
        const env = {
          HOME: realpathSync(root),
          VERCEL_OIDC_TOKEN: undefined,
          AI_GATEWAY_API_KEY: envToken,
          FX_DISABLE_KEYCHAIN: "1",
          // Doctor asks the provider; a refused local port keeps it offline.
          FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:9/coding-agent/v1/models",
        };

        const status = await runFx(["status", "--json"], { env });
        const doctor = await runFx(["doctor", "auth", "--json"], { env });

        const expectedAuth = {
          auth: "AI_GATEWAY_API_KEY",
          auth_refreshable: false,
        };
        expect(JSON.parse(status.stdout.trim())).toMatchObject(expectedAuth);
        expect(JSON.parse(doctor.stdout.trim())).toMatchObject(expectedAuth);
        expect(status.stdout).not.toContain(envToken);
        expect(doctor.stdout).not.toContain(envToken);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx status --json returns valid status JSON",
    async () => {
      // A fresh profile, so a developer's own settings can't leak in.
      const home = createIsolatedTestHome();
      try {
        const r = await runFx(["status", "--json"], { env: { ...NO_GATEWAY_AUTH, HOME: home } });
        expect(r.code).toBe(0);
        const json = JSON.parse(r.stdout.trim());
        expect(json.kind).toBe("status");
        expect(json).toHaveProperty("model");
        expect(json).toHaveProperty("workspace");
        expect(json).toHaveProperty("permission_mode");
        expect(json).toHaveProperty("history_turns");
        expect(json).toHaveProperty("agent_step_limit");
        expect(json.update_channel).toBe("stable");
        expect(json.build_channel).toBe(buildChannel);
        expect(json.build_revision).toMatch(/^[0-9a-f]{12}$/);
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx status reports a persisted dev update channel",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-update-channel-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(
          join(home, ".fx", "settings.json"),
          '{"update_channel":"dev"}\n',
          { mode: 0o600 },
        );

        const result = await runFx(["status", "--json"], {
          cwd: realpathSync(workspace),
          env: { ...NO_GATEWAY_AUTH, HOME: home },
        });
        expect(result.code).toBe(0);
        expect(JSON.parse(result.stdout.trim())).toMatchObject({
          kind: "status",
          update_channel: "dev",
          build_channel: buildChannel,
        });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx status draws escape bytes in the model id as text",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-status-model-safe-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);

        // A color and a window title in the id; written raw, the terminal
        // would act on them and show "acme/red".
        const result = await runFx(["status"], {
          cwd: realpathSync(workspace),
          env: { ...NO_GATEWAY_AUTH, HOME: home, FX_MODEL: "acme/\x1b[31mred\x1b]0;owned\x07" },
        });
        expect(result.code).toBe(0);
        expect(result.stdout).toContain("[status] model=acme/\\x1b[31mred\\x1b]0;owned\\x07\n");
        expect(result.stdout).not.toContain("\x1b");
        expect(result.stdout).not.toContain("\x07");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx status reports the effort a new session starts with, workspace override first",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-status-effort-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const elsewhere = join(root, "elsewhere");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        mkdirSync(elsewhere);
        const env = { ...NO_GATEWAY_AUTH, HOME: home };

        const unset = await runFx(["status", "--json"], { cwd: realpathSync(elsewhere), env });
        expect(unset.code).toBe(0);
        expect(JSON.parse(unset.stdout.trim()).effort).toBe("auto");

        writeFileSync(
          join(home, ".fx", "settings.json"),
          JSON.stringify({ effort: "xhigh", workspaces: { [realpathSync(workspace)]: { effort: "low" } } }) + "\n",
          { mode: 0o600 },
        );
        const inWorkspace = await runFx(["status", "--json"], { cwd: realpathSync(workspace), env });
        const global = await runFx(["status", "--json"], { cwd: realpathSync(elsewhere), env });
        const text = await runFx(["status"], { cwd: realpathSync(elsewhere), env });
        for (const result of [inWorkspace, global, text]) {
          expect(result.code).toBe(0);
          expect(result.stderr).toBe("");
        }
        expect(JSON.parse(inWorkspace.stdout.trim()).effort).toBe("low");
        expect(JSON.parse(global.stdout.trim()).effort).toBe("xhigh");
        expect(text.stdout).toContain("[status] effort=xhigh\n");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx upgrade help documents release channels",
    async () => {
      const result = await runFx(["upgrade", "--help"]);
      expect(result.code).toBe(0);
      expect(result.stdout).toContain("--channel <stable|dev>");
      expect(result.stdout).toContain("Select and remember the release channel");
    },
    TIMEOUT,
  );

  test(
    "fx mcp list reports bad arguments as JSON when --json is given",
    async () => {
      const home = mkdtempSync(join(tmpdir(), "fx-mcp-list-json-"));
      try {
        for (const [args, error] of [
          [["mcp", "list", "--bogus", "--json"], "unknown flag --bogus"],
          [["mcp", "list", "--json", "--bogus"], "unknown flag --bogus"],
          [["mcp", "list", "extra", "--json"], "fx mcp list takes no server name."],
        ] as const) {
          const result = await runFx([...args], { env: { HOME: home } });
          expect(result.code).toBe(2);
          expect(result.stderr).toBe("");
          expect(JSON.parse(result.stdout)).toEqual({
            kind: "mcp_list",
            error,
            code: "InvalidLocalSurfaceArgs",
          });
        }
        const text = await runFx(["mcp", "list", "--bogus"], { env: { HOME: home } });
        expect(text.code).toBe(2);
        expect(text.stdout).toBe("");
        expect(text.stderr).toStartWith("fx mcp list: unknown flag --bogus\nusage: fx mcp list");
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx upgrade names a channel that does not exist and saves nothing",
    async () => {
      const home = mkdtempSync(join(tmpdir(), "fx-upgrade-channel-"));
      try {
        for (const args of [["upgrade", "--channel=nightly"], ["upgrade", "--channel", "nightly"]]) {
          const result = await runFx(args, { env: { HOME: home } });
          expect(result.code).toBe(2);
          expect(result.stdout).toBe("");
          expect(result.stderr).toStartWith("fx upgrade: invalid value for --channel: nightly\nusage: fx upgrade");
        }
        const json = await runFx(["upgrade", "--json", "--channel=nightly"], { env: { HOME: home } });
        expect(json.code).toBe(2);
        expect(JSON.parse(json.stdout)).toEqual({ kind: "upgrade", error: "invalid arguments", code: "InvalidUpgradeArgs" });
        expect(existsSync(join(home, ".fx", "settings.json"))).toBe(false);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx status --json defaults permission mode to auto",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-permission-default-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);

        const r = await runFx(["status", "--json"], {
          cwd: realpathSync(workspace),
          env: {
            ...NO_GATEWAY_AUTH,
            HOME: realpathSync(home),
            FX_PERMISSION_MODE: undefined,
          },
        });
        expect(r.code).toBe(0);
        const json = JSON.parse(r.stdout.trim());
        expect(json.permission_mode).toBe("auto");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "status and doctor apply an exact FX_MAX_AGENT_STEPS override",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-agent-step-limit-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const env = {
          ...NO_GATEWAY_AUTH,
          FX_DISABLE_KEYCHAIN: "1",
          HOME: realpathSync(home),
          FX_MAX_AGENT_STEPS: "3",
        };

        const status = await runFx(["status", "--json"], {
          cwd: realpathSync(workspace),
          env,
          timeoutMs: TIMEOUT,
        });
        expect(status.code).toBe(0);
        expect(JSON.parse(status.stdout.trim()).agent_step_limit).toBe(3);

        // No credential here, so the auth check fails.
        const doctor = await runFx(["doctor", "config", "auth", "--json"], {
          cwd: realpathSync(workspace),
          env,
          timeoutMs: TIMEOUT,
        });
        expect(doctor.code).toBe(1);
        const startup = JSON.parse(doctor.stdout.trim()).checks.find(
          (check: { name: string }) => check.name === "startup",
        );
        expect(startup.detail).toContain("and a limit of 3 steps");
        expect(startup.detail).not.toContain("agent_step_limit=");

        // One step reads in the singular.
        const one = await runFx(["doctor", "config", "--json"], {
          cwd: realpathSync(workspace),
          env: { ...env, FX_MAX_AGENT_STEPS: "1" },
          timeoutMs: TIMEOUT,
        });
        const oneStartup = JSON.parse(one.stdout.trim()).checks.find((check: { name: string }) => check.name === "startup");
        expect(oneStartup.detail).toEndWith("and a limit of 1 step");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "project profile-only settings are ignored before parsing and profile overrides win",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-profile-config-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(workspace);
        const homeRoot = realpathSync(home);
        const workspaceRoot = realpathSync(workspace);
        const env = {
          ...NO_GATEWAY_AUTH,
          HOME: homeRoot,
          FX_MODEL: undefined,
          FX_PERMISSION_MODE: undefined,
          FX_MAX_AGENT_STEPS: undefined,
        };

        writeFileSync(
          join(home, ".fx", "settings.json"),
          JSON.stringify({
            model: "anthropic/claude-sonnet-4.6",
            permission_mode: "auto",
          }) + "\n",
        );
        writeFileSync(
          join(workspace, ".fx.json"),
          JSON.stringify({
            model: 123,
            permission_mode: "danger",
            permission: { bash: true },
            status_line: 7,
            max_agent_steps: 7,
          }) + "\n",
        );

        const status = await runFx(["status", "--json"], {
          cwd: workspaceRoot,
          env,
          timeoutMs: TIMEOUT,
        });
        expect(status.code).toBe(0);
        const first = JSON.parse(status.stdout.trim());
        expect(first.model).toBe("anthropic/claude-sonnet-4.6");
        expect(first.permission_mode).toBe("auto");
        expect(first.agent_step_limit).toBe(7);
        expect(status.stderr).toContain(
          "fx: .fx.json: model is ignored, since only ~/.fx/settings.json can set it",
        );
        expect(status.stderr).toContain(
          "fx: .fx.json: permission_mode is ignored, since only ~/.fx/settings.json can set it",
        );
        expect(status.stderr).toContain(
          "fx: .fx.json: permission is ignored, since only ~/.fx/settings.json can set it",
        );
        expect(status.stderr).toContain(
          "fx: .fx.json: status_line is ignored, since only ~/.fx/settings.json can set it",
        );
        expect(status.stderr).not.toContain("danger");

        writeFileSync(
          join(home, ".fx", "settings.json"),
          JSON.stringify({
            model: "anthropic/claude-sonnet-4.6",
            permission_mode: "auto",
            workspaces: {
              [workspaceRoot]: {
                max_agent_steps: 4,
              },
            },
          }) + "\n",
        );

        const overridden = await runFx(["status", "--json"], {
          cwd: workspaceRoot,
          env,
          timeoutMs: TIMEOUT,
        });
        expect(overridden.code).toBe(0);
        const second = JSON.parse(overridden.stdout.trim());
        expect(second.model).toBe("anthropic/claude-sonnet-4.6");
        expect(second.permission_mode).toBe("auto");
        expect(second.agent_step_limit).toBe(4);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "FX_TRACE_LOG as a FIFO fails closed without blocking startup",
    async () => {
      if (platform() === "win32") return;
      const home = createIsolatedTestHome();
      const fifoDir = mkdtempSync(join(tmpdir(), "fx-e2e-trace-fifo-"));
      try {
        const fxHome = join(home, ".fx");
        const fifo = join(fifoDir, "trace.fifo");
        expect(spawnSync("mkfifo", [fifo]).status).toBe(0);

        const result = await runFx(["status"], {
          cwd: fifoDir,
          env: {
            ...NO_GATEWAY_AUTH,
            HOME: home,
            FX_HOME: fxHome,
            FX_DISABLE_KEYCHAIN: "1",
            FX_TRACE_LOG: fifo,
          },
          timeoutMs: 5_000,
        });
        expect(result.timedOut, "fx blocked opening the FIFO trace log").toBe(false);
        expect(result.code).toBe(0);
        expect(result.stderr).toBe("");
      } finally {
        cleanupIsolatedTestHome(home);
        rmSync(fifoDir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "special settings files fail closed without blocking CLI startup",
    async () => {
      if (platform() === "win32") return;
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-config-special-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const fxDir = join(home, ".fx");
        mkdirSync(fxDir, { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        chmodSync(fxDir, 0o700);

        const env = {
          ...NO_GATEWAY_AUTH,
          HOME: home,
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_SOUND: "0",
        };

        expect(spawnSync("mkfifo", [join(fxDir, "settings.json")]).status).toBe(0);
        const userStartedAt = Date.now();
        const user = await runFx(["status", "--json"], {
          cwd: workspace,
          env,
          timeoutMs: 3_000,
        });
        expect(Date.now() - userStartedAt).toBeLessThan(3_000);
        expect(user.code).toBe(0);
        expect(JSON.parse(user.stdout)).toMatchObject({ kind: "status" });
        expect(user.stderr).toContain("fx: ~/.fx/settings.json is ignored: it is not a regular file");

        rmSync(join(fxDir, "settings.json"));
        expect(spawnSync("mkfifo", [join(workspace, ".fx.json")]).status).toBe(0);
        const projectStartedAt = Date.now();
        const project = await runFx(["status", "--json"], {
          cwd: workspace,
          env,
          timeoutMs: 3_000,
        });
        expect(Date.now() - projectStartedAt).toBeLessThan(3_000);
        expect(project.code).toBe(0);
        expect(JSON.parse(project.stdout)).toMatchObject({ kind: "status" });
        expect(project.stderr).toContain("fx: .fx.json is ignored: it is not a regular file");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: fx ask --resume works in the session's folder", () => {
  const replyText = (text: string) =>
    fakeGatewaySse([
      { type: "text-delta", id: "answer_1", delta: text },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 5 }, outputTokens: { total: 1 } } },
    ]);

  type Run = (cwd: string, args: string[]) => Promise<{ stdout: string; stderr: string }>;
  type RawRun = (cwd: string, args: string[], extraEnv?: Record<string, string>) => Promise<{ code: number; stdout: string; stderr: string }>;
  type Project = { first: string; other: string; ask: Run; fx: Run; raw: RawRun; requests: () => string[]; env: Record<string, string | undefined> };
  async function withProject(run: (paths: Project) => Promise<void>, replies: Response[]) {
    const home = createIsolatedTestHome();
    const first = join(home, "first-project");
    const other = join(home, "other-project");
    mkdirSync(first);
    mkdirSync(other);
    const gateway = startFakeGateway(replies, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
    const env = fxChildEnv({
      HOME: home,
      AI_GATEWAY_API_KEY: "resume-folder-key",
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    });
    const raw: RawRun = async (cwd, args, extraEnv = {}) => {
      const proc = bunSpawnFx(args, { cwd, env: { ...env, ...extraEnv }, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
      const [stdout, stderr] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text()]);
      return { code: await proc.exited, stdout, stderr };
    };
    const fx: Run = async (cwd, args) => {
      const { code, stdout, stderr } = await raw(cwd, args);
      expect(code, stderr).toBe(0);
      return { stdout, stderr };
    };
    const ask: Run = (cwd, args) => fx(cwd, ["ask", "--json", "--full-access", ...args]);
    try {
      await run({ first: realpathSync(first), other: realpathSync(other), ask, fx, raw, requests: () => gateway.requests.map((request) => request.body), env });
    } finally {
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }

  test(
    "a resume from another folder runs in the session's folder, keeps it saved there, and says so",
    () =>
      withProject(
        async ({ first, other, ask, fx }) => {
          const created = JSON.parse((await ask(first, ["Start here."])).stdout) as { session_id: string };
          const resumed = await ask(other, ["--resume", created.session_id, "Where are you?"]);
          expect(resumed.stdout).toContain(first);
          expect(resumed.stdout).not.toContain(other);
          expect(resumed.stderr).toContain(`fx ask: working in ${first}, this session's folder`);
          const listed = JSON.parse((await fx(other, ["sessions", "--all", "--json"])).stdout) as { sessions: Array<{ id: string; workspace_root: string }> };
          expect(listed.sessions.map((session) => [session.id, session.workspace_root])).toEqual([[created.session_id, first]]);
        },
        [replyText("started"), fakeShellRun("pwd_1", "pwd"), replyText("done")],
      ),
    TIMEOUT,
  );

  test(
    "a resume reads no session folder through a profile whose .fx is a link (D67)",
    () =>
      withProject(
        async ({ first, other, ask, raw }) => {
          const created = JSON.parse((await ask(first, ["Start here."])).stdout) as { session_id: string };
          // Another home whose .fx is a link to the profile that holds the session.
          const linkedHome = join(other, "linked-home");
          mkdirSync(linkedHome);
          symlinkSync(join(first, "..", ".fx"), join(linkedHome, ".fx"));
          const resumed = await raw(other, ["ask", "--json", "--full-access", "--resume", created.session_id, "Where are you?"], { HOME: linkedHome });
          expect(resumed.code).toBe(1);
          expect(resumed.stderr).not.toContain("fx ask: working in");
          expect(resumed.stderr).not.toContain(first);
        },
        [replyText("started")],
      ),
    TIMEOUT,
  );

  test(
    "a resume whose folder is gone opens in this folder and warns with both folders",
    () =>
      withProject(
        async ({ first, other, ask }) => {
          const created = JSON.parse((await ask(first, ["Start here."])).stdout) as { session_id: string };
          rmSync(first, { recursive: true, force: true });
          const resumed = await ask(other, ["--resume", created.session_id, "Where are you?"]);
          expect(resumed.stdout).toContain(other);
          expect(resumed.stderr).toContain(`fx ask: ${first} no longer exists · this session now works in ${other}`);
        },
        [replyText("started"), fakeShellRun("pwd_1", "pwd"), replyText("done")],
      ),
    TIMEOUT,
  );

  test(
    "a session moved out of its removed folder still lists that folder as its origin (D113)",
    () =>
      withProject(
        async ({ first, other, ask, fx }) => {
          const created = JSON.parse((await ask(first, ["Start here."])).stdout) as { session_id: string };
          rmSync(first, { recursive: true, force: true });
          await ask(other, ["--resume", created.session_id, "Go on."]);
          type Listed = { id: string; workspace_root: string; origin_workspace_root: string };
          const listed = JSON.parse((await fx(other, ["sessions", "--all", "--json"])).stdout) as { sessions: Listed[] };
          expect(listed.sessions.map((session) => [session.id, session.workspace_root, session.origin_workspace_root])).toEqual([
            [created.session_id, other, first],
          ]);
          const last = JSON.parse((await fx(other, ["session", "last", "--json"])).stdout) as Listed;
          expect([last.id, last.workspace_root, last.origin_workspace_root]).toEqual([created.session_id, other, first]);
        },
        [replyText("started"), replyText("done")],
      ),
    TIMEOUT,
  );

  /// `fx ask --json --full-access` with `args`, started in `folder` after
  /// another process removed it: the shell keeps its folder, gone.
  async function askFromRemovedFolder(folder: string, env: Record<string, string | undefined>, args: string[], launchArgs: string[] = []) {
    const proc = Bun.spawn(["sh", "-c", 'cd "$1" && rmdir "$1" && shift && exec "$@"', "sh", folder, FX_BIN, ...launchArgs, "ask", "--json", "--full-access", ...args], {
      env: plainEnv(env) as Record<string, string>,
      stdin: "ignore",
      stdout: "pipe",
      stderr: "pipe",
    });
    const [stdout, stderr] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text()]);
    return { code: await proc.exited, stdout, stderr };
  }

  test(
    "a resume from a folder that is gone goes back to the session's folder",
    () =>
      withProject(
        async ({ first, other, ask, env }) => {
          const created = JSON.parse((await ask(first, ["Start here."])).stdout) as { session_id: string };
          const gone = join(other, "gone");
          mkdirSync(gone);
          const resumed = await askFromRemovedFolder(gone, env, ["--resume", created.session_id, "Where are you?"]);
          expect(resumed.code, resumed.stderr).toBe(0);
          expect(resumed.stdout).toContain(first);
          expect(resumed.stderr).toContain(`fx ask: working in ${first}, this session's folder`);
        },
        [replyText("started"), fakeShellRun("pwd_1", "pwd"), replyText("done")],
      ),
    TIMEOUT,
  );

  test(
    "a resume from a folder that is gone, of a session whose folder is gone too, reports the missing folder as JSON",
    () =>
      withProject(
        async ({ first, other, ask, env }) => {
          const created = JSON.parse((await ask(first, ["Start here."])).stdout) as { session_id: string };
          rmSync(first, { recursive: true, force: true });
          const gone = join(other, "gone");
          mkdirSync(gone);
          const resumed = await askFromRemovedFolder(gone, env, ["--resume", created.session_id, "Where are you?"]);
          expect(resumed.code).toBe(1);
          expect(JSON.parse(resumed.stdout).error).toBe("FileNotFound");
        },
        [replyText("started")],
      ),
    TIMEOUT,
  );

  test(
    "a relative --add-dir names a folder under the one the resume started in, not under the session's folder",
    () =>
      withProject(
        async ({ first, other, ask, fx, requests }) => {
          const created = JSON.parse((await ask(first, ["Start here."])).stdout) as { session_id: string };
          mkdirSync(join(first, "extra"));
          mkdirSync(join(other, "extra"));
          await fx(other, ["--add-dir", "./extra", "ask", "--json", "--full-access", "--resume", created.session_id, "Which folders?"]);
          const resumed = requests().find((body) => body.includes("Which folders?"))!;
          expect(resumed).toContain(join(other, "extra"));
          expect(resumed).not.toContain(join(first, "extra"));
        },
        [replyText("started"), replyText("done")],
      ),
    TIMEOUT,
  );

  test(
    "a relative --add-dir from a folder that is gone is not looked for in the session's folder",
    () =>
      withProject(
        async ({ first, other, ask, env, requests }) => {
          const created = JSON.parse((await ask(first, ["Start here."])).stdout) as { session_id: string };
          mkdirSync(join(first, "extra"));
          const gone = join(other, "gone");
          mkdirSync(gone);
          const resumed = await askFromRemovedFolder(gone, { ...env, PWD: undefined }, ["--resume", created.session_id, "Which folders?"], ["--add-dir", "./extra"]);
          expect(resumed.code).toBe(1);
          expect(JSON.parse(resumed.stdout).error).toBe("FileNotFound");
          expect(requests().some((body) => body.includes("Which folders?"))).toBe(false);
        },
        [replyText("started"), replyText("done")],
      ),
    TIMEOUT,
  );

  test(
    "a session saved under a link to the folder fx runs in works there with no line",
    () =>
      withProject(
        async ({ first, other, ask }) => {
          const created = JSON.parse((await ask(first, ["Start here."])).stdout) as { session_id: string };
          // The session's folder becomes a link to the other folder.
          rmSync(first, { recursive: true, force: true });
          symlinkSync(other, first);
          const resumed = await ask(other, ["--resume", created.session_id, "Where are you?"]);
          expect(resumed.stderr).not.toContain("fx ask: ");
        },
        [replyText("started"), replyText("done")],
      ),
    TIMEOUT,
  );
});

describe("cli: resumed token calibration", () => {
  // Each `fx ask` is its own process, so a resumed one starts without the
  // calibration the first one measured. It must take that calibration from the
  // saved model call, or it compacts on fx's raw estimate.
  test(
    "fx ask --resume calibrates its first request from the saved calls and does not compact early",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace);
      // The reply is about 153 KB of words, which fx estimates at about one
      // token per 3.6 bytes. The fake reports one input token per 16 request
      // bytes, so the measured count is far below the raw estimate.
      const reply = nonRepeatingText("calibration words ".length * 8_500, 0, "calibration words ");
      const gateway = startDynamicFakeGateway(
        (body) =>
          fakeGatewaySse([
            { type: "text-delta", id: "answer_1", delta: reply },
            {
              type: "finish",
              finishReason: { unified: "stop", raw: "stop" },
              usage: { inputTokens: { total: Math.ceil(body.length / 16) }, outputTokens: { total: 10 } },
            },
          ]),
        { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 200_000 }] },
      );
      const env = fxChildEnv({
        HOME: home,
        AI_GATEWAY_API_KEY: "resume-calibration-key",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_AUTO_COMPACT_PERCENT: "20",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      });
      const ask = async (args: string[], prompt: string) => {
        const proc = bunSpawnFx(["ask", "--json", "--auto", ...args, prompt], {
          cwd: workspace,
          env,
          stdin: "ignore",
          stdout: "pipe",
          stderr: "pipe",
        });
        const [stdout, stderr] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text()]);
        expect(await proc.exited, stderr).toBe(0);
        return JSON.parse(stdout) as { session_id: string };
      };
      try {
        const first = await ask([], "CALIBRATION_FIRST Write the long reply.");
        const beforeResume = gateway.requestCount();
        await ask(["--resume", first.session_id], "CALIBRATION_SECOND Continue.");
        expect(gateway.requestCount() - beforeResume).toBe(1);
        // A compacted request carries its summary block. A plain turn compacts
        // without a model call, so the resumed request is what shows it.
        expect(gateway.requests.at(-1)!.body).not.toContain("compacted_conversation");
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    60_000,
  );

  // About 238 KB of words, which fx estimates at about 66,000 tokens. Sent
  // without usage, so the turn after it starts uncalibrated.
  const longReply = nonRepeatingText("alpha beta gamma ".length * 14_000, 0, "alpha beta gamma ");
  const refused = () =>
    new Response(JSON.stringify({ error: { message: "request refused", type: "invalid_request_error" } }), {
      status: 400,
      headers: { "content-type": "application/json" },
    });
  const answer = (text: string, inputTokens?: number) =>
    fakeGatewaySse([
      { type: "text-delta", id: "answer_1", delta: text },
      {
        type: "finish",
        finishReason: { unified: "stop", raw: "stop" },
        ...(inputTokens === undefined ? {} : { usage: { inputTokens: { total: inputTokens }, outputTokens: { total: 5 } } }),
      },
    ]);
  const readNote = (inputTokens: number) =>
    fakeGatewaySse([
      { type: "tool-call", toolCallId: "read_note_1", toolName: "read_file", input: { path: "note.txt" } },
      {
        type: "finish",
        finishReason: { unified: "tool-calls", raw: "tool-calls" },
        usage: { inputTokens: { total: inputTokens }, outputTokens: { total: 5 } },
      },
    ]);
  const calibrationModels = {
    models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 200_000, max_tokens: 8_192 }],
  };

  // Each run is its own `fx ask` process with its own trace of the
  // compaction decisions, compacting at `percent` of the usable input.
  function tracedAsk(home: string, gateway: { baseUrl: string; chatUrl: string }) {
    const workspace = join(home, "workspace");
    mkdirSync(workspace);
    writeFileSync(join(workspace, "note.txt"), "a short note\n");
    let runs = 0;
    return async (percent: number, args: string[], prompt: string) => {
      runs += 1;
      const tracePath = join(home, `trace-${runs}.log`);
      const env = fxChildEnv({
        HOME: home,
        AI_GATEWAY_API_KEY: "resume-calibration-key",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_AUTO_COMPACT_PERCENT: String(percent),
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "context_compaction",
      });
      const proc = bunSpawnFx(["ask", "--json", "--auto", ...args, prompt], {
        cwd: workspace,
        env,
        stdin: "ignore",
        stdout: "pipe",
        stderr: "pipe",
      });
      const [stdout, stderr] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text()]);
      const code = await proc.exited;
      const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
      return { code, stdout, stderr, trace };
    };
  }

  // The provider's count the run's first request was calibrated with, as
  // its compaction decision traces it: "null" when it had none.
  const firstPriorInputTokens = (trace: string) => trace.match(/event=decision .*?prior_input_tokens=(\S+)/)?.[1];

  // fx ask binds its AI Gateway connection pool whatever provider it starts
  // on, so a resumed gateway session reuses one connection, as the terminal
  // and fx acp do.
  test(
    "fx ask --resume of an AI Gateway session from a profile on another provider retries on one gateway connection",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace);
      const unavailable = new Response(JSON.stringify({ error: { message: "provider temporarily unavailable" } }), {
        status: 503,
        headers: { "content-type": "application/json", "retry-after": "0" },
      });
      const gateway = startFakeGateway([
        fakeGatewayFinalText("POOL_SEED_DONE"),
        unavailable,
        fakeGatewayFinalText("POOL_RESUME_DONE"),
      ]);
      const env = fxChildEnv({
        HOME: home,
        AI_GATEWAY_API_KEY: "resume-pool-key",
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      });
      const ask = async (args: string[], prompt: string) => {
        const proc = bunSpawnFx(["ask", "--json", "--auto", ...args, prompt], {
          cwd: workspace,
          env,
          stdin: "ignore",
          stdout: "pipe",
          stderr: "pipe",
        });
        const [stdout, stderr] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text()]);
        expect(await proc.exited, stderr).toBe(0);
        return JSON.parse(stdout) as { session_id: string; answer?: string };
      };
      try {
        mkdirSync(join(home, ".fx"), { recursive: true });
        writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ models: { gateway: FAKE_GATEWAY_MODEL }, session_titles: false }));
        const first = await ask([], "Seed the gateway session.");
        const seeded = gateway.completionConnectionCount();
        // The profile now starts on another provider; the resumed session
        // stays on AI Gateway.
        writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ provider: "codex", models: { codex: "gpt-5.4" }, session_titles: false }));
        const resumed = await ask(["--resume", first.session_id], "Continue on the gateway.");
        expect(JSON.stringify(resumed)).toContain("POOL_RESUME_DONE");
        expect(gateway.requests).toHaveLength(3);
        // The 503 and its retry share one connection.
        expect(gateway.completionConnectionCount() - seeded).toBe(1);
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT * 2,
  );

  test(
    "fx ask --resume starts uncalibrated after a compaction that kept a turn and a failed request",
    async () => {
      const home = createIsolatedTestHome();
      let phase: "long" | "kept" | "refuse" | "after" = "long";
      const gateway = startDynamicFakeGateway((_body) => {
        if (phase === "long") return answer(longReply);
        if (phase === "kept") return answer("KEPT_TURN_REPLY", 60_000);
        if (phase === "refuse") return refused();
        return answer("AFTER_REPLY", 500);
      }, calibrationModels);
      const ask = tracedAsk(home, gateway);
      try {
        const first = await ask(80, [], "CALIBRATION_LONG Write the long reply.");
        expect(first.code, first.stderr).toBe(0);
        const sessionId = (JSON.parse(first.stdout) as { session_id: string }).session_id;
        phase = "kept";
        const kept = await ask(80, ["--resume", sessionId], "CALIBRATION_KEPT Reply briefly.");
        expect(kept.code, kept.stderr).toBe(0);
        // Measured at 60,000 tokens, the next request is past 25%: it
        // compacts the long turn, keeps the short one, and is refused.
        phase = "refuse";
        const failed = await ask(25, ["--resume", sessionId], "CALIBRATION_REFUSED Go on.");
        expect(failed.code, failed.stderr).not.toBe(0);
        expect(failed.trace).toMatch(/event=committed .*removed_turns=1\b/);
        phase = "after";
        const resumed = await ask(80, ["--resume", sessionId], "CALIBRATION_AFTER Go on.");
        expect(resumed.code, resumed.stderr).toBe(0);
        const sent = gateway.requests.at(-1)!.body;
        expect(sent).toContain("compacted_conversation");
        expect(sent).toContain("KEPT_TURN_REPLY");
        // The kept turn was measured before the compaction, so it does not
        // calibrate the request after it.
        expect(firstPriorInputTokens(resumed.trace), resumed.trace).toBe("null");
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    60_000,
  );

  type TracedRun = Awaited<ReturnType<ReturnType<typeof tracedAsk>>>;

  // A turn that reads a note, measured high enough that its next request
  // compacts the long turn and keeps this one whole, without asking a model
  // for the summary. `next` answers that request; `check` gets the turn and
  // the resumed run after it.
  async function compactInsideTurn(next: () => Response, check: (turn: TracedRun, resumed: TracedRun) => void) {
    const home = createIsolatedTestHome();
    let gateway: ReturnType<typeof startDynamicFakeGateway> | undefined;
    let bodyFailed = false;
    try {
      let phase: "long" | "turn" | "resume" = "long";
      let turnRequests = 0;
      gateway = startDynamicFakeGateway((_body) => {
        if (phase === "long") return answer(longReply);
        if (phase === "resume") return answer("RESUMED_REPLY", 500);
        turnRequests += 1;
        return turnRequests === 1 ? readNote(170_000) : next();
      }, calibrationModels);
      const ask = tracedAsk(home, gateway);
      const first = await ask(80, [], "CALIBRATION_LONG Write the long reply.");
      expect(first.code, first.stderr).toBe(0);
      const sessionId = (JSON.parse(first.stdout) as { session_id: string }).session_id;
      phase = "turn";
      const turn = await ask(80, ["--resume", sessionId], "CALIBRATION_TOOL Read note.txt, then reply.");
      expect(turn.trace).toMatch(/event=committed .*removed_turns=1\b/);
      expect(turnRequests).toBe(2);
      phase = "resume";
      const resumed = await ask(80, ["--resume", sessionId], "CALIBRATION_RESUMED Go on.");
      expect(resumed.code, resumed.stderr).toBe(0);
      check(turn, resumed);
    } catch (err) {
      bodyFailed = true;
      throw err;
    } finally {
      runTeardownSync(
        [
          ["gateway.stop", () => gateway?.stop()],
          ["cleanupIsolatedTestHome", () => cleanupIsolatedTestHome(home)],
        ],
        bodyFailed,
      );
    }
  }

  test(
    "fx ask --resume starts uncalibrated after a compaction inside a turn whose next request failed",
    async () => {
      await compactInsideTurn(refused, (turn, resumed) => {
        expect(turn.code, turn.stderr).not.toBe(0);
        // The turn's first request went out before the compaction, so it
        // does not calibrate the request after it.
        expect(firstPriorInputTokens(resumed.trace), resumed.trace).toBe("null");
      });
    },
    60_000,
  );

  test(
    "fx ask --resume calibrates from a call an older fx saved in a turn after the compaction",
    async () => {
      const home = createIsolatedTestHome();
      let phase: "long" | "turn" | "next" | "resume" = "long";
      let turnRequests = 0;
      const gateway = startDynamicFakeGateway((_body) => {
        if (phase === "long") return answer(longReply);
        if (phase === "next") return answer("NEXT_TURN_REPLY", 888);
        if (phase === "resume") return answer("RESUMED_REPLY", 500);
        turnRequests += 1;
        return turnRequests === 1 ? readNote(170_000) : answer("AFTER_COMPACTION_REPLY", 777);
      }, calibrationModels);
      const ask = tracedAsk(home, gateway);
      try {
        const first = await ask(80, [], "CALIBRATION_LONG Write the long reply.");
        expect(first.code, first.stderr).toBe(0);
        const sessionId = (JSON.parse(first.stdout) as { session_id: string }).session_id;
        phase = "turn";
        const turn = await ask(80, ["--resume", sessionId], "CALIBRATION_TOOL Read note.txt, then reply.");
        expect(turn.code, turn.stderr).toBe(0);
        expect(turn.trace).toMatch(/event=committed .*removed_turns=1\b/);
        phase = "next";
        const next = await ask(80, ["--resume", sessionId], "CALIBRATION_NEXT Reply briefly.");
        expect(next.code, next.stderr).toBe(0);
        saveAsOlderFx(home, sessionId);
        phase = "resume";
        const resumed = await ask(80, ["--resume", sessionId], "CALIBRATION_RESUMED Go on.");
        expect(resumed.code, resumed.stderr).toBe(0);
        // The newest turn came after the compaction, which did not keep it.
        expect(firstPriorInputTokens(resumed.trace), resumed.trace).toBe("888");
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    60_000,
  );

  test(
    "fx ask --resume takes no calibration from a turn an older fx saved that the compaction kept",
    async () => {
      const home = createIsolatedTestHome();
      let phase: "long" | "kept" | "refuse" | "after" = "long";
      const gateway = startDynamicFakeGateway((_body) => {
        if (phase === "long") return answer(longReply);
        if (phase === "kept") return answer("KEPT_TURN_REPLY", 60_000);
        if (phase === "refuse") return refused();
        return answer("AFTER_REPLY", 500);
      }, calibrationModels);
      const ask = tracedAsk(home, gateway);
      try {
        const first = await ask(80, [], "CALIBRATION_LONG Write the long reply.");
        expect(first.code, first.stderr).toBe(0);
        const sessionId = (JSON.parse(first.stdout) as { session_id: string }).session_id;
        phase = "kept";
        const kept = await ask(80, ["--resume", sessionId], "CALIBRATION_KEPT Reply briefly.");
        expect(kept.code, kept.stderr).toBe(0);
        phase = "refuse";
        const failed = await ask(25, ["--resume", sessionId], "CALIBRATION_REFUSED Go on.");
        expect(failed.code, failed.stderr).not.toBe(0);
        expect(failed.trace).toMatch(/event=committed .*removed_turns=1\b/);
        saveAsOlderFx(home, sessionId);
        phase = "after";
        const resumed = await ask(80, ["--resume", sessionId], "CALIBRATION_AFTER Go on.");
        expect(resumed.code, resumed.stderr).toBe(0);
        expect(gateway.requests.at(-1)!.body).toContain("KEPT_TURN_REPLY");
        // The kept turn was measured before the compaction.
        expect(firstPriorInputTokens(resumed.trace), resumed.trace).toBe("null");
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    60_000,
  );

  test(
    "fx ask --resume calibrates from the request a turn sent after compacting",
    async () => {
      await compactInsideTurn(
        () => answer("AFTER_COMPACTION_REPLY", 777),
        (turn, resumed) => {
          expect(turn.code, turn.stderr).toBe(0);
          expect(firstPriorInputTokens(resumed.trace), resumed.trace).toBe("777");
        },
      );
    },
    60_000,
  );
});

describe("cli: usage", () => {
  const today = utcDate(USAGE_NOW_MS);
  const reportRow = (start: string, end: string): ReportRow[] => {
    if (start === today) {
      return [{ model: "provider/a", request_count: 2, input_tokens: 10, output_tokens: 5, total_cost: 0.5 }];
    }
    if (end !== utcDate(USAGE_NOW_MS - DAY_MS)) return [];
    // The month's finished days add a second model on top of the week's.
    return start === "2026-10-01"
      ? [
        { model: "provider/b", request_count: 4, input_tokens: 40, output_tokens: 8, total_cost: 2 },
        { model: "provider/a", request_count: 1, input_tokens: 4, output_tokens: 1, total_cost: 0.25 },
      ]
      : [{ model: "provider/a", request_count: 1, input_tokens: 4, output_tokens: 1, total_cost: 0.25 }];
  };

  function usageFixture(prefix: string, options: Parameters<typeof usageFake>[0] = {}) {
    const root = mkdtempSync(join(tmpdir(), prefix));
    const home = join(root, "home");
    mkdirSync(home);
    const clock = join(root, "clock");
    writeUsageClock(clock, USAGE_NOW_MS);
    const fake = usageFake({ report: reportRow, ...options });
    const gateway = startFakeGateway([], { usage: fake.handler });
    const env = {
      ...NO_GATEWAY_AUTH,
      ...usageEnv(gateway.baseUrl, clock),
      HOME: realpathSync(home),
    };
    return {
      root,
      home,
      clock,
      fake,
      gateway,
      env,
      stop() {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      },
    };
  }

  test(
    "fx usage without a sign-in says so, reads nothing, and leaves the profile alone",
    async () => {
      const fixture = usageFixture("fx-e2e-usage-none-");
      try {
        const text = await runFx(["usage"], { env: fixture.env });
        expect(text.code).toBe(1);
        expect(text.stdout).toContain("Usage needs an AI Gateway sign-in: run fx login or set an API key.");
        const json = await runFx(["usage", "--json"], { env: fixture.env });
        expect(json.code).toBe(1);
        expect(JSON.parse(json.stdout)).toMatchObject({
          kind: "usage",
          schema_version: 2,
          source: "ai_gateway",
          status: "unavailable",
          reason: "no_gateway_sign_in",
        });
        expect(fixture.fake.requests).toEqual([]);
        expect(readdirSync(fixture.home)).toEqual([]);
      } finally {
        fixture.stop();
      }
    },
    TIMEOUT,
  );

  test(
    "fx usage reads an API key's spend from AI Gateway and fetches finished days once a day",
    async () => {
      const fixture = usageFixture("fx-e2e-usage-key-");
      const env = { ...fixture.env, AI_GATEWAY_API_KEY: "e2e-usage-key" };
      try {
        const month = await runFx(["usage", "--json"], { env });
        expect(month.code).toBe(0);
        expect(month.stderr).toBe("");
        const report = JSON.parse(month.stdout);
        expect(report).toMatchObject({
          source: "ai_gateway",
          period: "month",
          status: "ready",
          reason: null,
          budget: null,
          totals: { request_count: 7, input_tokens: 54, output_tokens: 14 },
        });
        expect(report.totals.spend).toBeCloseTo(2.75, 6);
        expect(report.models.map((row: { model: string }) => row.model)).toEqual(["provider/b", "provider/a"]);
        expect(fixture.fake.reportRanges()).toEqual([
          `${today}..${today}`,
          "2026-10-06..2026-10-11",
          "2026-10-01..2026-10-11",
        ]);
        for (const request of fixture.fake.requests) {
          expect(request.authorization).toBe("Bearer e2e-usage-key");
          expect(request.query.get("api_key_id")).toBe("self");
          expect(request.query.get("group_by")).toBe("model");
        }

        // Later the same day only today is read again; the cache answers the rest.
        const week = await runFx(["usage", "--period", "7d"], { env });
        expect(week.code).toBe(0);
        expect(week.stderr).toBe("");
        expect(week.stdout).toContain("Usage (7d, UTC) from AI Gateway");
        expect(week.stdout).toContain("Requests      3");
        expect(week.stdout).toContain("- provider/a  $0.7500  3 requests  20 tokens");
        expect(fixture.fake.reportRanges().slice(3)).toEqual([`${today}..${today}`]);

        // A new UTC day reads its finished days again.
        writeUsageClock(fixture.clock, USAGE_NOW_MS + DAY_MS);
        const next = await runFx(["usage", "--json", "--period", "today"], { env });
        expect(next.code).toBe(0);
        expect(fixture.fake.reportRanges().slice(4)).toEqual([
          "2026-10-13..2026-10-13",
          "2026-10-07..2026-10-12",
          "2026-10-01..2026-10-12",
        ]);
        const output = month.stdout + week.stdout + next.stdout;
        expect(output).not.toContain("e2e-usage-key");
      } finally {
        fixture.stop();
      }
    },
    TIMEOUT,
  );

  test(
    "fx usage with fx login reads the member's team spend and budget",
    async () => {
      const fixture = usageFixture("fx-e2e-usage-member-", {
        budget: {
          users: [{ budget: { limitAmount: 50, currentSpend: 12, refreshPeriod: "monthly" } }],
        },
      });
      writeSeededFxAuth(fixture.home, "team_e2e", fixture.gateway.baseUrl);
      const env = { ...fixture.env, FX_TEST_OAUTH_ISSUER_URL: fixture.gateway.baseUrl };
      try {
        const json = await runFx(["usage", "--json"], { env });
        expect(json.code).toBe(0);
        expect(json.stderr).toBe("");
        expect(JSON.parse(json.stdout)).toMatchObject({
          status: "ready",
          budget: { limit: 50, spent: 12, period: "monthly" },
        });
        const reports = fixture.fake.requests.filter((request) => request.path === "/v1/report");
        expect(reports).toHaveLength(3);
        for (const request of reports) {
          expect(request.authorization).toBe(`Bearer ${SEEDED_GATEWAY_TOKEN}`);
          expect(request.team).toBe("team_e2e");
          expect(request.query.get("metered_scope")).toBe("user");
        }
        const budget = fixture.fake.requests.find((request) => request.path === "/ai-gateway/usage-report");
        expect(budget?.query.get("teamId")).toBe("team_e2e");
        expect(budget?.query.get("scope")).toBe("user");

        const text = await runFx(["usage"], { env });
        expect(text.code).toBe(0);
        expect(text.stdout).toContain("Budget        $12.00 of $50.00 this month");
        expect(text.stdout).not.toContain(SEEDED_GATEWAY_TOKEN);
      } finally {
        fixture.stop();
      }
    },
    TIMEOUT,
  );

  test(
    "fx usage keeps its cache in FX_HOME",
    async () => {
      const fixture = usageFixture("fx-e2e-usage-fx-home-");
      const fxHome = join(realpathSync(fixture.root), "profile");
      const env = { ...fixture.env, AI_GATEWAY_API_KEY: "e2e-usage-key", FX_HOME: fxHome };
      try {
        const json = await runFx(["usage", "--json"], { env });
        expect(json.code).toBe(0);
        expect(readdirSync(join(fxHome, "usage-cache")).length).toBeGreaterThan(0);
        expect(existsSync(join(fixture.home, ".fx"))).toBe(false);
      } finally {
        fixture.stop();
      }
    },
    TIMEOUT,
  );

  test(
    "fx usage keeps the last numbers when AI Gateway refuses the sign-in",
    async () => {
      let refuse = false;
      const fixture = usageFixture("fx-e2e-usage-refused-", {
        report: (start, end) =>
          refuse ? new Response("unauthorized", { status: 401 }) : reportRow(start, end),
      });
      const env = { ...fixture.env, AI_GATEWAY_API_KEY: "e2e-usage-key" };
      try {
        expect((await runFx(["usage", "--json"], { env })).code).toBe(0);
        refuse = true;
        // Past the one-minute floor, so the second process fetches again.
        writeUsageClock(fixture.clock, USAGE_NOW_MS + 2 * 60 * 1000);
        const json = await runFx(["usage", "--json"], { env });
        expect(json.code).toBe(1);
        const report = JSON.parse(json.stdout);
        expect(report).toMatchObject({ status: "failed", reason: "refused" });
        expect(report.totals.request_count).toBe(7);
        const text = await runFx(["usage"], { env });
        expect(text.stdout).toContain("Refresh failed: AI Gateway refused this sign-in.");
        expect(text.stdout).toContain("Requests      7");
      } finally {
        fixture.stop();
      }
    },
    TIMEOUT,
  );

  test(
    "fx usage says the team cannot read usage reports when AI Gateway answers 403",
    async () => {
      const fixture = usageFixture("fx-e2e-usage-plan-", {
        report: () => Response.json({ error: { message: "Custom reporting requires a paid plan" } }, { status: 403 }),
      });
      const env = { ...fixture.env, AI_GATEWAY_API_KEY: "e2e-usage-key" };
      try {
        const json = await runFx(["usage", "--json"], { env });
        expect(json.code).toBe(1);
        expect(JSON.parse(json.stdout)).toMatchObject({ status: "failed", reason: "not_available" });
        const text = await runFx(["usage"], { env });
        expect(text.stdout).toContain("Refresh failed: usage reports aren't available for this team.");
        expect(text.stdout).not.toContain("refused this sign-in");
      } finally {
        fixture.stop();
      }
    },
    TIMEOUT,
  );

  test(
    "fx usage shows the Token Pass 5-hour limit and monthly credit, asking for them first",
    async () => {
      const fixture = usageFixture("fx-e2e-usage-token-pass-", { tokenPass: tokenPassCreditsBody() });
      const env = { ...fixture.env, AI_GATEWAY_API_KEY: "e2e-usage-key", TZ: "UTC" };
      try {
        const text = await runFx(["usage"], { env });
        expect(text.code).toBe(0);
        expect(text.stderr).toBe("");
        const lines = text.stdout.split("\n");
        expect(lines.slice(1, 3)).toEqual([
          "Token Pass 5-hour limit: 25% used, resets 17:40 UTC",
          "Token Pass credit:       $3.75 left of $5, resets Nov 1, 2026 00:00 UTC",
        ]);
        expect(text.stdout).toContain("Requests      7");
        // The credits come first, so a refused report cannot stop them; an
        // API key names its own team, so the request names none.
        expect(fixture.fake.requests[0]?.path).toBe("/coding-agent/v1/credits");
        const credits = fixture.fake.requests.filter((request) => request.path === "/coding-agent/v1/credits");
        expect(credits).toHaveLength(1);
        expect(credits[0]!.authorization).toBe("Bearer e2e-usage-key");
        expect(credits[0]!.query.get("teamId")).toBeNull();

        const json = await runFx(["usage", "--json"], { env });
        expect(json.code).toBe(0);
        const report = JSON.parse(json.stdout);
        expect(report).toMatchObject({ schema_version: 2, status: "ready", totals: { request_count: 7 } });
        expect(report.token_pass).toEqual({
          granted: "5",
          remaining: "3.75",
          resets_at: "2026-11-01T00:00:00.000Z",
          window: {
            limit: "1",
            used: "0.25",
            used_percent: 25,
            started_at: "2026-10-12T12:40:00.000Z",
            resets_at: "2026-10-12T17:40:00.000Z",
          },
        });
      } finally {
        fixture.stop();
      }
    },
    TIMEOUT,
  );

  test(
    "fx usage with fx login asks for the team's Token Pass by teamId, before its first request in the window",
    async () => {
      const idle = tokenPassBase({ limit: "1", used: "0", started_at: null, resets_at: null });
      const fixture = usageFixture("fx-e2e-usage-token-pass-member-", { tokenPass: tokenPassCreditsBody(idle) });
      writeSeededFxAuth(fixture.home, "team_e2e", fixture.gateway.baseUrl);
      const env = { ...fixture.env, FX_TEST_OAUTH_ISSUER_URL: fixture.gateway.baseUrl, TZ: "UTC" };
      try {
        const text = await runFx(["usage"], { env });
        expect(text.code).toBe(0);
        expect(text.stdout).toContain("Token Pass 5-hour limit: 0% used, starts with your next request\n");
        const credits = fixture.fake.requests.find((request) => request.path === "/coding-agent/v1/credits");
        expect(credits?.query.get("teamId")).toBe("team_e2e");
        expect(credits?.authorization).toBe(`Bearer ${SEEDED_GATEWAY_TOKEN}`);
        expect(text.stdout).not.toContain(SEEDED_GATEWAY_TOKEN);

        const json = JSON.parse((await runFx(["usage", "--json"], { env })).stdout);
        expect(json.token_pass.window).toEqual({ limit: "1", used: "0", used_percent: 0, started_at: null, resets_at: null });
      } finally {
        fixture.stop();
      }
    },
    TIMEOUT,
  );

  test(
    "fx usage shows only the Token Pass lines each plan and answer allows",
    async () => {
      let answer: object | Response = tokenPassCreditsBody();
      const fixture = usageFixture("fx-e2e-usage-token-pass-cases-", { tokenPass: () => answer });
      const env = { ...fixture.env, AI_GATEWAY_API_KEY: "e2e-usage-key", TZ: "UTC" };
      const monthly = "resets Nov 1, 2026 00:00 UTC";
      const cases: Array<{ name: string; body: object; lines: string[]; json: unknown }> = [
        {
          name: "window used up, and past its limit",
          body: tokenPassCreditsBody(tokenPassBase({ limit: "1", used: "1.2", started_at: "2026-10-12T11:17:00.000Z", resets_at: "2026-10-12T16:17:00.000Z" })),
          lines: ["Token Pass 5-hour limit: 100% used, resets 16:17 UTC", `Token Pass credit:       $3.75 left of $5, ${monthly}`],
          json: { window: { used_percent: 100 } },
        },
        {
          name: "Token Pass Plus, with no window",
          body: tokenPassCreditsBody({ granted: "20", remaining: "18", resets_at: "2026-11-01T00:00:00.000Z", window: null }),
          lines: [`Token Pass credit:       $18.00 left of $20, ${monthly}`],
          json: { granted: "20", window: null },
        },
        {
          name: "monthly credit used up, which hides the window",
          body: tokenPassCreditsBody({ ...tokenPassBase(), remaining: "0" }),
          lines: [`Token Pass credit:       used up, ${monthly}`],
          json: { remaining: "0" },
        },
        {
          name: "an older AI Gateway, with no grant or window",
          body: tokenPassCreditsBody({ remaining: "3.75", resets_at: "2026-11-01T00:00:00.000Z" }),
          lines: [`Token Pass credit:       $3.75 left, ${monthly}`],
          json: { granted: null, window: null },
        },
        // AI Gateway's window while the limit is enforced: it could not read
        // the window, or the pass balance; and a cap of 20% of a $4.99 grant.
        {
          name: "window read failed",
          body: tokenPassCreditsBody(tokenPassBase({ limit: "1", resets_at: null, started_at: null, used: null })),
          lines: ["Token Pass 5-hour limit: - used, reset time unknown", `Token Pass credit:       $3.75 left of $5, ${monthly}`],
          json: { window: { limit: "1", used: null, used_percent: null } },
        },
        {
          name: "balance read failed",
          body: tokenPassCreditsBody(tokenPassBase({ limit: "1", resets_at: "2026-10-12T17:40:00.000Z", started_at: "2026-10-12T12:40:00.000Z", used: null })),
          lines: ["Token Pass 5-hour limit: - used, resets 17:40 UTC", `Token Pass credit:       $3.75 left of $5, ${monthly}`],
          json: { window: { used_percent: null } },
        },
        {
          name: "cap of a $4.99 grant, just short of it",
          body: tokenPassCreditsBody(tokenPassBase({ limit: "0.998", resets_at: "2026-10-12T17:40:00.000Z", started_at: "2026-10-12T12:40:00.000Z", used: "0.9979999999" })),
          lines: ["Token Pass 5-hour limit: 99% used, resets 17:40 UTC", `Token Pass credit:       $3.75 left of $5, ${monthly}`],
          json: { window: { used_percent: 99 } },
        },
        {
          name: "unknown and unsafe values",
          body: tokenPassCreditsBody({
            granted: null,
            remaining: "\u001b]52;c;aGk=\u0007",
            resets_at: "soon\u001b[2K",
            window: { limit: "0", used: "0.5", started_at: null, resets_at: null },
          }),
          lines: ["Token Pass 5-hour limit: - used, reset time unknown", "Token Pass credit:       - left, reset time unknown"],
          json: { granted: null, remaining: null, resets_at: null, window: { limit: "0", used_percent: null } },
        },
      ];
      try {
        for (const item of cases) {
          answer = item.body;
          const text = await runFx(["usage"], { env });
          expect({ name: item.name, code: text.code }).toEqual({ name: item.name, code: 0 });
          const shown = text.stdout.split("\n").filter((line) => line.startsWith("Token Pass"));
          expect({ name: item.name, shown }).toEqual({ name: item.name, shown: item.lines });
          expect(text.stdout).not.toContain("\u001b");
          const json = JSON.parse((await runFx(["usage", "--json"], { env })).stdout);
          expect({ name: item.name, token_pass: json.token_pass }).toMatchObject({ name: item.name, token_pass: item.json });
        }

        // A team without Token Pass gets no Token Pass lines and a null field.
        answer = tokenPassCreditsBody(null);
        const none = await runFx(["usage"], { env });
        expect(none.stdout).not.toContain("Token Pass");
        expect(JSON.parse((await runFx(["usage", "--json"], { env })).stdout).token_pass).toBeNull();
      } finally {
        fixture.stop();
      }
    },
    TIMEOUT,
  );

  test(
    "fx usage shows the Token Pass of a team that cannot read usage reports",
    async () => {
      const fixture = usageFixture("fx-e2e-usage-token-pass-hobby-", {
        report: () => Response.json({ error: { message: "Custom reporting requires a paid plan" } }, { status: 403 }),
        tokenPass: tokenPassCreditsBody(),
      });
      const env = { ...fixture.env, AI_GATEWAY_API_KEY: "e2e-usage-key", TZ: "UTC" };
      try {
        const json = await runFx(["usage", "--json"], { env });
        expect(json.code).toBe(1);
        const report = JSON.parse(json.stdout);
        expect(report).toMatchObject({ status: "failed", reason: "not_available", token_pass: { remaining: "3.75" } });
        const text = await runFx(["usage"], { env });
        const credit = text.stdout.indexOf("Token Pass credit:       $3.75 left of $5");
        const refused = text.stdout.indexOf("Refresh failed: usage reports aren't available for this team.");
        expect(credit).toBeGreaterThan(0);
        expect(refused).toBeGreaterThan(credit);
        expect(text.stdout).toContain("Token Pass 5-hour limit: 25% used, resets 17:40 UTC");
      } finally {
        fixture.stop();
      }
    },
    TIMEOUT,
  );

  test(
    "fx usage still shows the spend when AI Gateway does not answer for Token Pass",
    async () => {
      const fixture = usageFixture("fx-e2e-usage-token-pass-down-", {
        tokenPass: new Response("unavailable", { status: 503 }),
      });
      const env = { ...fixture.env, AI_GATEWAY_API_KEY: "e2e-usage-key" };
      try {
        const json = await runFx(["usage", "--json"], { env });
        expect(json.code).toBe(0);
        const report = JSON.parse(json.stdout);
        expect(report).toMatchObject({ status: "ready", reason: null, token_pass: null, totals: { request_count: 7 } });
        expect(fixture.fake.reportRanges()).toHaveLength(3);
        const text = await runFx(["usage"], { env });
        expect(text.code).toBe(0);
        expect(text.stdout).not.toContain("Token Pass");
        expect(text.stdout).not.toContain("Refresh failed");
      } finally {
        fixture.stop();
      }
    },
    TIMEOUT,
  );

  test(
    "fx usage asks AI Gateway for Token Pass only for an AI Gateway sign-in",
    async () => {
      const fixture = usageFixture("fx-e2e-usage-token-pass-codex-", {
        codex: { usage: codexUsageBody(), profile: codexProfileBody(), breakdown: codexBreakdownBody() },
        tokenPass: tokenPassCreditsBody(),
      });
      writeChatGptLogin(fixture.home, "acct_e2e");
      const env = { ...fixture.env, FX_PROVIDER: "codex", FX_MODEL: "codex-e2e-model" };
      try {
        const json = await runFx(["usage", "--json"], { env });
        expect(json.code).toBe(0);
        expect(JSON.parse(json.stdout)).toMatchObject({ source: "chatgpt", token_pass: null });
        expect(fixture.fake.requests.map((request) => request.path)).not.toContain("/coding-agent/v1/credits");
      } finally {
        fixture.stop();
      }
    },
    TIMEOUT,
  );

  test(
    "fx usage with Codex reads the ChatGPT plan's limits and activity",
    async () => {
      const fixture = usageFixture("fx-e2e-usage-codex-", {
        codex: {
          usage: codexUsageBody(),
          profile: codexProfileBody(),
          breakdown: codexBreakdownBody(),
        },
      });
      writeChatGptLogin(fixture.home, "acct_e2e");
      // Times show in the local zone, fixed here at five and a half hours east of UTC.
      const env = { ...fixture.env, FX_PROVIDER: "codex", FX_MODEL: "codex-e2e-model", TZ: "IST-5:30" };
      try {
        const text = await runFx(["usage", "--period", "today"], { env });
        expect(text.code).toBe(0);
        expect(text.stderr).toBe("");
        expect(text.stdout).toContain("Codex usage from ChatGPT for samdoe, updated 21:00 IST");
        expect(text.stdout).toContain("Tokens        40000 today, 100000 7d, 100000 month, 9000000 lifetime");
        expect(text.stdout).toContain("Share by model (today): gpt-e2e-large fast 70.0%, gpt-e2e-small standard 30.0%");
        expect(text.stdout).toContain("Plan          pro");
        expect(text.stdout).toContain("Credits       12.40");
        expect(text.stdout).toContain("- codex (5h window): 42% used, resets 23:00 IST");
        expect(text.stdout).toContain("- codex (168h window): 18% used");
        const paths = fixture.fake.requests.map((request) => request.path).sort();
        expect(paths).toEqual([
          "/backend-api/wham/profiles/me",
          "/backend-api/wham/usage",
          "/backend-api/wham/usage/daily-token-usage-breakdown",
        ]);
        for (const request of fixture.fake.requests) {
          expect(request.chatgptAccount).toBe("acct_e2e");
          expect(request.authorization?.startsWith("Bearer header.")).toBe(true);
        }
        expect(fixture.fake.reportRanges()).toEqual([]);

        const json = await runFx(["usage", "--json"], { env });
        expect(JSON.parse(json.stdout)).toMatchObject({
          source: "chatgpt",
          status: "ready",
          codex: { plan: "pro" },
        });
      } finally {
        fixture.stop();
      }
    },
    TIMEOUT,
  );

  test(
    "fx usage with Grok reads the plan's allowance and credits",
    async () => {
      const fixture = usageFixture("fx-e2e-usage-grok-", {
        grok: { billing: grokBillingBody(), settings: grokSettingsBody() },
      });
      writeGrokLogin(fixture.home, "acct_grok_e2e");
      // Times show in the local zone; five and a half hours east, the reset moves to the next day.
      const env = { ...fixture.env, FX_PROVIDER: "grok", FX_MODEL: "grok-4.20", TZ: "IST-5:30" };
      try {
        const text = await runFx(["usage"], { env });
        expect(text.code).toBe(0);
        expect(text.stderr).toBe("");
        expect(text.stdout).toContain("Grok usage from xAI, updated 21:00 IST");
        expect(text.stdout).toContain("Plan          SuperGrok Heavy");
        expect(text.stdout).toContain("Used          63% of the weekly allowance, resets Oct 15, 2026 02:00 IST");
        expect(text.stdout).toContain("Credits       $12.50");
        expect(text.stdout).toContain("Pay as you go $3.00 of $100.00 this month");
        expect(fixture.fake.requests.map((request) => request.path).sort()).toEqual(["/billing", "/settings"]);
        for (const request of fixture.fake.requests) {
          expect(request.grokUser).toBe("acct_grok_e2e");
        }
        expect(fixture.fake.requests.find((request) => request.path === "/billing")?.query.get("format"))
          .toBe("credits");

        const json = await runFx(["usage", "--json"], { env });
        expect(JSON.parse(json.stdout)).toMatchObject({ source: "grok", status: "ready" });
      } finally {
        fixture.stop();
      }
    },
    TIMEOUT,
  );

  test(
    "fx usage with Google isolates accounts, rejects empty replies, and reports source google for key mode",
    async () => {
      let answer: object | Response = googleUsageBody();
      const fixture = usageFixture("fx-e2e-usage-google-", {
        google: { usage: () => answer },
      });
      writeGoogleUsageLogin(fixture.home, "sub-google-a", "ya29.account-a");
      const env = { ...fixture.env, FX_PROVIDER: "google", FX_MODEL: "gemini-4-hydrogen", TZ: "UTC" };
      try {
        const text = await runFx(["usage"], { env });
        expect(text.code).toBe(0);
        expect(text.stderr).toBe("");
        expect(text.stdout).toContain("Usage: Google AI Ultra plan, updated 15:30 UTC");
        expect(text.stdout).toContain("5.1% used, 94.9% left this month, resets Nov 1, 2026 07:30 UTC");
        expect(text.stdout).toContain("Share of usage by model");
        expect(text.stdout).toContain("- gemini-4-neon  70%");
        expect(text.stdout).toContain("- gemini-4-hydrogen  30%");
        expect(text.stdout).not.toContain("AI Gateway");
        expect(fixture.fake.requests).toHaveLength(1);
        expect(fixture.fake.requests[0]).toMatchObject({
          path: "/v1alpha:getUsagePerUserQuota",
          authorization: "Bearer ya29.account-a",
          team: null,
          dpop: null,
          apiKey: null,
        });

        const json = await runFx(["usage", "--json"], { env });
        expect(json.code).toBe(0);
        expect(JSON.parse(json.stdout)).toMatchObject({
          kind: "usage",
          schema_version: 2,
          source: "google",
          status: "ready",
          reason: null,
          codex: null,
          grok: null,
          google: {
            remaining_percent: 94.9,
            used_percent: 5.1,
            reset_time: "2026-11-01T07:30:00Z",
            models: [
              { model_id: "gemini-4-neon", used_percent: 70 },
              { model_id: "gemini-4-hydrogen", used_percent: 30 },
            ],
          },
        });

        // Switch to a second Google account whose response is empty: fails closed and never leaks account A.
        writeGoogleUsageLogin(fixture.home, "sub-google-b", "ya29.account-b");
        answer = {};
        const emptyText = await runFx(["usage"], { env });
        expect(emptyText.code).toBe(1);
        expect(emptyText.stdout).toContain("Refresh failed: unexpected Google response.");
        expect(emptyText.stdout).not.toContain("94.9%");
        expect(emptyText.stdout).not.toContain("% used");

        const emptyJson = await runFx(["usage", "--json"], { env });
        expect(emptyJson.code).toBe(1);
        expect(JSON.parse(emptyJson.stdout)).toMatchObject({
          source: "google",
          status: "failed",
          reason: "bad_response",
          google: null,
        });

        // Key mode in an isolated home makes no network request and reports source "google", never "ai_gateway".
        const keyHome = createIsolatedTestHome("fx-e2e-usage-google-key-");
        try {
          const requestsBeforeKey = fixture.fake.requests.length;
          const keyEnv = {
            ...fixture.env,
            HOME: keyHome,
            FX_PROVIDER: "google",
            FX_MODEL: "gemini-4-hydrogen",
            GEMINI_API_KEY: "test-gemini-key",
          };
          const keyText = await runFx(["usage"], { env: keyEnv });
          expect(keyText.code).toBe(1);
          expect(keyText.stdout).toContain("A Gemini API key has no Google AI Ultra plan allowance.");
          expect(keyText.stdout).not.toContain("AI Gateway");

          const keyJson = await runFx(["usage", "--json"], { env: keyEnv });
          expect(keyJson.code).toBe(1);
          expect(JSON.parse(keyJson.stdout)).toMatchObject({
            source: "google",
            status: "unavailable",
            reason: "google_api_key",
            google: null,
          });
          expect(fixture.fake.requests.length).toBe(requestsBeforeKey);
        } finally {
          cleanupIsolatedTestHome(keyHome);
        }
      } finally {
        fixture.stop();
      }
    },
    TIMEOUT,
  );

  test(
    "1874_E2: fx usage keeps cached month on failed day-2 refresh and omits updated/fetched_at_ms when uncached month fails",
    async () => {
      const yesterday = utcDate(USAGE_NOW_MS - DAY_MS);
      let failDay2 = false;
      const fixture = usageFixture("fx-e2e-usage-1874-", {
        report: (from) => {
          if (!failDay2) {
            if (from === yesterday) {
              return [{ model: "provider/yday", request_count: 1, input_tokens: 10, output_tokens: 5, total_cost: 1.0 }];
            }
            if (from === "2026-10-05") {
              return [{ model: "provider/week-cached", request_count: 5, input_tokens: 50, output_tokens: 20, total_cost: 10.0 }];
            }
            if (from === "2026-10-01") {
              return [{ model: "provider/month-cached", request_count: 15, input_tokens: 150, output_tokens: 60, total_cost: 30.0 }];
            }
          } else {
            if (from === today) {
              return [{ model: "provider/today", request_count: 2, input_tokens: 10, output_tokens: 5, total_cost: 0.5 }];
            }
            return new Response("gateway error", { status: 500 });
          }
          return [];
        },
      });
      writeUsageClock(fixture.clock, USAGE_NOW_MS - DAY_MS);
      const env = { ...fixture.env, AI_GATEWAY_API_KEY: "e2e-usage-key" };
      const emptyHome = createIsolatedTestHome();
      try {
        const seed = await runFx(["usage", "--period", "month"], { env });
        expect(seed.code).toBe(0);
        expect(seed.stdout).toContain("provider/month-cached");

        writeUsageClock(fixture.clock, USAGE_NOW_MS);
        failDay2 = true;

        const cachedJson = await runFx(["usage", "--period", "month", "--json"], { env });
        expect(cachedJson.code).toBe(1);
        const cachedParsed = JSON.parse(cachedJson.stdout);
        expect(cachedParsed.status).toBe("failed");
        expect(cachedParsed.totals.spend).toBeCloseTo(30.0, 6);
        expect(cachedParsed.models.map((m: { model: string }) => m.model)).toEqual(["provider/month-cached"]);

        const noCacheEnv = { ...env, HOME: emptyHome };
        const noCacheText = await runFx(["usage", "--period", "month"], { env: noCacheEnv });
        expect(noCacheText.code).toBe(1);
        expect(noCacheText.stdout).not.toContain(", updated ");
        expect(noCacheText.stdout).toContain("Usage (month, UTC) from AI Gateway\n");

        const noCacheJson = await runFx(["usage", "--period", "month", "--json"], { env: noCacheEnv });
        expect(noCacheJson.code).toBe(1);
        const noCacheParsed = JSON.parse(noCacheJson.stdout);
        expect(noCacheParsed.status).toBe("failed");
        expect(noCacheParsed.fetched_at_ms).toBeNull();
      } finally {
        cleanupIsolatedTestHome(emptyHome);
        fixture.stop();
      }
    },
    TIMEOUT,
  );
});

describe("cli: permissions", () => {
  test(
    "fx permissions --json returns valid permissions JSON",
    async () => {
      const home = createIsolatedTestHome();
      try {
        const r = await runFx(["permissions", "--json"], { env: { ...NO_GATEWAY_AUTH, HOME: home } });
        expect(r.code).toBe(0);
        const json = JSON.parse(r.stdout.trim());
        expect(json.kind).toBe("permissions");
        expect(json).toHaveProperty("mode");
        expect(json).toHaveProperty("grant_count");
        expect(json.grant_scope).toBe("session");
        expect(json.runtime_grants_available).toBe(false);
        expect(json.rules_scope).toBe("persistent_config");
        expect(Array.isArray(json.rules)).toBe(true);
        expect(Array.isArray(json.grants)).toBe(true);
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx permissions draws escape bytes in configured rules as text",
    async () => {
      const home = createIsolatedTestHome();
      try {
        // A rule from settings.json, with ESC, a C1 CSI, and a BiDi override.
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        writeFileSync(
          join(home, ".fx", "settings.json"),
          JSON.stringify({ permission: { bash: { "make \u001b]0;t\u0007 \u009b31m\u202ex": "allow" } } }) + "\n",
          { mode: 0o600 },
        );
        const r = await runFx(["permissions"], { env: { ...NO_GATEWAY_AUTH, HOME: home } });
        expect(r.code).toBe(0);
        expect(r.stdout).toContain(" - allow bash -> make \\x1b]0;t\\x07 \\u{009b}31m\\u{202e}x\n");
        for (const raw of ["\u001b", "\u0007", "\u009b", "\u202e"]) expect(r.stdout).not.toContain(raw);
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );
});

describe("cli: doctor", () => {
  test(
    "fx doctor --all --json returns valid doctor JSON",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-doctor-json-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);

        const r = await runFx(["doctor", "--all", "--json"], {
          cwd: realpathSync(workspace),
          env: {
            ...NO_GATEWAY_AUTH,
            FX_DISABLE_KEYCHAIN: "1",
            HOME: realpathSync(home),
          },
          timeoutMs: TIMEOUT,
        });
        expect(r.code).toBe(1);
        const json = JSON.parse(r.stdout.trim());
        expect(json.kind).toBe("doctor");
        expect(Array.isArray(json.checks)).toBe(true);
        expect(json).toHaveProperty("ok_count");
        expect(json).toHaveProperty("warn_count");
        expect(json).toHaveProperty("fail_count");
        expect(json.checks).toContainEqual({
          name: "auth",
          area: "auth",
          status: "fail",
          detail: MISSING_AUTH_MESSAGE,
          fix: "fx login",
        });
        for (const check of json.checks) {
          expect(check).toHaveProperty("name");
          expect(check).toHaveProperty("status");
          expect(check).toHaveProperty("detail");
          expect(["ok", "warn", "fail"]).toContain(check.status);
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx doctor --all --json leaves an empty home unchanged",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-doctor-no-create-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);

        const r = await runFx(["doctor", "--all", "--json"], {
          cwd: realpathSync(workspace),
          env: {
            ...NO_GATEWAY_AUTH,
            FX_DISABLE_KEYCHAIN: "1",
            HOME: realpathSync(home),
          },
          timeoutMs: TIMEOUT,
        });

        expect(r.code).toBe(1);
        expect(JSON.parse(r.stdout.trim()).kind).toBe("doctor");
        expect(existsSync(join(home, ".fx"))).toBe(false);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx doctor sessions --json bounds diagnostics while reporting the cache-free session count",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-doctor-bounded-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        const limit = doctorSessionDiagnosticsLimit();
        const sessionCount = limit + 32;
        for (let i = 0; i < sessionCount; i += 1) {
          writeLegacySession(
            home,
            workspaceRoot,
            `doctor-bounded-${String(i).padStart(3, "0")}`,
            { updatedAtMs: i + 1 },
          );
        }

        expect(existsSync(join(home, ".fx", "sessions", "summary.json"))).toBe(false);

        // No credential here, so the auth check fails.
        const r = await runFx(["doctor", "auth", "sessions", "--json"], {
          cwd: workspaceRoot,
          env: {
            ...NO_GATEWAY_AUTH,
            FX_DISABLE_KEYCHAIN: "1",
            HOME: home,
          },
          timeoutMs: TIMEOUT,
        });

        expect(r.code).toBe(1);
        expect(r.stderr).toBe("");
        expect(r.stdout.length).toBeLessThan(64 * 1024);
        const json = JSON.parse(r.stdout.trim());
        expect(json.kind).toBe("doctor");
        expect(json.checks.length).toBeLessThan(sessionCount);
        expect(json.checks).toEqual(
          expect.arrayContaining([
            expect.objectContaining({
              name: "session",
              status: "warn",
              detail: expect.stringContaining(
                `truncated after ${limit} session director`,
              ),
            }),
            expect.objectContaining({
              name: "sessions",
              status: "ok",
              // Sessions an older fx saved, each converted when first
              // opened (D73).
              detail: expect.stringContaining(
                `${sessionCount} session(s) saved by an older fx`,
              ),
            }),
          ]),
        );
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: logout", () => {
  test(
    "fx logout revokes refresh and access tokens after local deletion",
    async () => {
      const home = mkdtempSync(join(tmpdir(), "fx-e2e-logout-revocation-"));
      const authPath = join(home, ".fx", "auth.json");
      const issuer = startLogoutIssuer([200, 200], authPath);
      try {
        writeSeededFxAuth(home, undefined, issuer.issuerUrl);

        const logout = await runFx(["logout"], {
          env: {
            ...NO_GATEWAY_AUTH,
            HOME: realpathSync(home),
            FX_DISABLE_KEYCHAIN: "1",
          },
        });

        expect(logout.code).toBe(0);
        expect(logout.stdout).toBe("Signed out of fx.\n");
        expect(logout.stderr).toBe("");
        expect(anyFxLoginStored(home)).toBe(false);
        expect(issuer.requests).toEqual([
          { method: "GET", path: "/.well-known/openid-configuration" },
          {
            method: "POST",
            path: "/oauth/revoke",
            tokenTypeHint: "refresh_token",
            validForm: true,
            localSessionPresent: false,
          },
          {
            method: "POST",
            path: "/oauth/revoke",
            tokenTypeHint: "access_token",
            validForm: true,
            localSessionPresent: false,
          },
        ]);
        for (const secret of [
          SEEDED_GATEWAY_TOKEN,
          "seeded-refresh-token",
          issuer.providerDetail,
        ]) {
          expect(logout.stdout).not.toContain(secret);
          expect(logout.stderr).not.toContain(secret);
        }
      } finally {
        issuer.stop();
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx logout warns once and sends no tokens without a revocation endpoint",
    async () => {
      const home = mkdtempSync(join(tmpdir(), "fx-e2e-logout-no-revocation-"));
      const authPath = join(home, ".fx", "auth.json");
      const issuer = startLogoutIssuer([], authPath, null);
      try {
        writeSeededFxAuth(home, undefined, issuer.issuerUrl);

        const logout = await runFx(["logout"], {
          env: {
            ...NO_GATEWAY_AUTH,
            HOME: realpathSync(home),
            FX_DISABLE_KEYCHAIN: "1",
          },
        });

        expect(logout.code).toBe(0);
        expect(logout.stdout).toBe("Signed out of fx.\n");
        expect(logout.stderr).toBe(
          "Warning: signed out locally, but the remote session could not be revoked.\n",
        );
        expect(anyFxLoginStored(home)).toBe(false);
        // No retry could revoke it there, so nothing is kept.
        expect(existsSync(join(home, ".fx", "auth-revocations.json"))).toBe(false);
        expect(issuer.requests).toEqual([
          { method: "GET", path: "/.well-known/openid-configuration" },
        ]);
      } finally {
        issuer.stop();
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx logout warns once and sends no tokens to an invalid revocation endpoint",
    async () => {
      const home = mkdtempSync(join(tmpdir(), "fx-e2e-logout-invalid-revocation-"));
      const authPath = join(home, ".fx", "auth.json");
      const catcher = startRequestCatcher();
      const issuer = startLogoutIssuer([], authPath, catcher.endpoint);
      try {
        writeSeededFxAuth(home, undefined, issuer.issuerUrl);

        const logout = await runFx(["logout"], {
          env: {
            ...NO_GATEWAY_AUTH,
            HOME: realpathSync(home),
            FX_DISABLE_KEYCHAIN: "1",
          },
        });

        expect(logout.code).toBe(0);
        expect(logout.stdout).toBe("Signed out of fx.\n");
        expect(catcher.requests).toEqual([]);
        expect(logout.stderr).toBe(
          "Warning: signed out locally, but the remote session could not be revoked.\n",
        );
        expect(anyFxLoginStored(home)).toBe(false);
        // No retry could revoke it there, so nothing is kept.
        expect(existsSync(join(home, ".fx", "auth-revocations.json"))).toBe(false);
        expect(issuer.requests).toEqual([
          { method: "GET", path: "/.well-known/openid-configuration" },
        ]);
      } finally {
        issuer.stop();
        catcher.stop();
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx logout removes an unsafe saved login and warns that it could not revoke it",
    async () => {
      const home = mkdtempSync(join(tmpdir(), "fx-e2e-logout-rejected-login-"));
      const issuer = startLogoutIssuer([200, 200]);
      const authPath = join(home, ".fx", "auth.json");
      try {
        writeSeededFxAuth(home, undefined, issuer.issuerUrl);
        chmodSync(authPath, 0o644);

        const logout = await runFx(["logout"], {
          env: {
            ...NO_GATEWAY_AUTH,
            HOME: realpathSync(home),
            FX_DISABLE_KEYCHAIN: "1",
          },
        });

        expect(logout.code).toBe(0);
        expect(logout.stdout).toBe("Signed out of fx.\n");
        expect(logout.stderr).toBe(
          "Warning: signed out locally, but the remote session could not be revoked.\n",
        );
        expect(anyFxLoginStored(home)).toBe(false);
        expect(issuer.requests).toEqual([]);
        for (const secret of [
          SEEDED_GATEWAY_TOKEN,
          "seeded-refresh-token",
          issuer.providerDetail,
        ]) {
          expect(logout.stdout).not.toContain(secret);
          expect(logout.stderr).not.toContain(secret);
        }
      } finally {
        issuer.stop();
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx logout fails when the saved login cannot be deleted",
    async () => {
      const home = mkdtempSync(join(tmpdir(), "fx-e2e-logout-delete-failure-"));
      const issuer = startLogoutIssuer([200, 200]);
      const fxDir = join(home, ".fx");
      const authPath = join(fxDir, "auth.json");
      try {
        writeSeededFxAuth(home, undefined, issuer.issuerUrl);
        chmodSync(fxDir, 0o500);

        const env = {
          ...NO_GATEWAY_AUTH,
          HOME: realpathSync(home),
          FX_DISABLE_KEYCHAIN: "1",
        };
        const logout = await runFx(["logout"], { env });
        const status = await runFx(["status", "--json"], { env });

        expect(logout.code).toBe(1);
        expect(logout.stdout).toBe("");
        expect(logout.stderr).toBe(
          "fx logout: failed to durably remove saved fx login\n",
        );
        expect(existsSync(authPath)).toBe(true);
        expect(JSON.parse(status.stdout).auth).toBe("fx login");
        expect(issuer.requests).toEqual([]);
      } finally {
        chmodSync(fxDir, 0o700);
        issuer.stop();
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx logout deletes only the saved login and keeps environment credentials available",
    async () => {
      const home = mkdtempSync(join(tmpdir(), "fx-e2e-logout-env-"));
      const authPath = join(home, ".fx", "auth.json");
      const issuer = startLogoutIssuer([500, 200], authPath);
      const oidcToken = "logout-oidc-token";
      const apiToken = "logout-api-key-token";
      try {
        writeSeededFxAuth(home, undefined, issuer.issuerUrl);
        const env = {
          HOME: realpathSync(home),
          VERCEL_OIDC_TOKEN: oidcToken,
          AI_GATEWAY_API_KEY: apiToken,
          FX_DISABLE_KEYCHAIN: "1",
        };

        const logout = await runFx(["logout"], { env });
        expect(logout.code).toBe(0);
        expect(logout.stdout).toBe("Signed out of fx.\n");
        // The 500 may pass, so fx keeps the tokens to revoke them later.
        expect(logout.stderr).toBe(
          "Warning: signed out locally, but the remote session could not be revoked. fx will try again later.\n",
        );
        expect(anyFxLoginStored(home)).toBe(false);
        expect(issuer.requests).toEqual([
          { method: "GET", path: "/.well-known/openid-configuration" },
          {
            method: "POST",
            path: "/oauth/revoke",
            tokenTypeHint: "refresh_token",
            validForm: true,
            localSessionPresent: false,
          },
          {
            method: "POST",
            path: "/oauth/revoke",
            tokenTypeHint: "access_token",
            validForm: true,
            localSessionPresent: false,
          },
        ]);

        const oidcStatus = await runFx(["status", "--json"], { env });
        const apiEnv = { ...env, VERCEL_OIDC_TOKEN: undefined };
        const apiStatus = await runFx(["status", "--json"], { env: apiEnv });
        // Doctor asks the provider; a refused local port keeps it offline.
        const doctor = await runFx(["doctor", "auth", "--json"], {
          env: { ...apiEnv, FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:9/coding-agent/v1/models" },
        });
        expect(JSON.parse(oidcStatus.stdout)).toMatchObject({
          auth: "VERCEL_OIDC_TOKEN",
          auth_refreshable: false,
        });
        expect(JSON.parse(apiStatus.stdout)).toMatchObject({
          auth: "AI_GATEWAY_API_KEY",
          auth_refreshable: false,
        });
        expect(JSON.parse(doctor.stdout)).toMatchObject({
          auth: "AI_GATEWAY_API_KEY",
          auth_refreshable: false,
        });

        for (const output of [
          logout.stdout,
          logout.stderr,
          oidcStatus.stdout,
          apiStatus.stdout,
          doctor.stdout,
        ]) {
          for (const secret of [
            SEEDED_GATEWAY_TOKEN,
            "seeded-refresh-token",
            oidcToken,
            apiToken,
            issuer.providerDetail,
          ]) {
            expect(output).not.toContain(secret);
          }
        }
      } finally {
        issuer.stop();
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx logout leaves an active API key unchanged when no login exists",
    async () => {
      const home = mkdtempSync(join(tmpdir(), "fx-e2e-logout-no-login-"));
      const apiToken = "logout-existing-api-key";
      try {
        const env = {
          HOME: realpathSync(home),
          VERCEL_OIDC_TOKEN: undefined,
          AI_GATEWAY_API_KEY: apiToken,
          FX_DISABLE_KEYCHAIN: "1",
        };
        const logout = await runFx(["logout"], { env });
        const status = await runFx(["status", "--json"], { env });

        expect(logout.code).toBe(0);
        expect(logout.stdout).toBe("No fx login session found.\n");
        expect(logout.stderr).toBe("");
        expect(JSON.parse(status.stdout)).toMatchObject({
          auth: "AI_GATEWAY_API_KEY",
          auth_refreshable: false,
        });
        expect(logout.stdout).not.toContain(apiToken);
        expect(status.stdout).not.toContain(apiToken);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(platform() !== "darwin")(
    "fx logout leaves the macOS Keychain API key untouched",
    async () => {
      const runId = `${process.pid}-${Date.now()}`;
      const account = `fx-e2e-logout-${runId}`;
      const keychainToken = `vca_fake_logout_key_${runId}`;
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-logout-keychain-"));
      const home = join(root, "home");
      mkdirSync(join(home, "Library"), { recursive: true });
      symlinkSync(
        join(homedir(), "Library", "Keychains"),
        join(home, "Library", "Keychains"),
        "dir",
      );
      const issuer = startLogoutIssuer([200, 200]);

      try {
        const store = spawnSync(
          "/usr/bin/security",
          ["add-generic-password", "-a", account, "-s", KEYCHAIN_SERVICE, "-U", "-w", keychainToken],
          { encoding: "utf8" },
        );
        expect(store.status, store.stderr).toBe(0);
        writeSeededFxAuth(home, undefined, issuer.issuerUrl);

        const env = {
          ...NO_GATEWAY_AUTH,
          HOME: realpathSync(home),
          USER: account,
        };
        const logout = await runFx(["logout"], { env });
        const status = await runFx(["status", "--json"], { env });
        const stored = spawnSync(
          "/usr/bin/security",
          ["find-generic-password", "-a", account, "-s", KEYCHAIN_SERVICE, "-w"],
          { encoding: "utf8", env: { ...process.env, ...env } },
        );

        expect(logout.code).toBe(0);
        expect(logout.stderr).toBe("");
        expect(anyFxLoginStored(home)).toBe(false);
        expect(stored.status).toBe(0);
        expect(stored.stdout.trim()).toBe(keychainToken);
        expect(JSON.parse(status.stdout).auth).not.toBe("fx login");
        expect(logout.stdout).not.toContain(keychainToken);
        expect(status.stdout).not.toContain(keychainToken);
      } finally {
        issuer.stop();
        spawnSync(
          "/usr/bin/security",
          ["delete-generic-password", "-a", account, "-s", KEYCHAIN_SERVICE],
          { encoding: "utf8" },
        );
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  type RevokeReply = { status: number; body?: string; location?: string };
  type RevokePost = {
    method: string;
    token: string | null;
    clientId: string | null;
    hint: string | null;
    localSessionPresent: boolean;
  };
  type RevokeTraceEvent = { status: number; ok: boolean };
  type LogoutTarget = {
    label: string;
    argv: string[];
    seed: (home: string, issuerUrl: string) => void;
    envFor: (revokeUrl: string) => Record<string, string>;
    loginRel: string;
    keptRel: string;
    lockLine: string;
    stdout: string;
    warn: string;
    tokens: string[];
    refreshToken: string;
    hints: Array<string | null>;
    checkStoreEmpty?: boolean;
  };

  const LOGOUT_TARGETS: readonly LogoutTarget[] = [
    {
      label: "codex",
      argv: ["logout", "codex"],
      seed: (home) => writeChatGptLogin(home),
      envFor: (url) => ({ FX_TEST_CHATGPT_REVOKE_URL: url }),
      loginRel: join(".fx", "chatgpt-auth.json"),
      keptRel: join(".fx", "chatgpt-revocations.json"),
      lockLine: "ChatGPT login lock released",
      stdout: "Signed out of Codex.\n",
      warn:
        "fx logout: local Codex session removed, but remote revocation " +
        "could not be confirmed; fx will try again later\n",
      tokens: ["chatgpt-refresh"],
      refreshToken: "chatgpt-refresh",
      hints: ["refresh_token"],
    },
    {
      label: "grok",
      argv: ["logout", "grok"],
      seed: (home) => writeGrokLogin(home),
      envFor: (url) => ({ FX_TEST_GROK_REVOKE_URL: url }),
      loginRel: join(".fx", "grok-auth.json"),
      keptRel: join(".fx", "grok-revocations.json"),
      lockLine: "Grok login lock released",
      stdout: "Signed out of Grok.\n",
      warn:
        "fx logout: local Grok session removed, but remote revocation " +
        "could not be confirmed; fx will try again later\n",
      tokens: ["grok-refresh"],
      refreshToken: "grok-refresh",
      hints: [null],
    },
    {
      label: "fx_login",
      argv: ["logout"],
      seed: (home, issuerUrl) => writeSeededFxAuth(home, undefined, issuerUrl),
      envFor: () => ({}),
      loginRel: join(".fx", "auth.json"),
      keptRel: join(".fx", "auth-revocations.json"),
      lockLine: "fx login lock released",
      stdout: "Signed out of fx.\n",
      warn:
        "Warning: signed out locally, but the remote session could not be revoked. " +
        "fx will try again later.\n",
      tokens: ["seeded-refresh-token", SEEDED_GATEWAY_TOKEN],
      refreshToken: "seeded-refresh-token",
      hints: ["refresh_token", "access_token"],
      checkStoreEmpty: true,
    },
  ];

  function parseRevokeFuzzSeed(): number {
    const raw = process.env.FX_REVOKE_FUZZ_SEED?.trim();
    if (!raw) return 0x7009_2040;
    if (!/^(?:0x[0-9a-f]+|\d+)$/i.test(raw)) {
      throw new Error(`Invalid FX_REVOKE_FUZZ_SEED=${JSON.stringify(raw)}`);
    }
    const parsed = Number.parseInt(raw, 0);
    if (!Number.isSafeInteger(parsed)) {
      throw new Error(`Invalid FX_REVOKE_FUZZ_SEED=${JSON.stringify(raw)}`);
    }
    return parsed >>> 0;
  }

  function parseRevokeTraceEvents(text: string): RevokeTraceEvent[] {
    const re = /^\d+ \[auth\] event=oauth_revoke_result v=1 status=(\d+) ok=(true|false)$/;
    const events: RevokeTraceEvent[] = [];
    for (const line of text.split("\n")) {
      const m = re.exec(line);
      if (m) events.push({ status: Number(m[1]), ok: m[2] === "true" });
      else if (line.includes("oauth_revoke_result")) {
        throw new Error(`malformed revoke trace line: ${line}`);
      }
    }
    return events;
  }

  function readTraceIfPresent(path: string): string {
    return existsSync(path) ? readFileSync(path, "utf8") : "";
  }

  function startRevokeServer(
    replyFor: (attempt: number, issuerUrl: string) => RevokeReply,
    loginPath: string,
  ) {
    const posts: RevokePost[] = [];
    let elsewhereHits = 0;
    const server = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      async fetch(req) {
        const url = new URL(req.url);
        const issuerUrl = `http://127.0.0.1:${server.port}`;
        if (url.pathname === "/.well-known/openid-configuration") {
          return Response.json({
            issuer: issuerUrl,
            device_authorization_endpoint: `${issuerUrl}/oauth/device`,
            token_endpoint: `${issuerUrl}/oauth/token`,
            revocation_endpoint: `${issuerUrl}/revoke`,
          });
        }
        if (url.pathname === "/elsewhere") {
          elsewhereHits += 1;
          return new Response("redirect target", { status: 200 });
        }
        if (url.pathname === "/revoke" && req.method === "POST") {
          const params = new URLSearchParams(await req.text());
          const attempt = posts.length;
          posts.push({
            method: req.method,
            token: params.get("token"),
            clientId: params.get("client_id"),
            hint: params.get("token_type_hint"),
            localSessionPresent: existsSync(loginPath),
          });
          const reply = replyFor(attempt, issuerUrl);
          const headers: Record<string, string> = {};
          if (reply.location) headers.Location = reply.location;
          if (reply.status === 204 || reply.status === 205 || reply.status === 304) {
            return new Response(null, { status: reply.status, headers });
          }
          return new Response(reply.body ?? "", { status: reply.status, headers });
        }
        return new Response("not found", { status: 404 });
      },
    });
    const issuerUrl = `http://127.0.0.1:${server.port}`;
    return {
      issuerUrl,
      revokeUrl: `${issuerUrl}/revoke`,
      posts,
      getElsewhereHits: () => elsewhereHits,
      stop: () => server.stop(true),
    };
  }

  async function startRawClose204Server(loginPath: string) {
    let requests = 0;
    let requestLine = "";
    let localSessionPresent: boolean | null = null;
    const sockets = new Set<{ destroy(): void }>();
    const server = createServer((socket) => {
      sockets.add(socket);
      socket.on("close", () => sockets.delete(socket));
      socket.on("error", () => {});
      let buf = Buffer.alloc(0);
      let responded = false;
      socket.on("data", (chunk) => {
        if (responded) return;
        buf = Buffer.concat([buf, chunk]);
        const headEnd = buf.indexOf("\r\n\r\n");
        if (headEnd === -1) return;
        const head = buf.subarray(0, headEnd).toString("latin1");
        const m = /^content-length:\s*(\d+)/im.exec(head);
        const need = m ? Number(m[1]) : 0;
        if (buf.length < headEnd + 4 + need) return;
        responded = true;
        requests += 1;
        requestLine = head.split("\r\n", 1)[0] ?? "";
        localSessionPresent = existsSync(loginPath);
        socket.end("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n");
      });
    });
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(0, "127.0.0.1", () => {
        server.off("error", reject);
        resolve();
      });
    });
    const addr = server.address();
    if (!addr || typeof addr === "string") throw new Error("unexpected socket address");
    return {
      revokeUrl: `http://127.0.0.1:${addr.port}/revoke`,
      getRequests: () => requests,
      getRequestLine: () => requestLine,
      getLocalSessionPresent: () => localSessionPresent,
      stop: () => {
        for (const s of sockets) s.destroy();
        return new Promise<void>((resolve) => server.close(() => resolve()));
      },
    };
  }

  function logoutEnv(home: string, tracePath: string, extra: Record<string, string>) {
    return {
      ...NO_GATEWAY_AUTH,
      HOME: home,
      FX_DISABLE_KEYCHAIN: "1",
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: "auth",
      ...extra,
    };
  }

  async function runLogoutCase(opts: {
    target: LogoutTarget;
    replies: (issuerUrl: string) => RevokeReply[];
    traceName: string;
    label: string;
  }) {
    const { target, traceName, label } = opts;
    const home = createIsolatedTestHome();
    const realHome = realpathSync(home);
    const loginPath = join(realHome, target.loginRel);
    const keptPath = join(realHome, target.keptRel);
    const tracePath = join(realHome, traceName);
    let planned: RevokeReply[] = [];
    const server = startRevokeServer((attempt, issuerUrl) => {
      planned = opts.replies(issuerUrl);
      return planned[attempt] ?? planned[planned.length - 1]!;
    }, loginPath);
    try {
      planned = opts.replies(server.issuerUrl);
      target.seed(realHome, server.issuerUrl);
      const res = await runFx(target.argv, {
        cwd: realHome,
        env: logoutEnv(realHome, tracePath, target.envFor(server.revokeUrl)),
        timeoutMs: 15_000,
      });
      const trace = readTraceIfPresent(tracePath);
      const events = parseRevokeTraceEvents(trace);
      const ctx =
        `${label} trace=${tracePath} events=${JSON.stringify(events)} ` +
        `stderr=${JSON.stringify(res.stderr)}`;
      const expectedEvents = planned.map((r) => ({
        status: r.status,
        ok: r.status >= 200 && r.status <= 299,
      }));
      const allOk = expectedEvents.every((e) => e.ok);

      expect(res.code, ctx).toBe(0);
      expect(res.stdout, ctx).toBe(target.stdout);
      expect(existsSync(loginPath), ctx).toBe(false);
      if (target.checkStoreEmpty) expect(anyFxLoginStored(realHome), ctx).toBe(false);
      expect(server.posts.length, ctx).toBe(target.hints.length);
      expect(server.getElsewhereHits(), ctx).toBe(0);
      for (let i = 0; i < target.hints.length; i += 1) {
        const post = server.posts[i]!;
        expect(post.localSessionPresent, ctx).toBe(false);
        expect(post.hint, ctx).toBe(target.hints[i] ?? null);
        expect(post.token, ctx).toBe(target.tokens[i]!);
        expect(Boolean(post.clientId), ctx).toBe(true);
      }
      expect(trace, ctx).toContain(target.lockLine);
      expect(res.stderr, ctx).toBe(allOk ? "" : target.warn);
      expect(existsSync(keptPath), ctx).toBe(!allOk);
      if (!allOk) {
        expect(readFileSync(keptPath, "utf8"), ctx).toContain(target.refreshToken);
      }
      for (const secret of target.tokens) {
        expect(res.stdout, ctx).not.toContain(secret);
        expect(res.stderr, ctx).not.toContain(secret);
        expect(trace, ctx).not.toContain(secret);
      }
      expect(events, ctx).toEqual(expectedEvents);
    } finally {
      server.stop();
      cleanupIsolatedTestHome(home);
    }
  }

  test(
    "revocation accepts 2xx statuses including 204 and rejects non-2xx",
    async () => {
      for (const target of LOGOUT_TARGETS) {
        for (const status of [204, 200, 400, 500]) {
          await runLogoutCase({
            target,
            replies: () => target.hints.map(() => ({ status })),
            traceName: `${target.label}-${status}.log`,
            label: `${target.label}:${status}`,
          });
        }
      }
      const fxTarget = LOGOUT_TARGETS.find((t) => t.label === "fx_login")!;
      for (const pair of [[200, 204], [204, 400]] as const) {
        await runLogoutCase({
          target: fxTarget,
          replies: () => [{ status: pair[0] }, { status: pair[1] }],
          traceName: `fx-mixed-${pair[0]}-${pair[1]}.log`,
          label: `fx_login:${pair[0]}/${pair[1]}`,
        });
      }
      const codex = LOGOUT_TARGETS.find((t) => t.label === "codex")!;
      await runLogoutCase({
        target: codex,
        replies: (issuer) => [{ status: 307, location: `${issuer}/elsewhere` }],
        traceName: "codex-307.log",
        label: "codex:307",
      });

      const rawHome = createIsolatedTestHome();
      const rawReal = realpathSync(rawHome);
      const rawLogin = join(rawReal, codex.loginRel);
      const rawKept = join(rawReal, codex.keptRel);
      const rawTrace = join(rawReal, "codex-raw-204.log");
      const rawServer = await startRawClose204Server(rawLogin);
      try {
        codex.seed(rawReal, "");
        const res = await runFx(codex.argv, {
          cwd: rawReal,
          env: logoutEnv(rawReal, rawTrace, codex.envFor(rawServer.revokeUrl)),
          timeoutMs: 15_000,
        });
        const trace = readTraceIfPresent(rawTrace);
        const events = parseRevokeTraceEvents(trace);
        const ctx =
          `codex:raw204 trace=${rawTrace} events=${JSON.stringify(events)} ` +
          `stderr=${JSON.stringify(res.stderr)}`;
        expect(res.code, ctx).toBe(0);
        expect(res.stdout, ctx).toBe(codex.stdout);
        expect(res.stderr, ctx).toBe("");
        expect(existsSync(rawLogin), ctx).toBe(false);
        expect(existsSync(rawKept), ctx).toBe(false);
        expect(rawServer.getRequests(), ctx).toBe(1);
        expect(rawServer.getRequestLine(), ctx).toMatch(/^POST \/revoke HTTP\/1\.[01]$/);
        expect(rawServer.getLocalSessionPresent(), ctx).toBe(false);
        expect(events, ctx).toEqual([{ status: 204, ok: true }]);
        expect(trace, ctx).not.toContain(codex.refreshToken);
      } finally {
        await rawServer.stop();
        cleanupIsolatedTestHome(rawHome);
      }

      const retryHome = createIsolatedTestHome();
      const retryReal = realpathSync(retryHome);
      const retryLogin = join(retryReal, codex.loginRel);
      const retryKept = join(retryReal, codex.keptRel);
      const t1 = join(retryReal, "codex-retry-1.log");
      const t2 = join(retryReal, "codex-retry-2.log");
      const retryServer = startRevokeServer(
        (attempt) => ({ status: attempt === 0 ? 503 : 204 }),
        retryLogin,
      );
      try {
        codex.seed(retryReal, "");
        const r1 = await runFx(codex.argv, {
          cwd: retryReal,
          env: logoutEnv(retryReal, t1, codex.envFor(retryServer.revokeUrl)),
          timeoutMs: 15_000,
        });
        const raw1 = readTraceIfPresent(t1);
        const e1 = parseRevokeTraceEvents(raw1);
        const c1 =
          `codex:retry1 trace=${t1} events=${JSON.stringify(e1)} ` +
          `stderr=${JSON.stringify(r1.stderr)}`;
        expect(r1.code, c1).toBe(0);
        expect(r1.stdout, c1).toBe(codex.stdout);
        expect(r1.stderr, c1).toBe(codex.warn);
        expect(existsSync(retryKept), c1).toBe(true);
        expect(e1, c1).toEqual([{ status: 503, ok: false }]);
        expect(raw1, c1).not.toContain(codex.tokens[0]!);

        const r2 = await runFx(codex.argv, {
          cwd: retryReal,
          env: logoutEnv(retryReal, t2, codex.envFor(retryServer.revokeUrl)),
          timeoutMs: 15_000,
        });
        const raw2 = readTraceIfPresent(t2);
        const e2 = parseRevokeTraceEvents(raw2);
        const c2 =
          `codex:retry2 trace=${t2} events=${JSON.stringify(e2)} ` +
          `stderr=${JSON.stringify(r2.stderr)}`;
        expect(r2.code, c2).toBe(0);
        expect(r2.stdout, c2).toBe("No Codex login session found.\n");
        expect(r2.stderr, c2).toBe("");
        expect(existsSync(retryKept), c2).toBe(false);
        expect(retryServer.posts.length, c2).toBe(2);
        expect(e2, c2).toEqual([{ status: 204, ok: true }]);
        expect(raw2, c2).not.toContain(codex.tokens[0]!);
      } finally {
        retryServer.stop();
        cleanupIsolatedTestHome(retryHome);
      }
    },
    60_000,
  );

  test(
    "revocation fuzz status outcomes and trace invariants",
    async () => {
      const seed = parseRevokeFuzzSeed();
      const rng = new SeededRng(seed);
      const pinned = [204, 200, 201, 205, 299, 300, 301, 302, 304, 307, 400, 500, 599];
      const bodies = ["", "{}", '{"error":"invalid_grant"}', "plain"];
      const statuses = [...pinned];
      while (statuses.length < 24) {
        statuses.push(rng.chance(0.5) ? rng.int(200, 299) : rng.int(300, 599));
      }
      let non200TwoXx = 0;
      let nonTwoXx = 0;
      for (let i = 0; i < statuses.length; i += 1) {
        const status = statuses[i]!;
        const target = LOGOUT_TARGETS[i < 3 ? i : rng.int(0, 2)]!;
        const body = bodies[rng.int(0, bodies.length - 1)]!;
        if (status >= 200 && status <= 299) {
          if (status !== 200) non200TwoXx += 1;
        } else {
          nonTwoXx += 1;
        }
        await runLogoutCase({
          target,
          replies: (issuer) =>
            target.hints.map(() => ({
              status,
              body,
              location: status >= 300 && status <= 399 ? `${issuer}/elsewhere` : undefined,
            })),
          traceName: `fuzz-${i}-${status}.log`,
          label: `seed=0x${seed.toString(16)} trial=${i} target=${target.label} status=${status}`,
        });
      }
      expect(non200TwoXx).toBeGreaterThan(0);
      expect(nonTwoXx).toBeGreaterThan(0);
    },
    60_000,
  );

  test(
    "pending revocation retries 500 then 200, unblocks future-pinned lease, and keeps 0.0.21 files",
    async () => {
      // 1. 500 then 200 retry preserves 0.0.21 api-key and settings.json.
      {
        const home = createIsolatedTestHome();
        const realHome = realpathSync(home);
        const fxDir = join(realHome, ".fx");
        const apiKeyPath = join(fxDir, "api-key");
        const settingsPath = join(fxDir, "settings.json");
        const keptPath = join(fxDir, "auth-revocations.json");
        const tracePath = join(realHome, "pending-retry.log");
        const apiKeyValue = "vck_saved_0021_key";
        const settingsValue = JSON.stringify({ provider: "gateway" }) + "\n";
        const server = startRevokeServer(
          (attempt) => ({ status: attempt < 2 ? 500 : 200 }),
          join(fxDir, "auth.json"),
        );
        try {
          writeSeededFxAuth(realHome, undefined, server.issuerUrl);
          writeFileSync(apiKeyPath, apiKeyValue, { mode: 0o600 });
          chmodSync(apiKeyPath, 0o600);
          writeFileSync(settingsPath, settingsValue, { mode: 0o600 });
          chmodSync(settingsPath, 0o600);

          const r1 = await runFx(["logout"], {
            cwd: realHome,
            env: logoutEnv(realHome, tracePath, {}),
            timeoutMs: TIMEOUT,
          });
          const ctx1 = `r1 trace=${tracePath} stderr=${JSON.stringify(r1.stderr)}`;
          expect(r1.code, ctx1).toBe(0);
          expect(anyFxLoginStored(realHome), ctx1).toBe(false);
          expect(existsSync(keptPath), ctx1).toBe(true);
          expect(lstatSync(keptPath).mode & 0o777, ctx1).toBe(0o600);
          expect(readFileSync(keptPath, "utf8"), ctx1).toContain("seeded-refresh-token");
          expect(readFileSync(apiKeyPath, "utf8"), ctx1).toBe(apiKeyValue);
          expect(readFileSync(settingsPath, "utf8"), ctx1).toBe(settingsValue);

          const r2 = await runFx(["logout"], {
            cwd: realHome,
            env: logoutEnv(realHome, tracePath, {}),
            timeoutMs: TIMEOUT,
          });
          const ctx2 = `r2 trace=${tracePath} stderr=${JSON.stringify(r2.stderr)}`;
          expect(r2.code, ctx2).toBe(0);
          expect(existsSync(keptPath), ctx2).toBe(false);
          expect(server.posts.length, ctx2).toBe(4);
          expect(readFileSync(apiKeyPath, "utf8"), ctx2).toBe(apiKeyValue);
          expect(readFileSync(settingsPath, "utf8"), ctx2).toBe(settingsValue);
        } finally {
          server.stop();
          cleanupIsolatedTestHome(home);
        }
      }

      // 2. Unrelated pending revocation leaves a 0.0.21 saved login untouched.
      {
        const home = createIsolatedTestHome();
        const realHome = realpathSync(home);
        const fxDir = join(realHome, ".fx");
        const apiKeyPath = join(fxDir, "api-key");
        const settingsPath = join(fxDir, "settings.json");
        const authKeptPath = join(fxDir, "auth-revocations.json");
        const googleKeptPath = join(fxDir, "google-revocations.json");
        const tracePath = join(realHome, "pending-unrelated.log");
        const server = startRevokeServer(() => ({ status: 200 }), join(fxDir, "google-auth.json"));
        try {
          writeSeededFxAuth(realHome, "team_saved_0021", server.issuerUrl);
          writeFileSync(apiKeyPath, "vck_unrelated_key", { mode: 0o600 });
          chmodSync(apiKeyPath, 0o600);
          writeFileSync(settingsPath, "{}\n", { mode: 0o600 });
          chmodSync(settingsPath, 0o600);
          writeFileSync(
            authKeptPath,
            JSON.stringify({
              version: 1,
              entries: [{
                saved_at_ms: Date.now() - 60_000,
                refresh_token: "other-account-refresh",
                access_token: "other-account-access",
                issuer: server.issuerUrl,
                client_id: "test-client",
              }],
            }) + "\n",
            { mode: 0o600 },
          );
          chmodSync(authKeptPath, 0o600);
          writeFileSync(
            googleKeptPath,
            JSON.stringify({
              version: 1,
              entries: [{ saved_at_ms: Date.now() - 60_000, refresh_token: "1//other-google-refresh" }],
            }) + "\n",
            { mode: 0o600 },
          );
          chmodSync(googleKeptPath, 0o600);

          const status = await runFx(["status", "--json"], {
            cwd: realHome,
            env: logoutEnv(realHome, tracePath, {}),
            timeoutMs: TIMEOUT,
          });
          expect(status.code, `status trace=${tracePath}`).toBe(0);
          expect(anyFxLoginStored(realHome)).toBe(true);

          const gLogout = await runFx(["logout", "google"], {
            cwd: realHome,
            env: logoutEnv(realHome, tracePath, { FX_TEST_GOOGLE_REVOKE_URL: server.revokeUrl }),
            timeoutMs: TIMEOUT,
          });
          const gCtx = `google-logout trace=${tracePath} stderr=${JSON.stringify(gLogout.stderr)}`;
          expect(gLogout.code, gCtx).toBe(0);
          expect(existsSync(googleKeptPath), gCtx).toBe(false);
          expect(server.posts.map((p) => p.token), gCtx).toEqual(["1//other-google-refresh"]);
          expect(anyFxLoginStored(realHome), gCtx).toBe(true);
          expect(readFileSync(apiKeyPath, "utf8"), gCtx).toBe("vck_unrelated_key");
          expect(readFileSync(settingsPath, "utf8"), gCtx).toBe("{}\n");
          expect(existsSync(authKeptPath), gCtx).toBe(true);
        } finally {
          server.stop();
          cleanupIsolatedTestHome(home);
        }
      }

      // 3. Future-pinned lease is retried immediately while an in-cap lease is respected.
      {
        const home = createIsolatedTestHome();
        const realHome = realpathSync(home);
        const fxDir = join(realHome, ".fx");
        mkdirSync(fxDir, { recursive: true, mode: 0o700 });
        chmodSync(fxDir, 0o700);
        const keptPath = join(fxDir, "auth-revocations.json");
        const apiKeyPath = join(fxDir, "api-key");
        const tracePath = join(realHome, "pending-lease-cap.log");
        const server = startRevokeServer(() => ({ status: 200 }), join(fxDir, "auth.json"));
        try {
          const now = Date.now();
          writeFileSync(apiKeyPath, "vck_lease_key", { mode: 0o600 });
          chmodSync(apiKeyPath, 0o600);
          writeFileSync(
            keptPath,
            JSON.stringify({
              version: 1,
              entries: [
                {
                  saved_at_ms: now - 10_000,
                  refresh_token: "pinned-refresh",
                  access_token: "pinned-access",
                  issuer: server.issuerUrl,
                  client_id: "test-client",
                  sender_pid: process.pid,
                  sending_until_ms: now + 3_600_000,
                },
                {
                  saved_at_ms: now - 5_000,
                  refresh_token: "active-refresh",
                  access_token: "active-access",
                  issuer: server.issuerUrl,
                  client_id: "test-client",
                  sender_pid: process.pid,
                  sending_until_ms: now + 60_000,
                },
              ],
            }) + "\n",
            { mode: 0o600 },
          );
          chmodSync(keptPath, 0o600);

          const res = await runFx(["logout"], {
            cwd: realHome,
            env: logoutEnv(realHome, tracePath, {}),
            timeoutMs: TIMEOUT,
          });
          const ctx = `lease-cap trace=${tracePath} posts=${JSON.stringify(server.posts)} stderr=${JSON.stringify(res.stderr)}`;
          expect(res.code, ctx).toBe(0);
          expect(server.posts.map((p) => p.token), ctx).toEqual(["pinned-refresh", "pinned-access"]);
          expect(existsSync(keptPath), ctx).toBe(true);
          expect(readFileSync(keptPath, "utf8"), ctx).toContain("active-refresh");
          expect(readFileSync(keptPath, "utf8"), ctx).not.toContain("pinned-refresh");
          expect(readFileSync(apiKeyPath, "utf8"), ctx).toBe("vck_lease_key");
        } finally {
          server.stop();
          cleanupIsolatedTestHome(home);
        }
      }
    },
    TIMEOUT,
  );

  test(
    "pending revocation fuzz retry and lease cap across 20 trials",
    async () => {
      const seed = 0x4b45_5054;
      const rng = new SeededRng(seed);
      const leaseKinds = ["none", "expired", "within_cap", "future_pinned", "huge"] as const;
      for (let trial = 0; trial < 20; trial += 1) {
        const home = createIsolatedTestHome();
        const realHome = realpathSync(home);
        const fxDir = join(realHome, ".fx");
        mkdirSync(fxDir, { recursive: true, mode: 0o700 });
        chmodSync(fxDir, 0o700);
        const keptPath = join(fxDir, "auth-revocations.json");
        const markerPath = join(fxDir, "auth-revocations.keychain");
        const apiKeyPath = join(fxDir, "api-key");
        const tracePath = join(realHome, `pending-fuzz-${trial}.log`);
        const leaseKind = leaseKinds[trial < leaseKinds.length ? trial : rng.int(0, leaseKinds.length - 1)]!;
        const failFirst = rng.chance(0.5);
        const writeStaleMarker = rng.chance(0.5);
        const writeApiKey = rng.chance(0.5);
        const steps = [
          `trial=${trial}`,
          `lease=${leaseKind}`,
          `failFirst=${failFirst}`,
          `marker=${writeStaleMarker}`,
          `apiKey=${writeApiKey}`,
        ];
        let failOnce = failFirst;
        const server = startRevokeServer(() => {
          if (failOnce) {
            failOnce = false;
            return { status: 500 };
          }
          return { status: 200 };
        }, join(fxDir, "auth.json"));
        try {
          const now = Date.now();
          const entry: Record<string, unknown> = {
            saved_at_ms: now - 10_000,
            refresh_token: `fuzz-refresh-${trial}`,
            access_token: `fuzz-access-${trial}`,
            issuer: server.issuerUrl,
            client_id: "test-client",
          };
          if (leaseKind === "expired") {
            entry.sender_pid = process.pid;
            entry.sending_until_ms = now - 5_000;
          } else if (leaseKind === "within_cap") {
            entry.sender_pid = process.pid;
            entry.sending_until_ms = now + 60_000;
          } else if (leaseKind === "future_pinned") {
            entry.sender_pid = process.pid;
            entry.sending_until_ms = now + 3_600_000;
          } else if (leaseKind === "huge") {
            entry.sender_pid = process.pid;
            entry.sending_until_ms = Number.MAX_SAFE_INTEGER;
          }
          writeFileSync(keptPath, JSON.stringify({ version: 1, entries: [entry] }) + "\n", { mode: 0o600 });
          chmodSync(keptPath, 0o600);
          if (writeStaleMarker) {
            writeFileSync(markerPath, "1\n", { mode: 0o600 });
            chmodSync(markerPath, 0o600);
          }
          const keyVal = `vck_fuzz_key_${trial}`;
          if (writeApiKey) {
            writeFileSync(apiKeyPath, keyVal, { mode: 0o600 });
            chmodSync(apiKeyPath, 0o600);
          }

          const env = logoutEnv(realHome, tracePath, {});
          const r1 = await runFx(["logout"], { cwd: realHome, env, timeoutMs: TIMEOUT });
          steps.push(`r1.code=${r1.code}`, `posts1=${server.posts.length}`);
          const ctx = `seed=0x${seed.toString(16)} steps=${JSON.stringify(steps)} trace=${tracePath}`;
          expect(r1.code, ctx).toBe(0);
          if (leaseKind === "within_cap") {
            expect(server.posts.length, ctx).toBe(0);
            expect(existsSync(keptPath), ctx).toBe(true);
          } else if (failFirst) {
            expect(server.posts.length, ctx).toBe(2);
            expect(existsSync(keptPath), ctx).toBe(true);
            const r2 = await runFx(["logout"], { cwd: realHome, env, timeoutMs: TIMEOUT });
            steps.push(`r2.code=${r2.code}`, `posts2=${server.posts.length}`);
            const ctx2 = `seed=0x${seed.toString(16)} steps=${JSON.stringify(steps)} trace=${tracePath}`;
            expect(r2.code, ctx2).toBe(0);
            expect(server.posts.length, ctx2).toBe(4);
            expect(existsSync(keptPath), ctx2).toBe(false);
          } else {
            expect(server.posts.length, ctx).toBe(2);
            expect(existsSync(keptPath), ctx).toBe(false);
          }
          if (writeApiKey) expect(readFileSync(apiKeyPath, "utf8"), ctx).toBe(keyVal);
        } finally {
          server.stop();
          cleanupIsolatedTestHome(home);
        }
      }
    },
    60_000,
  );
});

describe("cli: setup", () => {
  test(
    "fx --provider with a bad name lists the built-in providers, Google second",
    async () => {
      const r = await runFx(["--provider", "bad!", "ask", "hi"], { env: { ...NO_GATEWAY_AUTH } });
      expect(r.code).toBe(2);
      expect(r.stdout).toBe("");
      expect(r.stderr.split("\n")[0]).toBe("fx: --provider accepts gateway, google, codex, grok, or a configured provider name");
    },
    TIMEOUT,
  );

  test(
    "fx setup is removed: it exits 2 and names fx login vercel --api-key",
    async () => {
      const r = await runFx(["setup", "--anything"], {
        env: { ...NO_GATEWAY_AUTH, FX_DISABLE_KEYCHAIN: "1" },
      });
      expect(r.code).toBe(2);
      expect(r.stdout).toBe("");
      expect(r.stderr).toBe("fx: fx setup was removed; use fx login vercel --api-key\n");
    },
    TIMEOUT,
  );

  test(
    "fx login --api-key pastes a key and is only for vercel and google",
    async () => {
      for (const args of [["login", "--api-key"], ["login", "vercel", "--api-key"]]) {
        const disabled = await runFx(args, { env: { ...NO_GATEWAY_AUTH, FX_DISABLE_KEYCHAIN: "1" } });
        expect(disabled.code).toBe(1);
        expect(disabled.stdout).toBe("");
        expect(disabled.stderr).toBe("fx login: an interactive terminal is required to paste an API key\n");
      }

      const noTerminal = await runFx(["login", "--api-key"], { env: { ...NO_GATEWAY_AUTH } });
      expect(noTerminal.code).toBe(1);
      expect(noTerminal.stderr).toBe("fx login: an interactive terminal is required to paste an API key\n");

      const usage = "usage: fx login [vercel|google|codex|grok] [--api-key]\n";
      const cases: [string[], string][] = [
        [["login", "codex", "--api-key"], "fx login: --api-key works only with vercel or google\n"],
        [["login", "--bogus"], "fx login: unknown flag --bogus\n" + usage],
        [["login", "vercel", "codex"], usage],
      ];
      for (const [args, stderr] of cases) {
        const r = await runFx(args, { env: { ...NO_GATEWAY_AUTH } });
        expect(r.code).toBe(2);
        expect(r.stdout).toBe("");
        expect(r.stderr).toBe(stderr);
      }
    },
    TIMEOUT,
  );

  test(
    "fx setup never invokes the configured Vercel CLI",
    async () => {
      const runId = `${process.pid}-${Date.now()}`;
      const fakeDir = mkdtempSync(join(tmpdir(), "fx-e2e-vercel-cli-"));
      const fakeCli = join(fakeDir, "vc");
      const invocationLog = join(fakeDir, "invoked");

      writeFileSync(
        fakeCli,
        `#!/bin/sh
set -eu
printf '%s\\n' invoked > '${invocationLog}'
exit 99
`,
        { mode: 0o700 },
      );

      try {
        const r = await runFx(["setup"], {
          env: {
            ...NO_GATEWAY_AUTH,
            USER: `fx-e2e-setup-${runId}`,
            FX_VERCEL_CLI_PATH: fakeCli,
          },
          timeoutMs: TIMEOUT,
        });
        expect(r.code).toBe(2);
        expect(r.stdout).toBe("");
        expect(r.stderr).toBe("fx: fx setup was removed; use fx login vercel --api-key\n");
        expect(existsSync(invocationLog)).toBe(false);
      } finally {
        rmSync(fakeDir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

// The file backend is only selected off macOS, so these run on Linux CI.
describe("cli: stored key file backend", () => {
  test.skipIf(platform() === "darwin")(
    "a 0600 key file resolves, and a loosened one is refused rather than reported absent",
    async () => {
      const home = mkdtempSync(join(tmpdir(), "fx-stored-key-file-"));
      const fxDir = join(home, ".fx");
      mkdirSync(fxDir, { recursive: true, mode: 0o700 });
      chmodSync(fxDir, 0o700);
      const keyPath = join(fxDir, "api-key");
      writeFileSync(keyPath, "vca_file_backend_key", { mode: 0o600 });
      chmodSync(keyPath, 0o600);
      const env = { ...NO_GATEWAY_AUTH, HOME: realpathSync(home) };

      try {
        const readable = await runFx(["status", "--json"], { env });
        expect(readable.code).toBe(0);
        const readableJson = JSON.parse(readable.stdout);
        expect(readableJson.auth).toBe("stored API key (profile file)");
        expect(readableJson.auth_help).toBeUndefined();
        expect(readable.stdout).not.toContain("vca_file_backend_key");

        chmodSync(keyPath, 0o644);
        const refused = await runFx(["status", "--json"], { env });
        expect(refused.code).toBe(0);
        const refusedJson = JSON.parse(refused.stdout);
        expect(refusedJson.auth).toBe("missing");
        // Refusal must not read as absence.
        expect(refusedJson.auth_help).toContain("could not read the stored API key");
        expect(refusedJson.auth_help).not.toBe(MISSING_AUTH_MESSAGE);

        rmSync(keyPath);
        const absent = await runFx(["status", "--json"], { env });
        const absentJson = JSON.parse(absent.stdout);
        expect(absentJson.auth).toBe("missing");
        expect(absentJson.auth_help).toBe(MISSING_AUTH_MESSAGE);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(platform() === "darwin")(
    "a key file with another hard link is refused, and fx status names the file and the fix without its content",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-stored-key-linked-")));
      const fxDir = join(home, ".fx");
      mkdirSync(fxDir, { recursive: true, mode: 0o700 });
      chmodSync(fxDir, 0o700);
      const sentinel = "fxsentinel-d4-e2e-linked-key";
      const keyPath = join(fxDir, "api-key");
      writeFileSync(keyPath, sentinel, { mode: 0o600 });
      chmodSync(keyPath, 0o600);
      const otherLink = join(home, "backup-of-api-key");
      linkSync(keyPath, otherLink);
      const gateway = startFakeGateway([fakeGatewayFinalText("LINKED_KEY_MUST_NOT_ANSWER")]);
      const env = {
        ...NO_GATEWAY_AUTH,
        HOME: home,
        FX_DISABLE_KEYCHAIN: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      };

      try {
        const status = await runFx(["status", "--json"], { env });
        expect(status.code, status.stderr).toBe(0);
        const statusJson = JSON.parse(status.stdout);
        expect(statusJson.auth).toBe("missing");
        expect(statusJson.auth_help).toContain("~/.fx/api-key has another hard link, so fx does not read it. Remove the other link, then try again.");
        expect(statusJson.auth_help).not.toContain("chmod");

        const ask = await runFx(["ask", "--json", "--no-save", "hello"], { env });
        expect(ask.code, ask.stderr).toBe(1);
        expect(JSON.parse(ask.stdout).error).toBe("CredentialStorageUnavailable");
        expect(gateway.requests).toHaveLength(0);
        for (const output of [status.stdout, status.stderr, ask.stdout, ask.stderr]) expect(output).not.toContain(sentinel);

        // With the other link gone the key is used again.
        rmSync(otherLink);
        const fixed = await runFx(["status", "--json"], { env });
        expect(JSON.parse(fixed.stdout).auth).toBe("stored API key (profile file)");
      } finally {
        gateway.stop();
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(platform() === "darwin")(
    "fx status names each refused key file by its real place, also with FX_HOME outside HOME, with the fix for its cause",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-refused-place-home-")));
      const outside = realpathSync(mkdtempSync(join(tmpdir(), "fx-refused-place-profile-")));
      const sentinel = "fxsentinel-f5001-e2e-place";
      try {
        for (const fxHome of [undefined, join(outside, "fx-profile")]) {
          const fxDir = fxHome ?? join(home, ".fx");
          const shown = fxHome ?? "~/.fx";
          const env = { ...NO_GATEWAY_AUTH, HOME: home, FX_DISABLE_KEYCHAIN: "1", ...(fxHome ? { FX_HOME: fxHome } : {}) };
          const cases: Array<{ name: string; setup: (path: string) => void; settings?: object; want: (place: string) => string }> = [
            { name: "api-key", setup: (path) => { writeFileSync(path, sentinel, { mode: 0o600 }); chmodSync(path, 0o644); }, want: (place) => `fx could not read the stored API key: ${place} is open to other users, so fx does not read it. Run \`chmod 600 ${place}\`, then try again.` },
            { name: "api-key", setup: (path) => { writeFileSync(join(home, "real-key"), sentinel, { mode: 0o600 }); symlinkSync(join(home, "real-key"), path); }, want: (place) => `fx could not read the stored API key: ${place} is not a plain file, so fx does not read it. Replace it with the real file, then try again.` },
            { name: "api-key", setup: (path) => mkdirSync(path), want: (place) => `fx could not read the stored API key: ${place} is not a plain file, so fx does not read it. Replace it with the real file, then try again.` },
            { name: "gemini-api-key", settings: { experimental: { google: true }, provider: "google" }, setup: (path) => { writeFileSync(path, sentinel, { mode: 0o600 }); linkSync(path, join(home, "other-link")); }, want: (place) => `fx could not read the saved Gemini API key: ${place} has another hard link, so fx does not read it. Remove the other link, then try again.` },
          ];
          for (const testCase of cases) {
            rmSync(fxDir, { recursive: true, force: true });
            rmSync(join(home, "real-key"), { force: true });
            rmSync(join(home, "other-link"), { force: true });
            mkdirSync(fxDir, { recursive: true, mode: 0o700 });
            chmodSync(fxDir, 0o700);
            if (testCase.settings) writeFileSync(join(fxDir, "settings.json"), JSON.stringify(testCase.settings));
            testCase.setup(join(fxDir, testCase.name));
            const status = await runFx(["status", "--json"], { env });
            expect(status.code, status.stderr).toBe(0);
            const help = JSON.parse(status.stdout).auth_help;
            expect(help).toContain(testCase.want(`${shown}/${testCase.name}`));
            if (fxHome) expect(help).not.toContain("~/.fx");
            expect(`${status.stdout}${status.stderr}`).not.toContain(sentinel);
          }
        }
      } finally {
        rmSync(home, { recursive: true, force: true });
        rmSync(outside, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx logout google leaves a Gemini key file it refuses as it is, and names the file and the fix",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-refused-gemini-logout-")));
      const fxDir = join(home, ".fx");
      mkdirSync(fxDir, { recursive: true, mode: 0o700 });
      chmodSync(fxDir, 0o700);
      writeFileSync(join(fxDir, "settings.json"), JSON.stringify({ experimental: { google: true } }));
      const keyPath = join(fxDir, "gemini-api-key");
      writeFileSync(keyPath, "fxsentinel-f5001-e2e-gemini", { mode: 0o600 });
      chmodSync(keyPath, 0o644);
      const env = { ...NO_GATEWAY_AUTH, HOME: home, FX_DISABLE_KEYCHAIN: "1" };
      try {
        const logout = await runFx(["logout", "google"], { env });
        expect(logout.code).toBe(1);
        expect(logout.stderr).toBe("fx logout: kept the saved Gemini API key. ~/.fx/gemini-api-key is open to other users, so fx does not read it. Run `chmod 600 ~/.fx/gemini-api-key`, then try again.\n");
        expect(readFileSync(keyPath, "utf8")).toBe("fxsentinel-f5001-e2e-gemini");
        chmodSync(keyPath, 0o600);
        const fixed = await runFx(["logout", "google"], { env });
        expect(fixed.code, fixed.stderr).toBe(0);
        expect(existsSync(keyPath)).toBe(false);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "saved MCP sign-ins replaced by a symlink are named as no plain file, never as saved by a newer fx",
    async () => {
      const home = realpathSync(mkdtempSync(join("/tmp", "fx-mcp-store-symlink-")));
      const directory = join(home, ".fx", "mcp-credentials");
      mkdirSync(directory, { recursive: true, mode: 0o700 });
      chmodSync(join(home, ".fx"), 0o700);
      writeFileSync(join(home, "real-store.json"), JSON.stringify({ version: 1, servers: [] }), { mode: 0o600 });
      symlinkSync(join(home, "real-store.json"), join(directory, "credentials-v3.json"));
      writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({ mcp: { fixture: { type: "http", url: "http://127.0.0.1:9/mcp" } } }));
      try {
        const logout = await runFx(["mcp", "logout", "fixture"], { env: { ...NO_GATEWAY_AUTH, HOME: home, FX_DISABLE_KEYCHAIN: "1" } });
        expect(logout.code).toBe(1);
        expect(logout.stderr).toContain("~/.fx/mcp-credentials/credentials-v3.json is not a plain file, so fx does not read it. Replace it with the real file, then try again.");
        expect(logout.stderr).not.toContain("newer fx");
        expect(lstatSync(join(directory, "credentials-v3.json")).isSymbolicLink()).toBe(true);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "saved MCP sign-ins open to other users are refused with the file and the fix, and never written over",
    async () => {
      const home = realpathSync(mkdtempSync(join("/tmp", "fx-mcp-store-open-")));
      const directory = join(home, ".fx", "mcp-credentials");
      mkdirSync(directory, { recursive: true, mode: 0o700 });
      chmodSync(join(home, ".fx"), 0o700);
      const storePath = join(directory, "credentials-v3.json");
      const sentinel = "fxsentinel-d4-e2e-mcp-access";
      const credential = JSON.stringify({
        access: sentinel, refresh: "fxsentinel-d4-e2e-mcp-refresh", expires_at_ms: null, skew_ms: 30_000,
        token_endpoint: "http://127.0.0.1:9/token", revocation_endpoint: "http://127.0.0.1:9/revoke",
        resource: "http://127.0.0.1:9/mcp", client_id: "fx-mcp-test-client", client_secret: null, method: "none",
      });
      writeFileSync(storePath, JSON.stringify({ version: 1, servers: [{ name: "fixture", url: "http://127.0.0.1:9/mcp", credential }] }), { mode: 0o644 });
      chmodSync(storePath, 0o644);
      writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({ mcp: { fixture: { type: "http", url: "http://127.0.0.1:9/mcp" } } }));
      const saved = readFileSync(storePath, "utf8");
      const env = { ...NO_GATEWAY_AUTH, HOME: home, FX_DISABLE_KEYCHAIN: "1" };

      try {
        const logout = await runFx(["mcp", "logout", "fixture"], { env });
        expect(logout.code).toBe(1);
        expect(logout.stderr).toContain("~/.fx/mcp-credentials/credentials-v3.json is open to other users");
        expect(logout.stderr).toContain("chmod 600 ~/.fx/mcp-credentials/credentials-v3.json");
        expect(`${logout.stdout}${logout.stderr}`).not.toContain(sentinel);
        expect(readFileSync(storePath, "utf8")).toBe(saved);

        chmodSync(storePath, 0o600);
        const fixed = await runFx(["mcp", "logout", "fixture"], { env });
        expect(fixed.code, fixed.stderr).toBe(0);
        expect(readFileSync(storePath, "utf8")).not.toContain(sentinel);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "FX_DISABLE_KEYCHAIN=1 uses ~/.fx/api-key for fx status --json and fx ask",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-disable-keychain-file-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const fxDir = join(home, ".fx");
      mkdirSync(fxDir, { recursive: true, mode: 0o700 });
      chmodSync(fxDir, 0o700);
      mkdirSync(workspace, { recursive: true });
      const sentinel = "fxsentinel-k1-cli-file-key";
      const keyPath = join(fxDir, "api-key");
      writeFileSync(keyPath, sentinel, { mode: 0o600 });
      chmodSync(keyPath, 0o600);
      const gateway = startFakeGateway([
        fakeGatewayFinalText("FILE_KEY_OK_1"),
        fakeGatewayFinalText("FILE_KEY_OK_TRUE"),
      ]);

      try {
        for (const [switchValue, reply] of [["1", "FILE_KEY_OK_1"], ["true", "FILE_KEY_OK_TRUE"]] as const) {
          const env = {
            ...NO_GATEWAY_AUTH,
            HOME: home,
            FX_DISABLE_KEYCHAIN: switchValue,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_AUTO_UPGRADE: "0",
            FX_SOUND: "0",
          };
          const status = await runFx(["status", "--json"], { cwd: workspace, env, timeoutMs: TIMEOUT });
          expect(status.code).toBe(0);
          expect(status.stderr).toBe("");
          const statusJson = JSON.parse(status.stdout);
          expect(statusJson.auth).toBe("stored API key (profile file)");
          expect(statusJson.auth_help).toBeUndefined();
          expect(status.stdout).not.toContain(sentinel);

          const ask = await runFx(["ask", "--json", "--auto", "--no-save", "Say ok"], {
            cwd: workspace,
            env,
            timeoutMs: TIMEOUT,
          });
          expect(ask.code).toBe(0);
          expect(ask.stderr).toBe("");
          expect(ask.stdout).toContain(reply);
          expect(ask.stdout).not.toContain(sentinel);
        }
        expect(gateway.requests.length).toBe(2);
        expect(gateway.requests[0].headers.get("authorization")).toBe(`Bearer ${sentinel}`);
        expect(gateway.requests[1].headers.get("authorization")).toBe(`Bearer ${sentinel}`);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: Keychain authentication", () => {
  test.skipIf(platform() !== "darwin")(
    "fx ask reads an existing Keychain credential without onboarding",
    async () => {
      const runId = `${process.pid}-${Date.now()}`;
      const account = `fx-e2e-ask-${runId}`;
      const fakeKey = `vca_fake_ask_key_${runId}`;
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-keychain-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(join(home, "Library"), { recursive: true });
      symlinkSync(
        join(homedir(), "Library", "Keychains"),
        join(home, "Library", "Keychains"),
        "dir",
      );
      mkdirSync(workspace);
      const gateway = startFakeGateway([
        fakeGatewayFinalText("Keychain ask complete"),
      ]);

      try {
        const store = spawnSync(
          "/usr/bin/security",
          [
            "add-generic-password",
            "-a",
            account,
            "-s",
            KEYCHAIN_SERVICE,
            "-U",
            "-w",
            fakeKey,
          ],
          { encoding: "utf8" },
        );
        expect(store.status, store.stderr).toBe(0);

        const lookup = spawnSync(
          "/usr/bin/security",
          [
            "find-generic-password",
            "-a",
            account,
            "-s",
            KEYCHAIN_SERVICE,
            "-w",
          ],
          {
            encoding: "utf8",
            env: {
              ...process.env,
              HOME: realpathSync(home),
              USER: account,
            },
          },
        );
        expect(lookup.status, lookup.stderr).toBe(0);
        expect(lookup.stdout.trim()).toBe(fakeKey);

        const result = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-save",
            "Say exactly: Keychain ask complete",
          ],
          {
            cwd: realpathSync(workspace),
            env: {
              ...NO_GATEWAY_AUTH,
              HOME: realpathSync(home),
              USER: account,
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_MODEL: FAKE_GATEWAY_MODEL,
              FX_AUTO_UPGRADE: "0",
            },
            timeoutMs: TIMEOUT,
          },
        );

        expect(result.code).toBe(0);
        expect(result.stderr).toBe("");
        expect(JSON.parse(result.stdout).output.trim()).toBe(
          "Keychain ask complete",
        );
        expect(result.stdout).not.toContain(fakeKey);
        expect(existsSync(join(home, ".fx"))).toBe(false);
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.requests[0]!.headers.get("authorization")).toBe(
          `Bearer ${fakeKey}`,
        );
      } finally {
        gateway.stop();
        spawnSync(
          "/usr/bin/security",
          [
            "delete-generic-password",
            "-a",
            account,
            "-s",
            KEYCHAIN_SERVICE,
          ],
          { encoding: "utf8" },
        );
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: read-only no-create matrix", () => {
  const probes = [
    { args: ["status", "--json"], code: 0, kind: "status" },
    { args: ["sessions", "--json"], code: 0, kind: "sessions", count: 0 },
    { args: ["session", "last", "--json"], code: 1, error: "no saved sessions" },
    { args: ["session", "--id", "missing.valid-id", "--json"], code: 1, error: "record not found" },
    { args: ["doctor", "--all", "--json"], code: 1, kind: "doctor" },
  ] as const;

  for (const probe of probes) {
    test(
      `${probe.args.join(" ")} leaves an empty home unchanged`,
      async () => {
        const root = mkdtempSync(join(tmpdir(), "fx-e2e-no-create-"));
        try {
          const home = join(root, "home");
          const workspace = join(root, "workspace");
          mkdirSync(home);
          mkdirSync(workspace);
          const before = snapshotTree(home);

          const result = await runFx([...probe.args], {
            cwd: realpathSync(workspace),
            env: {
              ...NO_GATEWAY_AUTH,
              HOME: realpathSync(home),
              FX_DISABLE_KEYCHAIN: "1",
              FX_TEST_FAIL_ON_DURABLE_MUTATION: "1",
            },
            timeoutMs: TIMEOUT,
          });

          expect(result.code).toBe(probe.code);
          if ("kind" in probe) {
            const output = JSON.parse(result.stdout);
            expect(output.kind).toBe(probe.kind);
            if ("count" in probe) expect(output.count).toBe(probe.count);
          } else {
            const output = JSON.parse(result.stdout);
            expect(output.error).toContain(probe.error);
            expect(result.stderr).toBe("");
          }
          expect(snapshotTree(home)).toEqual(before);
          expect(existsSync(join(home, ".fx"))).toBe(false);
        } finally {
          rmSync(root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }
});

describe("cli: missing durable home", () => {
  test(
    "read-only commands tolerate a nonexistent HOME and saved ask bootstraps it",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-missing-home-path-"));
      const home = join(root, "missing-home");
      const workspace = join(root, "workspace");
      const gateway = startFakeGateway([
        fakeGatewayFinalText("missing home persisted"),
      ]);
      try {
        mkdirSync(workspace);
        const cwd = realpathSync(workspace);
        const baseEnv = {
          HOME: home,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_DISABLE_KEYCHAIN: "1",
        };

        const status = await runFx(["status", "--json"], {
          cwd,
          env: { ...baseEnv, AI_GATEWAY_API_KEY: undefined },
          timeoutMs: TIMEOUT,
        });
        expect(status.code).toBe(0);
        expect(status.stderr).toBe("");
        expect(JSON.parse(status.stdout).kind).toBe("status");
        expect(existsSync(home)).toBe(false);

        const listed = await runFx(["sessions", "--json"], {
          cwd,
          env: { ...baseEnv, AI_GATEWAY_API_KEY: undefined },
          timeoutMs: TIMEOUT,
        });
        expect(listed.code).toBe(0);
        expect(JSON.parse(listed.stdout)).toEqual({
          kind: "sessions",
          count: 0,
          sessions: [],
        });
        expect(existsSync(home)).toBe(false);

        const asked = await runFx(
          ["ask", "--json", "--auto", "Persist under the new home."],
          {
            cwd,
            env: {
              ...baseEnv,
              AI_GATEWAY_API_KEY: "missing-home-key",
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_MODEL: FAKE_GATEWAY_MODEL,
            },
            timeoutMs: TIMEOUT,
          },
        );
        expect(asked.code).toBe(0);
        expect(JSON.parse(asked.stdout).output.trim()).toBe(
          "missing home persisted",
        );
        expect(existsSync(join(home, ".fx", "sessions"))).toBe(true);
        expect(gateway.requests).toHaveLength(1);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "session commands fail precisely while doctor remains available without HOME",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-no-home-"));
      try {
        const workspace = join(root, "workspace");
        mkdirSync(workspace);
        const cwd = realpathSync(workspace);
        const env = {
          ...NO_GATEWAY_AUTH,
          FX_DISABLE_KEYCHAIN: "1",
          HOME: undefined,
        };

        for (const args of [
          ["sessions", "--json"],
          ["session", "last", "--json"],
          ["session", "--id", "missing.valid-id", "--json"],
        ]) {
          const result = await runFx(args, { cwd, env, timeoutMs: TIMEOUT });
          expect(result.code).toBe(1);
          expect(result.stderr).toBe("");
          expect(JSON.parse(result.stdout)).toEqual(
            expect.objectContaining({
              code: "HomeNotSet",
            }),
          );
        }

        const doctor = await runFx(["doctor", "--all", "--json"], {
          cwd,
          env,
          timeoutMs: TIMEOUT,
        });
        // No credential here, so the auth check fails.
        expect(doctor.code).toBe(1);
        expect(JSON.parse(doctor.stdout).checks).toEqual(
          expect.arrayContaining([
            expect.objectContaining({
              name: "state",
              detail: "failed to inspect sessions: HOME is not set",
            }),
          ]),
        );
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: sessions", () => {
  test(
    "fx sessions ls lists the same sessions as fx sessions",
    async () => {
      const home = mkdtempSync(join(tmpdir(), "fx-e2e-sessions-ls-"));
      try {
        const bare = await runFx(["sessions", "--json"], { env: { HOME: home } });
        const explicit = await runFx(["sessions", "ls", "--json"], {
          env: { HOME: home },
        });
        expect(bare.code).toBe(0);
        expect(explicit.code).toBe(0);
        expect(explicit.stderr).toBe("");
        const listed = JSON.parse(explicit.stdout);
        expect(listed).toMatchObject({ kind: "sessions", count: 0, sessions: [] });
        expect(listed).toEqual(JSON.parse(bare.stdout));
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx sessions --help lists ls and convert",
    async () => {
      const home = mkdtempSync(join(tmpdir(), "fx-e2e-sessions-help-"));
      try {
        const help = await runFx(["sessions", "--help"], { env: { HOME: home } });
        expect(help.code).toBe(0);
        expect(help.stdout).toContain("sessions [ls]");
        expect(help.stdout).toContain("  ls");
        expect(help.stdout).toContain("  convert");
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx sessions --json returns valid sessions JSON",
    async () => {
      const home = mkdtempSync(join(tmpdir(), "fx-e2e-sessions-empty-"));
      try {
        const r = await runFx(["sessions", "--json"], { env: { HOME: home } });
        expect(r.code).toBe(0);
        const json = JSON.parse(r.stdout.trim());
        expect(json.kind).toBe("sessions");
        expect(json).toHaveProperty("count");
        expect(Array.isArray(json.sessions)).toBe(true);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx sessions text shows named, unnamed, and renamed sessions",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-session-names-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const sessionsDir = join(home, ".fx", "sessions");
        mkdirSync(sessionsDir, { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        chmodSync(join(home, ".fx"), 0o700);
        chmodSync(sessionsDir, 0o700);
        const workspaceRoot = realpathSync(workspace);
        writeConversationSession(home, workspaceRoot, "named-session", {
          title: "Investigate cache misses",
          updatedAtMs: 3,
          turns: ["first named turn", "second named turn"],
        });
        writeConversationSession(home, workspaceRoot, "unnamed-session", {
          updatedAtMs: 2,
        });
        writeConversationSession(home, workspaceRoot, "script-only-session", {
          title: "Review landing page",
          updatedAtMs: 1_700_000_000_123,
          conversationLanguage: "und-Latn",
          turns: ["review the landing page"],
        });

        // A session a week old shows the date it changed in the local zone, fixed here at five and a half hours east of UTC.
        const first = await runFx(["sessions"], {
          cwd: workspaceRoot,
          env: { HOME: home, ...NO_GATEWAY_AUTH, TZ: "IST-5:30" },
          timeoutMs: TIMEOUT,
        });
        expect(first.code).toBe(0);
        expect(first.stderr).toBe("");
        expect(first.stdout).toMatch(/^TITLE +TURNS +UPDATED +SESSION ID$/m);
        expect(first.stdout).toMatch(/^Investigate cache misses +2 +1970-01-01 +named-session$/m);
        expect(first.stdout).toMatch(/^Untitled session +0 +1970-01-01 +unnamed-session$/m);
        // 2023-11-14 22:13:20 UTC is already the 15th in that zone.
        expect(first.stdout).toMatch(/^Review landing page +1 +2023-11-15 +script-only-session$/m);
        expect(first.stdout).not.toContain("updated_at_ms");
        expect(first.stdout).not.toContain("language=");

        const structured = await runFx(["sessions", "--json"], {
          cwd: workspaceRoot,
          env: { HOME: home, ...NO_GATEWAY_AUTH },
          timeoutMs: TIMEOUT,
        });
        expect(structured.code).toBe(0);
        expect(structured.stderr).toBe("");
        expect(JSON.parse(structured.stdout).sessions[0]).toMatchObject({
          id: "script-only-session",
          updated_at_ms: 1_700_000_000_123,
          conversation_language: "und-Latn",
        });

        const namedPath = join(sessionsDir, "named-session", "session.json");
        const renamedMetadata = JSON.parse(readFileSync(namedPath, "utf8"));
        renamedMetadata.title = "Investigate cache hits";
        writeFileSync(namedPath, JSON.stringify(renamedMetadata) + "\n", {
          mode: 0o600,
        });
        const renamed = await runFx(["sessions"], {
          cwd: workspaceRoot,
          env: { HOME: home, ...NO_GATEWAY_AUTH },
          timeoutMs: TIMEOUT,
        });
        expect(renamed.code).toBe(0);
        expect(renamed.stderr).toBe("");
        expect(renamed.stdout).toMatch(/^Investigate cache hits +2 +\S+ +named-session$/m);
        expect(renamed.stdout).not.toContain("Investigate cache misses");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx session last draws escape bytes in the saved language as text",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-session-language-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(join(home, ".fx", "sessions"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        // A saved file's language can hold a C1 CSI and a BiDi override:
        // only ASCII control bytes are refused when it loads.
        writeConversationSession(home, workspaceRoot, "language-session", {
          conversationLanguage: "es\u009b31m\u202ex",
        });
        const shown = await runFx(["session", "last"], {
          cwd: workspaceRoot,
          env: { HOME: home, ...NO_GATEWAY_AUTH },
          timeoutMs: TIMEOUT,
        });
        expect(shown.code, `stdout: ${shown.stdout}\nstderr: ${shown.stderr}`).toBe(0);
        expect(shown.stdout).toContain("[session] language-session\n");
        expect(shown.stdout).toContain("\nlanguage: es\\u{009b}31m\\u{202e}x\n");
        for (const raw of ["\u009b", "\u202e"]) expect(shown.stdout).not.toContain(raw);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx sessions text applies daylight saving time for each session's own date",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-session-dst-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        // 2023-07-10 04:30 UTC, during daylight saving time: 00:30 EDT, but
        // 23:30 the day before in EST.
        writeConversationSession(home, workspaceRoot, "summer-session", {
          title: "Summer session",
          updatedAtMs: 1_688_963_400_000,
        });
        // 2023-11-15 04:30 UTC, after daylight saving time ends: 23:30 EST
        // the day before, but 00:30 in EDT.
        writeConversationSession(home, workspaceRoot, "winter-session", {
          title: "Winter session",
          updatedAtMs: 1_700_022_600_000,
        });

        const listed = await runFx(["sessions"], {
          cwd: workspaceRoot,
          env: { HOME: home, ...NO_GATEWAY_AUTH, TZ: "EST5EDT,M3.2.0,M11.1.0" },
          timeoutMs: TIMEOUT,
        });
        expect(listed.code).toBe(0);
        expect(listed.stderr).toBe("");
        expect(listed.stdout).toMatch(/^Summer session +0 +2023-07-10 +summer-session$/m);
        expect(listed.stdout).toMatch(/^Winter session +0 +2023-11-14 +winter-session$/m);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "session listing pages direct metadata without an index",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-session-pages-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const sessionsDir = join(home, ".fx", "sessions");
        mkdirSync(sessionsDir, { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        chmodSync(join(home, ".fx"), 0o700);
        chmodSync(sessionsDir, 0o700);
        const workspaceRoot = realpathSync(workspace);
        for (let index = 0; index < 201; index += 1) {
          const id = `direct-session-${index.toString().padStart(5, "0")}`;
          writeConversationSession(home, workspaceRoot, id, {
            title: id,
            createdAtMs: 20_000 - index,
            updatedAtMs: 20_000 - index,
          });
        }
        expect(existsSync(join(sessionsDir, "index.json"))).toBe(false);

        const first = await runFx(["sessions", "--json"], {
          cwd: workspaceRoot,
          env: { HOME: home, ...NO_GATEWAY_AUTH },
          timeoutMs: TIMEOUT,
        });
        expect(first.code).toBe(0);
        expect(Buffer.byteLength(first.stdout)).toBeLessThan(100_000);
        const firstJson = JSON.parse(first.stdout) as {
          count: number;
          has_more: boolean;
          next_cursor: string;
          sessions: Array<{ id: string; history_len: number }>;
        };
        expect(firstJson.count).toBe(100);
        expect(firstJson.has_more).toBe(true);
        expect(firstJson.sessions).toHaveLength(100);
        expect(firstJson.sessions[0]).toMatchObject({
          id: "direct-session-00000",
          history_len: 0,
        });
        expect(firstJson.sessions[99].id).toBe("direct-session-00099");

        const second = await runFx(
          ["sessions", "--json", "--cursor", firstJson.next_cursor],
          {
            cwd: workspaceRoot,
            env: { HOME: home, ...NO_GATEWAY_AUTH },
            timeoutMs: TIMEOUT,
          },
        );
        expect(second.code).toBe(0);
        const secondJson = JSON.parse(second.stdout) as {
          count: number;
          has_more: boolean;
          sessions: Array<{ id: string }>;
        };
        expect(secondJson.count).toBe(100);
        expect(secondJson.has_more).toBe(true);
        expect(secondJson.sessions[0].id).toBe("direct-session-00100");
        expect(secondJson.sessions[99].id).toBe("direct-session-00199");

        const one = await runFx(["sessions", "--json", "--limit", "1"], {
          cwd: workspaceRoot,
          env: { HOME: home, ...NO_GATEWAY_AUTH },
          timeoutMs: TIMEOUT,
        });
        expect(one.code).toBe(0);
        expect(JSON.parse(one.stdout)).toMatchObject({
          count: 1,
          has_more: true,
          sessions: [{ id: "direct-session-00000" }],
        });

        const invalid = await runFx(["sessions", "--limit", "0"], {
          cwd: workspaceRoot,
          env: { HOME: home, ...NO_GATEWAY_AUTH },
          timeoutMs: TIMEOUT,
        });
        expect(invalid.code).not.toBe(0);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "session lists use projections when event logs are unreadable",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-session-projections-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        const fixture = spawnSync(
          "python3",
          [
            join(REPO_ROOT, "benchmarks", "session_list_fixture.py"),
            "--home",
            home,
            "--workspace",
            workspaceRoot,
            "--sessions",
            "2",
            "--log-size",
            "4096",
            "--deny-event-read",
          ],
          { encoding: "utf8" },
        );
        expect(fixture.status).toBe(0);

        const before = snapshotSessionData(join(home, ".fx"));
        const listed = await runFx(["sessions", "--json"], {
          cwd: workspaceRoot,
          env: { HOME: home },
          timeoutMs: TIMEOUT,
        });
        expect(listed.code).toBe(0);
        expect(JSON.parse(listed.stdout)).toEqual({
          kind: "sessions",
          count: 2,
          sessions: [
            {
              id: "benchmark-session-01",
              title: "Benchmark session 01",
              preview: "Benchmark session 01 preview",
              workspace_root: workspaceRoot,
              origin_workspace_root: workspaceRoot,
              created_at_ms: 1001,
              updated_at_ms: 2001,
              history_len: 1,
              conversation_language: "en",
            },
            {
              id: "benchmark-session-00",
              title: "Benchmark session 00",
              preview: "Benchmark session 00 preview",
              workspace_root: workspaceRoot,
              origin_workspace_root: workspaceRoot,
              created_at_ms: 1000,
              updated_at_ms: 2000,
              history_len: 0,
              conversation_language: "en",
            },
          ],
        });
        expect(snapshotSessionData(join(home, ".fx"))).toEqual(before);

        const latest = await runFx(["session", "last", "--json"], {
          cwd: workspaceRoot,
          env: { HOME: home },
          timeoutMs: TIMEOUT,
        });
        expect(latest.code).toBe(0);
        expect(JSON.parse(latest.stdout)).toEqual({
          kind: "session_summary",
          id: "benchmark-session-01",
          title: "Benchmark session 01",
          preview: "Benchmark session 01 preview",
          workspace_root: workspaceRoot,
          origin_workspace_root: workspaceRoot,
          created_at_ms: 1001,
          updated_at_ms: 2001,
          history_len: 1,
          conversation_language: "en",
        });
        expect(snapshotSessionData(join(home, ".fx"))).toEqual(before);

        const detail = await runFx(
          ["session", "--id", "benchmark-session-00", "--json"],
          {
            cwd: workspaceRoot,
            env: { HOME: home },
            timeoutMs: TIMEOUT,
          },
        );
        expect(detail.code).not.toBe(0);
        expect(detail.stderr).toBe("");
        // The damage is named, and doctor says what can be done (D78).
        const failure = JSON.parse(detail.stdout);
        expect(failure.code).toBe("InvalidSessionFormat");
        expect(failure.error).toContain("AccessDenied");
        expect(failure.error).toContain("run `fx doctor sessions`");
        expect(snapshotSessionData(join(home, ".fx"))).toEqual(before);
        // Their event logs cannot be read, so whether each is a child's
        // cannot be told: they are listed, and nothing is written back.
        expect(existsSync(join(home, ".fx", "sessions", ".resume-catalog"))).toBe(false);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "session lists return every session for small and large stores",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-session-sizes-"));
      try {
        // 40 sessions is past sessions_before_helper_threads in
        // src/core/session/session_catalog_cache.zig, so it takes the helper threads.
        for (const sessions of [8, 40]) {
          const home = join(root, `home-${sessions}`);
          const workspace = join(root, `workspace-${sessions}`);
          mkdirSync(home);
          mkdirSync(workspace);
          const workspaceRoot = realpathSync(workspace);
          const fixture = spawnSync(
            "python3",
            [
              join(REPO_ROOT, "benchmarks", "session_list_fixture.py"),
              "--home",
              home,
              "--workspace",
              workspaceRoot,
              "--sessions",
              String(sessions),
              "--log-size",
              "4096",
            ],
            { encoding: "utf8" },
          );
          expect(fixture.status).toBe(0);

          const listed = await runFx(["sessions", "--json"], {
            cwd: workspaceRoot,
            env: { HOME: home },
            timeoutMs: TIMEOUT,
          });
          expect(listed.code).toBe(0);
          const page = JSON.parse(listed.stdout);
          expect(page.count).toBe(sessions);
          expect(page.sessions.map((session: { id: string }) => session.id)).toEqual(
            Array.from(
              { length: sessions },
              (_, index) => `benchmark-session-${String(sessions - 1 - index).padStart(2, "0")}`,
            ),
          );
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "workspace-scoped session discovery filters list and last by cwd",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-workspace-sessions-"));
      try {
        const home = join(root, "home");
        const workspaceA = join(root, "workspace-a");
        const workspaceB = join(root, "workspace-b");
        mkdirSync(home);
        mkdirSync(workspaceA);
        mkdirSync(workspaceB);
        const workspaceARoot = realpathSync(workspaceA);
        const workspaceBRoot = realpathSync(workspaceB);

        writeLegacySession(home, workspaceARoot, "workspace-a-older", {
          updatedAtMs: 20,
        });
        writeLegacySession(home, workspaceARoot, "workspace-a-latest", {
          updatedAtMs: 40,
        });
        writeLegacySession(home, workspaceBRoot, "workspace-b-newest", {
          updatedAtMs: 80,
        });

        const listA = await runFx(["sessions", "--json"], {
          cwd: workspaceARoot,
          env: { HOME: home, ...NO_GATEWAY_AUTH },
          timeoutMs: TIMEOUT,
        });
        expect(listA.code).toBe(0);
        const jsonA = JSON.parse(listA.stdout);
        expect(jsonA.kind).toBe("sessions");
        expect(jsonA.count).toBe(2);
        expect(jsonA.sessions.map((session: { id: string }) => session.id))
          .toEqual(["workspace-a-latest", "workspace-a-older"]);

        const lastA = await runFx(["session", "last", "--json"], {
          cwd: workspaceARoot,
          env: { HOME: home, ...NO_GATEWAY_AUTH },
          timeoutMs: TIMEOUT,
        });
        expect(lastA.code).toBe(0);
        expect(JSON.parse(lastA.stdout).id).toBe("workspace-a-latest");

        const listB = await runFx(["sessions", "--json"], {
          cwd: workspaceBRoot,
          env: { HOME: home, ...NO_GATEWAY_AUTH },
          timeoutMs: TIMEOUT,
        });
        expect(listB.code).toBe(0);
        const jsonB = JSON.parse(listB.stdout);
        expect(jsonB.count).toBe(1);
        expect(jsonB.sessions.map((session: { id: string }) => session.id))
          .toEqual(["workspace-b-newest"]);

        const exactForeign = await runFx(
          ["session", "--id", "workspace-b-newest", "--json"],
          {
            cwd: workspaceARoot,
            env: { HOME: home, ...NO_GATEWAY_AUTH },
            timeoutMs: TIMEOUT,
          },
        );
        expect(exactForeign.code).toBe(0);
        expect(JSON.parse(exactForeign.stdout).id).toBe("workspace-b-newest");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "session discovery reports corrupt records and distinguishes an unreadable latest session",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-corrupt-sessions-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        writeLegacySession(home, workspaceRoot, "readable-session", {
          updatedAtMs: 30,
        });
        for (const [id, contents] of [
          ["invalid-json", "{"],
          ["truncated", '{"schema_version":2,"id":"truncated"}'],
        ] as const) {
          const directory = join(home, ".fx", "sessions", id);
          mkdirSync(directory, { recursive: true, mode: 0o700 });
          writeFileSync(join(directory, "session.json"), contents, {
            mode: 0o600,
          });
        }

        const listed = await runFx(["sessions", "--json"], {
          cwd: workspaceRoot,
          env: { HOME: home, ...NO_GATEWAY_AUTH },
          timeoutMs: TIMEOUT,
        });
        expect(listed.code).toBe(0);
        expect(JSON.parse(listed.stdout)).toMatchObject({
          kind: "sessions",
          count: 1,
          skipped_invalid: 2,
          sessions: [{ id: "readable-session" }],
        });

        rmSync(join(home, ".fx", "sessions", "readable-session"), {
          recursive: true,
          force: true,
        });
        const latest = await runFx(["session", "last", "--json"], {
          cwd: workspaceRoot,
          env: { HOME: home, ...NO_GATEWAY_AUTH },
          timeoutMs: TIMEOUT,
        });
        expect(latest.code).toBe(1);
        expect(latest.stderr).toBe("");
        expect(JSON.parse(latest.stdout)).toMatchObject({
          error: expect.stringContaining("saved sessions are unreadable"),
        });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "profile-wide session discovery recovers sessions after a workspace rename",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-renamed-workspace-"));
      try {
        const home = join(root, "home");
        const original = join(root, "workspace-before");
        const renamed = join(root, "workspace-after");
        mkdirSync(home);
        mkdirSync(original);
        const originalRoot = realpathSync(original);
        writeLegacySession(home, originalRoot, "renamed-workspace-session", {
          updatedAtMs: 40,
        });
        renameSync(original, renamed);
        const renamedRoot = realpathSync(renamed);

        const scoped = await runFx(["sessions", "--json"], {
          cwd: renamedRoot,
          env: { HOME: home, ...NO_GATEWAY_AUTH },
          timeoutMs: TIMEOUT,
        });
        expect(JSON.parse(scoped.stdout)).toMatchObject({ count: 0, sessions: [] });

        const recovered = await runFx(["sessions", "--all", "--json"], {
          cwd: renamedRoot,
          env: { HOME: home, ...NO_GATEWAY_AUTH },
          timeoutMs: TIMEOUT,
        });
        expect(recovered.code).toBe(0);
        expect(JSON.parse(recovered.stdout)).toMatchObject({
          count: 1,
          sessions: [
            {
              id: "renamed-workspace-session",
              workspace_root: originalRoot,
            },
          ],
        });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx sessions --json ignores malformed and oversized list caches",
    async () => {
      for (const cached of ["{", "x".repeat(4 * 1024 * 1024 + 1)]) {
        const root = mkdtempSync(join(tmpdir(), "fx-e2e-sessions-cache-"));
        try {
          const home = join(root, "home");
          const workspace = join(root, "workspace");
          mkdirSync(join(home, ".fx", "sessions"), { recursive: true });
          mkdirSync(workspace, { recursive: true });
          writeFileSync(join(home, ".fx", "sessions", "list.json"), cached);

          const r = await runFx(["sessions", "--json"], {
            cwd: realpathSync(workspace),
            env: { HOME: home },
            timeoutMs: TIMEOUT,
          });
          expect(r.code).toBe(0);
          expect(JSON.parse(r.stdout.trim())).toEqual({
            kind: "sessions",
            count: 0,
            sessions: [],
          });
        } finally {
          rmSync(root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test(
    "exact session flags address special-token and 255-byte IDs literally",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-session-exact-ids-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        const ids = [
          "last",
          "migrate",
          "--json",
          "--allow-large",
          "x".repeat(255),
        ];
        for (const id of ids) writeLegacySession(home, workspaceRoot, id);

        for (const id of ids) {
          const result = await runFx(
            ["session", "--id", id, "--json"],
            {
              cwd: workspaceRoot,
              env: { HOME: home },
              timeoutMs: TIMEOUT,
            },
          );
          expect(result.code).toBe(0);
          expect(JSON.parse(result.stdout).id).toBe(id);
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "expected json failures emit machine-readable stdout",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-json-errors-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        const cases: Array<{
          args: string[];
          kind: string;
          code: number;
          expectedError?: string;
        }> = [
          { args: ["session", "last", "--json"], kind: "session", code: 1 },
          {
            args: ["ask", "--json"],
            kind: "ask",
            code: 2,
            expectedError: "MissingPrompt",
          },
          {
            args: ["ask", "--json", "--no-save", "--resume", "last", "hello"],
            kind: "ask",
            code: 2,
            expectedError: "InvalidAskArgs",
          },
          {
            args: ["ask", "--json", "--bogus", "hello"],
            kind: "ask",
            code: 2,
            expectedError: "InvalidAskArgs",
          },
        ];

        for (const item of cases) {
          const result = await runFx(item.args, {
            cwd: workspaceRoot,
            env: { HOME: home, ...NO_GATEWAY_AUTH },
            timeoutMs: TIMEOUT,
          });
          expect(result.code).toBe(item.code);
          expect(result.stdout.trim().length).toBeGreaterThan(0);
          const parsed = JSON.parse(result.stdout.trim());
          expect(parsed.kind ?? item.kind).toBe(item.kind);
          expect(typeof parsed.error).toBe("string");
          if (item.expectedError) expect(parsed.error).toBe(item.expectedError);
          // The JSON field reports the status the process exits with.
          if (item.kind === "ask") expect(parsed.exit_code).toBe(item.code);
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: removed task and background commands", () => {
  test(
    "fx task, fx tasks, and fx background are not commands",
    async () => {
      const home = createIsolatedTestHome();
      try {
        const env = { ...NO_GATEWAY_AUTH, HOME: home };
        for (const command of ["task", "tasks"]) {
          const result = await runFx([command], { env });
          expect(result.code).toBe(2);
          expect(result.stderr).toContain(`fx: unknown command ${command} (did you mean ask?)`);
        }
        // A word that isn't close to a command is a first prompt for a session.
        const background = await runFx(["background"], { env });
        expect(background.code).toBe(1);
        expect(background.stderr).toContain("fx requires an interactive terminal (TTY).");
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "legacy tasks files are ignored by ordinary session loading",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-legacy-tasks-ignored-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home, { recursive: true });
        mkdirSync(workspace, { recursive: true });
        const workspaceRoot = realpathSync(workspace);
        writeLegacySession(home, workspaceRoot, "legacy-tasks-session");
        const tasksDir = join(home, ".fx", "sessions", "legacy-tasks-session", "tasks");
        mkdirSync(tasksDir, { recursive: true });
        writeFileSync(join(tasksDir, "unreadable-legacy-shape.json"), "not json\n");

        const result = await runFx(
          ["session", "--id", "legacy-tasks-session", "--json"],
          {
            cwd: workspaceRoot,
            env: { HOME: home, ...NO_GATEWAY_AUTH },
            timeoutMs: TIMEOUT,
          },
        );
        expect(result.code).toBe(0);
        expect(JSON.parse(result.stdout).id).toBe("legacy-tasks-session");
        expect(existsSync(join(tasksDir, "unreadable-legacy-shape.json"))).toBe(true);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

function modelsGatewayEnv(home: string, modelsUrl: string) {
  return {
    AI_GATEWAY_API_KEY: SEEDED_GATEWAY_TOKEN,
    VERCEL_OIDC_TOKEN: undefined,
    HOME: home,
    FX_DISABLE_KEYCHAIN: "1",
    FX_AUTO_UPGRADE: "0",
    FX_TEST_GATEWAY_MODELS_URL: modelsUrl,
  };
}

function catalogTraceEvents(trace: string): string[] {
  return trace.split("\n").filter((line) =>
    line.includes("[catalog] event=model_catalog_load ")
  );
}

describe("cli: models", () => {
  test("fx models lists Google's lineup first, and reads the short tier keywords only as words", async () => {
    const home = createIsolatedTestHome();
    // The acme/test-* names hold pro, o3, lite, and beta inside longer words.
    const ids = ["google/gemma-4-31b-it", "google/gemini-4-neon", "google/gemini-4-carbon", "google/gemini-4-hydrogen", "google/gemini-helium", "google/gemini-2.5-pro", "minimax/minimax-m3", "openai/gpt-5.4-mini", "acme/test-prover", "acme/test-photo3d", "acme/test-satellite", "acme/test-alphabeta"];
    const gateway = startFakeGateway([], {
      models: () => ids.map((id, index) => ({ id, type: "language", released: 100 + index, tags: ["tool-use"] })),
    });
    try {
      const result = await runFx(["models", "--json"], { env: modelsGatewayEnv(home, `${gateway.baseUrl}/coding-agent/v1/models`) });
      expect(result.code).toBe(0);
      expect(result.stderr).toBe("");
      expect(JSON.parse(result.stdout.trim()).ids).toEqual([
        "google/gemini-4-neon",
        "google/gemini-4-carbon",
        "google/gemini-helium",
        "google/gemini-4-hydrogen",
        "google/gemini-2.5-pro",
        "google/gemma-4-31b-it",
        "acme/test-alphabeta",
        "acme/test-satellite",
        "acme/test-photo3d",
        "acme/test-prover",
        "minimax/minimax-m3",
        "openai/gpt-5.4-mini",
      ]);
    } finally {
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  });

  test("fx models draws escape bytes in a catalog model id as text, and --json keeps the id", async () => {
    const home = createIsolatedTestHome();
    // A color and a window title in the id; written raw, the terminal would
    // act on them and show "acme/red".
    const hostile = "acme/\x1b[31mred\x1b]0;owned\x07";
    const gateway = startFakeGateway([], {
      models: () => [{ id: hostile, type: "language", released: 100, tags: ["tool-use"] }],
    });
    try {
      const env = modelsGatewayEnv(home, `${gateway.baseUrl}/coding-agent/v1/models`);
      const text = await runFx(["models"], { env });
      expect(text.code).toBe(0);
      expect(text.stdout).toContain(" - acme/\\x1b[31mred\\x1b]0;owned\\x07\n");
      expect(text.stdout).not.toContain("\x1b");
      expect(text.stdout).not.toContain("\x07");
      const json = await runFx(["models", "--json"], { env });
      expect(json.code).toBe(0);
      expect(JSON.parse(json.stdout.trim()).ids).toEqual([hostile]);
    } finally {
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  });

  for (const scenario of [
    {
      name: "an ordinary public empty catalog",
      authenticated: false,
      expected:
        "[models] no models returned by gateway\n[models] Using the public model catalog; sign in with Vercel or use an AI Gateway API key for team-private models.\n",
    },
    {
      name: "a rejected credential empty fallback catalog",
      authenticated: true,
      expected:
        "[models] no models returned by gateway\n[models] Your Gateway credential was rejected; using the public model catalog.\n",
    },
  ]) {
    test(
      `fx models renders exact text for ${scenario.name}`,
      async () => {
        const home = createIsolatedTestHome();
        const gateway = startFakeGateway([], {
          models(request) {
            if (scenario.authenticated && request.headers.get("authorization")) {
              return new Response("rejected", { status: 401 });
            }
            return [];
          },
        });

        try {
          const result = await runFx(["models"], {
            env: {
              ...modelsGatewayEnv(home, `${gateway.baseUrl}/coding-agent/v1/models`),
              ...(scenario.authenticated ? {} : NO_GATEWAY_AUTH),
            },
          });

          expect(result.code).toBe(0);
          expect(result.stderr).toBe("");
          expect(result.stdout).toBe(scenario.expected);
          expect(gateway.modelRequests).toHaveLength(scenario.authenticated ? 2 : 1);
          if (scenario.authenticated) {
            expect(gateway.modelRequests[0]!.headers.get("authorization")).toBe(`Bearer ${SEEDED_GATEWAY_TOKEN}`);
          }
          const publicRequest = gateway.modelRequests.at(-1)!;
          expect(publicRequest.headers.get("authorization")).toBeNull();
          expect(publicRequest.headers.get("x-vercel-ai-gateway-team")).toBeNull();
        } finally {
          gateway.stop();
          cleanupIsolatedTestHome(home);
        }
      },
      TIMEOUT,
    );
  }

  test(
    "fx models retries a rejected API key exactly once without authentication",
    async () => {
      for (const rejectedStatus of [401, 403]) {
        const home = createIsolatedTestHome();
        const tracePath = join(home, "catalog-trace.log");
        const gateway = startFakeGateway([], {
          models(request) {
            if (request.headers.get("authorization")) {
              return Response.json({ error: "rejected" }, { status: rejectedStatus });
            }
            return [{ id: "public/fallback", type: "language", tags: ["tool-use"] }];
          },
        });

        try {
          const result = await runFx(["models", "--json"], {
            env: {
              ...modelsGatewayEnv(home, `${gateway.baseUrl}/coding-agent/v1/models`),
              FX_TRACE_LOG: tracePath,
              FX_TRACE_SCOPES: "catalog",
            },
          });

          expect(result.code).toBe(0);
          expect(result.stderr).toBe("");
          expect(JSON.parse(result.stdout.trim())).toEqual({
            kind: "models",
            count: 1,
            shown_count: 1,
            more_count: 0,
            private_models_hidden: true,
            ids: ["public/fallback"],
            models: [{ id: "public/fallback", efforts: [], fast: false, ultrafast: false }],
          });

          expect(gateway.modelRequests).toHaveLength(2);
          expect(gateway.modelRequests[0]!.headers.get("authorization")).toBe(`Bearer ${SEEDED_GATEWAY_TOKEN}`);
          expect(gateway.modelRequests[1]!.headers.get("authorization")).toBeNull();
          expect(gateway.modelRequests[1]!.headers.get("x-vercel-ai-gateway-team")).toBeNull();

          const trace = readFileSync(tracePath, "utf8");
          const events = catalogTraceEvents(trace);
          expect(events).toHaveLength(1);
          expect(events[0]).toContain(
            `requested_access=authenticated credential_source=ai_gateway_api_key effective_access=public_only public_only_reason=authenticated_credential_rejected anonymous_fallback=true outcome=loaded failure_category=authentication http_status=${rejectedStatus} retryable=false`,
          );
          for (const secret of [SEEDED_GATEWAY_TOKEN, "team_123", "vercel-labs"]) {
            expect(trace).not.toContain(secret);
          }
        } finally {
          gateway.stop();
          cleanupIsolatedTestHome(home);
        }
      }
    },
    TIMEOUT,
  );

  // The Gateway reads another provider's sign-in as no preference, so the key
  // it signs in with is the automatic one, which may fall back; only a key the
  // person chose keeps the refusal.
  for (const scenario of [
    { source: "chatgpt_subscription", fallsBack: true },
    { source: "ai_gateway_api_key", fallsBack: false },
  ]) {
    test(
      `fx models with the Gateway and a ${scenario.source} preference ${scenario.fallsBack ? "falls back to" : "keeps away from"} the public catalog when its key is rejected`,
      async () => {
        for (const rejectedStatus of [401, 403]) {
          const home = createIsolatedTestHome();
          const tracePath = join(home, "catalog-trace.log");
          mkdirSync(join(home, ".fx"), { recursive: true });
          writeFileSync(
            join(home, ".fx", "settings.json"),
            JSON.stringify({ provider: "gateway", credential_source: scenario.source }),
          );
          const gateway = startFakeGateway([], {
            models(request) {
              if (request.headers.get("authorization")) {
                return Response.json({ error: "rejected" }, { status: rejectedStatus });
              }
              return [{ id: "public/fallback", type: "language", tags: ["tool-use"] }];
            },
          });

          try {
            const result = await runFx(["models", "--json"], {
              env: {
                ...modelsGatewayEnv(home, `${gateway.baseUrl}/coding-agent/v1/models`),
                FX_TRACE_LOG: tracePath,
                FX_TRACE_SCOPES: "catalog",
              },
            });

            expect(gateway.modelRequests[0]!.headers.get("authorization")).toBe(`Bearer ${SEEDED_GATEWAY_TOKEN}`);
            if (scenario.fallsBack) {
              expect(JSON.parse(result.stdout.trim())).toMatchObject({
                kind: "models",
                private_models_hidden: true,
                ids: ["public/fallback"],
              });
              expect(result.code).toBe(0);
              expect(result.stderr).toBe("");
              expect(gateway.modelRequests).toHaveLength(2);
              expect(gateway.modelRequests[1]!.headers.get("authorization")).toBeNull();
              expect(gateway.modelRequests[1]!.headers.get("x-vercel-ai-gateway-team")).toBeNull();
              const events = catalogTraceEvents(readFileSync(tracePath, "utf8"));
              expect(events).toHaveLength(1);
              expect(events[0]).toContain("anonymous_fallback=true outcome=loaded");
            } else {
              expect(JSON.parse(result.stdout.trim())).toMatchObject({ kind: "models", code: "AuthenticationRejected" });
              expect(result.code).toBe(1);
              expect(gateway.modelRequests).toHaveLength(1);
            }
          } finally {
            gateway.stop();
            cleanupIsolatedTestHome(home);
          }
        }
      },
      TIMEOUT,
    );
  }

  test(
    "fx models --json describes each Gateway model's name, efforts, and speed lanes",
    async () => {
      const home = createIsolatedTestHome();
      const gateway = startFakeGateway([], {
        models: () => [
          {
            id: "openai/astra",
            name: "Astra ",
            type: "language",
            owned_by: "openai",
            tags: ["tool-use"],
            reasoning_options: [{ type: "effort", values: ["low", "high"] }],
            pricing: {
              service_tiers: {
                priority: { input: "1", output: "2" },
                ultrafast: { input: "3", output: "4" },
              },
            },
          },
          { id: "provider/plain", type: "language", tags: ["tool-use"] },
        ],
      });

      try {
        const result = await runFx(["models", "--json"], {
          env: modelsGatewayEnv(home, `${gateway.baseUrl}/coding-agent/v1/models`),
        });

        expect(result.code).toBe(0);
        expect(result.stderr).toBe("");
        const json = JSON.parse(result.stdout.trim());
        expect(json.models).toHaveLength(2);
        expect(json.models).toEqual(
          expect.arrayContaining([
            { id: "openai/astra", name: "Astra", efforts: ["low", "high"], fast: true, ultrafast: true },
            { id: "provider/plain", efforts: [], fast: false, ultrafast: false },
          ]),
        );
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx models preserves network and 5xx failures without anonymous retry",
    async () => {
      const unavailableHome = createIsolatedTestHome();
      const gateway = startFakeGateway([], {
        models: () => Response.json({ error: "unavailable" }, { status: 500 }),
      });
      try {
        const result = await runFx(["models", "--json"], {
          env: modelsGatewayEnv(unavailableHome, `${gateway.baseUrl}/coding-agent/v1/models`),
        });
        expect(result.code).not.toBe(0);
        expect(result.stderr).toBe("");
        expect(JSON.parse(result.stdout.trim()).code).toBe("GatewayUnavailable");
        // The catalog answered, so the message does not blame the connection.
        expect(JSON.parse(result.stdout.trim()).error).toBe("could not list models: Unavailable");
        expect(gateway.modelRequests).toHaveLength(1);
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(unavailableHome);
      }

      const home = createIsolatedTestHome();
      let connections = 0;
      const server = createServer((socket) => {
        connections += 1;
        socket.destroy();
      });
      await new Promise<void>((resolve, reject) => {
        server.once("error", reject);
        server.listen(0, "127.0.0.1", resolve);
      });
      try {
        const address = server.address();
        if (address === null || typeof address === "string") throw new Error("missing server address");
        const env = modelsGatewayEnv(home, `http://127.0.0.1:${address.port}/v1/models`);
        const result = await runFx(["models", "--json"], { env });
        expect(result.code).not.toBe(0);
        expect(result.stderr).toBe("");
        expect(JSON.parse(result.stdout.trim()).code).toBe("TransportFailure");
        expect(JSON.parse(result.stdout.trim()).error).toBe(
          "could not list models: couldn't connect to AI Gateway; check your network connection or firewall",
        );
        expect(connections).toBe(1);

        const text = await runFx(["models"], { env });
        expect(text.code).not.toBe(0);
        expect(text.stderr).toBe(
          "fx models: could not list models: couldn't connect to AI Gateway; check your network connection or firewall\n",
        );

        // Switching to the Gateway from another provider loads its catalog
        // the same way, and a failed switch keeps the saved provider.
        const settingsPath = join(home, ".fx", "settings.json");
        mkdirSync(join(home, ".fx"), { recursive: true });
        writeFileSync(settingsPath, JSON.stringify({ provider: "codex" }));
        const selection = await runFx(["provider", "gateway"], { env });
        expect(selection.code).not.toBe(0);
        expect(selection.stderr).toBe(
          "fx provider: couldn't connect to AI Gateway to load the target model catalog; check your network connection or firewall\n",
        );
        expect(JSON.parse(readFileSync(settingsPath, "utf8")).provider).toBe("codex");
      } finally {
        await new Promise<void>((resolve) => server.close(() => resolve()));
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx provider writes why the target's model list did not load to FX_TRACE_LOG",
    async () => {
      const home = createIsolatedTestHome();
      const gateway = startFakeGateway([], {
        models: () => Response.json({ error: "unavailable" }, { status: 503 }),
      });
      try {
        const settingsPath = join(home, ".fx", "settings.json");
        mkdirSync(join(home, ".fx"), { recursive: true });
        writeFileSync(settingsPath, JSON.stringify({ provider: "codex" }));
        const tracePath = join(home, "trace.log");
        const selection = await runFx(["provider", "gateway"], {
          env: {
            ...modelsGatewayEnv(home, `${gateway.baseUrl}/coding-agent/v1/models`),
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "catalog",
          },
        });
        expect(selection.code).not.toBe(0);
        expect(selection.stderr).toBe(
          "fx provider: Vercel AI Gateway did not answer (HTTP 503), so fx could not load its model list. Try again in a moment.\n",
        );
        expect(readFileSync(tracePath, "utf8")).toContain(
          "provider selection catalog failed provider=gateway category=gateway_unavailable http_status=503",
        );
        expect(JSON.parse(readFileSync(settingsPath, "utf8")).provider).toBe("codex");
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  for (const scenario of [
    {
      name: "rate limiting",
      response: () => Response.json({ error: "slow down" }, { status: 429 }),
      code: "RateLimited",
    },
    {
      name: "malformed JSON",
      response: () => new Response("{not-json", {
        headers: { "content-type": "application/json" },
      }),
      code: "MalformedResponse",
    },
    {
      name: "a malformed top-level catalog array",
      response: () => Response.json([]),
      code: "MalformedResponse",
    },
    {
      name: "a catalog without data",
      response: () => Response.json({}),
      code: "MalformedResponse",
    },
    {
      name: "a catalog with non-array data",
      response: () => Response.json({ data: {} }),
      code: "MalformedResponse",
    },
  ]) {
    test(
      `fx models preserves ${scenario.name} without anonymous retry`,
      async () => {
        const home = createIsolatedTestHome();
        const gateway = startFakeGateway([], { models: scenario.response });
        try {
          const result = await runFx(["models", "--json"], {
            env: modelsGatewayEnv(home, `${gateway.baseUrl}/coding-agent/v1/models`),
          });

          expect(result.code).not.toBe(0);
          expect(result.stderr).toBe("");
          expect(JSON.parse(result.stdout.trim()).code).toBe(scenario.code);
          expect(gateway.modelRequests).toHaveLength(1);
          expect(gateway.modelRequests[0]!.headers.get("authorization")).toBe(`Bearer ${SEEDED_GATEWAY_TOKEN}`);
        } finally {
          gateway.stop();
          cleanupIsolatedTestHome(home);
        }
      },
      TIMEOUT,
    );
  }

  test(
    "cancelling fx models does not retry anonymously",
    async () => {
      const home = createIsolatedTestHome();
      const gateway = startFakeGateway([], {
        models: () => new Promise<Response>(() => {}),
      });
      const proc = bunSpawnFx(["models", "--json"], {
        cwd: REPO_ROOT,
        env: fxChildEnv(modelsGatewayEnv(home, `${gateway.baseUrl}/coding-agent/v1/models`)),
        stdout: "pipe",
        stderr: "pipe",
      });

      try {
        const started = Date.now();
        while (gateway.modelRequests.length === 0) {
          if (Date.now() - started >= TIMEOUT) {
            throw new Error("timed out waiting for the cancellable model request");
          }
          await Bun.sleep(25);
        }
        expect(gateway.modelRequests).toHaveLength(1);
        expect(gateway.modelRequests[0]!.headers.get("authorization")).toBe(`Bearer ${SEEDED_GATEWAY_TOKEN}`);

        proc.kill("SIGTERM");
        await proc.exited;
        expect(gateway.modelRequests).toHaveLength(1);
      } finally {
        proc.kill("SIGKILL");
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx models rejects E2E gateway redirects without contacting the target",
    async () => {
      const home = createIsolatedTestHome();
      const captureRequests: string[] = [];
      const captureServer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch(request) {
          captureRequests.push(
            `${request.method} ${new URL(request.url).pathname} authorization=${request.headers.get("authorization") ?? ""}`,
          );
          return Response.json({ data: [] });
        },
      });
      const redirectServer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch() {
          return Response.redirect(`http://127.0.0.1:${captureServer.port}/capture`, 302);
        },
      });

      try {
        const r = await runFx(["models", "--json"], {
          env: {
            HOME: home,
            FX_DISABLE_KEYCHAIN: "1",
            AI_GATEWAY_API_KEY: "redirect-proof-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_TEST_GATEWAY_MODELS_URL: `http://127.0.0.1:${redirectServer.port}/v1/models`,
          },
        });

        expect(captureRequests).toEqual([]);
        expect(r.code).not.toBe(0);
        expect(r.stderr).toBe("");
        expect(JSON.parse(r.stdout.trim())).toMatchObject({
          kind: "models",
          error: expect.stringContaining("could not list models:"),
          code: expect.any(String),
        });
      } finally {
        redirectServer.stop(true);
        captureServer.stop(true);
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  // Mirror the gateway's credential handling for private model catalogs.
  for (const scenario of [
    {
      name: "uses the anonymous public catalog without a credential",
      seedFxLogin: false,
      expiredFxLogin: false,
      authEnv: {},
      expectAuthHeader: false,
      expectPrivate: false,
      expectedTrace:
        "requested_access=public_only credential_source=none effective_access=public_only public_only_reason=no_credential anonymous_fallback=false outcome=loaded failure_category=none http_status=none retryable=none",
    },
    {
      name: "uses the selected fx login team catalog",
      seedFxLogin: true,
      expiredFxLogin: false,
      authEnv: {},
      expectAuthHeader: true,
      expectPrivate: true,
      expectedTeamQuery: "team_123",
      expectedTrace:
        "requested_access=authenticated credential_source=fx_login effective_access=authenticated public_only_reason=none anonymous_fallback=false outcome=loaded failure_category=none http_status=none retryable=none",
    },
    {
      name: "refreshes an expired fx login before loading the selected team catalog",
      seedFxLogin: true,
      expiredFxLogin: true,
      authEnv: {},
      expectAuthHeader: true,
      expectPrivate: true,
      expectedTeamQuery: "team_123",
      expectedTrace:
        "requested_access=authenticated credential_source=fx_login effective_access=authenticated public_only_reason=none anonymous_fallback=false outcome=loaded failure_category=none http_status=none retryable=none",
    },
    {
      name: "sends an API key so the catalog includes team-private models",
      seedFxLogin: false,
      expiredFxLogin: false,
      authEnv: { AI_GATEWAY_API_KEY: SEEDED_GATEWAY_TOKEN },
      expectAuthHeader: true,
      expectPrivate: true,
      expectedTrace:
        "requested_access=authenticated credential_source=ai_gateway_api_key effective_access=authenticated public_only_reason=none anonymous_fallback=false outcome=loaded failure_category=none http_status=none retryable=none",
    },
    {
      name: "sends deployment OIDC so the catalog includes team-private models",
      seedFxLogin: false,
      expiredFxLogin: false,
      authEnv: { VERCEL_OIDC_TOKEN: SEEDED_GATEWAY_TOKEN },
      expectAuthHeader: true,
      expectPrivate: true,
      expectedTrace:
        "requested_access=authenticated credential_source=vercel_oidc_token effective_access=authenticated public_only_reason=none anonymous_fallback=false outcome=loaded failure_category=none http_status=none retryable=none",
    },
  ]) {
    test(
      `fx models --json ${scenario.name}`,
      async () => {
        const root = mkdtempSync(join(tmpdir(), "fx-e2e-team-models-"));
        const requests: Array<{ headers: Headers; teamId: string | null }> = [];
        const oauthRequests: string[] = [];
        const server = Bun.serve({
          hostname: "127.0.0.1",
          port: 0,
          async fetch(request) {
            const headers = new Headers(request.headers);
            const url = new URL(request.url);
            if (url.pathname === "/.well-known/openid-configuration") {
              oauthRequests.push(url.pathname);
              return Response.json({
                issuer: `http://127.0.0.1:${server.port}`,
                device_authorization_endpoint: `http://127.0.0.1:${server.port}/oauth/device`,
                token_endpoint: `http://127.0.0.1:${server.port}/oauth/token`,
                revocation_endpoint: `http://127.0.0.1:${server.port}/oauth/revoke`,
              });
            }
            if (url.pathname === "/oauth/token") {
              oauthRequests.push(url.pathname);
              await request.text();
              return Response.json({
                access_token: SEEDED_GATEWAY_TOKEN,
                refresh_token: "rotated-refresh-token",
                expires_in: 3600,
                scope: "openid",
                token_type: "Bearer",
              });
            }
            requests.push({ headers, teamId: url.searchParams.get("teamId") });
            const seededAuth =
              headers.get("authorization") === `Bearer ${SEEDED_GATEWAY_TOKEN}` &&
              (!scenario.seedFxLogin || url.searchParams.get("teamId") === "team_123");
            return Response.json({
              data: [
                { id: "public/sentinel", type: "language", tags: ["tool-use"] },
                ...(seededAuth
                  ? [{ id: "private/blue-hornbill", type: "language", tags: ["tool-use"] }]
                  : []),
              ],
            });
          },
        });

        try {
          const home = join(root, "home");
          const workspace = join(root, "workspace");
          const tracePath = join(root, "catalog-trace.log");
          mkdirSync(home);
          mkdirSync(workspace);
          if (scenario.seedFxLogin) {
            writeSeededFxAuth(
              home,
              "team_123",
              `http://127.0.0.1:${server.port}`,
              scenario.expiredFxLogin
                ? Date.now() - 60_000
                : Date.now() + 60 * 60 * 1000,
            );
          }

          const r = await runFx(["models", "--json"], {
            cwd: realpathSync(workspace),
            env: {
              ...NO_GATEWAY_AUTH,
              ...scenario.authEnv,
              HOME: realpathSync(home),
              FX_DISABLE_KEYCHAIN: "1",
              FX_AUTO_UPGRADE: "0",
              FX_GATEWAY_BASE_URL: `http://127.0.0.1:${server.port}`,
              FX_TEST_GATEWAY_MODELS_URL: undefined,
              FX_TRACE_LOG: tracePath,
              FX_TRACE_SCOPES: "catalog",
            },
            timeoutMs: TIMEOUT,
          });

          expect(r.code).toBe(0);
          expect(r.stderr).toBe("");
          const json = JSON.parse(r.stdout.trim());
          expect(json.kind).toBe("models");
          expect(requests).toHaveLength(1);
          if (scenario.expectAuthHeader) {
            expect(requests[0]!.headers.get("authorization")).toBe(`Bearer ${SEEDED_GATEWAY_TOKEN}`);
          } else {
            expect(requests[0]!.headers.get("authorization")).toBeNull();
            expect(requests[0]!.headers.get("x-vercel-ai-gateway-team")).toBeNull();
          }
          expect(requests[0]!.teamId).toBe(scenario.expectedTeamQuery ?? null);
          expect(oauthRequests).toEqual(
            scenario.expiredFxLogin
              ? ["/.well-known/openid-configuration", "/oauth/token"]
              : [],
          );
          expect(json.ids).toContain("public/sentinel");
          if (scenario.expectPrivate) {
            expect(json.ids).toContain("private/blue-hornbill");
          } else {
            expect(json.ids).not.toContain("private/blue-hornbill");
          }
          expect(json.private_models_hidden).toBe(!scenario.expectPrivate);
          if (scenario.seedFxLogin && !scenario.expiredFxLogin) {
            expect(requests[0]!.headers.get("x-vercel-ai-gateway-team")).toBeNull();
          }

          const trace = readFileSync(tracePath, "utf8");
          const events = catalogTraceEvents(trace);
          expect(events).toHaveLength(1);
          expect(events[0]).toContain(scenario.expectedTrace);
          for (const secret of [
            SEEDED_GATEWAY_TOKEN,
            "seeded-refresh-token",
            "team_123",
            "vercel-labs",
          ]) {
            expect(trace).not.toContain(secret);
          }
        } finally {
          server.stop(true);
          rmSync(root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  test.skipIf(!HAS_API_KEY)(
    "fx models --json returns valid models JSON",
    async () => {
      const home = createIsolatedTestHome();
      try {
        const r = await runFx(["models", "--json"], { env: { HOME: home }, timeoutMs: 30_000 });
        expect(r.code).toBe(0);
        const json = JSON.parse(r.stdout.trim());
        expect(json.kind).toBe("models");
        expect(json).toHaveProperty("count");
        expect(Array.isArray(json.ids)).toBe(true);
        expect(json.ids.length).toBeGreaterThan(0);
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    30_000,
  );
});

describe("cli: credits", () => {
  test(
    "fx credits --json preserves Gateway HTTP denial details",
    async () => {
      const home = createIsolatedTestHome();
      const requests: Array<{
        method: string;
        path: string;
        authorizationMatchesExpected: boolean;
      }> = [];
      const server = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch(request) {
          requests.push({
            method: request.method,
            path: new URL(request.url).pathname,
            authorizationMatchesExpected:
              request.headers.get("authorization") ===
              "Bearer credits-fake-key",
          });
          return Response.json(
            { error: { code: "credit_card_required", message: "Buy credits to use AI Gateway." } },
            { status: 403 },
          );
        },
      });

      try {
        const r = await runFx(["credits", "--json"], {
          env: {
            AI_GATEWAY_API_KEY: "credits-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            HOME: realpathSync(home),
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_GATEWAY_CREDITS_URL: `http://127.0.0.1:${server.port}/v1/credits`,
            HOME: home,
          },
        });

        expect(requests).toEqual([{
          method: "GET",
          path: "/v1/credits",
          authorizationMatchesExpected: true,
        }]);
        expect(r.code).not.toBe(0);
        expect(r.stderr).toBe("");
        const json = JSON.parse(r.stdout.trim());
        expect(json.kind).toBe("credits");
        expect(json.error).toContain("API access denied");
        expect(json.error).toContain("HTTP 403");
        expect(json.error).toContain("Buy credits to use AI Gateway.");
      } finally {
        server.stop(true);
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx credits reports the amount used and the team's Token Pass credit in text and JSON",
    async () => {
      const home = createIsolatedTestHome();
      // AI Gateway names the amount spent `total_used`, which fx reports as used.
      const server = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch: () =>
          Response.json({
            balance: "12.50",
            total_used: "4.50",
            token_pass: { remaining: "79.92906", resets_at: "2026-12-05T08:00:00.000Z" },
          }),
      });

      try {
        const env = {
          AI_GATEWAY_API_KEY: "credits-fake-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_GATEWAY_CREDITS_URL: `http://127.0.0.1:${server.port}/v1/credits`,
        };
        const json = await runFx(["credits", "--json"], { env });
        expect(json.code).toBe(0);
        expect(json.stderr).toBe("");
        const credits = JSON.parse(json.stdout.trim());
        expect(credits.used).toBe("4.50");
        expect(credits.token_pass).toEqual({
          remaining: "79.92906",
          resets_at: "2026-12-05T08:00:00.000Z",
        });

        const text = await runFx(["credits"], { env });
        expect(text.code).toBe(0);
        expect(text.stdout).toContain("[credits] used=4.50\n");
        expect(text.stdout).toContain("[credits] token_pass_remaining=79.92906\n");
        expect(text.stdout).toContain("[credits] token_pass_resets_at=2026-12-05T08:00:00.000Z\n");
      } finally {
        server.stop(true);
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx credits --json reads an answer at its 1 MiB cap and refuses a larger one",
    async () => {
      const home = createIsolatedTestHome();
      // fx reads at most this much of a credits answer (credits_response_max_bytes).
      const cap = 1024 * 1024;
      let size = cap;
      const server = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch: () => {
          const head = '{"balance":"12.50","total_used":"4.50","pad":"';
          const tail = '"}';
          return new Response(head + "x".repeat(size - head.length - tail.length) + tail, {
            headers: { "content-type": "application/json" },
          });
        },
      });

      try {
        const env = {
          AI_GATEWAY_API_KEY: "credits-fake-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_GATEWAY_CREDITS_URL: `http://127.0.0.1:${server.port}/v1/credits`,
        };
        const atCap = await runFx(["credits", "--json"], { env });
        expect(atCap.code, atCap.stderr).toBe(0);
        expect(atCap.stderr).toBe("");
        expect(JSON.parse(atCap.stdout.trim()).used).toBe("4.50");

        // A 5 MiB answer, as the catalog readers refuse one past their cap.
        size = 5 * cap;
        const over = await runFx(["credits", "--json"], { env });
        expect(over.code).toBe(1);
        expect(over.stderr).toBe("");
        const json = JSON.parse(over.stdout.trim());
        expect(json.kind).toBe("credits");
        expect(json.error).toContain("unexpected response from gateway");
      } finally {
        server.stop(true);
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask points a team whose Token Pass credit is used up at the Token Pass tab when AI Gateway's balance 402 arrives",
    async () => {
      const home = createIsolatedTestHome();
      let hasPass = true;
      // AI Gateway checks the balance before it routes, and passes a request
      // on pass credit while any is left; with the pass spent and no AI
      // Gateway credit, every credential gets this 402.
      const balanceRefusal = () => Response.json({
        error: {
          message: "AI Gateway requires a positive credit balance for all requests (including BYOK requests). Buy AI Gateway Credit at https://vercel.com/acme/~/ai-gateway?modal=top-up.",
          type: "insufficient_funds",
        },
      }, { status: 402 });
      const gateway = startFakeGateway([balanceRefusal, balanceRefusal], {
        usage: (url) => url.pathname === "/coding-agent/v1/credits"
          ? Response.json({ balance: "0", token_pass: hasPass ? { remaining: "0", resets_at: "2027-01-14T08:00:00.000Z" } : null })
          : null,
      });
      try {
        const env = {
          AI_GATEWAY_API_KEY: "fake-spent-pass-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
        };
        const hint = "See when Token Pass credit resets in the Token Pass tab at https://vercel.com/d?to=%2F%5Bteam%5D%2F%7E%2Fai-gateway%2Ftoken-pass.";
        const spent = await runFx(["ask", "--no-save", "Reply with OK."], { env });
        expect(spent.code).toBe(1);
        expect(spent.stderr).toContain("AI Gateway requires a positive credit balance");
        expect(spent.stderr).toContain(hint);

        // The same 402 to a team without Token Pass says nothing of it.
        hasPass = false;
        const plain = await runFx(["ask", "--no-save", "Reply with OK."], { env });
        expect(plain.code).toBe(1);
        expect(plain.stderr).toContain("AI Gateway requires a positive credit balance");
        expect(plain.stderr).not.toContain("Token Pass");
        expect(gateway.requests).toHaveLength(2);
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    60_000,
  );

  test(
    "fx ask starts a team with Token Pass on the Token Pass default, keeps a chosen model, and saves the answer",
    async () => {
      const home = createIsolatedTestHome();
      let hasPass = true;
      let tracePath = "";
      const trace = () => (existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "");
      const creditsAnswer = () => Response.json({ balance: "5.00", token_pass: hasPass ? { remaining: "79.92906" } : null });
      // While set, the credits check's answer waits for the run's model
      // request, so the run chooses its model on the saved answer alone.
      let holdCredits = false;
      const held: Array<() => void> = [];
      const releaseHeld = () => {
        holdCredits = false;
        for (const send of held.splice(0)) send();
      };
      let lookupFinished: Promise<void> = Promise.resolve();
      // The test's end stops the lookup wait, so it does not poll a removed folder.
      const stopLookupWait = new AbortController();
      const gateway = startFakeGateway([
        fakeGatewayFinalText("TOKEN_PASS_ASK"),
        fakeGatewayFinalText("CHOSEN_MODEL_ASK"),
        async () => {
          // fx chose the model before the check answered. Send the answer,
          // and reply once the lookup has it, so the run saves it at its end.
          releaseHeld();
          lookupFinished = pollUntil(
            home,
            () => trace().includes("[credits] lookup finished"),
            10_000,
            "`[credits] lookup finished` in the trace",
            stopLookupWait.signal,
          );
          await lookupFinished.catch(() => {});
          return fakeGatewayFinalText("SAVED_ANSWER_ASK");
        },
        fakeGatewayFinalText("NO_PASS_ASK"),
      ], {
        usage: (url) => {
          if (url.pathname !== "/coding-agent/v1/credits") return null;
          if (!holdCredits) return creditsAnswer();
          return new Promise<Response>((resolve) => held.push(() => resolve(creditsAnswer())));
        },
      });
      try {
        const env = {
          AI_GATEWAY_API_KEY: "fake-token-pass-ask-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
          FX_TRACE_SCOPES: "credits",
        };
        const ask = async (args: string[], answer: string) => {
          // Runs that save their session save the answer too; a --no-save run
          // leaves the profile as it was.
          tracePath = join(home, `${answer}.trace.log`);
          const result = await runFx(["ask", "--json", ...args, "Which model answers?"], {
            env: { ...env, FX_TRACE_LOG: tracePath },
            timeoutMs: TIMEOUT,
          });
          expect(result.code, result.stderr).toBe(0);
          expect(result.stdout).toContain(answer);
        };
        const models = () => gateway.requests.map((request) => request.headers.get("ai-language-model-id"));
        const saved = () => Object.values(JSON.parse(readFileSync(join(home, ".fx", "token-pass.json"), "utf8")).teams);

        // No saved answer: fx waits for the check and starts on Token Pass.
        await ask([], "TOKEN_PASS_ASK");
        expect(models()).toEqual(["deepseek/deepseek-v4.1-flash"]);
        expect(saved()).toEqual(["has_pass"]);

        // A model the run names wins.
        await ask(["--model", FAKE_GATEWAY_MODEL], "CHOSEN_MODEL_ASK");
        expect(models()[1]).toBe(FAKE_GATEWAY_MODEL);

        // The team loses Token Pass: this run still follows the saved
        // answer, its check saves the new one, and the next run follows it.
        hasPass = false;
        holdCredits = true;
        await ask([], "SAVED_ANSWER_ASK");
        await lookupFinished;
        expect(models()[2]).toBe("deepseek/deepseek-v4.1-flash");
        expect(saved()).toEqual(["no_pass"]);
        await ask([], "NO_PASS_ASK");
        expect(models()[3]).toBe("google/gemini-4-neon");
      } finally {
        stopLookupWait.abort();
        releaseHeld();
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask says once per run that AI Gateway credit paid for a Token Pass reply because the pass is used up, in text and JSON",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "work");
      mkdirSync(workspace);
      writeFileSync(join(workspace, "notes.md"), "Token Pass notes\n");
      const notice = "Token Pass is used up for now, so AI Gateway credit paid for this reply. See when it resets in fx usage.";
      const gateway = startFakeGateway([
        // The text run takes two requests, and AI Gateway credit pays for both.
        fakeGatewaySse([
          { type: "tool-call", toolCallId: "notes_1", toolName: "read_file", input: { path: "notes.md" } },
          {
            type: "finish",
            finishReason: { unified: "tool-calls", raw: "tool-calls" },
            providerMetadata: { gateway: { routing: tokenPassUsedUpRouting } },
          },
        ]),
        fakeGatewayRoutedFinalText("CREDIT_PAID_TEXT_ASK", tokenPassUsedUpRouting),
        fakeGatewayRoutedFinalText("CREDIT_PAID_JSON_ASK", tokenPassUsedUpRouting),
        fakeGatewayRoutedFinalText("PASS_PAID_ASK", tokenPassServedRouting),
      ], {
        models: tokenPassCatalog(true),
        usage: (url) => url.pathname === "/coding-agent/v1/credits"
          ? Response.json({ balance: "5.00", token_pass: { remaining: "0" } })
          : null,
      });
      try {
        const env = {
          AI_GATEWAY_API_KEY: "fake-token-pass-used-up-ask-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
        };
        const count = (text: string) => text.split(notice).length - 1;

        const text = await runFx(["ask", "Read notes.md, then answer."], { cwd: workspace, env, timeoutMs: TIMEOUT });
        expect(text.code, text.stderr).toBe(0);
        expect(text.stdout).toContain("CREDIT_PAID_TEXT_ASK");
        expect(count(text.stdout)).toBe(0);
        expect(count(text.stderr)).toBe(1);
        expect(text.stderr).toContain(`[notice] ${notice}\n`);

        const json = await runFx(["ask", "--json", "Answer."], { cwd: workspace, env, timeoutMs: TIMEOUT });
        expect(json.code, json.stderr).toBe(0);
        const result = JSON.parse(json.stdout);
        expect(result.output).toContain("CREDIT_PAID_JSON_ASK");
        expect(result.notices.filter((entry: { text: string }) => entry.text === notice))
          .toEqual([{ topic: "system", tone: "neutral", text: notice }]);

        // A reply the pass paid for says nothing about AI Gateway credit.
        const paid = await runFx(["ask", "--json", "Answer again."], { cwd: workspace, env, timeoutMs: TIMEOUT });
        expect(paid.code, paid.stderr).toBe(0);
        expect(JSON.parse(paid.stdout).output).toContain("PASS_PAID_ASK");
        expect(count(paid.stdout + paid.stderr)).toBe(0);
        expect(gateway.requests.map((request) => request.headers.get("ai-language-model-id")))
          .toEqual(Array(4).fill("deepseek/deepseek-v4.1-flash"));
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --resume goes on with the Token Pass default its session started on",
    async () => {
      const home = createIsolatedTestHome();
      const gateway = startFakeGateway([fakeGatewayFinalText("TOKEN_PASS_START_ASK"), fakeGatewayFinalText("TOKEN_PASS_RESUMED_ASK")], {
        usage: (url) => url.pathname === "/coding-agent/v1/credits"
          ? Response.json({ balance: "5.00", token_pass: { remaining: "79.92906" } })
          : null,
      });
      try {
        const env = {
          AI_GATEWAY_API_KEY: "fake-token-pass-resume-ask-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
        };
        const first = await runFx(["ask", "--json", "Which model answers?"], { env, timeoutMs: TIMEOUT });
        expect(first.code, first.stderr).toBe(0);
        const sessionId = JSON.parse(first.stdout).session_id;
        const resumed = await runFx(["ask", "--json", "--resume", sessionId, "Which model answers now?"], { env, timeoutMs: TIMEOUT });
        expect(resumed.code, resumed.stderr).toBe(0);
        expect(resumed.stdout).toContain("TOKEN_PASS_RESUMED_ASK");
        expect({
          sent: gateway.requests.map((request) => request.headers.get("ai-language-model-id")),
          reported: JSON.parse(resumed.stdout).model,
        }).toEqual({
          sent: ["deepseek/deepseek-v4.1-flash", "deepseek/deepseek-v4.1-flash"],
          reported: "deepseek/deepseek-v4.1-flash",
        });
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --no-save leaves the profile as it was when the Token Pass check answers",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-no-save-token-pass-"));
      const home = join(root, "home");
      mkdirSync(home);
      let creditsAnswered = 0;
      const gateway = startFakeGateway([fakeGatewayFinalText("NO_PROFILE_ASK"), fakeGatewayFinalText("PROFILE_ASK")], {
        usage: (url) => {
          if (url.pathname !== "/coding-agent/v1/credits") return null;
          creditsAnswered += 1;
          return Response.json({ balance: "5.00", token_pass: { remaining: "79.92906" } });
        },
      });
      try {
        const env = {
          AI_GATEWAY_API_KEY: "fake-no-save-token-pass-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
          FX_AUTO_UPGRADE: "0",
        };
        // With no saved answer the run waits for the check, which answers
        // that the team has Token Pass, and starts on the Token Pass default.
        const first = await runFx(["ask", "--json", "--no-save", "Which model answers?"], { env, timeoutMs: TIMEOUT });
        expect(first.code, first.stderr).toBe(0);
        expect(first.stdout).toContain("NO_PROFILE_ASK");
        expect(creditsAnswered).toBe(1);
        expect(gateway.requests[0]!.headers.get("ai-language-model-id")).toBe("deepseek/deepseek-v4.1-flash");
        expect(existsSync(join(home, ".fx"))).toBe(false);

        // With a profile, the run leaves every file in it as it was.
        mkdirSync(join(home, ".fx"), { mode: 0o700 });
        writeFileSync(join(home, ".fx", "settings.json"), "{}\n", { mode: 0o600 });
        const before = snapshotTree(home);
        const second = await runFx(["ask", "--json", "--no-save", "Which model answers?"], { env, timeoutMs: TIMEOUT });
        expect(second.code, second.stderr).toBe(0);
        expect(second.stdout).toContain("PROFILE_ASK");
        expect(creditsAnswered).toBe(2);
        expect(snapshotTree(home)).toEqual(before);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx processes that save Token Pass answers at once keep every team's answer, private to the user",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-token-pass-writers-"));
      const home = join(root, "home");
      mkdirSync(home);
      const savedPath = join(home, ".fx", "token-pass.json");
      const writers = 8;
      const rounds = 3;
      const gateway = startFakeGateway(
        Array.from({ length: writers * rounds }, () => fakeGatewayFinalText("TOKEN_PASS_WRITER")),
        { usage: (url) => url.pathname === "/coding-agent/v1/credits" ? Response.json({ balance: "5.00", token_pass: { remaining: "10.0" } }) : null },
      );
      try {
        for (let round = 0; round < rounds; round += 1) {
          rmSync(join(home, ".fx"), { recursive: true, force: true });
          const results = await Promise.all(Array.from({ length: writers }, (_, index) =>
            runFx(["ask", "--json", "Which model answers?"], {
              // Outside the repository, so eight fx at once read no workspace.
              cwd: root,
              env: {
                AI_GATEWAY_API_KEY: `fake-token-pass-writer-${round}-${index}`,
                VERCEL_OIDC_TOKEN: undefined,
                HOME: home,
                FX_MODEL: undefined,
                FX_DISABLE_KEYCHAIN: "1",
                FX_GATEWAY_BASE_URL: gateway.baseUrl,
                FX_GATEWAY_CHAT_URL: gateway.chatUrl,
                FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
                FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
                FX_AUTO_UPGRADE: "0",
              },
              timeoutMs: TIMEOUT,
            })));
          for (const result of results) expect(result.code, result.stderr).toBe(0);
          const teams = JSON.parse(readFileSync(savedPath, "utf8")).teams;
          expect(Object.values(teams)).toEqual(Array.from({ length: writers }, () => "has_pass"));
          expect(lstatSync(savedPath).mode & 0o777).toBe(0o600);
        }
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test(
    "fx logout vercel keeps the Token Pass answers of credentials it did not sign out",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-token-pass-logout-")));
      const fxDir = join(home, ".fx");
      mkdirSync(fxDir, { recursive: true, mode: 0o700 });
      chmodSync(fxDir, 0o700);
      writeFileSync(join(fxDir, "auth.json"), JSON.stringify({
        version: 1, issuer: "http://127.0.0.1:9", client_id: "test-client", access_token: "fxsentinel-d4-e2e-logout-access",
        refresh_token: "fxsentinel-d4-e2e-logout-refresh", expires_at_ms: Date.now() + 3_600_000,
        scope: "openid offline_access", token_type: "Bearer", team_id: "team_1", team_slug: "example-team",
      }) + "\n", { mode: 0o600 });
      const savedPath = join(fxDir, "token-pass.json");
      // An API key's answer: the old fx login names no account, so it has none.
      const saved = JSON.stringify({ teams: { "0123456789abcdef0123456789abcdef": "has_pass" } }) + "\n";
      writeFileSync(savedPath, saved, { mode: 0o600 });
      try {
        const result = await runFx(["logout", "vercel"], {
          env: { ...NO_GATEWAY_AUTH, HOME: home, FX_DISABLE_KEYCHAIN: "1", FX_TEST_OAUTH_ISSUER_URL: "http://127.0.0.1:9" },
          timeoutMs: TIMEOUT,
        });
        expect(result.code, result.stderr).toBe(0);
        expect(existsSync(join(fxDir, "auth.json"))).toBe(false);
        expect(readFileSync(savedPath, "utf8")).toBe(saved);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx logout vercel forgets the Token Pass answer saved under the signed-out login's account and team, and only that one",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-token-pass-logout-account-")));
      const fxDir = join(home, ".fx");
      signInKeyedFxLogin(home, {
        issuer: "http://127.0.0.1:9", client_id: "test-client", access_token: "fxsentinel-d4-e2e-logout-account-access",
        refresh_token: "fxsentinel-d4-e2e-logout-account-refresh", expires_at_ms: Date.now() + 3_600_000,
        scope: "openid offline_access", token_type: "Bearer", team_id: "team_1", team_slug: "example-team", account_id: "acct_signed_out",
      });
      // src/core/gateway/token_pass.zig `identity`: an fx login's answer is
      // saved under its account and its team.
      const loginAnswer = (account: string, team: string) =>
        createHash("sha256").update(`login\0${account}\0${team}`).digest("hex").slice(0, 32);
      const signedOut = loginAnswer("acct_signed_out", "team_1");
      const otherTeam = loginAnswer("acct_signed_out", "team_2");
      const otherAccount = loginAnswer("acct_other", "team_1");
      const apiKey = "0123456789abcdef0123456789abcdef";
      const savedPath = join(fxDir, "token-pass.json");
      writeFileSync(savedPath, JSON.stringify({
        teams: { [signedOut]: "has_pass", [otherTeam]: "has_pass", [otherAccount]: "no_pass", [apiKey]: "has_pass" },
      }) + "\n", { mode: 0o600 });
      try {
        const result = await runFx(["logout", "vercel"], {
          env: { ...NO_GATEWAY_AUTH, HOME: home, FX_DISABLE_KEYCHAIN: "1", FX_TEST_OAUTH_ISSUER_URL: "http://127.0.0.1:9" },
          timeoutMs: TIMEOUT,
        });
        expect(result.code, result.stderr).toBe(0);
        expect(anyFxLoginStored(home)).toBe(false);
        expect(JSON.parse(readFileSync(savedPath, "utf8")).teams).toEqual({ [otherTeam]: "has_pass", [otherAccount]: "no_pass", [apiKey]: "has_pass" });
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --no-save starts on the saved Token Pass answer and leaves it as it was when the check answers otherwise or late",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-no-save-saved-token-pass-"));
      const home = join(root, "home");
      mkdirSync(home);
      const savedPath = join(home, ".fx", "token-pass.json");
      let tracePath = "";
      const trace = () => (existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "");
      const hasPass = () => Response.json({ balance: "5.00", token_pass: { remaining: "79.92906" } });
      const noPass = () => Response.json({ balance: "5.00", token_pass: null });
      // Each run sets how the credits check answers; a held answer is sent
      // when the run's model request arrives, or after the run.
      let credits: () => Response | Promise<Response> = hasPass;
      const held: Array<() => void> = [];
      const hold = (answer: () => Response) => () =>
        new Promise<Response>((resolve) => held.push(() => resolve(answer())));
      const releaseHeld = () => {
        for (const send of held.splice(0)) send();
      };
      let lookupFinished: Promise<void> = Promise.resolve();
      // The test's end stops the lookup wait, so it does not poll a removed folder.
      const stopLookupWait = new AbortController();
      const gateway = startFakeGateway([
        fakeGatewayFinalText("SAVING_ASK"),
        async () => {
          // fx chose the model before the check answered. Send the answer,
          // and reply once the lookup has it, so the run takes it at its end.
          releaseHeld();
          lookupFinished = pollUntil(
            root,
            () => trace().includes("[credits] lookup finished"),
            10_000,
            "`[credits] lookup finished` in the trace",
            stopLookupWait.signal,
          );
          await lookupFinished.catch(() => {});
          return fakeGatewayFinalText("NO_PASS_ASK");
        },
        fakeGatewayFinalText("LATE_ASK"),
      ], {
        usage: (url) => url.pathname === "/coding-agent/v1/credits" ? credits() : null,
      });
      try {
        const ask = async (args: string[], answer: string) => {
          tracePath = join(root, `${answer}.trace.log`);
          const result = await runFx(["ask", "--json", ...args, "Which model answers?"], {
            env: {
              AI_GATEWAY_API_KEY: "fake-no-save-saved-answer-key",
              VERCEL_OIDC_TOKEN: undefined,
              HOME: home,
              FX_MODEL: undefined,
              FX_DISABLE_KEYCHAIN: "1",
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
              FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
              FX_AUTO_UPGRADE: "0",
              FX_TRACE_LOG: tracePath,
              FX_TRACE_SCOPES: "credits,token_pass",
            },
            timeoutMs: TIMEOUT,
          });
          expect(result.code, result.stderr).toBe(0);
          expect(result.stdout).toContain(answer);
        };
        const models = () => gateway.requests.map((request) => request.headers.get("ai-language-model-id"));

        // A run that saves its session saves that the team has Token Pass.
        await ask([], "SAVING_ASK");
        expect(models()).toEqual(["deepseek/deepseek-v4.1-flash"]);
        expect(Object.values(JSON.parse(readFileSync(savedPath, "utf8")).teams)).toEqual(["has_pass"]);
        const savedBytes = readFileSync(savedPath);
        const before = snapshotTree(home);

        // The team lost Token Pass. The run starts on the saved answer, takes
        // the check's answer, and saves nothing.
        credits = hold(noPass);
        await ask(["--no-save"], "NO_PASS_ASK");
        await lookupFinished;
        expect(models()[1]).toBe("deepseek/deepseek-v4.1-flash");
        expect(trace()).toContain("check answered answer=no_pass");
        expect(readFileSync(savedPath).equals(savedBytes)).toBe(true);
        expect(snapshotTree(home)).toEqual(before);

        // The check answers only after the run: the run neither waits for it
        // nor saves anything. The trace, not a time limit, shows it did not
        // wait.
        credits = hold(noPass);
        await ask(["--no-save"], "LATE_ASK");
        releaseHeld();
        expect(models()[2]).toBe("deepseek/deepseek-v4.1-flash");
        expect(trace()).not.toContain("check wait started");
        expect(trace()).toContain("check dropped reason=ask_finished");
        expect(readFileSync(savedPath).equals(savedBytes)).toBe(true);
        expect(snapshotTree(home)).toEqual(before);
      } finally {
        stopLookupWait.abort();
        releaseHeld();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --no-save leaves the saved Token Pass answer as it was when the credits check fails and the model list's marks answer",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-no-save-credits-down-"));
      const home = join(root, "home");
      mkdirSync(home);
      const savedPath = join(home, ".fx", "token-pass.json");
      let tracePath = "";
      const trace = () => (existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "");
      let creditsDown = false;
      let creditsFailed = 0;
      let lookupFinished: Promise<void> = Promise.resolve();
      // The test's end stops the lookup wait, so it does not poll a removed folder.
      const stopLookupWait = new AbortController();
      const gateway = startFakeGateway([
        fakeGatewayFinalText("SAVING_ASK"),
        async () => {
          // Reply once the lookup has the 503, so it fails during the run.
          lookupFinished = pollUntil(
            root,
            () => trace().includes("[credits] lookup finished"),
            10_000,
            "`[credits] lookup finished` in the trace",
            stopLookupWait.signal,
          );
          await lookupFinished.catch(() => {});
          return fakeGatewayFinalText("CREDITS_DOWN_ASK");
        },
      ], {
        // AI Gateway marks Token Pass models only for a team with a pass.
        models: tokenPassCatalog(true),
        usage: (url) => {
          if (url.pathname !== "/coding-agent/v1/credits") return null;
          if (!creditsDown) return Response.json({ balance: "5.00", token_pass: null });
          creditsFailed += 1;
          return new Response("unavailable", { status: 503 });
        },
      });
      try {
        const ask = async (args: string[], answer: string) => {
          tracePath = join(root, `${answer}.trace.log`);
          const result = await runFx(["ask", "--json", ...args, "Which model answers?"], {
            env: {
              AI_GATEWAY_API_KEY: "fake-no-save-credits-down-key",
              VERCEL_OIDC_TOKEN: undefined,
              HOME: home,
              FX_MODEL: undefined,
              FX_DISABLE_KEYCHAIN: "1",
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
              FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
              FX_AUTO_UPGRADE: "0",
              FX_TRACE_LOG: tracePath,
              FX_TRACE_SCOPES: "credits,token_pass",
            },
            timeoutMs: TIMEOUT,
          });
          expect(result.code, result.stderr).toBe(0);
          expect(result.stdout).toContain(answer);
        };
        const models = () => gateway.requests.map((request) => request.headers.get("ai-language-model-id"));

        // A run that saves its session waits for the check, which says the
        // team has no Token Pass, and saves that.
        await ask([], "SAVING_ASK");
        expect(models()).toEqual(["google/gemini-4-neon"]);
        expect(Object.values(JSON.parse(readFileSync(savedPath, "utf8")).teams)).toEqual(["no_pass"]);
        const savedBytes = readFileSync(savedPath);
        const before = snapshotTree(home);

        // The credits check fails. The model list's marks say the team has
        // Token Pass, so the run starts on the Token Pass default and saves
        // nothing.
        creditsDown = true;
        await ask(["--no-save"], "CREDITS_DOWN_ASK");
        await lookupFinished;
        expect(creditsFailed).toBe(1);
        expect(models()[1]).toBe("deepseek/deepseek-v4.1-flash");
        expect(trace()).toContain("check answered answer=has_pass source=catalog");
        expect(readFileSync(savedPath).equals(savedBytes)).toBe(true);
        expect(snapshotTree(home)).toEqual(before);
      } finally {
        stopLookupWait.abort();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask takes Token Pass from the model list's marks when the credits check fails",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace);
      const tracePath = join(home, "title-trace.log");
      let titleSent = false;
      // The test's end stops the title wait, so it does not poll a removed folder.
      const stopTitleWait = new AbortController();
      const gateway = startFakeGateway([
        async () => {
          // Reply once the title is done, or after 10 s, as before.
          await waitForCondition(
            () => titleSent && existsSync(tracePath) && readFileSync(tracePath, "utf8").includes("event=title_generation_done"),
            10_000,
            10,
            stopTitleWait.signal,
          ).catch(() => false);
          return fakeGatewayFinalText("CATALOG_PASS_ASK");
        },
      ], {
        models: tokenPassCatalog(true),
        titleResponses: [() => {
          titleSent = true;
          return fakeGatewayFinalText("Catalog Pass Title");
        }],
        usage: (url) => url.pathname === "/coding-agent/v1/credits" ? new Response("unavailable", { status: 503 }) : null,
      });
      try {
        const result = await runFx(["ask", "--json", "Which model answers?"], {
          cwd: workspace,
          env: {
            AI_GATEWAY_API_KEY: "fake-catalog-pass-ask-key",
            VERCEL_OIDC_TOKEN: undefined,
            HOME: home,
            FX_MODEL: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "session",
          },
          timeoutMs: TIMEOUT,
        });
        expect(result.code, result.stderr).toBe(0);
        expect(result.stdout).toContain("CATALOG_PASS_ASK");
        // The marks answer for the team: the run starts on the Token Pass
        // default, titles itself with a Token Pass model, and saves the answer.
        expect(gateway.requests.map((request) => request.headers.get("ai-language-model-id"))).toEqual(["deepseek/deepseek-v4.1-flash"]);
        expect(gateway.titleRequests.map((request) => request.headers.get("ai-language-model-id"))).toEqual(["zai/glm-5.3-flash"]);
        expect(existsSync(tracePath)).toBe(true);
        const trace = readFileSync(tracePath, "utf8");
        expect(trace).toContain("event=title_generation_done status=generated");
        expect(trace).not.toContain("reason=exit_no_wait");
        expect(Object.values(JSON.parse(readFileSync(join(home, ".fx", "token-pass.json"), "utf8")).teams)).toEqual(["has_pass"]);
      } finally {
        stopTitleWait.abort();
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask stops at AI Gateway's Token Pass 5-hour limit after one request and shows when it resets",
    async () => {
      const home = createIsolatedTestHome();
      // AI Gateway's refusal: the type of every rate limit, the reset in the
      // message, and a retry-after that a resend cannot beat.
      const windowMessage =
        "Your Vercel Token Pass 5-hour limit is used up. It resets in 1m (2026-12-18T23:12:30Z). " +
        "Upgrade to Token Pass Plus to remove the 5-hour limit: https://vercel.com/acme/~/ai-gateway/token-pass.";
      const gateway = startDynamicFakeGateway(() =>
        Response.json(
          { error: { message: windowMessage, type: "rate_limit_exceeded", param: { name: "RateLimitExceededError", statusCode: 429 } } },
          { status: 429, headers: { "retry-after": "20" } },
        )
      );
      try {
        const result = await runFx(["ask", "--no-save", "--model", FAKE_GATEWAY_MODEL, "Say hi"], {
          env: {
            AI_GATEWAY_API_KEY: "fake-token-pass-window-key",
            VERCEL_OIDC_TOKEN: undefined,
            HOME: home,
            FX_DISABLE_KEYCHAIN: "1",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
            // Inside this budget a rate limit would wait 20 s and send again.
            FX_TEST_RECOVERY_RETRY_BUDGET_MS: "60000",
          },
          timeoutMs: 2 * TIMEOUT,
        });
        expect(result.code).toBe(1);
        expect(result.stderr).toContain("Token Pass 5-hour limit is used up. It resets in 1m");
        expect(gateway.requests).toHaveLength(1);
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    2 * TIMEOUT,
  );

  test(
    "fx ask --model does not wait for a slow credits check before sending the first model request",
    async () => {
      const home = createIsolatedTestHome();
      const tracePath = join(home, "trace.log");
      let creditsResponded = false;
      let creditsRespondedAtFirstRequest: boolean | null = null;
      let resolveCreditsGate: (() => void) | null = null;
      const creditsGate = new Promise<void>((resolve) => {
        resolveCreditsGate = resolve;
      });
      const releaseCredits = () => {
        resolveCreditsGate?.();
        resolveCreditsGate = null;
      };
      const gateway = startDynamicFakeGateway(() => {
        if (creditsRespondedAtFirstRequest === null) {
          creditsRespondedAtFirstRequest = creditsResponded;
        }
        releaseCredits();
        return fakeGatewayFinalText("FAST_CREDITS_ASK");
      }, {
        usage: (url) => {
          if (url.pathname !== "/coding-agent/v1/credits") return null;
          return creditsGate.then(() => {
            creditsResponded = true;
            return Response.json({ balance: "5.00", token_pass: { remaining: "79.92906" } });
          });
        },
      });
      try {
        const env = {
          AI_GATEWAY_API_KEY: "fake-slow-credits-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "token_pass",
        };
        const result = await runFx(
          ["ask", "--json", "--no-save", "--model", FAKE_GATEWAY_MODEL, "Fast start?"],
          { env, timeoutMs: TIMEOUT },
        );
        expect(result.code, result.stderr).toBe(0);
        expect(result.stdout).toContain("FAST_CREDITS_ASK");
        expect(creditsRespondedAtFirstRequest).toBe(false);
        expect(existsSync(tracePath)).toBe(true);
        const trace = readFileSync(tracePath, "utf8");
        expect(trace).toContain("check started");
        expect(trace).not.toContain("check wait started");
        expect(trace).not.toContain("check wait ended without an answer");
        expect(trace).not.toContain("first prompt sent before the check answered");
      } finally {
        releaseCredits();
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    // Longer than runFx's own TIMEOUT, so the finally block always releases
    // the held credits answer, even when fx never sends a chat request.
    2 * TIMEOUT,
  );

  test.skipIf(!HAS_API_KEY)(
    "fx credits --json returns credits JSON or exits non-zero",
    async () => {
      const home = createIsolatedTestHome();
      try {
        const r = await runFx(["credits", "--json"], { env: { HOME: home }, timeoutMs: 30_000 });
        if (r.code === 0 && r.stdout.trim()) {
          const json = JSON.parse(r.stdout.trim());
          expect(json.kind).toBe("credits");
        } else {
          expect(r.code).not.toBe(0);
        }
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    30_000,
  );
});

describe("cli: replay failures", () => {
  test(
    "fx replay --json preserves structured failures for missing and malformed tapes",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-replay-json-errors-"));
      try {
        const missing = await runFx(["replay", join(root, "missing.fxtape"), "--json"]);
        expect(missing.code).toBe(1);
        expect(missing.stderr).toBe("");
        expect(JSON.parse(missing.stdout.trim())).toMatchObject({
          kind: "replay",
          code: "FileNotFound",
        });

        const malformedPath = join(root, "malformed.fxtape");
        writeFileSync(malformedPath, "not a tape");
        const malformed = await runFx(["replay", malformedPath, "--json"]);
        expect(malformed.code).toBe(1);
        expect(malformed.stderr).toBe("");
        expect(JSON.parse(malformed.stdout.trim())).toMatchObject({
          kind: "replay",
        });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx replay refuses a tape whose terminal is larger than fx draws, in a plain sentence",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-replay-too-large-"));
      try {
        // 4 columns by 65,535 rows: fewer cells than fx's grids hold, but one
        // row more, as no fx records.
        const tapePath = join(root, "tall.fxtape");
        writeFileSync(tapePath, stdoutTape(4, 65_535, ["drawn rows\r\n"]));
        const text = await runFx(["replay", tapePath]);
        expect(text.code).toBe(1);
        expect(text.stdout).toBe("");
        expect(text.stderr).toBe(
          "fx replay: bad tape: its terminal is 4 columns by 65535 rows, and fx replays at most 262144 cells, " +
            "rows times columns, and at most 65534 rows or columns.\n",
        );
        const json = await runFx(["replay", tapePath, "--json"]);
        expect(json.code).toBe(1);
        expect(json.stderr).toBe("");
        expect(JSON.parse(json.stdout.trim())).toMatchObject({ kind: "replay", code: "TerminalTooLarge" });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx replay refuses a tape whose bytes its grid does not read, in a plain sentence",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-replay-refused-bytes-"));
      try {
        // The engine reads at most 2 intermediate bytes and 16 parameters in a
        // control sequence, and buffers at most 1 MiB of a synchronized update.
        const longUpdate = "\x1b[?2026h" + "x".repeat(1024 * 1024 + 1);
        const cases = [
          {
            name: "intermediates",
            reads: ["hi", "\x1b[   "],
            code: "TooManyCsiIntermediates",
            sentence: "fx replay: bad tape: frame 2 writes a control sequence with more intermediate bytes than fx reads.\n",
          },
          {
            name: "parameters",
            reads: ["\x1b[" + ";".repeat(16) + "m"],
            code: "TooManyCsiParameters",
            sentence: "fx replay: bad tape: frame 1 writes a control sequence with more parameters than fx reads.\n",
          },
          {
            name: "synchronized-update",
            reads: [longUpdate.slice(0, 1024), longUpdate.slice(1024)],
            code: "SynchronizedUpdateTooLarge",
            sentence: "fx replay: bad tape: frame 2 writes a synchronized update longer than fx buffers.\n",
          },
        ];
        for (const tape of cases) {
          const tapePath = join(root, `${tape.name}.fxtape`);
          writeFileSync(tapePath, stdoutTape(80, 24, tape.reads));
          const text = await runFx(["replay", tapePath]);
          expect({ tape: tape.name, code: text.code, stdout: text.stdout, stderr: text.stderr }).toEqual({
            tape: tape.name,
            code: 1,
            stdout: "",
            stderr: tape.sentence,
          });
          const json = await runFx(["replay", tapePath, "--json"]);
          expect({ tape: tape.name, code: json.code, stderr: json.stderr }).toEqual({ tape: tape.name, code: 1, stderr: "" });
          expect(JSON.parse(json.stdout.trim())).toMatchObject({
            kind: "replay",
            code: tape.code,
            error: tape.sentence.trimEnd(),
          });
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx replay --golden --json treats --json as the golden path value and reports text error on stderr",
    async () => {
      const res = await runFx(["replay", "--golden", "--json"]);
      expect(res.code).toBe(2);
      expect(res.stdout).toBe("");
      expect(res.stderr).toContain("fx replay: missing tape path");
    },
    TIMEOUT,
  );
});

/// A tape, as `FX_RECORD` writes one, whose frames are the given stdout reads.
function stdoutTape(cols: number, rows: number, reads: string[]): Buffer {
  const version = Buffer.from("test");
  const header = Buffer.alloc(18);
  header.write("FXTP\x01", 0, "binary");
  header.writeUInt16LE(cols, 5);
  header.writeUInt16LE(rows, 7);
  header.writeBigInt64LE(0n, 9);
  header.writeUInt8(version.length, 17);
  const parts = [header, version];
  for (const read of reads) {
    const payload = Buffer.from(read, "binary");
    const frame = Buffer.alloc(9);
    frame.writeInt32LE(0, 0);
    frame.writeUInt8(1, 4);
    frame.writeUInt32LE(payload.length, 5);
    parts.push(frame, payload);
  }
  return Buffer.concat(parts);
}

describe("cli: replay", () => {
  test(
    "fx replay draws a wide character at the last column of the widest terminal fx draws",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-replay-widest-"));
      try {
        const tapePath = join(root, "widest.fxtape");
        const wide = Buffer.from("\u754C").toString("binary");
        writeFileSync(tapePath, stdoutTape(65_534, 4, [`\x1b[1;65534H${wide}`]));
        const replay = await runFx(["replay", tapePath]);
        expect(replay.code).toBe(0);
        expect(replay.stderr).toBe("");
        const rows = replay.stdout.split("\n");
        // It does not fit in the last column, so it wraps to the next row.
        expect(rows[0]!.slice(1, -1).trimEnd()).toBe("");
        expect(rows[1]!.startsWith("|\u754C")).toBe(true);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx replay drops charset designations, also when a read splits one",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-replay-charset-"));
      try {
        const tapePath = join(root, "charset.fxtape");
        writeFileSync(tapePath, stdoutTape(40, 6, [
          // What `tput sgr0` sends on xterm terminfo.
          "1 sgr0: A\x1b(B\x1b[mC\r\n",
          "2 split: A\x1b(",
          "BC\r\n",
          // ncurses line drawing; the designation is ignored, not applied.
          "3 lines: \x1b(0lqqk\x1b(B end\r\n",
          "4 ESC SP F: A\x1b F C\r\n",
        ]));
        const goldenPath = join(root, "golden.txt");
        const replay = await runFx(["replay", tapePath, "--golden", goldenPath]);
        expect(replay.code).toBe(0);
        expect(replay.stderr).toBe("");
        const rows = readFileSync(goldenPath, "utf8")
          .split("\n")
          .slice(0, 4)
          .map((line) => line.slice(1, -1).trimEnd());
        expect(rows).toEqual([
          "1 sgr0: AC",
          "2 split: AC",
          "3 lines: lqqk end",
          "4 ESC SP F: A C",
        ]);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
  test(
    "fx replay draws at a resize frame's size, which the golden file shows",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-replay-resize-probe-"));
      try {
        const tapePath = join(root, "resize.fxtape");
        const header = Buffer.alloc(18);
        header.write("FXTP\x01", 0, "binary");
        header.writeUInt16LE(80, 5);
        header.writeUInt16LE(24, 7);
        header.writeUInt8(4, 17);
        const frame = (kind: number, payload: Buffer): Buffer => {
          const head = Buffer.alloc(9);
          head.writeInt32LE(0, 0);
          head.writeUInt8(kind, 4);
          head.writeUInt32LE(payload.length, 5);
          return Buffer.concat([head, payload]);
        };
        const size = Buffer.alloc(4);
        size.writeUInt16LE(100, 0);
        size.writeUInt16LE(40, 2);
        writeFileSync(
          tapePath,
          Buffer.concat([
            header,
            Buffer.from("test"),
            frame(1, Buffer.from("top\r\n")),
            frame(3, size),
            frame(1, Buffer.from("\x1b[40;1Hlast")),
          ]),
        );
        const goldenPath = join(root, "golden.txt");
        const replay = await runFx(["replay", tapePath, "--golden", goldenPath]);
        expect(replay.code).toBe(0);
        expect(replay.stderr).toBe("");
        const rows = readFileSync(goldenPath, "utf8").split("\n");
        expect(rows[39]).toBeDefined();
        expect(rows[39]!.slice(1, -1).trimEnd()).toBe("last");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: ask input validation", () => {
  test(
    "fx ask rejects invalid UTF-8 stdin before Gateway or session effects",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-invalid-utf8-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(home);
      mkdirSync(workspace);
      const requests: string[] = [];
      const server = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch(request) {
          requests.push(new URL(request.url).pathname);
          return Response.json({ error: "request should not arrive" }, { status: 400 });
        },
      });

      try {
        const result = await runFx(["ask", "--json", "--no-save"], {
          cwd: realpathSync(workspace),
          env: {
            ...NO_GATEWAY_AUTH,
            HOME: realpathSync(home),
            AI_GATEWAY_API_KEY: "invalid-utf8-proof-key",
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_GATEWAY_CHAT_URL: `http://127.0.0.1:${server.port}/ai/v1/chat/completions`,
          },
          stdin: Uint8Array.from([0xff, 0xfe, 0x80, 0x68, 0x69]),
          timeoutMs: TIMEOUT,
        });

        expect(result.code).toBe(1);
        expect(result.stderr).toBe("");
        expect(JSON.parse(result.stdout.trim())).toMatchObject({
          exit_code: 1,
          error: "InvalidPromptText",
        });
        expect(requests).toEqual([]);
        expect(existsSync(join(home, ".fx"))).toBe(false);
      } finally {
        server.stop(true);
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  // A child saves its model, so its model override is held to the saved model rule before any child exists. With no
  // catalog to check it against, a CR LF in the override reached the child and failed it only on its resume.
  test("a subagent model override with a control byte is refused at admission and starts no child", async () => {
    const home = realpathSync(createIsolatedTestHome());
    const gateway = startDynamicFakeGateway((body: string) => {
      if (body.includes("You are the subagent")) return fakeGatewayFinalText("CHILD_DONE\n");
      if (body.includes('"override_call"')) return fakeGatewayFinalText("PARENT_DONE\n");
      return fakeGatewayToolCall("override_call", "subagent", {
        request: { action: "message", agent: "worker", model: "x\r\ny", message: "Reply CHILD_DONE." },
      });
    });
    try {
      const env = {
        HOME: home,
        FX_HOME: join(home, ".fx"),
        AI_GATEWAY_API_KEY: "override-fake-gateway-key",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access",
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:9/coding-agent/v1/models",
      };
      const result = await runFx(["ask", "--json", "Delegate one reply."], { cwd: home, env, timeoutMs: 60_000 });
      expect({ code: result.code, stderr: result.stderr }).toMatchObject({ code: 0 });
      expect(gateway.requests.filter((request) => request.body.includes("You are the subagent"))).toHaveLength(0);
      const told = gateway.requests[1]!.body;
      expect(told).toContain('\\"error_code\\":\\"invalid_model\\"');
      expect(told).toContain("no control character and no space at either end");
      expect(JSON.parse(result.stdout).output).toBe("PARENT_DONE\n");
    } finally {
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 60_000);

  // G-008 design fact 3: a tool runs only after its intent is saved. `fx ask`
  // used to trace a failed tool-call write and run the tool anyway.
  test("fx ask: a refused tool-call write runs no tool and ends the turn with the error", async () => {
    const home = realpathSync(createIsolatedTestHome());
    const target = join(home, "never-written.txt");
    const gateway = startDynamicFakeGateway((body: string) => {
      if (body.includes(TITLE_GENERATION_MARKER)) return fakeGatewayFinalText("Refused write");
      if (body.includes("refused_write_1")) return fakeGatewayFinalText("AFTER_TOOLS\n");
      return fakeGatewayToolCall("refused_write_1", "write_file", { path: target, content: "written\n" });
    });
    try {
      const env = {
        HOME: home,
        FX_HOME: join(home, ".fx"),
        AI_GATEWAY_API_KEY: "refused-write-fake-gateway-key",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access",
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:9/coding-agent/v1/models",
        // Every write of the turn's running tool calls fails as a full disk fails it.
        FX_TEST_SESSION_TOOL_CALLS_FAIL: "1",
      };
      const result = await runFx(["ask", "--json", "Write the file."], { cwd: home, env, timeoutMs: 60_000 });
      expect(existsSync(target)).toBe(false);
      expect(gateway.requests.filter((request) => request.body.includes("refused_write_1"))).toHaveLength(0);
      expect(result.code).toBe(1);
      expect(JSON.parse(result.stdout)).toMatchObject({ exit_code: 1, error: "NoSpaceLeft", tool_calls: [] });
    } finally {
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 60_000);

  // A profile's model is held to the saved model rule when the profile loads, before any child exists. A profile with
  // a CR LF model used to start a child that failed only on its resume.
  test("a subagent started from a profile with a control byte in its model is refused and starts no child", async () => {
    const home = realpathSync(createIsolatedTestHome());
    const profileDir = join(home, ".fx", "agents", "badmodel");
    mkdirSync(profileDir, { recursive: true });
    writeFileSync(
      join(profileDir, "profile.json"),
      JSON.stringify({ description: "Profile with CRLF model", model: "x\r\ny" }),
    );
    const gateway = startDynamicFakeGateway((body: string) => {
      if (body.includes("You are the subagent")) return fakeGatewayFinalText("CHILD_DONE\n");
      if (body.includes('"profile_call"')) return fakeGatewayFinalText("PARENT_DONE\n");
      return fakeGatewayToolCall("profile_call", "subagent", {
        request: { action: "message", agent: "worker", profile: "badmodel", message: "Reply CHILD_DONE." },
      });
    });
    try {
      const env = {
        HOME: home,
        FX_HOME: join(home, ".fx"),
        AI_GATEWAY_API_KEY: "profile-fake-gateway-key",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access",
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:9/coding-agent/v1/models",
      };
      const result = await runFx(["ask", "--json", "Delegate one reply."], { cwd: home, env, timeoutMs: 60_000 });
      expect({ code: result.code, stderr: result.stderr }).toMatchObject({ code: 0 });
      expect(gateway.requests.filter((request) => request.body.includes("You are the subagent"))).toHaveLength(0);
      const told = gateway.requests[1]!.body;
      expect(told).toContain('\\"error_code\\":\\"profile_unavailable\\"');
      expect(told).toContain("model must be 1 to 1024 bytes of valid text with no control character and no space at either end");
      expect(JSON.parse(result.stdout).output).toBe("PARENT_DONE\n");
    } finally {
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 60_000);

  // AI Gateway tells a subagent's requests from main's by these headers, and links each child to its parent.
  test("a subagent's requests carry its own trace id and name main's as the parent", async () => {
    const home = realpathSync(createIsolatedTestHome());
    const gateway = startDynamicFakeGateway((body: string) => {
      if (body.includes("You are the subagent")) return fakeGatewayFinalText("CHILD_DONE\n");
      if (body.includes('"trace_call"')) return fakeGatewayFinalText("PARENT_DONE\n");
      return fakeGatewayToolCall("trace_call", "subagent", {
        request: { action: "message", agent: "worker", message: "Reply CHILD_DONE." },
      });
    });
    try {
      const env = {
        HOME: home,
        FX_HOME: join(home, ".fx"),
        AI_GATEWAY_API_KEY: "trace-fake-gateway-key",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access",
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:9/coding-agent/v1/models",
      };
      const result = await runFx(["ask", "--json", "Delegate one reply."], { cwd: home, env, timeoutMs: 60_000 });
      expect({ code: result.code, stderr: result.stderr }).toMatchObject({ code: 0 });
      const parsed = JSON.parse(result.stdout);
      expect(parsed.output).toContain("PARENT_DONE");
      const mainId: string = parsed.session_id;
      expect(mainId.length).toBeGreaterThan(0);

      const child = gateway.requests.filter((request) => request.body.includes("You are the subagent"));
      const main = gateway.requests.filter((request) => !request.body.includes("You are the subagent"));
      expect(child.length).toBeGreaterThan(0);
      expect(main.length).toBeGreaterThan(1);
      for (const request of main) {
        expect(request.headers.get("x-ai-trace-id")).toBe(mainId);
        expect(request.headers.get("x-ai-trace-kind")).toBe("main");
        expect(request.headers.get("x-ai-parent-trace-id")).toBeNull();
      }
      const childId = child[0]!.headers.get("x-session-id");
      expect(childId).not.toBeNull();
      expect(childId).not.toBe(mainId);
      for (const request of child) {
        expect(request.headers.get("x-session-id")).toBe(childId);
        expect(request.headers.get("x-ai-trace-id")).toBe(childId);
        expect(request.headers.get("x-ai-trace-kind")).toBe("subagent");
        expect(request.headers.get("x-ai-parent-trace-id")).toBe(mainId);
      }
    } finally {
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 60_000);

  test("[dev-experiment:child_cooperation] a subagent's commands name the chat and the subagent, main's name only the chat, and both name the outer chat", async () => {
    for (const options of [{ profile: "clean" }, { profile: "user" }, { tty: true }]) {
      const home = realpathSync(createIsolatedTestHome());
      enableChildCooperation(home);
      // Prints `IDS=<FX_SESSION_ID>/<FX_AGENT>/<FX_PARENT_SESSION_ID>`, with `unset` for each one the command lacks.
      const report = {
        action: "run",
        command: "printf 'IDS=%s/%s/%s' \"${FX_SESSION_ID-unset}\" \"${FX_AGENT-unset}\" \"${FX_PARENT_SESSION_ID-unset}\"",
        ...options,
      };
      const gateway = startDynamicFakeGateway((body: string) => {
        if (body.includes("You are the subagent")) {
          if (body.includes('"worker_ids"')) return fakeGatewayFinalText("CHILD_DONE\n");
          return fakeGatewayToolCall("worker_ids", "shell", { request: report });
        }
        if (body.includes('"delegate_ids"')) return fakeGatewayFinalText("PARENT_DONE\n");
        if (body.includes('"main_ids"')) {
          return fakeGatewayToolCall("delegate_ids", "subagent", {
            request: { action: "message", agent: "worker", message: "Report your ids." },
          });
        }
        return fakeGatewayToolCall("main_ids", "shell", { request: report });
      });
      try {
        const env = {
          HOME: home,
          FX_HOME: join(home, ".fx"),
          AI_GATEWAY_API_KEY: "ids-fake-gateway-key",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_PERMISSION_MODE: "full-access",
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:9/coding-agent/v1/models",
          // The outer fx's values: its chat reaches every command only as
          // FX_PARENT_SESSION_ID, and its subagent's names reach none.
          FX_SESSION_ID: "outer-session",
          FX_AGENT: "outer-agent",
          FX_PARENT_SESSION_ID: "outer-parent",
        };
        const result = await runFx(["ask", "--json", "Report the ids, then delegate."], { cwd: home, env, timeoutMs: 60_000 });
        expect({ code: result.code, stderr: result.stderr, options }).toMatchObject({ code: 0 });
        const mainId: string = JSON.parse(result.stdout).session_id;
        expect(mainId.length).toBeGreaterThan(0);
        const bodies = gateway.requests.map((request) => request.body);
        const child = bodies.filter((body) => body.includes("You are the subagent")).join("\n");
        const main = bodies.filter((body) => !body.includes("You are the subagent")).join("\n");
        expect({ options, found: child.includes(`IDS=${mainId}/worker/outer-session`) }).toEqual({ options, found: true });
        expect({ options, found: main.includes(`IDS=${mainId}/unset/outer-session`) }).toEqual({ options, found: true });
        expect(bodies.join("\n")).not.toContain("outer-agent");
        expect(bodies.join("\n")).not.toContain("outer-parent");
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    }
  }, 180_000);

  test("[dev-experiment:remove_env_secrets] with experimental.remove_env_secrets on, the agent's and a subagent's commands lose secret names but env_allow's, and fx keeps its own key", async () => {
    // Prints `SECRETS=<FAKE_OPENAI_API_KEY>/<NPM_TOKEN>/<ALLOWED_TOKEN>/<PLAIN_VALUE>/<STARTUP_SECRET>`, with `unset` for each one the command lacks.
    const command =
      "printf '%s=%s/%s/%s/%s/%s' SECRETS \"${FAKE_OPENAI_API_KEY-unset}\" \"${NPM_TOKEN-unset}\" \"${ALLOWED_TOKEN-unset}\" \"${PLAIN_VALUE-unset}\" \"${STARTUP_SECRET-unset}\"";
    const cases = [
      { options: { profile: "clean" }, removes: true, expected: "SECRETS=unset/unset/allowed-value/plain-value/unset" },
      // The user's startup files export STARTUP_SECRET, and the shell snapshot carries it to the command unless the rule removes it.
      { options: { profile: "user" }, removes: true, expected: "SECRETS=unset/unset/allowed-value/plain-value/unset" },
      { options: { tty: true }, removes: true, expected: "SECRETS=unset/unset/allowed-value/plain-value/" },
      { options: { profile: "user" }, removes: false, expected: "SECRETS=openai-secret-value/npm-secret-value/allowed-value/plain-value/startup-secret-value" },
      { options: { profile: "clean" }, removes: false, expected: "SECRETS=openai-secret-value/npm-secret-value/allowed-value/plain-value/unset" },
    ];
    for (const { options, removes, expected } of cases) {
      const home = realpathSync(createIsolatedTestHome());
      mkdirSync(join(home, ".fx"), { recursive: true });
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ experimental: { remove_env_secrets: removes }, env_allow: ["ALLOWED_TOKEN"] }),
      );
      for (const startupFile of [".zshenv", ".bash_profile", ".bashrc", ".profile"]) {
        writeFileSync(join(home, startupFile), "export STARTUP_SECRET=startup-secret-value\n");
      }
      const report = { action: "run", command, ...options };
      const gateway = startDynamicFakeGateway((body: string) => {
        if (body.includes("You are the subagent")) {
          if (body.includes('"worker_secrets"')) return fakeGatewayFinalText("CHILD_DONE\n");
          return fakeGatewayToolCall("worker_secrets", "shell", { request: report });
        }
        if (body.includes('"delegate_secrets"')) return fakeGatewayFinalText("PARENT_DONE\n");
        if (body.includes('"main_secrets"')) {
          return fakeGatewayToolCall("delegate_secrets", "subagent", {
            request: { action: "message", agent: "worker", message: "Report the variables." },
          });
        }
        return fakeGatewayToolCall("main_secrets", "shell", { request: report });
      });
      try {
        const env = {
          HOME: home,
          FX_HOME: join(home, ".fx"),
          AI_GATEWAY_API_KEY: "secrets-fake-gateway-key",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_PERMISSION_MODE: "full-access",
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:9/coding-agent/v1/models",
          FAKE_OPENAI_API_KEY: "openai-secret-value",
          NPM_TOKEN: "npm-secret-value",
          ALLOWED_TOKEN: "allowed-value",
          PLAIN_VALUE: "plain-value",
        };
        const result = await runFx(["ask", "--json", "Report the variables, then delegate."], { cwd: home, env, timeoutMs: 60_000 });
        expect({ code: result.code, stderr: result.stderr, options }).toMatchObject({ code: 0 });
        const bodies = gateway.requests.map((request) => request.body);
        const reported = (text: string) => text.match(/SECRETS=[^"\\\s]*/)?.[0] ?? "no report";
        const child = reported(bodies.filter((body) => body.includes("You are the subagent")).join("\n"));
        const main = reported(bodies.filter((body) => !body.includes("You are the subagent")).join("\n"));
        // A terminal's shell reads the startup files itself, so only the first four values are the rule's.
        const matches = (value: string) => ("tty" in options ? value.startsWith(expected) : value === expected);
        expect({ options, removes, main, child, match: matches(main) && matches(child) }).toMatchObject({ options, removes, match: true });
        // fx's own requests still carry the key the commands lost.
        for (const request of gateway.requests) {
          expect(request.headers.get("authorization")).toBe("Bearer secrets-fake-gateway-key");
        }
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    }
  }, 240_000);

  test("[dev-experiment:child_cooperation] a command of an fx that no other fx started gets no FX_PARENT_SESSION_ID, nor an inherited one", async () => {
    // FX_SESSION_ID that is not a session id names no outer chat.
    const cases: Array<{ name: string; inherited: Record<string, string> }> = [
      { name: "top", inherited: { FX_PARENT_SESSION_ID: "stale-parent" } },
      { name: "bad id", inherited: { FX_SESSION_ID: "bad/id", FX_PARENT_SESSION_ID: "stale-parent" } },
      { name: "empty id", inherited: { FX_SESSION_ID: "", FX_PARENT_SESSION_ID: "stale-parent" } },
    ];
    for (const { name, inherited } of cases) {
      const home = realpathSync(createIsolatedTestHome());
      enableChildCooperation(home);
      const gateway = startFakeGateway([
        fakeGatewayToolCall("parent_ids", "shell", {
          request: { action: "run", command: "printf 'PARENT=%s' \"${FX_PARENT_SESSION_ID-unset}\"", profile: "clean" },
        }),
        fakeGatewayFinalText("PARENT_IDS_DONE\n"),
      ]);
      try {
        const env = {
          HOME: home,
          FX_HOME: join(home, ".fx"),
          AI_GATEWAY_API_KEY: "parent-ids-fake-gateway-key",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_PERMISSION_MODE: "full-access",
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:9/coding-agent/v1/models",
          ...inherited,
        };
        const result = await runFx(["ask", "--json", "Report the outer chat."], { cwd: home, env, timeoutMs: 60_000 });
        expect({ name, code: result.code, stderr: result.stderr }).toMatchObject({ name, code: 0 });
        const bodies = gateway.requests.map((request) => request.body).join("\n");
        expect({ name, found: bodies.includes("PARENT=unset") }).toEqual({ name, found: true });
        expect(bodies).not.toContain("stale-parent");
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    }
  }, 180_000);

  test("[dev-experiment:child_cooperation] every command gets FX_BIN, the fx that runs it, in place of an inherited one", async () => {
    const version = spawnFxSync(["--version"], { encoding: "utf8" }).stdout.trim();
    expect(version.length).toBeGreaterThan(0);
    for (const options of [{ profile: "clean" }, { profile: "user" }, { tty: true }]) {
      const home = realpathSync(createIsolatedTestHome());
      enableChildCooperation(home);
      const report = join(home, "fx-bin-report");
      const gateway = startFakeGateway([
        fakeGatewayToolCall("fx_bin", "shell", {
          request: {
            action: "run",
            command: `{ printf 'BIN=%s\\n' "\${FX_BIN-unset}"; printf 'VERSION=%s\\n' "$("$FX_BIN" --version)"; } > '${report}'`,
            ...options,
          },
        }),
        fakeGatewayFinalText("FX_BIN_DONE\n"),
      ]);
      try {
        const env = {
          HOME: home,
          FX_HOME: join(home, ".fx"),
          AI_GATEWAY_API_KEY: "fx-bin-fake-gateway-key",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_PERMISSION_MODE: "full-access",
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:9/coding-agent/v1/models",
          // The outer fx's, which no command may see.
          FX_BIN: "/outer/fx",
        };
        const result = await runFx(["ask", "--json", "Report the fx binary."], { cwd: home, env, timeoutMs: 60_000 });
        expect({ options, code: result.code, stderr: result.stderr }).toMatchObject({ options, code: 0 });
        const output = readFileSync(report, "utf8");
        const bin = /^BIN=(.*)$/m.exec(output)?.[1] ?? "";
        expect({ options, absolute: bin.startsWith("/") }).toEqual({ options, absolute: true });
        expect({ options, same: existsSync(bin) && realpathSync(bin) === realpathSync(FX_BIN) }).toEqual({ options, same: true });
        expect({ options, output }).toEqual({ options, output: `BIN=${bin}\nVERSION=${version}\n` });
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    }
  }, 180_000);

  test("with experimental.child_cooperation off, a command learns no chat, agent, outer chat, or fx path, not even inherited ones, and fx session current reads an id", async () => {
    for (const options of [{ profile: "clean" }, { profile: "user" }, { tty: true }]) {
      const home = realpathSync(createIsolatedTestHome());
      const report = join(home, "dark-report");
      const gateway = startFakeGateway([
        fakeGatewayToolCall("dark_ids", "shell", {
          request: {
            action: "run",
            command: `printf 'IDS=%s/%s/%s/%s AGENT_MARK=%s SOCKET=%s' "\${FX_SESSION_ID-unset}" "\${FX_AGENT-unset}" "\${FX_PARENT_SESSION_ID-unset}" "\${FX_BIN-unset}" "\${AI_AGENT-unset}" "\${FX_MCP_CALL_SOCKET-unset}" > '${report}'`,
            ...options,
          },
        }),
        fakeGatewayFinalText("DARK_IDS_DONE\n"),
      ]);
      try {
        const env = {
          HOME: home,
          FX_HOME: join(home, ".fx"),
          AI_GATEWAY_API_KEY: "dark-ids-fake-gateway-key",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_PERMISSION_MODE: "full-access",
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:9/coding-agent/v1/models",
          // An outer fx with the experiment on gave this fx its values; none passes through.
          FX_SESSION_ID: "outer-session",
          FX_AGENT: "outer-agent",
          FX_PARENT_SESSION_ID: "outer-parent",
          FX_BIN: "/outer/fx",
        };
        const result = await runFx(["ask", "--json", "Report the ids."], { cwd: home, env, timeoutMs: 60_000 });
        expect({ options, code: result.code, stderr: result.stderr }).toMatchObject({ options, code: 0 });
        // The marker that says fx's agent started the command stays, and a
        // session with no MCP tools gives the command no socket.
        expect({ options, output: readFileSync(report, "utf8") }).toEqual({ options, output: "IDS=unset/unset/unset/unset AGENT_MARK=fx SOCKET=unset" });
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    }

    // `current` is no keyword, so fx reads it as a session id that names no session.
    const home = realpathSync(createIsolatedTestHome());
    try {
      const current = await runFx(["session", "current", "--json"], { cwd: home, env: { HOME: home } });
      expect(current.code).toBe(1);
      expect(JSON.parse(current.stdout)).toEqual({ kind: "session", error: "record not found", code: "SessionNotFound" });
    } finally {
      cleanupIsolatedTestHome(home);
    }
  }, 180_000);

  test("[dev-experiment:child_cooperation] with experimental.child_cooperation on, fx session info names each command's own agent while the main agent's command and a subagent's command run at once", async () => {
    const home = realpathSync(createIsolatedTestHome());
    enableChildCooperation(home);
    const go = join(home, "go");
    // The main agent's command asks, yields, and waits until the subagent's
    // command has asked too, so both commands hold the bridge at once.
    const mainCommand = `"$FX_BIN" session info --json > '${join(home, "main.json")}'; while [ ! -f '${go}' ]; do sleep 0.1; done`;
    const childCommand = `"$FX_BIN" session info --json > '${join(home, "child.json")}'; touch '${go}'`;
    const gateway = startDynamicFakeGateway((body: string) => {
      if (body.includes("You are the subagent")) {
        if (body.includes('"worker_info"')) return fakeGatewayFinalText("CHILD_DONE\n");
        return fakeGatewayToolCall("worker_info", "shell", { request: { action: "run", command: childCommand, profile: "clean" } });
      }
      if (body.includes('"delegate_info"')) return fakeGatewayFinalText("PARENT_DONE\n");
      if (body.includes('"main_wait"')) {
        return fakeGatewayToolCall("delegate_info", "subagent", { request: { action: "message", agent: "worker", message: "Ask about your session." } });
      }
      return fakeGatewayToolCall("main_wait", "shell", { request: { action: "run", command: mainCommand, profile: "clean", yield_time_ms: 1000 } });
    });
    try {
      const env = {
        HOME: home, FX_HOME: join(home, ".fx"), AI_GATEWAY_API_KEY: "info-both-fake-gateway-key", FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access", FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:9/coding-agent/v1/models",
      };
      const result = await runFx(["ask", "--json", "Wait, then delegate."], { cwd: home, env, timeoutMs: 60_000 });
      expect({ code: result.code, stderr: result.stderr }).toMatchObject({ code: 0 });
      const chat: string = JSON.parse(result.stdout).session_id;
      // The subagent asked while the main agent's command still ran.
      expect(existsSync(go)).toBe(true);
      const main = JSON.parse(readFileSync(join(home, "main.json"), "utf8"));
      const child = JSON.parse(readFileSync(join(home, "child.json"), "utf8"));
      expect({ session: main.session_id, agent: main.agent }).toEqual({ session: chat, agent: null });
      expect({ session: child.session_id, agent: child.agent }).toEqual({ session: chat, agent: "worker" });
    } finally {
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 120_000);

  test("[dev-experiment:child_cooperation] with experimental.child_cooperation on, fx session info tells a command its chat and agent, also with no MCP tools, in plain, user, and terminal commands", async () => {
    const version = spawnFxSync(["--version"], { encoding: "utf8" }).stdout.trim();
    for (const options of [{ profile: "clean" }, { profile: "user" }, { tty: true }]) {
      const home = realpathSync(createIsolatedTestHome());
      enableChildCooperation(home);
      // Each agent's command writes its JSON answer, its exit code, and the text form.
      const ask = (label: string) => ({
        action: "run",
        command: `"$FX_BIN" session info --json > '${join(home, `${label}.json`)}'; echo "$?" > '${join(home, `${label}.code`)}'; "$FX_BIN" session info > '${join(home, `${label}.txt`)}'`,
        ...options,
      });
      const gateway = startDynamicFakeGateway((body: string) => {
        if (body.includes("You are the subagent")) {
          if (body.includes('"worker_info"')) return fakeGatewayFinalText("CHILD_DONE\n");
          return fakeGatewayToolCall("worker_info", "shell", { request: ask("child") });
        }
        if (body.includes('"delegate_info"')) return fakeGatewayFinalText("PARENT_DONE\n");
        if (body.includes('"main_info"')) {
          return fakeGatewayToolCall("delegate_info", "subagent", { request: { action: "message", agent: "worker", message: "Ask about your session." } });
        }
        return fakeGatewayToolCall("main_info", "shell", { request: ask("main") });
      });
      try {
        const env = {
          HOME: home,
          FX_HOME: join(home, ".fx"),
          AI_GATEWAY_API_KEY: "info-fake-gateway-key",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_PERMISSION_MODE: "full-access",
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:9/coding-agent/v1/models",
        };
        const result = await runFx(["ask", "--json", "Ask about the session, then delegate."], { cwd: home, env, timeoutMs: 60_000 });
        expect({ options, code: result.code, stderr: result.stderr }).toMatchObject({ options, code: 0 });
        const chat: string = JSON.parse(result.stdout).session_id;
        for (const [label, agent] of [["main", null], ["child", "worker"]] as const) {
          expect({ options, label, code: readFileSync(join(home, `${label}.code`), "utf8").trim() }).toEqual({ options, label, code: "0" });
          const info = JSON.parse(readFileSync(join(home, `${label}.json`), "utf8"));
          // The session has no MCP tools, so the command may ask only about itself.
          expect({ options, label, info: { ...info, limits: undefined } }).toEqual({
            options, label,
            info: { protocol: 1, fx_version: info.fx_version, ops: ["hello", "info", "status"], limits: undefined, session_id: chat, agent, workspace_root: home },
          });
          expect(version).toContain(info.fx_version);
          const text = readFileSync(join(home, `${label}.txt`), "utf8");
          expect({ options, label, line: text.includes(`session_id: ${chat}\n`) }).toEqual({ options, label, line: true });
          expect({ options, label, line: text.includes(`agent: ${agent ?? "none"}\n`) }).toEqual({ options, label, line: true });
          expect({ options, label, line: text.includes("ops: hello, info, status\n") }).toEqual({ options, label, line: true });
        }
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    }
  }, 180_000);

  test("[dev-experiment:child_cooperation] fx session info and status exit 3 outside fx and after their command ended, and are session ids while the experiment is off", async () => {
    const home = realpathSync(createIsolatedTestHome());
    const saved = join(home, "saved-access");
    const gateway = startFakeGateway([
      fakeGatewayToolCall("save_access", "shell", {
        request: { action: "run", command: `printf '%s\\n%s\\n' "$FX_MCP_CALL_SOCKET" "$FX_MCP_CALL_TOKEN" > '${saved}'`, profile: "clean" },
      }),
      fakeGatewayFinalText("SAVED\n"),
    ]);
    try {
      // While the experiment is off, `info` is a session id like any other.
      const dark = await runFx(["session", "info", "--json"], { cwd: home, env: { HOME: home } });
      expect(dark.code).toBe(1);
      expect(JSON.parse(dark.stdout)).toEqual({ kind: "session", error: "record not found", code: "SessionNotFound" });
      const darkStatus = await runFx(["session", "status", "--json"], { cwd: home, env: { HOME: home } });
      expect(darkStatus.code).toBe(1);
      expect(JSON.parse(darkStatus.stdout)).toEqual({ kind: "session", error: "record not found", code: "SessionNotFound" });

      enableChildCooperation(home);
      const outside = await runFx(["session", "info"], { cwd: home, env: { HOME: home } });
      expect({ code: outside.code, stderr: outside.stderr }).toEqual({
        code: 3,
        stderr: "fx session info: no live fx session to ask. It works only in a command that fx's shell tool runs, until that command ends.\n",
      });
      const outsideStatus = await runFx(["session", "status", "linking 3/7"], { cwd: home, env: { HOME: home } });
      expect({ code: outsideStatus.code, stdout: outsideStatus.stdout, stderr: outsideStatus.stderr }).toEqual({
        code: 3,
        stdout: "",
        stderr: "fx session status: no live fx session to ask. It works only in a command that fx's shell tool runs, until that command ends.\n",
      });
      // No TEXT, two of them, or an option is a usage mistake.
      for (const args of [["session", "status"], ["session", "status", "a", "b"], ["session", "status", "--json"]]) {
        const usage = await runFx(args, { cwd: home, env: { HOME: home } });
        expect({ args, code: usage.code }).toEqual({ args, code: 2 });
      }

      const env = {
        HOME: home, FX_HOME: join(home, ".fx"), AI_GATEWAY_API_KEY: "info-end-fake-gateway-key", FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access", FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:9/coding-agent/v1/models",
      };
      const result = await runFx(["ask", "--json", "Save the access."], { cwd: home, env, timeoutMs: 60_000 });
      expect({ code: result.code, stderr: result.stderr }).toMatchObject({ code: 0 });
      const [socket, token] = readFileSync(saved, "utf8").split("\n");
      expect(socket!.length).toBeGreaterThan(0);
      expect(token!.length).toBe(64);
      // The command and its fx are gone, so its access answers nothing.
      const after = await runFx(["session", "info"], { cwd: home, env: { HOME: home, FX_MCP_CALL_SOCKET: socket!, FX_MCP_CALL_TOKEN: token! } });
      expect(after.code).toBe(3);
      expect(after.stderr).toStartWith("fx session info: cannot reach fx (");
      const afterStatus = await runFx(["session", "status", "late"], { cwd: home, env: { HOME: home, FX_MCP_CALL_SOCKET: socket!, FX_MCP_CALL_TOKEN: token! } });
      expect(afterStatus.code).toBe(3);
      expect(afterStatus.stderr).toStartWith("fx session status: cannot reach fx (");
    } finally {
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 120_000);

  test("only on dev with experimental.child_cooperation on, a command gets its access as FX_SOCKET and FX_TOKEN beside the older names, never an outer fx's, and fx session info reads the new pair first, then the older one; with it off, a person's own FX_SOCKET and FX_TOKEN pass through, and an outer fx's never do", async () => {
    const home = realpathSync(createIsolatedTestHome());
    const out = join(home, "names");
    mkdirSync(out);
    const fx = '"$FX_BIN"';
    // Each name's value, or "unset".
    const show = (file: string) =>
      `printf 'FX_SOCKET=%s\\nFX_TOKEN=%s\\nFX_MCP_CALL_SOCKET=%s\\nFX_MCP_CALL_TOKEN=%s\\n' "\${FX_SOCKET-unset}" "\${FX_TOKEN-unset}" "\${FX_MCP_CALL_SOCKET-unset}" "\${FX_MCP_CALL_TOKEN-unset}" > '${out}/${file}'`;
    // `fx session info` with each pair alone, with both, with the older pair
    // wrong, with the new pair wrong, and with none.
    const ask = (name: string, prefix: string) => `${prefix}${fx} session info --json > '${out}/${name}.json' 2> '${out}/${name}.err'; echo $? > '${out}/${name}.code'`;
    const onCommand = [
      show("on.txt"),
      ask("both", ""),
      ask("new", "env -u FX_MCP_CALL_SOCKET -u FX_MCP_CALL_TOKEN "),
      ask("old", "env -u FX_SOCKET -u FX_TOKEN "),
      ask("old-wrong", "FX_MCP_CALL_SOCKET=/nonexistent/s FX_MCP_CALL_TOKEN=00 "),
      ask("new-wrong", "FX_SOCKET=/nonexistent/s "),
      ask("new-no-token", "env -u FX_TOKEN "),
      ask("none", "env -u FX_SOCKET -u FX_TOKEN -u FX_MCP_CALL_SOCKET -u FX_MCP_CALL_TOKEN "),
    ].join("; ");
    const onGateway = startFakeGateway([
      fakeGatewayToolCall("names_on", "shell", { request: { action: "run", command: onCommand, profile: "clean" } }),
      fakeGatewayFinalText("NAMES ON\n"),
    ]);
    const offGateway = startFakeGateway([
      fakeGatewayToolCall("names_off", "shell", { request: { action: "run", command: show("off.txt"), profile: "clean" } }),
      fakeGatewayFinalText("NAMES OFF\n"),
    ]);
    const offOuterGateway = startFakeGateway([
      fakeGatewayToolCall("names_off_outer", "shell", { request: { action: "run", command: show("off-outer.txt"), profile: "clean" } }),
      fakeGatewayFinalText("NAMES OFF OUTER\n"),
    ]);
    // An outer fx's command started this fx, so fx's own environment holds
    // that command's access under every name.
    const outer = {
      FX_SOCKET: "/tmp/fx-mcp-outer/s", FX_TOKEN: "outer-token",
      FX_MCP_CALL_SOCKET: "/tmp/fx-mcp-outer/s", FX_MCP_CALL_TOKEN: "outer-token",
    };
    // A person's own FX_SOCKET and FX_TOKEN, for another tool.
    const own = { ...outer, FX_SOCKET: "/tmp/own-tool/s", FX_TOKEN: "own-token" };
    const envFor = (gateway: ReturnType<typeof startFakeGateway>, inherited: Record<string, string>) => ({
      HOME: home, FX_HOME: join(home, ".fx"), AI_GATEWAY_API_KEY: "names-fake-gateway-key", FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_PERMISSION_MODE: "full-access", FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0",
      FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:9/coding-agent/v1/models",
      ...inherited,
    });
    const namesNotSet = { FX_SOCKET: "unset", FX_TOKEN: "unset", FX_MCP_CALL_SOCKET: "unset", FX_MCP_CALL_TOKEN: "unset" };
    const names = (file: string) => Object.fromEntries(
      readFileSync(join(out, file), "utf8").trim().split("\n").map((line) => [line.slice(0, line.indexOf("=")), line.slice(line.indexOf("=") + 1)]),
    );
    const read = (name: string) => ({
      code: Number(readFileSync(join(out, `${name}.code`), "utf8").trim()),
      stdout: readFileSync(join(out, `${name}.json`), "utf8"),
      stderr: readFileSync(join(out, `${name}.err`), "utf8"),
    });
    try {
      enableChildCooperation(home);
      const on = await runFx(["ask", "--json", "Show the names."], { cwd: home, env: envFor(onGateway, outer), timeoutMs: 60_000 });
      expect({ code: on.code, stderr: on.stderr }).toMatchObject({ code: 0 });
      const given = names("on.txt");
      if (buildChannel === "dev") {
        // The same access under both pairs, this fx's own, never the outer one.
        expect(given.FX_SOCKET).toBe(given.FX_MCP_CALL_SOCKET);
        expect(given.FX_TOKEN).toBe(given.FX_MCP_CALL_TOKEN);
        expect(given.FX_SOCKET).not.toBe(outer.FX_SOCKET);
        expect(given.FX_SOCKET).toStartWith("/");
        expect(given.FX_TOKEN).toMatch(/^[0-9a-f]{64}$/);
        const chat = onlySessionId(home);
        for (const name of ["both", "new", "old", "old-wrong"]) {
          const answer = read(name);
          expect({ name, code: answer.code, stderr: answer.stderr }).toEqual({ name, code: 0, stderr: "" });
          expect({ name, session: JSON.parse(answer.stdout).session_id }).toEqual({ name, session: chat });
        }
        // A wrong new pair is not passed over for the older one, and with no pair fx is out of reach.
        for (const name of ["new-wrong", "new-no-token", "none"]) {
          const answer = read(name);
          expect({ name, code: answer.code }).toEqual({ name, code: 3 });
          expect(answer.stderr).toStartWith("fx session info: ");
        }
        // A socket with no token names the missing variable.
        expect(read("new-no-token").stderr).toStartWith("fx session info: FX_TOKEN is missing or is not a token fx gave this command.");
      } else {
        expect(given).toEqual(namesNotSet);
      }

      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ experimental: { child_cooperation: false } }));
      const off = await runFx(["ask", "--json", "Show the names."], { cwd: home, env: envFor(offGateway, own), timeoutMs: 60_000 });
      expect({ code: off.code, stderr: off.stderr }).toMatchObject({ code: 0 });
      // With the experiment off, fx leaves FX_SOCKET and FX_TOKEN as they
      // are, so a person's own reach the command, and it owns only the older
      // names: with no MCP tools the bridge registers no command
      // (mcp-stdio.test.ts has the case with tools), and an outer fx's
      // access under them never passes through.
      expect(names("off.txt")).toEqual({ FX_SOCKET: own.FX_SOCKET, FX_TOKEN: own.FX_TOKEN, FX_MCP_CALL_SOCKET: "unset", FX_MCP_CALL_TOKEN: "unset" });

      // An outer fx with the experiment on gave its command the same access
      // under both pairs, so the new names that hold the older names' values
      // are that fx's, and go with the older names.
      const offOuter = await runFx(["ask", "--json", "Show the names."], { cwd: home, env: envFor(offOuterGateway, outer), timeoutMs: 60_000 });
      expect({ code: offOuter.code, stderr: offOuter.stderr }).toMatchObject({ code: 0 });
      expect(names("off-outer.txt")).toEqual(namesNotSet);
    } finally {
      onGateway.stop();
      offGateway.stop();
      offOuterGateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 120_000);

  test("[dev-experiment:child_cooperation] with experimental.child_cooperation on, fx session status shows a command's status line in fx ask's stream events and plain text, at most once a second there, and the model never reads it", async () => {
    const home = realpathSync(createIsolatedTestHome());
    enableChildCooperation(home);
    // Twenty statuses as fast as the command sends them, then a clear. The
    // shell builds the mark, so the command the model wrote does not hold it.
    const command = `mark=STATUS; for n in $(seq 1 20); do "$FX_BIN" session status "$mark-MARK $n/20" || exit 9; done; "$FX_BIN" session status '' || exit 9; printf 'built\\n'`;
    const bodies: string[] = [];
    const gateway = startDynamicFakeGateway((body: string) => {
      bodies.push(body);
      if (body.includes('"build_status"')) return fakeGatewayFinalText("BUILT\n");
      return fakeGatewayToolCall("build_status", "shell", { request: { action: "run", command, profile: "clean" } });
    });
    try {
      const env = {
        HOME: home, FX_HOME: join(home, ".fx"), AI_GATEWAY_API_KEY: "status-fake-gateway-key", FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access", FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: "http://127.0.0.1:9/coding-agent/v1/models",
      };

      // Every status reaches the stream as an event of the shell call, in order, the clear too.
      const streamed = await runFx(["ask", "--stream-events", "Build it."], { cwd: home, env, timeoutMs: 60_000 });
      expect({ code: streamed.code, stderr: streamed.stderr }).toMatchObject({ code: 0 });
      const events = streamed.stdout.trim().split("\n").map((line) => JSON.parse(line));
      const start = events.find((event) => event.type === "tool_start" && event.name === "shell");
      const statuses = events.filter((event) => event.type === "command_status");
      expect(statuses).toEqual([
        ...Array.from({ length: 20 }, (_, index) => ({ type: "command_status", call_id: start.call_id, text: `STATUS-MARK ${index + 1}/20` })),
        { type: "command_status", call_id: start.call_id, text: "" },
      ]);
      const end = events.findIndex((event) => event.type === "tool_end" && event.call_id === start.call_id);
      expect(events.findLastIndex((event) => event.type === "command_status")).toBeLessThan(end);

      // Plain text shows the first status after the call's own line, and no more than one a second.
      const plain = await runFx(["ask", "Build it."], { cwd: home, env, timeoutMs: 60_000 });
      expect(plain.code).toBe(0);
      const lines = plain.stderr.split("\n").filter((line) => line.includes("STATUS-MARK"));
      expect(lines[0]).toStartWith("Running ");
      expect(lines[0]).toEndWith(" \u00b7 STATUS-MARK 1/20");
      expect(lines.length).toBeLessThan(20);
      expect(plain.stdout).toContain("BUILT");

      // The model reads the command's output, never its status.
      expect(bodies.filter((body) => body.includes('"build_status"')).length).toBe(2);
      for (const body of bodies) expect(body).not.toContain("STATUS-MARK");
    } finally {
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 120_000);
});

describe("cli: session", () => {
  test(
    "fx session with no id exits non-zero or shows usage",
    async () => {
      const r = await runFx(["session"]);
      expect(r.code).not.toBe(0);
    },
    TIMEOUT,
  );

  test(
    "fx session exact id hides managed child detail",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-private-child-detail-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(join(home, ".fx", "sessions"), {
          recursive: true,
          mode: 0o700,
        });
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        const parentId = "visible-parent";
        const childId = "private-child";

        writeLegacySession(home, workspaceRoot, parentId);
        writeLegacySession(home, workspaceRoot, childId);
        const childControl = join(
          home,
          ".fx",
          "sessions",
          childId,
          "subagent",
        );
        mkdirSync(childControl, { recursive: true, mode: 0o700 });
        writeFileSync(
          join(childControl, "owner.json"),
          JSON.stringify({ schema_version: 1, parent_id: parentId }),
          { mode: 0o600 },
        );

        const parent = await runFx(
          ["session", "--id", parentId, "--json"],
          {
            cwd: workspaceRoot,
            env: { HOME: home, FX_DISABLE_KEYCHAIN: "1" },
          },
        );
        expect(parent).toMatchObject({ code: 0, stderr: "" });
        expect(JSON.parse(parent.stdout)).toMatchObject({
          kind: "session_detail",
          id: parentId,
        });

        const child = await runFx(
          ["session", "--id", childId, "--json"],
          {
            cwd: workspaceRoot,
            env: { HOME: home, FX_DISABLE_KEYCHAIN: "1" },
          },
        );
        expect(child.code).toBe(1);
        expect(child.stderr).toBe("");
        expect(JSON.parse(child.stdout)).toEqual({
          kind: "session",
          error: "record not found",
          code: "SessionNotFound",
        });
        expect(child.stdout).not.toContain(childId);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
  // The environment a run gets from `gateway`, with no key but the test's.
  function forkEnv(home: string, gateway: ReturnType<typeof startFakeGateway>): Record<string, string | undefined> {
    return {
      HOME: home,
      AI_GATEWAY_API_KEY: "session-fork-test-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0",
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    };
  }

  // Starts fx without waiting, so a test can work while it runs. The caller
  // owns `proc` and must end it.
  function startFx(args: string[], env: Record<string, string | undefined>, cwd: string) {
    const proc = bunSpawnFx(args, {
      cwd,
      env: Object.fromEntries(
        Object.entries({ ...env, NO_COLOR: "1", FX_SOUND: "0", PATH: process.env.PATH })
          .filter((entry): entry is [string, string] => entry[1] !== undefined),
      ),
      stdin: "ignore",
      stdout: "pipe",
      stderr: "pipe",
    });
    const finished = Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited])
      .then(([stdout, stderr, code]) => ({ stdout, stderr, code }));
    return { proc, finished };
  }

  test(
    "session fork copies a saved session by id and last, marks its title, leaves source untouched, and resumes cleanly",
    async () => {
      const root = createIsolatedTestHome();
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(home);
      mkdirSync(workspace);
      const workspaceRoot = realpathSync(workspace);
      const gateway = startFakeGateway([fakeGatewayFinalText("turn one ok"), fakeGatewayFinalText("follow up ok")]);
      const env = forkEnv(home, gateway);
      try {
        const first = await runFx(["ask", "--json", "Say the first answer."], { cwd: workspace, env });
        expect(first.code, first.stderr).toBe(0);
        const sourceId: string = JSON.parse(first.stdout).session_id;
        const sourceBefore = savedText(home, sourceId);

        const fork = await runFx(["session", "fork", sourceId, "--json"], { cwd: workspace, env: { HOME: home } });
        expect(fork.code, fork.stderr).toBe(0);
        expect(fork.stderr).toBe("");
        const forked = JSON.parse(fork.stdout);
        expect(forked).toMatchObject({
          kind: "session_fork",
          source_id: sourceId,
          workspace_root: workspaceRoot,
          history_turns: 1,
          copied_agents: 0,
          files_complete: true,
        });
        expect(forked.fork_id).not.toBe(sourceId);
        expect(savedText(home, sourceId)).toBe(sourceBefore);

        const follow = await runFx(["ask", "--resume", forked.fork_id, "--json", "follow up"], { cwd: workspace, env });
        expect(follow.code, follow.stderr).toBe(0);
        expect(follow.stdout).toContain("follow up ok");
        const forkDetail = await runFx(["session", forked.fork_id, "--json"], { cwd: workspace, env: { HOME: home } });
        expect(forkDetail.code, forkDetail.stderr).toBe(0);
        expect(JSON.parse(forkDetail.stdout).history_len).toBe(2);
        const sourceDetail = await runFx(["session", sourceId, "--json"], { cwd: workspace, env: { HOME: home } });
        expect(JSON.parse(sourceDetail.stdout).history_len).toBe(1);

        const last = await runFx(["session", "fork", "last"], { cwd: workspace, env: { HOME: home } });
        expect(last.code, last.stderr).toBe(0);
        expect(last.stderr).toBe("");
        expect(last.stdout).toContain("[session fork] copied");
        expect(last.stdout).toContain("history_turns:");
        expect(last.stdout).toContain("resume: fx --resume");
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(root);
      }
    },
    TIMEOUT,
  );

  test(
    "session fork copies a live mid-turn session without blocking the running agent",
    async () => {
      const root = createIsolatedTestHome();
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(home);
      mkdirSync(workspace);
      let signalTurn2Started!: () => void;
      const turn2Started = new Promise<void>((resolve) => (signalTurn2Started = resolve));
      let releaseTurn2!: () => void;
      const turn2Released = new Promise<void>((resolve) => (releaseTurn2 = resolve));
      const gateway = startFakeGateway([
        fakeGatewayFinalText("turn one ok"),
        async () => {
          signalTurn2Started();
          await turn2Released;
          return fakeGatewayFinalText("turn two ok");
        },
        fakeGatewayFinalText("side answer"),
      ]);
      const env = forkEnv(home, gateway);
      let turn2: ReturnType<typeof startFx> | undefined;
      try {
        const first = await runFx(["ask", "--json", "Say the first answer."], { cwd: workspace, env });
        expect(first.code, first.stderr).toBe(0);
        const sourceId: string = JSON.parse(first.stdout).session_id;

        turn2 = startFx(["ask", "--resume", sourceId, "--json", "Say the second answer."], env, workspace);
        await Promise.race([
          turn2Started,
          turn2.finished.then((done) => {
            throw new Error(`turn two ended before the gateway saw it: ${done.stderr}`);
          }),
        ]);

        const live = await runFx(["sessions", "--live", "--all", "--json"], { cwd: workspace, env: { HOME: home } });
        expect(live.code, live.stderr).toBe(0);
        expect(JSON.parse(live.stdout).sessions).toContainEqual(expect.objectContaining({ id: sourceId, state: "working" }));

        const fork = await runFx(["session", "fork", sourceId, "--json"], { cwd: workspace, env: { HOME: home } });
        expect(fork.code, fork.stderr).toBe(0);
        expect(fork.stderr).toBe("");
        const forked = JSON.parse(fork.stdout);
        expect(forked.fork_id).not.toBe(sourceId);
        expect(forked).toMatchObject({ kind: "session_fork", source_id: sourceId, history_turns: 1, files_complete: true });

        const side = await runFx(["ask", "--resume", forked.fork_id, "--json", "side question"], { cwd: workspace, env });
        expect(side.code, side.stderr).toBe(0);
        expect(side.stdout).toContain("side answer");

        releaseTurn2();
        const done = await turn2.finished;
        expect(done.code, done.stderr).toBe(0);
        expect(done.stdout).toContain("turn two ok");
        const detail = await runFx(["session", sourceId, "--json"], { cwd: workspace, env: { HOME: home } });
        expect(JSON.parse(detail.stdout).history_len).toBe(2);
      } finally {
        releaseTurn2();
        if (turn2 && turn2.proc.exitCode === null) turn2.proc.kill();
        if (turn2) await turn2.finished;
        gateway.stop();
        cleanupIsolatedTestHome(root);
      }
    },
    TIMEOUT * 2,
  );

  test(
    "session fork reports usage and lookup errors with stable exit codes",
    async () => {
      const root = createIsolatedTestHome();
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(home);
      mkdirSync(workspace);
      try {
        const usage = await runFx(["session", "fork"], { cwd: workspace, env: { HOME: home } });
        expect(usage.code).toBe(2);
        expect(usage.stderr).toContain("session fork <last|id>|--id <id> [--json]");

        const tail = await runFx(["session", "fork", "id", "--tail", "5", "--json"], { cwd: workspace, env: { HOME: home } });
        expect(tail.code).toBe(2);
        expect(tail.stderr).toBe("");
        expect(JSON.parse(tail.stdout)).toEqual({ kind: "session", error: "invalid arguments", code: "InvalidSessionForkArgs" });

        const missing = await runFx(["session", "fork", "missing-session", "--json"], { cwd: workspace, env: { HOME: home } });
        expect(missing.code).toBe(1);
        expect(missing.stderr).toBe("");
        expect(JSON.parse(missing.stdout)).toEqual({ kind: "session", error: "record not found", code: "SessionNotFound" });

        const last = await runFx(["session", "fork", "last", "--json"], { cwd: workspace, env: { HOME: home } });
        expect(last.code).toBe(1);
        expect(last.stderr).toBe("");
        expect(JSON.parse(last.stdout)).toMatchObject({ kind: "session", code: "NoSavedSessions" });
      } finally {
        cleanupIsolatedTestHome(root);
      }
    },
    TIMEOUT,
  );
});

describe("cli: interactive startup", () => {
  test(
    "fx explains a first argument it can't take as a command or a prompt",
    async () => {
      const cases: Array<[string[], string]> = [
        [["fix", "the", "login", "bug"], 'fx: put the prompt in quotes: fx "fix the login bug"\n'],
        [["stauts"], "fx: unknown command stauts (did you mean status?)\n"],
        [["-p", "fix the bug"], 'fx: -p isn\'t an fx flag; to run one request and exit, use fx ask "fix the bug"\n'],
        [["--print"], 'fx: --print isn\'t an fx flag; to run one request and exit, use fx ask "<prompt>"\n'],
        [[""], "fx: the prompt is empty\n"],
      ];
      for (const [args, stderr] of cases) {
        const r = await runFx(args, { env: NO_GATEWAY_AUTH });
        expect(r.code, args.join(" ")).toBe(2);
        expect(r.stdout).toBe("");
        expect(r.stderr).toBe(stderr);
      }
      for (const args of [["--modle", "x"], ["fix it", "--modle=x"]]) {
        const r = await runFx(args, { env: NO_GATEWAY_AUTH });
        expect(r.code, args.join(" ")).toBe(2);
        expect(r.stderr.split("\n")[0]).toBe("fx: unknown flag --modle (did you mean --model?)");
      }
    },
    TIMEOUT,
  );

  test(
    "interactive startup without TTY exits one",
    async () => {
      const cases = [
        [],
        ["--resume", "last"],
        ["--resume"],
        ["-r", "last"],
        ["session", "resume", "last"],
        ["session", "resume", "session.v3"],
        ["fix the login bug"],
        ["fix the login bug", "--model", "x"],
      ];

      for (const args of cases) {
        const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-no-tty-")));
        try {
          const r = await runFx(args, { env: { HOME: home } });
          expect(r.code).toBe(1);
          expect(r.stdout).toBe("");
          expect(r.stderr).toBe("fx requires an interactive terminal (TTY).\n");
          expect(readdirSync(home)).toEqual([]);
        } finally {
          rmSync(home, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test(
    "command flag errors name the flag and the last repeated flag wins",
    async () => {
      const failures: [string[], string][] = [
        [["status", "--jsno"], "fx status: unknown flag --jsno (did you mean --json?)\nusage: fx status [--json]\n"],
        [["sessions", "--limit"], "fx sessions: --limit needs a value\n"],
        [["usage", "--perod", "7d"], "fx usage: unknown flag --perod (did you mean --period?)\n"],
        [["workspace", "--json=1"], "fx workspace: --json doesn't take a value\n"],
      ];
      for (const [args, stderr] of failures) {
        const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-flag-errors-")));
        try {
          const r = await runFx(args, { env: { HOME: home } });
          expect(r.code).toBe(2);
          expect(r.stdout).toBe("");
          expect(r.stderr.startsWith(stderr)).toBe(true);
        } finally {
          rmSync(home, { recursive: true, force: true });
        }
      }

      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-flag-last-")));
      try {
        const r = await runFx(["sessions", "--limit=5", "--limit", "2", "--json", "--json"], { env: { HOME: home } });
        expect(r.code).toBe(0);
        expect(JSON.parse(r.stdout).kind).toBe("sessions");
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "removed resume spellings exit two and name the replacement",
    async () => {
      const cases: [string[], string][] = [
        [["--resume-last"], "fx: --resume-last was removed; use fx --resume last\n"],
        [["--resume-session.v3"], "fx: --resume-<id> was removed; use fx --resume <id>\n"],
        [["resume", "last"], "fx: fx resume was removed; use fx --resume [last|<id>] or fx session resume [last|<id>]\n"],
        [["session", "resume", "--id", "session.v3"], "fx session resume: --id was removed; use fx session resume <id>\n"],
        [["session", "resume", "--resume", "--last"], "fx session resume: --resume --last was removed; use fx session resume last\n"],
      ];

      for (const [args, stderr] of cases) {
        const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-removed-resume-")));
        try {
          const r = await runFx(args, { env: { HOME: home } });
          expect(r.code).toBe(2);
          expect(r.stdout).toBe("");
          expect(r.stderr).toBe(stderr);
          expect(readdirSync(home)).toEqual([]);
        } finally {
          rmSync(home, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );
});

describe("cli: pr", () => {
  test(
    "fx pr without gateway auth exits non-zero",
    async () => {
      const home = mkdtempSync(join(tmpdir(), "fx-e2e-noauth-"));
      try {
        const r = await runFx(["pr"], {
          env: { ...NO_GATEWAY_AUTH, HOME: home, FX_DISABLE_KEYCHAIN: "1" },
        });
        expect(r.code).not.toBe(0);
        expect(r.stderr).toContain(MISSING_AUTH_MESSAGE);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: issue", () => {
  test(
    "fx issue without gateway auth exits non-zero",
    async () => {
      const home = mkdtempSync(join(tmpdir(), "fx-e2e-noauth-"));
      try {
        const r = await runFx(["issue"], {
          env: { ...NO_GATEWAY_AUTH, HOME: home, FX_DISABLE_KEYCHAIN: "1" },
        });
        expect(r.code).not.toBe(0);
        expect(r.stderr).toContain(MISSING_AUTH_MESSAGE);
      } finally {
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: ask success", () => {
  test(
    "fx ask binds an explicitly invoked skill into the prompt",
    async () => {
      const root = makeSkillFixtureRoot();
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const skillDirectory = join(home, ".fx", "skills", "cli-explicit");
      const skillBody = "CLI_EXPLICIT_SKILL_BODY";
      const gateway = startFakeGateway([
        fakeGatewayFinalText("explicit skill ask complete"),
      ]);
      try {
        mkdirSync(skillDirectory, { recursive: true });
        mkdirSync(workspace);
        writeFileSync(
          join(skillDirectory, "SKILL.md"),
          `---\nname: cli-explicit\ndescription: explicit CLI fixture\n---\n\n${skillBody}\n`,
        );

        const result = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-save",
            "$cli-explicit apply the selected skill.",
          ],
          {
            cwd: realpathSync(workspace),
            env: {
              HOME: realpathSync(home),
              AI_GATEWAY_API_KEY: "fake-explicit-skill-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_MODEL: FAKE_GATEWAY_MODEL,
              FX_AUTO_UPGRADE: "0",
            },
            timeoutMs: TIMEOUT,
          },
        );

        expect(result.code).toBe(0);
        expect(result.stderr).toBe("");
        expect(JSON.parse(result.stdout).output.trim()).toBe(
          "explicit skill ask complete",
        );
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.modelRequests).toHaveLength(1);
        expect(gateway.requests[0]!.body).toContain(
          "Explicitly invoked skill content for this query:",
        );
        expect(gateway.requests[0]!.body).toContain(
          '<skill_content name=\\"cli-explicit\\"',
        );
        expect(gateway.requests[0]!.body).toContain('resource=\\"SKILL.md\\"');
        expect(gateway.requests[0]!.body).toContain('complete=\\"true\\"');
        expect(gateway.requests[0]!.body).toContain(skillBody);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  // `fx ask` shows no question, so the reply after one starts a new paragraph,
  // as it does after any other tool.
  const ASK_QUESTION = { questions: [{ question: "Choose next step?", options: [{ label: "Run tests" }, { label: "Stop" }] }] };
  for (const [placement, settings, call] of [
    ["direct", {}, { name: "ask_user_question", input: ASK_QUESTION }],
    ["toolbox", { tool_placement: { ask_user_question: "on_demand" } }, { name: "toolbox", input: { run: "ask_user_question", arguments: ASK_QUESTION } }],
  ] as const) {
    for (const [label, flags] of [["text", []], ["--json", ["--json"]]] as const) {
      test(
        `fx ask ${label} starts a new paragraph after a ${placement} question`,
        async () => {
          const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-question-break-"));
          const home = join(root, "home");
          const workspace = join(root, "workspace");
          const gateway = startFakeGateway([
            fakeGatewaySse([
              { type: "text-delta", id: "prose_1", delta: "One question first." },
              { type: "tool-call", toolCallId: "ask_1", toolName: call.name, input: call.input },
              { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
            ]),
            fakeGatewayFinalText("Done after the question."),
          ]);
          try {
            mkdirSync(join(home, ".fx"), { recursive: true });
            mkdirSync(workspace);
            writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify(settings));

            const result = await runFx(["ask", ...flags, "--auto", "--no-save", "Ask me, then finish."], {
              cwd: realpathSync(workspace),
              env: {
                HOME: realpathSync(home),
                AI_GATEWAY_API_KEY: "fake-question-break-key",
                VERCEL_OIDC_TOKEN: undefined,
                FX_GATEWAY_BASE_URL: gateway.baseUrl,
                FX_GATEWAY_CHAT_URL: gateway.chatUrl,
                FX_MODEL: FAKE_GATEWAY_MODEL,
                FX_AUTO_UPGRADE: "0",
              },
              timeoutMs: TIMEOUT,
            });

            expect(result.code, result.stderr).toBe(0);
            const output = label === "--json" ? JSON.parse(result.stdout).output : result.stdout;
            expect(output).toBe("One question first.\n\nDone after the question.");
          } finally {
            gateway.stop();
            rmSync(root, { recursive: true, force: true });
          }
        },
        TIMEOUT,
      );
    }
  }

  // No person and no parent answers a question in fx ask, so the run offers
  // no question tool, and a call that comes anyway, from a model's guess or a
  // session saved where the tool was offered, gets an error that says so.
  for (const [placement, settings, call] of [
    ["direct", {}, { name: "ask_user_question", input: ASK_QUESTION }],
    ["toolbox", { tool_placement: { ask_user_question: "on_demand" } }, { name: "toolbox", input: { run: "ask_user_question", arguments: ASK_QUESTION } }],
    // A field the tool does not take must not hide that no one can answer.
    ["direct, with a field the tool does not take", {}, { name: "ask_user_question", input: { ...ASK_QUESTION, multiSelect: true } }],
  ] as const) {
    test(
      `fx ask --json offers no question tool (${placement}), a question call gets an error result, and the session resumes`,
      async () => {
        const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-no-question-"));
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const noAnswerRoute = "ask_user_question is not available in this run: no person or parent can answer a question here. Do not call it again. Decide from your task, or end your turn and ask your question in plain text in your final reply.";
        const gateway = startFakeGateway([
          fakeGatewayToolCall("ask_1", call.name, call.input),
          fakeGatewayFinalText("Which next step do you want: run tests, or stop?"),
          fakeGatewayFinalText("Resumed after the question."),
        ]);
        try {
          mkdirSync(join(home, ".fx"), { recursive: true });
          mkdirSync(workspace);
          writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify(settings));
          const env = {
            HOME: realpathSync(home),
            AI_GATEWAY_API_KEY: "fake-no-question-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_AUTO_UPGRADE: "0",
          };
          const first = await runFx(["ask", "--json", "--auto", "Ask me, then finish."], { cwd: realpathSync(workspace), env, timeoutMs: TIMEOUT });
          expect(first.code, first.stderr).toBe(0);
          const run = JSON.parse(first.stdout);
          expect(run.output).toBe("Which next step do you want: run tests, or stop?");
          expect(run.tool_calls.map((entry: any) => [entry.name, entry.status])).toEqual([["ask_user_question", "error"]]);

          const bodies = gateway.requests.map((request) => JSON.parse(request.body)).filter((body) => (body.tools ?? []).length > 0);
          expect(bodies).toHaveLength(2);
          const toolNames = (body: any) => (body.tools as Array<{ name?: string }>).map((tool) => tool.name);
          const menu = (body: any) => (body.prompt as Array<{ role: string; content: unknown }>)
            .filter((message) => message.role === "system")
            .map((message) => JSON.stringify(message.content))
            .join("\n");
          for (const body of bodies) {
            expect(toolNames(body)).not.toContain("ask_user_question");
            expect(menu(body)).not.toContain("ask_user_question");
            // The run's instructions ask for a plain-text question instead.
            expect(menu(body)).toContain("this is a noninteractive run with no question UI");
          }
          const result = (bodies[1].prompt as Array<{ content: unknown }>)
            .flatMap((message) => (Array.isArray(message.content) ? message.content : []))
            .find((part: any) => part.type === "tool-result" && part.toolCallId === "ask_1");
          expect(result.output).toEqual({ type: "error-text", value: noAnswerRoute });

          const resumed = await runFx(["ask", "--json", "--auto", "--resume", run.session_id, "Run the tests."], { cwd: realpathSync(workspace), env, timeoutMs: TIMEOUT });
          expect(resumed.code, resumed.stderr).toBe(0);
          expect(JSON.parse(resumed.stdout).output).toBe("Resumed after the question.");
          const last = JSON.parse(gateway.requests.at(-1)!.body);
          expect(toolNames(last)).not.toContain("ask_user_question");
          expect(JSON.stringify(last.prompt)).toContain(noAnswerRoute);
        } finally {
          gateway.stop();
          rmSync(root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  // A subagent in `fx ask` has `ask_user_question` routed to its parent, so
  // its prompt must omit the contradictory noninteractive no-question-UI note
  // while the root `fx ask` agent keeps it.
  for (const [placement, settings, call] of [
    ["direct", {}, { name: "ask_user_question", input: ASK_QUESTION }],
    ["toolbox", { tool_placement: { ask_user_question: "on_demand" } }, { name: "toolbox", input: { run: "ask_user_question", arguments: ASK_QUESTION } }],
  ] as const) {
    test(
      `fx ask omits the noninteractive question-UI note for a subagent with ask_user_question routed to its parent (${placement})`,
      async () => {
        const home = realpathSync(createIsolatedTestHome());
        const workspace = join(home, "workspace");
        const noQuestionUiNote = "noninteractive run with no question UI";
        const parentBodies: string[] = [];
        const childBodies: string[] = [];
        const gateway = startDynamicFakeGateway((body: string) => {
          if (body.includes(TITLE_GENERATION_MARKER)) return fakeGatewayFinalText("Subagent question");
          const parsed = JSON.parse(body) as { tools?: unknown[] };
          if ((parsed.tools ?? []).length === 0) return fakeGatewayFinalText("OK");
          if (body.includes("You are the subagent")) {
            childBodies.push(body);
            if (childBodies.length === 1) {
              return fakeGatewayToolCall("child_ask_1", call.name, call.input);
            }
            return fakeGatewayFinalText("CHILD_WAITS");
          }
          parentBodies.push(body);
          if (parentBodies.length === 1) {
            return fakeGatewayToolCall("delegate_1", "subagent", {
              request: { action: "message", agent: "helper", message: "Ask the parent one question." },
            });
          }
          return fakeGatewayFinalText("PARENT_DONE");
        }, { classifierDecision: "clear" });
        try {
          mkdirSync(join(home, ".fx"), { recursive: true });
          mkdirSync(workspace, { recursive: true });
          writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify(settings));

          const result = await runFx(["ask", "--json", "--auto", "Delegate the question."], {
            cwd: workspace,
            env: {
              HOME: home,
              FX_HOME: join(home, ".fx"),
              AI_GATEWAY_API_KEY: "fake-subagent-question-note-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_MODEL: FAKE_GATEWAY_MODEL,
              FX_AUTO_UPGRADE: "0",
              FX_DISABLE_KEYCHAIN: "1",
              FX_SOUND: "0",
            },
            timeoutMs: TIMEOUT,
          });
          expect(result.code, result.stderr).toBe(0);

          const toolNames = (body: string) =>
            ((JSON.parse(body).tools ?? []) as Array<{ name?: string }>).map((tool) => tool.name);
          const systemText = (body: string) =>
            ((JSON.parse(body).prompt ?? []) as Array<{ role: string; content: unknown }>)
              .filter((message) => message.role === "system")
              .map((message) => (typeof message.content === "string" ? message.content : JSON.stringify(message.content)))
              .join("\n");

          expect(parentBodies.length).toBeGreaterThanOrEqual(1);
          for (const body of parentBodies) {
            expect(toolNames(body)).not.toContain("ask_user_question");
            expect(systemText(body)).not.toContain("ask_user_question");
            expect(systemText(body)).toContain(noQuestionUiNote);
          }

          expect(childBodies.length).toBeGreaterThanOrEqual(2);
          if (placement === "direct") {
            expect(toolNames(childBodies[0]!)).toContain("ask_user_question");
          } else {
            expect(toolNames(childBodies[0]!)).not.toContain("ask_user_question");
            expect(systemText(childBodies[0]!)).toContain("- ask_user_question:");
          }
          expect(systemText(childBodies[0]!)).toContain("ask_user_question sends them to it");
          expect(systemText(childBodies[0]!)).toContain("<fx-turn-context>");
          expect(systemText(childBodies[0]!)).toContain("Runtime context: permission mode is auto.");
          expect(childBodies[1]!).toContain("fx sent your question to your parent, not to the user.");
          for (const body of childBodies) {
            expect(body).not.toContain(noQuestionUiNote);
          }
        } finally {
          gateway.stop();
          cleanupIsolatedTestHome(home);
        }
      },
      TIMEOUT,
    );
  }

  test(
    "fx ask stdin prompts above the old 1 MiB limit reach Gateway byte-for-byte",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-large-stdin-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const sizes = [1024 * 1024 - 1, 1024 * 1024, 1024 * 1024 + 1, 3 * 1024 * 1024];
      const gateway = startFakeGateway(
        sizes.map((_, index) => fakeGatewayFinalText(`large stdin ${index}`)),
        { models: [{
          id: FAKE_GATEWAY_MODEL,
          type: "language",
          tags: ["tool-use"],
          // Keep the stdin transport cases below the separate compaction threshold.
          context_window: 2_000_000,
          max_tokens: 16_384,
        }] },
      );
      try {
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(join(home, ".fx", "settings.json"), "{}\n");

        for (const [index, size] of sizes.entries()) {
          const prompt = `B${"x".repeat(size - 2)}E`;
          const result = await runFx(
            ["ask", "--json", "--auto", "--no-save"],
            {
              cwd: realpathSync(workspace),
              env: {
                HOME: home,
                AI_GATEWAY_API_KEY: "fake-large-stdin-key",
                VERCEL_OIDC_TOKEN: undefined,
                FX_GATEWAY_BASE_URL: gateway.baseUrl,
                FX_GATEWAY_CHAT_URL: gateway.chatUrl,
                FX_MODEL: FAKE_GATEWAY_MODEL,
                FX_AUTO_UPGRADE: "0",
              },
              stdin: prompt,
              timeoutMs: 60_000,
            },
          );

          expect(result.code, JSON.stringify({ size, stdout: result.stdout, stderr: result.stderr })).toBe(0);
          expect(JSON.parse(result.stdout).output.trim()).toBe(`large stdin ${index}`);
          const request = JSON.parse(gateway.requests[index]!.body) as {
            prompt: Array<{ role: string; content: Array<{ type: string; text?: string }> }>;
          };
          const user = request.prompt.findLast((message) => message.role === "user");
          expect(user?.content.find((part) => part.type === "text")?.text).toBe(prompt);
        }

        expect(gateway.requests).toHaveLength(sizes.length);
        expect(gateway.modelRequests).toHaveLength(sizes.length);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    120_000,
  );

  test(
    "fx ask stdin resource overflow has distinct text and JSON errors",
    async () => {
      const oversized = Buffer.alloc(8 * 1024 * 1024 + 1, 0x78);
      const home = createIsolatedTestHome();
      try {
        const env = { ...NO_GATEWAY_AUTH, HOME: home, FX_DISABLE_KEYCHAIN: "1" };
        const textResult = await runFx(["ask", "--auto", "--no-save"], {
          env,
          stdin: oversized,
          timeoutMs: 60_000,
        });
        expect(textResult.code).toBe(1);
        expect(textResult.stdout).toBe("");
        expect(textResult.stderr).toBe(
          "fx ask: prompt exceeds the local input safety limit\n",
        );

        const jsonResult = await runFx(["ask", "--json", "--auto", "--no-save"], {
          env,
          stdin: oversized,
          timeoutMs: 60_000,
        });
        expect(jsonResult.code).toBe(1);
        expect(jsonResult.stderr).toBe("");
        expect(jsonResult.stdout).toBe(
          '{"output":"","final_output":"","exit_code":1,"model":"","resolved_provider":null,"session_id":"","steps":0,"tool_calls":[],"usage":{"input_tokens":null,"output_tokens":null},"error":"PromptResourceLimitExceeded","notices":[]}\n',
        );
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    120_000,
  );

  test(
    "fx ask sends catalog-backed portable reasoning",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-portable-reasoning-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const model = "provider/new-reasoning-model";
      const gateway = startFakeGateway(
        [fakeGatewayFinalText("portable ask complete")],
        {
          models: [{
            id: model,
            type: "language",
            tags: ["reasoning", "tool-use"],
            context_window: 750_000,
            max_tokens: 64_000,
            reasoning_options: [{ type: "effort", values: ["high"] }],
          }],
        },
      );
      try {
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(
          join(home, ".fx", "settings.json"),
          `${JSON.stringify({ model, effort: "high" })}\n`,
        );

        const result = await runFx(
          ["ask", "--json", "--auto", "--no-save", "Use portable reasoning."],
          {
            cwd: realpathSync(workspace),
            env: {
              HOME: home,
              AI_GATEWAY_API_KEY: "fake-portable-ask-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            },
            timeoutMs: 60_000,
          },
        );

        expect(result.code).toBe(0);
        expect(
          result.stderr
            .replace(
              /fx ask: warning: skipped \d+ invalid or unreadable skill candidates?; relaunch with FX_TRACE=1 to write a trace log\n/g,
              "",
            )
            .replace(
              /\[notice\] skill discovery warning: [^\n]*; relaunch with FX_TRACE=1 to write a trace log\n/g,
              "",
            ),
        ).toBe("");
        expect(JSON.parse(result.stdout).output.trim()).toBe("portable ask complete");
        expect(gateway.requests).toHaveLength(1);
        const request = JSON.parse(gateway.requests[0]!.body);
        expect(request).toMatchObject({
          reasoning: "high",
          maxOutputTokens: 64_000,
        });
        expect(gateway.modelRequests).toHaveLength(1);
        expect(request.providerOptions).toEqual({ gateway: { caching: "auto" } });
        expect(
          gateway.requests[0]!.headers.get(
            "ai-language-model-specification-version",
          ),
        ).toBe("4");
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  test(
    "fx ask keeps its flags as the session's choices: a resume with no flags goes on with them, a flag on a resume wins and is kept, and an environment value is not kept",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-run-choices-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const model = "openai/choices-model";
      const envModel = "openai/env-model";
      const entry = (id: string) => ({
        id,
        type: "language",
        owned_by: "openai",
        tags: ["reasoning", "tool-use"],
        context_window: 400_000,
        max_tokens: 64_000,
        reasoning_options: [{ type: "effort", values: ["low", "medium", "high"] }],
        fast_options: [{ type: "toggle" }],
      });
      const gateway = startFakeGateway(
        Array.from({ length: 6 }, (_, index) => fakeGatewayFinalText(`reply ${index}`)),
        { models: [entry(model), entry(envModel)] },
      );
      try {
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(join(home, ".fx", "settings.json"), `${JSON.stringify({ model })}\n`);
        const ask = (args: string[], extraEnv: Record<string, string> = {}) =>
          runFx(["ask", "--auto", ...args], {
            cwd: realpathSync(workspace),
            env: {
              HOME: home,
              AI_GATEWAY_API_KEY: "fake-run-choices-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
              FX_SOUND: "0",
              ...extraEnv,
            },
            timeoutMs: 60_000,
          });
        // What the last request asked for.
        const sent = () => {
          const request = gateway.requests.at(-1)!;
          const body = JSON.parse(request.body);
          return {
            model: request.headers.get("ai-language-model-id"),
            reasoning: body.reasoning ?? null,
            fast: body.providerOptions?.gateway?.speed === "fast",
          };
        };

        expect((await ask(["--effort", "high", "--fast", "first"])).code).toBe(0);
        expect(sent()).toEqual({ model, reasoning: "high", fast: true });

        expect((await ask(["--resume", "last", "no flags"])).code).toBe(0);
        expect(sent()).toEqual({ model, reasoning: "high", fast: true });

        expect((await ask(["--resume", "last", "--effort", "low", "--no-fast", "new flags"])).code).toBe(0);
        expect(sent()).toEqual({ model, reasoning: "low", fast: false });

        expect((await ask(["--resume", "last", "no flags again"])).code).toBe(0);
        expect(sent()).toEqual({ model, reasoning: "low", fast: false });

        expect((await ask(["--resume", "last", "from the environment"], { FX_MODEL: envModel })).code).toBe(0);
        expect(sent().model).toBe(envModel);

        expect((await ask(["--resume", "last", "after the environment"])).code).toBe(0);
        expect(sent()).toEqual({ model, reasoning: "low", fast: false });
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    120_000,
  );

  test(
    "fx ask keeps a --provider flag with that provider's settings model or default, never with FX_MODEL, and with a --model flag beside it",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-provider-choice-"));
      const envModel = "openai/env-model";
      const settingsModel = "openai/settings-model";
      const flagModel = "openai/flag-model";
      const gateway = startFakeGateway(
        Array.from({ length: 8 }, (_, index) => fakeGatewayFinalText(`reply ${index}`)),
        { models: [envModel, settingsModel, flagModel].map((id) => ({ id, type: "language", tags: ["tool-use"] })) },
      );
      try {
        // One profile per case: a settings model, and none.
        const profile = (name: string, settings: Record<string, unknown>) => {
          const home = join(root, name, "home");
          const workspace = join(root, name, "workspace");
          mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
          mkdirSync(workspace, { recursive: true });
          writeFileSync(join(home, ".fx", "settings.json"), `${JSON.stringify(settings)}\n`);
          return (args: string[], extraEnv: Record<string, string> = {}) =>
            runFx(["ask", "--auto", ...args], {
              cwd: realpathSync(workspace),
              env: {
                HOME: home,
                AI_GATEWAY_API_KEY: "fake-provider-choice-key",
                VERCEL_OIDC_TOKEN: undefined,
                FX_GATEWAY_BASE_URL: gateway.baseUrl,
                FX_GATEWAY_CHAT_URL: gateway.chatUrl,
                FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
                FX_SOUND: "0",
                ...extraEnv,
              },
              timeoutMs: 60_000,
            });
        };
        const sentModel = () => gateway.requests.at(-1)!.headers.get("ai-language-model-id");

        const withSettings = profile("settings", { model: settingsModel });
        expect((await withSettings(["--provider", "gateway", "first"], { FX_MODEL: envModel })).code).toBe(0);
        expect(sentModel()).toBe(envModel);
        expect((await withSettings(["--resume", "last", "second"])).code).toBe(0);
        expect(sentModel()).toBe(settingsModel);
        expect((await withSettings(["--resume", "last", "--provider", "gateway", "--model", flagModel, "third"], { FX_MODEL: envModel })).code).toBe(0);
        expect(sentModel()).toBe(flagModel);
        expect((await withSettings(["--resume", "last", "fourth"])).code).toBe(0);
        expect(sentModel()).toBe(flagModel);

        // With no settings model, the provider's default: the model a new
        // session of the same profile starts on.
        const withDefault = profile("default", {});
        expect((await withDefault(["fresh"])).code).toBe(0);
        const defaultModel = sentModel();
        expect(defaultModel).not.toBe(envModel);
        expect((await withDefault(["--provider", "gateway", "first"], { FX_MODEL: envModel })).code).toBe(0);
        expect(sentModel()).toBe(envModel);
        expect((await withDefault(["--resume", "last", "second"])).code).toBe(0);
        expect(sentModel()).toBe(defaultModel);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    120_000,
  );

  test(
    "fx ask checks --effort against a catalog that answers only a signed-in request, after it signs in",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-signed-in-catalog-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const model = "openai/signed-in-levels";
      const catalogAuth: (string | null)[] = [];
      const gateway = startFakeGateway(
        [fakeGatewayFinalText("high ran")],
        {
          // Like Codex, Grok and a Gateway team catalog: no credential, no list.
          models: (request) => {
            const auth = request.headers.get("authorization");
            catalogAuth.push(auth);
            if (!auth) return new Response("sign in", { status: 401 });
            return [{
              id: model,
              type: "language",
              owned_by: "openai",
              tags: ["reasoning", "tool-use"],
              context_window: 400_000,
              max_tokens: 64_000,
              reasoning_options: [{ type: "effort", values: ["low", "medium", "high"] }],
            }];
          },
        },
      );
      try {
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(join(home, ".fx", "settings.json"), `${JSON.stringify({ model })}\n`);
        const ask = (args: string[]) =>
          runFx(["ask", "--auto", "--no-save", ...args], {
            cwd: realpathSync(workspace),
            env: {
              HOME: home,
              AI_GATEWAY_API_KEY: "fake-signed-in-catalog-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
              FX_SOUND: "0",
            },
            timeoutMs: 60_000,
          });

        const unlisted = await ask(["--effort", "xhigh", "first"]);
        expect(unlisted.code).toBe(2);
        expect(unlisted.stderr).toContain(`Reasoning effort "xhigh" is not available for model "${model}" (available: low, medium, high)`);
        expect(gateway.requests).toHaveLength(0);

        const listed = await ask(["--effort", "high", "second"]);
        expect(listed.code).toBe(0);
        expect(gateway.requests).toHaveLength(1);
        expect(JSON.parse(gateway.requests[0]!.body).reasoning).toBe("high");
        expect(catalogAuth.some((auth) => auth !== null)).toBe(true);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  test(
    "fx ask refuses an --effort its model does not list, on a first and a resumed run, before any request",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-unlisted-effort-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const model = "openai/three-levels";
      const gateway = startFakeGateway(
        [fakeGatewayFinalText("saved"), fakeGatewayFinalText("high ran")],
        {
          models: [{
            id: model,
            type: "language",
            owned_by: "openai",
            tags: ["reasoning", "tool-use"],
            context_window: 400_000,
            max_tokens: 64_000,
            reasoning_options: [{ type: "effort", values: ["low", "medium", "high"] }],
          }],
        },
      );
      try {
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(join(home, ".fx", "settings.json"), `${JSON.stringify({ model })}\n`);
        const ask = (args: string[]) =>
          runFx(["ask", "--auto", ...args], {
            cwd: realpathSync(workspace),
            env: {
              HOME: home,
              AI_GATEWAY_API_KEY: "fake-unlisted-effort-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
              FX_SOUND: "0",
            },
            timeoutMs: 60_000,
          });
        const refusal = `fx ask: Reasoning effort "xhigh" is not available for model "${model}" (available: low, medium, high)\n`;

        const first = await ask(["--effort", "xhigh", "first"]);
        expect(first.code).toBe(2);
        expect(first.stderr).toContain(refusal);
        expect(gateway.requests).toHaveLength(0);

        const saved = await ask(["save a session"]);
        expect(saved.code).toBe(0);
        expect(gateway.requests).toHaveLength(1);

        const resumed = await ask(["--resume", "last", "--effort", "xhigh", "resumed"]);
        expect(resumed.code).toBe(2);
        expect(resumed.stderr).toContain(refusal);
        expect(gateway.requests).toHaveLength(1);

        const json = await ask(["--json", "--effort", "xhigh", "as json"]);
        expect(json.code).toBe(2);
        expect(JSON.parse(json.stdout)).toMatchObject({ exit_code: 2 });
        expect(json.stdout).toContain("UnavailableReasoningEffort");
        expect(gateway.requests).toHaveLength(1);

        // A level the model lists is sent as asked.
        const listed = await ask(["--effort", "high", "listed"]);
        expect(listed.code).toBe(0);
        expect(gateway.requests).toHaveLength(2);
        expect(JSON.parse(gateway.requests[1]!.body).reasoning).toBe("high");
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    90_000,
  );

  test.skipIf(!tmuxAvailable())(
    "fx ask in a terminal writes a refused --effort on its own line, whole, not joined to the banner",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-tty-effort-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const model = "openai/three-levels";
      const gateway = startFakeGateway([], {
        models: [{
          id: model,
          type: "language",
          owned_by: "openai",
          tags: ["reasoning", "tool-use"],
          context_window: 400_000,
          max_tokens: 64_000,
          reasoning_options: [{ type: "effort", values: ["low", "medium", "high"] }],
        }],
      });
      let session: TmuxSession | undefined;
      try {
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(join(home, ".fx", "settings.json"), `${JSON.stringify({ model, auto_upgrade: false })}\n`);
        session = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)} ask --auto --effort xhigh first`,
          cwd: realpathSync(workspace),
          width: 120,
          // The pane keeps its rows after fx ends, so they can be read.
          remainOnExit: true,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "fake-tty-effort-key",
            VERCEL_OIDC_TOKEN: "",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          },
        });
        // The notice restarts fx ask's area at the screen's top,
        // which moves the notice into the scrollback.
        await session.waitForScrollbackText("(available: low, medium, high)", 30_000);
        const lines = (await session.captureFullScrollback()).split("\n").map((line) => line.trimEnd());
        // The refusal starts its own row and fits it whole, so no banner text
        // runs into it and the screen's edge cuts nothing.
        expect(lines).toContain(`fx ask: Reasoning effort "xhigh" is not available for model "${model}" (available: low, medium, high)`);
        expect(gateway.requests).toHaveLength(0);
      } finally {
        await session?.kill();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  // GPT-6 loses the whole prompt cache when the request's own `reasoning`
  // changes, so a session keeps its first effort there and sends each later
  // change as an update message before that turn's user message (D106).
  for (const family of [
    { model: "openai/gpt-6.1-sol", updates: true },
    { model: "anthropic/claude-fable-5.2", updates: false },
  ]) {
    test(
      `fx ask --resume --effort on ${family.model} ${family.updates ? "keeps the first effort and extends the prompt" : "sends each turn's own effort"}`,
      async () => {
        const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-effort-updates-"));
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("turn done"), {
          models: [{
            id: family.model,
            type: "language",
            tags: ["reasoning", "tool-use"],
            context_window: 400_000,
            max_tokens: 64_000,
            reasoning_options: [{ type: "effort", values: ["low", "medium", "high", "xhigh"] }],
          }],
        });
        try {
          mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
          mkdirSync(workspace);
          writeFileSync(join(home, ".fx", "settings.json"), `${JSON.stringify({ model: family.model, auto_upgrade: false })}\n`);
          const env = {
            HOME: home,
            AI_GATEWAY_API_KEY: "fake-effort-updates-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            FX_AUTO_UPGRADE: "0",
          };
          const ask = async (args: string[]) => {
            const result = await runFx(["ask", "--json", "--auto", ...args], { cwd: realpathSync(workspace), env, timeoutMs: 60_000 });
            expect(result.code).toBe(0);
            return JSON.parse(result.stdout);
          };
          const first = await ask(["--effort", "low", "TURN 1 start."]);
          const sessionId: string = first.session_id;
          await ask(["--resume", sessionId, "--effort", "high", "TURN 2 more."]);
          await ask(["--resume", sessionId, "--effort", "high", "TURN 3 again."]);

          const bodies = gateway.requests.map((request) => JSON.parse(request.body) as { prompt: unknown[]; reasoning?: string });
          expect(bodies).toHaveLength(3);
          const updates = bodies.map((body) => body.prompt.filter((message) => JSON.stringify(message).includes("reasoningEffortUpdate")));
          if (!family.updates) {
            expect(bodies.map((body) => body.reasoning)).toEqual(["low", "high", "high"]);
            expect(updates.flat()).toEqual([]);
            return;
          }
          // Each request starts with the one before it, whole, and every
          // request-level field stays the same, so the provider reads it all
          // from its cache.
          for (let index = 1; index < bodies.length; index += 1) {
            const earlier = bodies[index - 1]!, later = bodies[index]!;
            expect(later.prompt.slice(0, earlier.prompt.length)).toEqual(earlier.prompt);
            expect({ ...later, prompt: null }).toEqual({ ...earlier, prompt: null });
          }
          expect(bodies.map((body) => body.reasoning)).toEqual(["low", "low", "low"]);
          const update = { role: "system", content: "", providerOptions: { openai: { reasoningEffortUpdate: "high" } } };
          expect(updates).toEqual([[], [update], [update]]);
          // The update sits right before turn 2's message; turn 3 asked for
          // the same effort, so it has none.
          const third = bodies[2]!.prompt;
          const at = third.findIndex((message) => JSON.stringify(message).includes("reasoningEffortUpdate"));
          expect(JSON.stringify(third[at + 1])).toContain("TURN 2 more.");
          expect(JSON.stringify(third[at - 1])).toContain("turn done");
        } finally {
          gateway.stop();
          rmSync(root, { recursive: true, force: true });
        }
      },
      120_000,
    );
  }

  test(
    "fx ask on GPT-6 sends a request again once without its effort update when the Gateway's fallback refuses it, and the next turn sends the update again (D106)",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-effort-update-refused-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const model = "openai/gpt-6.1-sol";
      // The 400 the AI Gateway returns when OpenAI fails and its fallback,
      // which takes no effort update messages, answers instead.
      const refusal = {
        error: {
          message: "Configuration updates are only supported by GPT-6 and later models",
          type: "AI_UnsupportedFunctionalityError",
          param: {
            error: "Configuration updates are only supported by GPT-6 and later models",
            statusCode: 400,
            name: "AI_UnsupportedFunctionalityError",
            message: "Configuration updates are only supported by GPT-6 and later models",
            functionality: "Message-level reasoningEffortUpdate",
            type: "AI_UnsupportedFunctionalityError",
          },
        },
        providerMetadata: { gateway: { routing: { originalModelId: model, resolvedProvider: "openai", fallbacksAvailable: ["bedrock"] } } },
      };
      let outage = false;
      const gateway = startDynamicFakeGateway((body) => {
        if (outage && body.includes("reasoningEffortUpdate")) return Response.json(refusal, { status: 400 });
        return fakeGatewayFinalText("turn done");
      }, {
        models: [{
          id: model,
          type: "language",
          tags: ["reasoning", "tool-use"],
          context_window: 400_000,
          max_tokens: 64_000,
          reasoning_options: [{ type: "effort", values: ["low", "medium", "high", "xhigh"] }],
        }],
      });
      try {
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(join(home, ".fx", "settings.json"), `${JSON.stringify({ model, auto_upgrade: false })}\n`);
        const env = {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-effort-update-refused-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_AUTO_UPGRADE: "0",
        };
        const ask = async (args: string[]) => {
          const result = await runFx(["ask", "--json", "--auto", ...args], { cwd: realpathSync(workspace), env, timeoutMs: 60_000 });
          return { code: result.code, json: result.code === 0 ? JSON.parse(result.stdout) : null, stderr: result.stderr };
        };
        const first = await ask(["--effort", "high", "TURN 1 start."]);
        expect(first.code).toBe(0);
        const sessionId: string = first.json.session_id;
        outage = true;
        const second = await ask(["--resume", sessionId, "--effort", "low", "TURN 2 lower."]);
        // The status the recovery module shows for the request it sends again.
        expect(second.stderr).toBe("[notice] Retrying without the effort change\n");
        expect(second.code).toBe(0);
        outage = false;
        const third = await ask(["--resume", sessionId, "--effort", "low", "TURN 3 again."]);
        expect(third.code).toBe(0);

        const bodies = gateway.requests.map((request) => JSON.parse(request.body) as { prompt: unknown[]; reasoning?: string });
        const updates = bodies.map((body) => body.prompt.filter((message) => JSON.stringify(message).includes("reasoningEffortUpdate")));
        const update = { role: "system", content: "", providerOptions: { openai: { reasoningEffortUpdate: "low" } } };
        // Turn 2's request goes out with the anchor and its update, is
        // refused, and goes again once with the turn's own effort and no
        // update. Turn 3 sends the anchor and turn 2's saved update again.
        expect(bodies.map((body) => body.reasoning)).toEqual(["high", "high", "low", "high"]);
        expect(updates).toEqual([[], [update], [], [update]]);
        const fourth = bodies[3]!.prompt;
        const at = fourth.findIndex((message) => JSON.stringify(message).includes("reasoningEffortUpdate"));
        expect(JSON.stringify(fourth[at + 1])).toContain("TURN 2 lower.");
        // The request sent again has the same messages, without the update.
        expect(bodies[2]!.prompt).toEqual(bodies[1]!.prompt.filter((message) => !JSON.stringify(message).includes("reasoningEffortUpdate")));
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    120_000,
  );

  test(
    "fx ask requests compressed model catalog and decodes gzip responses",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-gzip-catalog-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const model = "provider/compressed-catalog-model";
      let modelsAcceptEncoding: string | null = null;
      let chatBody = "";
      const catalogJson = JSON.stringify({
        object: "list",
        data: [
          {
            id: model,
            type: "language",
            tags: ["reasoning", "tool-use"],
            context_window: 500_000,
            max_tokens: 32_000,
            reasoning_options: [{ type: "effort", values: ["high"] }],
          },
        ],
      });
      const gzippedCatalog = Bun.gzipSync(Buffer.from(catalogJson));
      const sseBody =
        `data: ${JSON.stringify({ type: "text-delta", id: "a1", delta: "compressed catalog ok\n" })}\n\n` +
        `data: ${JSON.stringify({
          type: "finish",
          finishReason: { unified: "stop", raw: "stop" },
          usage: { inputTokens: { total: 4 }, outputTokens: { total: 3 } },
        })}\n\ndata: [DONE]\n\n`;

      const server = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const url = new URL(request.url);
          if (url.pathname === "/coding-agent/v1/models") {
            modelsAcceptEncoding = request.headers.get("accept-encoding");
            return new Response(gzippedCatalog, {
              headers: {
                "content-type": "application/json",
                "content-encoding": "gzip",
              },
            });
          }
          if (url.pathname === "/ai/v1/chat/completions") {
            chatBody = await request.text();
            return new Response(sseBody, {
              headers: { "content-type": "text/event-stream" },
            });
          }
          return new Response("not found", { status: 404 });
        },
      });

      try {
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(
          join(home, ".fx", "settings.json"),
          `${JSON.stringify({ model, effort: "high" })}\n`,
        );

        const baseUrl = `http://127.0.0.1:${server.port}`;
        const result = await runFx(
          ["ask", "--json", "--auto", "--no-save", "Check compressed catalog."],
          {
            cwd: realpathSync(workspace),
            env: {
              ...NO_GATEWAY_AUTH,
              HOME: realpathSync(home),
              AI_GATEWAY_API_KEY: "fake-gzip-catalog-key",
              FX_GATEWAY_BASE_URL: baseUrl,
              FX_GATEWAY_CHAT_URL: `${baseUrl}/ai/v1/chat/completions`,
              FX_AUTO_UPGRADE: "0",
            },
            timeoutMs: TIMEOUT,
          },
        );

        expect(result.code).toBe(0);
        expect(modelsAcceptEncoding ?? "").toContain("gzip");
        expect(JSON.parse(result.stdout).output.trim()).toBe("compressed catalog ok");
        expect(JSON.parse(chatBody)).toMatchObject({
          reasoning: "high",
          maxOutputTokens: 32_000,
        });
      } finally {
        server.stop(true);
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!HAS_API_KEY)(
    "live Gateway accepts catalog-backed portable reasoning",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-live-portable-reasoning-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      try {
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspace);
        writeFileSync(
          join(home, ".fx", "settings.json"),
          `${JSON.stringify({
            model: "openai/gpt-5.6-sol",
            effort: "high",
          })}\n`,
        );

        const result = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-save",
            "Reply with exactly: FX_PORTABLE_REASONING_LIVE_OK",
          ],
          {
            cwd: realpathSync(workspace),
            env: {
              HOME: home,
              FX_MODEL: undefined,
              FX_TRACE: "1",
              FX_TRACE_LOG: tracePath,
              FX_GATEWAY_BASE_URL: undefined,
              FX_GATEWAY_CHAT_URL: undefined,
              FX_TEST_GATEWAY_MODELS_URL: undefined,
              VERCEL_OIDC_TOKEN: undefined,
            },
            timeoutMs: 120_000,
          },
        );

        expect(result.code).toBe(0);
        expect(JSON.parse(result.stdout).output).toContain(
          "FX_PORTABLE_REASONING_LIVE_OK",
        );
        expect(readFileSync(tracePath, "utf8")).toContain(
          "reasoning=selected",
        );
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    120_000,
  );

  test.each([
    {
      name: "reports exact provider totals",
      reportedUsage: { inputTokens: { total: 17 }, outputTokens: { total: 23 } },
      expectedUsage: { input_tokens: 17, output_tokens: 23 },
      toolLoop: false,
      json: true,
    },
    {
      name: "reports null when provider totals are missing",
      reportedUsage: undefined,
      expectedUsage: { input_tokens: null, output_tokens: null },
      toolLoop: false,
      json: true,
    },
    {
      name: "sums main-agent completions across a read_file tool loop",
      reportedUsage: { inputTokens: { total: 17 }, outputTokens: { total: 23 } },
      expectedUsage: { input_tokens: 20, output_tokens: 28 },
      toolLoop: true,
      json: true,
    },
    {
      name: "leaves plain output unchanged",
      reportedUsage: { inputTokens: { total: 17 }, outputTokens: { total: 23 } },
      expectedUsage: undefined,
      toolLoop: false,
      json: false,
    },
  ])(
    "fx ask usage $name",
    async ({ reportedUsage, expectedUsage, toolLoop, json }) => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-usage-"));
      const answer = "Usage fixture complete.\n";
      const gateway = startFakeGateway([
        fakeGatewaySse([
          toolLoop
            ? {
                type: "tool-call",
                toolCallId: "read_usage_fixture",
                toolName: "read_file",
                input: JSON.stringify({ path: "fixture.txt" }),
              }
            : { type: "text-delta", id: "answer_1", delta: answer },
          {
            type: "finish",
            finishReason: toolLoop
              ? { unified: "tool-calls", raw: "tool-calls" }
              : { unified: "stop", raw: "stop" },
            usage: reportedUsage,
          },
        ]),
        ...(toolLoop ? [fakeGatewayFinalText(answer)] : []),
      ]);
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        writeFileSync(join(workspace, "fixture.txt"), "usage fixture contents\n");

        const result = await runFx(
          [
            "ask",
            ...(json ? ["--json"] : []),
            "--auto",
            "--no-save",
            toolLoop ? "Read fixture.txt and reply." : "Reply with the fixture answer.",
          ],
          {
            cwd: realpathSync(workspace),
            env: {
              HOME: realpathSync(home),
              AI_GATEWAY_API_KEY: "fake-ask-usage-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_DISABLE_KEYCHAIN: "1",
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
              FX_MODEL: FAKE_GATEWAY_MODEL,
              FX_AUTO_UPGRADE: "0",
            },
            timeoutMs: 60_000,
          },
        );

        expect(result.code).toBe(0);
        if (json) {
          const output = JSON.parse(result.stdout);
          expect(output.output).toBe(answer);
          expect(output.final_output).toBe(answer.trimEnd());
          expect(output.exit_code).toBe(0);
          expect(output.session_id).toBe("");
          expect(output.usage).toEqual(expectedUsage);
          expect(withoutCallDetails(output.tool_calls)).toEqual(
            toolLoop ? [{ name: "read_file", status: "success" }] : [],
          );
        } else {
          expect(result.stdout).toBe(answer);
        }
        if (toolLoop) {
          expect(result.stderr).toContain("Reading fixture.txt");
          expect(gateway.requests[1]!.body).toContain("usage fixture contents");
        } else {
          expect(result.stderr).toBe("");
        }
        expect(gateway.requests).toHaveLength(toolLoop ? 2 : 1);
        expect(gateway.classifierRequests).toHaveLength(0);
        expect(existsSync(join(home, ".fx"))).toBe(false);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  test(
    "saved ask resumes the exact session while no-save creates no durable state",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-persistence-"));
      const gateway = startFakeGateway([
        fakeGatewayFinalText("orange triangle"),
        fakeGatewayFinalText("blue circle"),
        fakeGatewayFinalText("green square"),
      ]);
      try {
        const savedHome = join(root, "saved-home");
        const noSaveHome = join(root, "no-save-home");
        const workspace = join(root, "workspace");
        mkdirSync(savedHome);
        mkdirSync(noSaveHome);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);

        const first = await runFx(
          ["ask", "--json", "--auto", "Reply with exactly: orange triangle"],
          {
            cwd: workspaceRoot,
            env: {
              HOME: realpathSync(savedHome),
              AI_GATEWAY_API_KEY: "fake-ask-persistence-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_MODEL: FAKE_GATEWAY_MODEL,
              FX_AUTO_UPGRADE: "0",
            },
            timeoutMs: 60_000,
          },
        );
        expect(first.code).toBe(0);
        expect(first.stderr).toBe("");
        const firstJson = JSON.parse(first.stdout.trim());
        expect(firstJson.usage).toEqual({ input_tokens: 3, output_tokens: 5 });
        expect(typeof firstJson.session_id).toBe("string");
        expect(firstJson.session_id.length).toBeGreaterThan(0);
        expect(gateway.requests[0]?.headers.get("x-session-id")).toBe(
          firstJson.session_id,
        );
        expect(gateway.requests[0]?.headers.get("x-session-affinity")).toBe(
          firstJson.session_id,
        );
        expect(gateway.requests[0]?.headers.get("x-ai-trace-id")).toBe(
          firstJson.session_id,
        );
        expect(gateway.requests[0]?.headers.get("x-ai-trace-kind")).toBe("main");
        expect(gateway.requests[0]?.headers.get("x-ai-parent-trace-id")).toBeNull();
        expect(
          gateway.requests[0]?.headers.get("x-vercel-gateway-extended-time"),
        ).toBe("true");
        expect(existsSync(sessionDir(savedHome, firstJson.session_id))).toBe(true);

        const resumed = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--resume",
            "last",
            "Reply with exactly: blue circle",
          ],
          {
            cwd: workspaceRoot,
            env: {
              HOME: realpathSync(savedHome),
              AI_GATEWAY_API_KEY: "fake-ask-persistence-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_MODEL: FAKE_GATEWAY_MODEL,
              FX_AUTO_UPGRADE: "0",
            },
            timeoutMs: 60_000,
          },
        );
        expect(resumed.code).toBe(0);
        expect(resumed.stderr).toBe("");
        const resumedJson = JSON.parse(resumed.stdout.trim());
        expect(resumedJson.session_id).toBe(firstJson.session_id);
        expect(resumedJson.usage).toEqual({ input_tokens: 3, output_tokens: 5 });
        expect(gateway.requests[1]?.headers.get("x-session-id")).toBe(
          firstJson.session_id,
        );
        expect(gateway.requests[1]?.headers.get("x-session-affinity")).toBe(
          firstJson.session_id,
        );
        const detail = await runFx(
          ["session", "--id", firstJson.session_id, "--json"],
          {
            cwd: workspaceRoot,
            env: { HOME: realpathSync(savedHome) },
            timeoutMs: 60_000,
          },
        );
        expect(detail.code).toBe(0);
        expect(JSON.parse(detail.stdout).history_len).toBe(2);

        const noSave = await runFx(
          ["ask", "--json", "--auto", "--no-save", "Reply with exactly: green square"],
          {
            cwd: workspaceRoot,
            env: {
              HOME: realpathSync(noSaveHome),
              AI_GATEWAY_API_KEY: "fake-ask-persistence-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_MODEL: FAKE_GATEWAY_MODEL,
              FX_AUTO_UPGRADE: "0",
            },
            timeoutMs: 60_000,
          },
        );
        expect(noSave.code).toBe(0);
        expect(noSave.stderr).toBe("");
        const noSaveJson = JSON.parse(noSave.stdout.trim());
        expect(noSaveJson.session_id).toBe("");
        expect(noSaveJson.usage).toEqual({ input_tokens: 3, output_tokens: 5 });
        expect(gateway.requests[2]?.headers.get("x-session-id")).toBeNull();
        expect(gateway.requests[2]?.headers.get("x-session-affinity")).toBeNull();
        expect(gateway.requests[2]?.headers.get("x-ai-trace-id")).toBeNull();
        expect(existsSync(join(noSaveHome, ".fx"))).toBe(false);
        expect(gateway.requests).toHaveLength(3);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    180_000,
  );

  test(
    "saved ask converts a legacy session once and continues after restart",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-legacy-convert-"));
      const gateway = startFakeGateway([
        fakeGatewayFinalText("LEGACY_CONVERTED_OK"),
        fakeGatewayFinalText("LEGACY_RESTART_OK"),
      ]);
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        const sessionId = "legacy-ask-convert";
        writeLegacySession(home, workspaceRoot, sessionId);
        const legacyDir = join(home, ".fx", "sessions", sessionId);
        const legacyPath = join(legacyDir, "session.json");
        const legacy = JSON.parse(readFileSync(legacyPath, "utf8"));
        const legacyOutput = "LEGACY_AVAILABLE_RESULT_BYTES";
        const legacySummary = "LEGACY_ONLY_EARLIER_CONTEXT: deploy to eu-west-1.";
        legacy.history_len = 2;
        legacy.history = [{
          kind: "compacted_summary",
          summary: legacySummary,
          removed_turn_count: 12,
          compaction_count: 1,
        }, {
          kind: "assistant",
          user: { text: "LEGACY_ORIGINAL_REQUEST", images: [] },
          assistant: "LEGACY_ORIGINAL_ANSWER",
          execution: {
            schema_version: 2,
            tool_steps: [{
              assistant: null,
              tool_calls: [{ id: "legacy-read", name: "read_file", arguments_json: '{"path":"past.txt"}', provider_result: null }],
              tool_results: [{
                tool_call_id: "legacy-read", tool_name: "read_file", status: "success",
                output: legacyOutput, output_handle: null, preview: null,
                output_bytes: legacyOutput.length, stored_output_bytes: legacyOutput.length,
                truncated: false, provider_native: false, created_at_ms: 2, permission_feedback: [],
              }],
            }],
            files: [
              { path: "", new_path: null, tool_call_id: "legacy-read", tool_name: "read_file", action: "unknown", status: "success", model_view_covers_full_file: false, stale: false },
              { path: "past.txt", new_path: null, tool_call_id: "legacy-read", tool_name: "read_file", action: "unknown", status: "success", model_view_covers_full_file: false, stale: false },
            ], steering: [],
          },
        }];
        writeFileSync(legacyPath, JSON.stringify(legacy) + "\n", { mode: 0o600 });
        const env = {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-legacy-convert-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
        };

        const first = await runFx(
          ["ask", "--json", "--auto", "--resume", sessionId, "Convert and continue."],
          { cwd: workspaceRoot, env, timeoutMs: 60_000 },
        );
        expect(first.code, first.stderr + first.stdout).toBe(0);
        expect(withoutConversionNotice(first.stderr)).toBe("");
        expect(JSON.parse(first.stdout)).toMatchObject({
          session_id: sessionId,
          final_output: "LEGACY_CONVERTED_OK",
        });

        // Converted once: the new store holds it, and v1's folder is gone.
        expect(existsSync(sessionDir(home, sessionId))).toBe(true);
        expect(existsSync(legacyDir)).toBe(false);

        const second = await runFx(
          ["ask", "--json", "--auto", "--resume", sessionId, "Continue after restart."],
          { cwd: workspaceRoot, env, timeoutMs: 60_000 },
        );
        expect(second.code).toBe(0);
        expect(second.stderr).toBe("");
        expect(JSON.parse(second.stdout)).toMatchObject({
          session_id: sessionId,
          final_output: "LEGACY_RESTART_OK",
        });
        const history = (await savedSession(home, sessionId)).history;
        expect(history.map((turn: { kind: string }) => turn.kind)).toEqual([
          "compacted_summary",
          "assistant",
          "assistant",
          "assistant",
        ]);
        expect(gateway.requests).toHaveLength(2);
        for (const request of gateway.requests) {
          expect(request.body).toContain(legacySummary);
          expect(request.body).toContain("LEGACY_ORIGINAL_REQUEST");
          expect(request.body).toContain("LEGACY_ORIGINAL_ANSWER");
          expect(request.body).toContain(legacyOutput);
        }
        // The old inline result keeps its bytes, but not the claim that it is
        // complete.
        const preserved = history[1].execution.tool_steps[0].tool_results[0];
        expect(preserved.tool_call_id).toBe("legacy-read");
        expect(preserved.truncated).toBe(true);
        expect(preserved.stored_output_bytes).toBe(legacyOutput.length);
        const blobs = join(sessionDir(home, sessionId), "blobs");
        expect(readdirSync(blobs).some((hash) => readFileSync(join(blobs, hash), "utf8") === legacyOutput)).toBe(true);
        expect(history[1].execution.files.map((file: { path: string }) => file.path)).toEqual(["past.txt"]);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    120_000,
  );

  test(
    "saved asks remain discoverable and resumable without session caches",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-session-cache-free-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const unrelatedReply = `unrelated saved turn ${nonRepeatingText(64 * 1024)}`;
      const gateway = startFakeGateway([
        fakeGatewayFinalText(unrelatedReply),
        fakeGatewayFinalText("first saved turn"),
        fakeGatewayFinalText("second saved turn"),
        fakeGatewayFinalText("exact resumed turn"),
        fakeGatewayFinalText("latest resumed turn"),
        fakeGatewayFinalText("continued target turn"),
        fakeGatewayFinalText("continued second turn"),
      ]);
      try {
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        const env = {
          HOME: realpathSync(home),
          AI_GATEWAY_API_KEY: "fake-session-cache-free-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
        };

        const unrelated = await runFx(
          ["ask", "--json", "--auto", "Save an unrelated long turn."],
          { cwd: workspaceRoot, env, timeoutMs: 60_000 },
        );
        expect(unrelated.code).toBe(0);
        expect(unrelated.stderr).toBe("");
        const unrelatedJson = JSON.parse(unrelated.stdout);
        const unrelatedSessionId = unrelatedJson.session_id as string;
        expect(unrelatedJson.output).toBe(unrelatedReply);

        const first = await runFx(
          ["ask", "--json", "--auto", "Reply with the first saved turn."],
          { cwd: workspaceRoot, env, timeoutMs: 60_000 },
        );
        expect(first.code).toBe(0);
        expect(first.stderr).toBe("");
        const sessionId = JSON.parse(first.stdout).session_id as string;
        const sessionsDir = join(home, ".fx", "sessions");
        expect(existsSync(join(sessionsDir, "index.json"))).toBe(false);
        expect(existsSync(join(sessionsDir, "latest"))).toBe(false);
        expect(existsSync(join(sessionsDir, "latest.lock"))).toBe(false);

        const createdNext = await runFx(
          ["ask", "--json", "--auto", "Create another saved turn."],
          { cwd: workspaceRoot, env, timeoutMs: 60_000 },
        );
        expect(createdNext.code).toBe(0);
        expect(createdNext.stderr).toBe("");
        const createdNextJson = JSON.parse(createdNext.stdout);
        const createdNextId = createdNextJson.session_id as string;
        expect(createdNextJson.output.trim()).toBe("second saved turn");

        const exact = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--resume",
            sessionId,
            "Reply with the exact resumed turn.",
          ],
          { cwd: workspaceRoot, env, timeoutMs: 60_000 },
        );
        expect(exact.code).toBe(0);
        expect(exact.stderr).toBe("");
        expect(JSON.parse(exact.stdout).output.trim()).toBe("exact resumed turn");

        const listed = await runFx(["sessions", "--json"], {
          cwd: workspaceRoot,
          env: { HOME: home, ...NO_GATEWAY_AUTH },
          timeoutMs: 60_000,
        });
        expect(listed.code).toBe(0);
        expect(listed.stderr).toBe("");
        const listedSessions = JSON.parse(listed.stdout).sessions;
        expect(listedSessions[0]).toMatchObject({
          id: sessionId,
          history_len: 2,
        });
        expect(listedSessions[1]).toMatchObject({
          id: createdNextId,
          history_len: 1,
        });
        expect(listedSessions[2]).toMatchObject({
          id: unrelatedSessionId,
          history_len: 1,
        });
        expect(existsSync(join(sessionsDir, "latest"))).toBe(false);

        const latest = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--resume",
            "last",
            "Reply with the latest resumed turn.",
          ],
          { cwd: workspaceRoot, env, timeoutMs: 60_000 },
        );
        expect(latest.code).toBe(0);
        expect(latest.stderr).toBe("");
        expect(JSON.parse(latest.stdout).session_id).toBe(sessionId);
        expect(JSON.parse(latest.stdout).output.trim()).toBe("latest resumed turn");

        const repaired = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--resume",
            sessionId,
            "Reply with the continued target turn.",
          ],
          { cwd: workspaceRoot, env, timeoutMs: 60_000 },
        );
        expect(repaired.code).toBe(0);
        expect(repaired.stderr).toBe("");
        expect(JSON.parse(repaired.stdout).output.trim()).toBe("continued target turn");
        const createdNextDetail = await runFx(
          ["session", "--id", createdNextId, "--json"],
          { cwd: workspaceRoot, env: { HOME: home }, timeoutMs: 60_000 },
        );
        expect(createdNextDetail.code).toBe(0);
        expect(createdNextDetail.stderr).toBe("");
        expect(JSON.parse(createdNextDetail.stdout).history_len).toBe(1);
        const continuedNext = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--resume",
            createdNextId,
            "Continue the second saved session.",
          ],
          { cwd: workspaceRoot, env, timeoutMs: 60_000 },
        );
        expect(continuedNext.code).toBe(0);
        expect(continuedNext.stderr).toBe("");
        expect(JSON.parse(continuedNext.stdout).output.trim()).toBe("continued second turn");
        const targetDetail = await runFx(
          ["session", "--id", sessionId, "--json"],
          { cwd: workspaceRoot, env: { HOME: home }, timeoutMs: 60_000 },
        );
        expect(targetDetail.code).toBe(0);
        expect(targetDetail.stderr).toBe("");
        expect(JSON.parse(targetDetail.stdout).history_len).toBe(4);
        const unrelatedDetail = await runFx(
          ["session", "--id", unrelatedSessionId, "--json"],
          { cwd: workspaceRoot, env: { HOME: home }, timeoutMs: 60_000 },
        );
        expect(unrelatedDetail.code).toBe(0);
        expect(unrelatedDetail.stderr).toBe("");
        expect(JSON.parse(unrelatedDetail.stdout).history_len).toBe(1);
        expect(gateway.requests).toHaveLength(7);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    300_000,
  );

  test.skipIf(!HAS_API_KEY)(
    "fx ask --json --no-save --auto returns valid JSON with output",
    async () => {
      const home = createIsolatedTestHome();
      try {
        const r = await runFx(
          ["ask", "--json", "--no-save", "--auto", "Say exactly: hello world"],
          { env: { HOME: home }, timeoutMs: 60_000 },
        );
        expect(r.code).toBe(0);
        const json = JSON.parse(r.stdout.trim());
        expect(typeof json.output).toBe("string");
        expect(json.output.length).toBeGreaterThan(0);
        expect(typeof json.final_output).toBe("string");
        expect(json.final_output.length).toBeGreaterThan(0);
        expect(typeof json.model).toBe("string");
        expect(Array.isArray(json.tool_calls)).toBe(true);
        expect(typeof json.steps).toBe("number");
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    60_000,
  );
});

describe("cli: error handling", () => {
  test(
    "fx ask rejects unknown options before a model turn and -- preserves literal prompt text",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-options-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const gateway = startFakeGateway([
        fakeGatewayFinalText("literal option prompt complete"),
      ]);
      try {
        mkdirSync(home);
        mkdirSync(workspace);
        const env = {
          HOME: realpathSync(home),
          AI_GATEWAY_API_KEY: "ask-options-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
        };

        const rejected = await runFx(["ask", "--definitely-unknown"], {
          cwd: realpathSync(workspace),
          env,
          timeoutMs: TIMEOUT,
        });
        expect(rejected.code).toBe(2);
        expect(rejected.stderr).toContain("usage: fx ask");
        expect(gateway.requests).toHaveLength(0);

        const literal = await runFx(
          [
            "ask",
            "--json",
            "--auto",
            "--no-save",
            "--",
            "--definitely-prompt-text",
          ],
          {
            cwd: realpathSync(workspace),
            env,
            timeoutMs: TIMEOUT,
          },
        );
        expect(literal.code).toBe(0);
        const literalJson = JSON.parse(literal.stdout);
        expect(literalJson.output.trim()).toBe(
          "literal option prompt complete",
        );
        expect(literalJson.final_output).toBe("literal option prompt complete");
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.requests[0]!.body).toContain("--definitely-prompt-text");
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask with no prompt exits 2",
    async () => {
      const home = createIsolatedTestHome();
      try {
        const r = await runFx(["ask"], { env: { ...NO_GATEWAY_AUTH, HOME: home } });
        expect(r.code).toBe(2);
        expect(r.stderr).toContain("missing prompt");
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx with a mistyped command exits 2",
    async () => {
      // A word that isn't close to a command is a first prompt instead.
      const r = await runFx(["statsu"]);
      expect(r.code).toBe(2);
      expect(r.stderr).toBe("fx: unknown command statsu (did you mean status?)\n");
    },
    TIMEOUT,
  );

  test(
    "fx ask explains no-save resume conflicts before a model turn",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-e2e-ask-resume-no-save-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const gateway = startFakeGateway([]);
      try {
        mkdirSync(home);
        mkdirSync(workspace);
        const env = {
          HOME: realpathSync(home),
          AI_GATEWAY_API_KEY: "ask-conflict-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
        };

        for (const args of [
          ["ask", "--no-save", "--resume", "last", "hello"],
          ["ask", "--resume", "session.v3", "--no-save", "hello"],
        ]) {
          const rejected = await runFx(args, {
            cwd: realpathSync(workspace),
            env,
            timeoutMs: TIMEOUT,
          });
          expect(rejected.code).toBe(2);
          expect(rejected.stdout).toBe("");
          expect(rejected.stderr).toContain(
            "fx ask: --no-save cannot be used with --resume",
          );
          expect(rejected.stderr).toContain(
            "usage: fx ask [--permission-mode <mode>|--ask|--auto|--full-access] [--provider <name>] [--model <id>] [--effort <level>] [--fast|--no-fast] [--ultrafast|--no-ultrafast] [--provider-order <a,b,...>] [--provider-strict|--no-provider-strict] [--image PATH] [--system TEXT] [--json] [--stream-events] [--quiet] [--prompt-permissions] [--timeout <seconds>] [--config <key=value>] [--no-save]",
          );
        }
        expect(gateway.requests).toHaveLength(0);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("cli: workspace access", () => {
  test(
    "workspace launch modifiers preserve ask help and report friendly option errors",
    async () => {
      const home = createIsolatedTestHome();
      try {
        const enabled = {
          ...NO_GATEWAY_AUTH,
          HOME: home,
        };

        const help = await runFx(
          ["--add-dir", "/tmp/shared", "ask", "--help"],
          { env: enabled },
        );
        expect(help.code).toBe(0);
        expect(help.stdout.startsWith("fx ask\n\n")).toBe(true);
        expect(help.stderr).toBe("");

        const missing = await runFx(["--add-dir"], { env: enabled });
        expect(missing.code).toBe(2);
        expect(missing.stderr).toContain("fx: --add-dir needs a value\n");
        expect(missing.stderr).not.toContain("InvalidFlag");

        // A repeated flag is not an error: the launch gets past parsing and
        // stops only because this run has no terminal.
        const duplicate = await runFx(
          ["--no-additional-dirs", "--no-additional-dirs"],
          { env: enabled },
        );
        expect(duplicate.code).toBe(1);
        expect(duplicate.stderr).toBe("fx requires an interactive terminal (TTY).\n");

        const badMode = await runFx(["--permission-mode", "never"], { env: enabled });
        expect(badMode.code).toBe(2);
        expect(badMode.stderr).toContain("fx: --permission-mode accepts ask, auto, or full-access\n");

        const beforeCommand = await runFx(["--auto", "status"], { env: enabled });
        expect(beforeCommand.code).toBe(2);
        expect(beforeCommand.stderr).toBe("fx: agent-run flags such as --permission-mode apply to a session and to fx ask, fx pr, fx issue, and fx acp\n");
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "workspace commands persist per-primary roots and track availability",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-workspace-access-cli-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const shared = join(root, "shared");
        const unknown = join(root, "unknown");
        const missing = join(root, "missing");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        chmodSync(join(home, ".fx"), 0o700);
        mkdirSync(workspace);
        mkdirSync(shared);
        mkdirSync(unknown);
        const workspaceRoot = realpathSync(workspace);
        const sharedRoot = realpathSync(shared);
        const unknownRoot = realpathSync(unknown);
        const baseEnv = {
          ...NO_GATEWAY_AUTH,
          HOME: realpathSync(home),
        };

        const added = await runFx(
          ["workspace", "add", sharedRoot, "--json"],
          { cwd: workspaceRoot, env: baseEnv },
        );
        expect(added.code).toBe(0);
        const addedJson = JSON.parse(added.stdout.trim());
        expect(addedJson).toMatchObject({
          kind: "workspace",
          action: "add",
          changed: true,
          limit: 16,
          path: sharedRoot,
        });
        expect(addedJson.additional_directories).toEqual([
          {
            path: sharedRoot,
            saved: true,
            command_line: false,
            available: true,
            active: true,
          },
        ]);

        const stored = JSON.parse(
          readFileSync(join(home, ".fx", "settings.json"), "utf8"),
        );
        expect(stored.workspaces[workspaceRoot].additional_directories).toEqual([
          sharedRoot,
        ]);

        for (const path of [unknownRoot, missing]) {
          const unknownRemoval = await runFx(
            ["workspace", "remove", path, "--json"],
            { cwd: workspaceRoot, env: baseEnv },
          );
          expect(unknownRemoval.code).toBe(1);
          expect(JSON.parse(unknownRemoval.stdout.trim())).toEqual({
            kind: "workspace",
            error: "directory is not configured as an additional workspace",
            code: "UnknownAdditionalDirectory",
          });
        }

        const removed = await runFx(
          ["workspace", "remove", sharedRoot, "--json"],
          { cwd: workspaceRoot, env: baseEnv },
        );
        expect(removed.code).toBe(0);
        expect(JSON.parse(removed.stdout.trim())).toMatchObject({
          action: "remove",
          changed: true,
          launch_flag_can_restore: false,
          additional_directories: [],
        });

        const readded = await runFx(
          ["workspace", "add", sharedRoot, "--json"],
          { cwd: workspaceRoot, env: baseEnv },
        );
        expect(readded.code).toBe(0);

        const active = await runFx(["workspace", "--json"], {
          cwd: workspaceRoot,
          env: {
            ...baseEnv,
          },
        });
        expect(active.code).toBe(0);
        expect(JSON.parse(active.stdout.trim())).toMatchObject({
          action: "list",
          changed: false,
          additional_directories: [{ path: sharedRoot, active: true }],
        });

        rmSync(sharedRoot, { recursive: true, force: true });
        const unavailable = await runFx(["workspace", "list", "--json"], {
          cwd: workspaceRoot,
          env: {
            ...baseEnv,
          },
        });
        expect(unavailable.code).toBe(0);
        expect(JSON.parse(unavailable.stdout.trim()).additional_directories).toEqual([
          {
            path: sharedRoot,
            saved: true,
            command_line: false,
            available: false,
            active: false,
          },
        ]);

        const unavailableRemoved = await runFx(
          ["workspace", "remove", `${sharedRoot}${sep}`, "--json"],
          { cwd: workspaceRoot, env: baseEnv },
        );
        expect(unavailableRemoved.code).toBe(0);
        expect(JSON.parse(unavailableRemoved.stdout.trim())).toMatchObject({
          action: "remove",
          changed: true,
          additional_directories: [],
        });
        const removedSettings = JSON.parse(
          readFileSync(join(home, ".fx", "settings.json"), "utf8"),
        );
        expect(
          removedSettings.workspaces?.[workspaceRoot]?.additional_directories,
        ).toBeUndefined();

        mkdirSync(sharedRoot);
        const restored = await runFx(
          ["workspace", "add", sharedRoot, "--json"],
          { cwd: workspaceRoot, env: baseEnv },
        );
        expect(restored.code).toBe(0);

        const cleared = await runFx(["workspace", "clear", "--json"], {
          cwd: workspaceRoot,
          env: baseEnv,
        });
        expect(cleared.code).toBe(0);
        expect(JSON.parse(cleared.stdout.trim())).toMatchObject({
          action: "clear",
          changed: true,
          additional_directories: [],
        });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  test(
    "workspace commands mutate persisted aliases by workspace identity",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-workspace-alias-cli-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const shared = join(root, "shared");
        const sharedLink = join(root, "shared-link");
        const missing = join(root, "missing");
        const realParent = join(root, "real-parent");
        const parentLink = join(root, "parent-link");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        chmodSync(join(home, ".fx"), 0o700);
        mkdirSync(workspace);
        mkdirSync(shared);
        mkdirSync(realParent);
        symlinkSync(shared, sharedLink, "dir");
        symlinkSync(realParent, parentLink, "dir");
        const workspaceRoot = realpathSync(workspace);
        const sharedRoot = realpathSync(shared);
        const settingsPath = join(home, ".fx", "settings.json");
        const baseEnv = {
          ...NO_GATEWAY_AUTH,
          HOME: realpathSync(home),
        };

        writeFileSync(
          settingsPath,
          JSON.stringify({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: [
                  `${sharedRoot}${sep}.`,
                  sharedLink,
                ],
              },
            },
          }) + "\n",
          { mode: 0o600 },
        );

        const unchanged = await runFx(
          ["workspace", "add", sharedRoot, "--json"],
          { cwd: workspaceRoot, env: baseEnv },
        );
        expect(unchanged.code).toBe(0);
        expect(JSON.parse(unchanged.stdout.trim())).toMatchObject({
          action: "add",
          changed: true,
          saved_changed: true,
          runtime_changed: false,
        });

        const removedAvailable = await runFx(
          ["workspace", "remove", sharedRoot, "--json"],
          { cwd: workspaceRoot, env: baseEnv },
        );
        expect(removedAvailable.code).toBe(0);
        expect(JSON.parse(removedAvailable.stdout.trim())).toMatchObject({
          action: "remove",
          changed: true,
          additional_directories: [],
        });
        let stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(
          stored.workspaces?.[workspaceRoot]?.additional_directories,
        ).toBeUndefined();

        writeFileSync(
          settingsPath,
          JSON.stringify({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: [
                  `${missing}${sep}.`,
                  join(missing, "child", ".."),
                ],
              },
            },
          }) + "\n",
          { mode: 0o600 },
        );
        const removedUnavailable = await runFx(
          ["workspace", "remove", missing, "--json"],
          { cwd: workspaceRoot, env: baseEnv },
        );
        expect(removedUnavailable.code).toBe(0);
        expect(JSON.parse(removedUnavailable.stdout.trim())).toMatchObject({
          action: "remove",
          changed: true,
          additional_directories: [],
        });
        stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(
          stored.workspaces?.[workspaceRoot]?.additional_directories,
        ).toBeUndefined();

        const realMissing = join(realParent, "missing");
        const linkedMissing = join(parentLink, "missing");
        writeFileSync(
          settingsPath,
          JSON.stringify({
            workspaces: {
              [workspaceRoot]: {
                additional_directories: [realMissing, linkedMissing],
              },
            },
          }) + "\n",
          { mode: 0o600 },
        );
        const removedLinkedPrefix = await runFx(
          ["workspace", "remove", linkedMissing, "--json"],
          { cwd: workspaceRoot, env: baseEnv },
        );
        expect(removedLinkedPrefix.code).toBe(0);
        expect(JSON.parse(removedLinkedPrefix.stdout.trim())).toMatchObject({
          action: "remove",
          changed: true,
          additional_directories: [],
        });
        stored = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(
          stored.workspaces?.[workspaceRoot]?.additional_directories,
        ).toBeUndefined();
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    30_000,
  );
});

describe("cli: MCP profile", () => {
  test("status and list start no MCP server, and doctor and show connect it", async () => {
    // Keep the root under /tmp so the MCP owner socket stays within macOS's 103-byte Unix address limit.
    const root = realpathSync(mkdtempSync(join("/tmp", "fx-cli-mcp-inspect-")));
    let bodyFailed = false;
    try {
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const pidPath = join(root, "mcp.pid");
      mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
      mkdirSync(workspace);
      writeFileSync(join(home, ".fx", "settings.json"), "{}\n", { mode: 0o600 });
      writeFileSync(
        join(home, ".fx", "mcp.json"),
        JSON.stringify({
          mcp: {
            fixture: {
              type: "local",
              command: [process.execPath, MODERN_MCP_FIXTURE],
              environment: { FX_MCP_PID_PATH: pidPath },
            },
          },
        }),
        { mode: 0o600 },
      );
      const env = { HOME: home, ...NO_GATEWAY_AUTH, FX_DISABLE_KEYCHAIN: "1" };
      const status = await runFx(["status", "--json"], { cwd: workspace, env });
      expect(status.code).toBe(0);
      expect(JSON.parse(status.stdout.trim()).mcp).toMatchObject({
        connection_check: "not_checked",
        servers: [{
          name: "fixture",
          source: "profile",
          connection: "not_checked",
          authentication: "not_checked",
        }],
      });
      expect(existsSync(pidPath)).toBe(false);

      const listed = await runFx(["mcp", "list"], { cwd: workspace, env });
      expect(listed.code).toBe(0);
      expect(listed.stdout).toMatch(/fixture +~\/\.fx\/mcp\.json +stdio +idle · starts on demand$/m);
      expect(existsSync(pidPath)).toBe(false);

      // Doctor checks each server in its own `fx mcp show` child. No
      // credential here, so the auth check fails.
      const doctor = await runFx(["doctor", "auth", "mcp", "--json"], { cwd: workspace, env, timeoutMs: TIMEOUT });
      expect(doctor.code).toBe(1);
      const doctorJson = JSON.parse(doctor.stdout.trim());
      expect(doctorJson.mcp.connection_check).toBe("checked");
      expect(doctorJson.checks).toContainEqual({ name: "mcp", area: "mcp", status: "ok", detail: "fixture ready · 1 tool" });
      expect(existsSync(pidPath)).toBe(true);

      const shown = await runFx(
        ["mcp", "show", "fixture"],
        { cwd: workspace, env, timeoutMs: TIMEOUT },
      );
      expect(shown.code).toBe(0);
      expect(shown.stderr).toBe("");
      expect(shown.stdout).toContain("  status     ready · 1 tool\n");
      expect(existsSync(pidPath)).toBe(true);
    } catch (err) {
      bodyFailed = true;
      throw err;
    } finally {
      runTeardownSync([["rmSync(root)", () => rmSync(root, { recursive: true, force: true })]], bodyFailed);
    }
  }, 30_000);

  test("add refuses a profile with both mcp and mcpServers and leaves it as it was", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-mcp-keys-")));
    const home = join(root, "home");
    const profilePath = join(home, ".fx", "mcp.json");
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    const both = JSON.stringify({
      mcp: { alpha: { command: "alpha-server" } },
      mcpServers: { beta: { command: "beta-server" } },
    });
    writeFileSync(profilePath, both, { mode: 0o600 });
    try {
      const refused = await runFx(
        ["mcp", "add", "gamma", "--", "gamma-server"],
        { env: { HOME: home, ...NO_GATEWAY_AUTH } },
      );
      expect(refused.code).toBe(1);
      expect(refused.stderr).toBe(
          "Couldn't add gamma to ~/.fx/mcp.json: the file has both \"mcp\" and \"mcpServers\"; merge them into one.\n",
      );
      expect(readFileSync(profilePath, "utf8")).toBe(both);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test.skipIf(platform() === "win32")("status, list, and add finish when ~/.fx/mcp.json is a fifo", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-mcp-fifo-")));
    const home = join(root, "home");
    const profilePath = join(home, ".fx", "mcp.json");
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    const env = { HOME: home, ...NO_GATEWAY_AUTH };
    try {
      // Opening a fifo for reading waits for a writer, and nothing writes here.
      expect(spawnSync("mkfifo", [profilePath]).status).toBe(0);
      const status = await runFx(["status", "--json"], { cwd: root, env });
      expect(status.code).toBe(0);
      expect(JSON.parse(status.stdout.trim()).mcp.inspection_error).toBe("DurablePathUnsafe");

      const list = await runFx(["mcp", "list"], { cwd: root, env });
      expect(list.code).toBe(1);
      expect(list.stderr).toBe("fx mcp: ~/.fx/mcp.json isn't a plain file; replace it with one\n");

      const add = await runFx(["mcp", "add", "probe", "--", "/bin/echo", "hi"], { cwd: root, env });
      expect(add.code).toBe(1);
      expect(add.stderr).toBe(
        "Couldn't add probe to ~/.fx/mcp.json: it isn't a plain file; replace it with one.\n",
      );
      expect(lstatSync(profilePath).isFIFO()).toBe(true);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test.skipIf(platform() === "win32")("list, add, and ask say what's wrong with an ~/.fx/mcp.json fx can't read", async () => {
    const linkLoop = "~/.fx/mcp.json is a link that loops or passes through too many links; replace it with a plain file";
    const tooLarge = "~/.fx/mcp.json is over 1 MB, the most fx reads; make it smaller";
    const cases = [
      {
        label: "link loop",
        make: (path: string) => symlinkSync("mcp.json", path),
        list: `fx mcp: ${linkLoop}\n`,
        add: "Couldn't add probe to ~/.fx/mcp.json: it is a link that loops or passes through too many links; replace it with a plain file.\n",
        ask: `fx ask: ${linkLoop}\n`,
      },
      {
        label: "over 1 MB",
        make: (path: string) =>
          writeFileSync(path, JSON.stringify({ mcpServers: {}, pad: "x".repeat(1024 * 1024) }), { mode: 0o600 }),
        list: `fx mcp: ${tooLarge}\n`,
        add: "Couldn't add probe to ~/.fx/mcp.json: it is over 1 MB, the most fx reads; make it smaller.\n",
        ask: `fx ask: ${tooLarge}\n`,
      },
      {
        label: "fifo",
        // Opening a fifo for reading waits for a writer, and nothing writes here.
        make: (path: string) => expect(spawnSync("mkfifo", [path]).status).toBe(0),
        ask: "fx ask: ~/.fx/mcp.json isn't a plain file; replace it with one\n",
      },
    ];
    for (const item of cases) {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-mcp-unreadable-")));
      const home = join(root, "home");
      const profilePath = join(home, ".fx", "mcp.json");
      mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
      const gateway = startFakeGateway([]);
      try {
        item.make(profilePath);
        const env = { HOME: home, ...NO_GATEWAY_AUTH };
        if (item.list) {
          const list = await runFx(["mcp", "list"], { cwd: root, env });
          expect({ label: item.label, code: list.code, stderr: list.stderr }).toEqual({ label: item.label, code: 1, stderr: item.list });
        }
        if (item.add) {
          const add = await runFx(["mcp", "add", "probe", "--", "/bin/echo", "hi"], { cwd: root, env });
          expect({ label: item.label, code: add.code, stderr: add.stderr }).toEqual({ label: item.label, code: 1, stderr: item.add });
        }
        // fx ask stops in words before it sends any model request.
        const askEnv = {
          HOME: home,
          AI_GATEWAY_API_KEY: "mcp-unreadable-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
        };
        const ask = await runFx(["ask", "--no-save", "Do nothing."], { cwd: root, env: askEnv });
        expect({ label: item.label, code: ask.code, stderr: ask.stderr }).toEqual({ label: item.label, code: 1, stderr: item.ask });
        expect(gateway.requestCount()).toBe(0);
      } finally {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    }
  }, 30_000);

  test.skipIf(platform() === "win32")("an MCP config of exactly 1 MiB is read and edited, and an edit that would make it larger writes nothing", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-mcp-limit-")));
    const home = join(root, "home");
    const project = join(root, ".mcp.json");
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    const env = { HOME: home, ...NO_GATEWAY_AUTH };
    const mib = 1024 * 1024;
    const sized = (key: string, name: string) => {
      const head = `{"${key}":{"${name}":{"command":"/bin/true"}},"pad":"`;
      return head + "x".repeat(mib - head.length - 2) + `"}`;
    };
    try {
      writeFileSync(join(home, ".fx", "mcp.json"), sized("mcp", "mine"), { mode: 0o600 });
      writeFileSync(project, sized("mcpServers", "theirs"));
      const list = await runFx(["mcp", "list"], { cwd: root, env });
      expect({ code: list.code, stderr: list.stderr }).toEqual({ code: 0, stderr: "" });
      expect(list.stdout).toContain("mine ");
      expect(list.stdout).toContain("theirs ");

      const before = readFileSync(project, "utf8");
      const add = await runFx(["mcp", "add", "--project", "extra", "--", "/bin/true"], { cwd: root, env });
      expect({ code: add.code, stdout: add.stdout, stderr: add.stderr }).toEqual({
        code: 1,
        stdout: "",
        stderr: "Couldn't add extra to .mcp.json: written back, it would be over 1 MB, the most fx reads; make it smaller by hand first.\n",
      });
      expect(readFileSync(project, "utf8")).toBe(before);

      const remove = await runFx(["mcp", "remove", "--project", "theirs"], { cwd: root, env });
      expect({ code: remove.code, stdout: remove.stdout, stderr: remove.stderr }).toEqual({ code: 0, stdout: "Removed theirs from .mcp.json.\n", stderr: "" });

      // fx writes an edited file back indented, so a remove can make a compact
      // file larger; one that would pass the limit is refused, not written.
      const compact = `{"mcpServers":{"a":{"command":"/bin/true"},"b":{"command":"/bin/true"}},"pad":[${Array(300_000).fill(0).join(",")}]}`;
      writeFileSync(project, compact);
      const grows = await runFx(["mcp", "remove", "--project", "a"], { cwd: root, env });
      expect({ code: grows.code, stdout: grows.stdout, stderr: grows.stderr }).toEqual({
        code: 1,
        stdout: "",
        stderr: "Couldn't remove a from .mcp.json: written back, it would be over 1 MB, the most fx reads; make it smaller by hand first.\n",
      });
      expect(readFileSync(project, "utf8")).toBe(compact);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 30_000);

  test("concurrent adds of different names keep both", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-mcp-race-")));
    const home = join(root, "home");
    mkdirSync(home, { recursive: true });
    try {
      const [first, second] = await Promise.all([
        runFx(["mcp", "add", "first", "--", "first-server"], {
          env: { HOME: home, ...NO_GATEWAY_AUTH },
        }),
        runFx(["mcp", "add", "second", "--", "second-server"], {
          env: { HOME: home, ...NO_GATEWAY_AUTH },
        }),
      ]);
      expect(first.code).toBe(0);
      expect(second.code).toBe(0);
      const profile = JSON.parse(
        readFileSync(join(home, ".fx", "mcp.json"), "utf8"),
      );
      expect(Object.keys(profile.mcpServers).sort()).toEqual(["first", "second"]);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("add fails precisely without HOME and on a flag it doesn't have", async () => {
    const missingHome = await runFx(["mcp", "add", "fixture", "--", "node"], {
      env: { HOME: undefined, ...NO_GATEWAY_AUTH },
    });
    expect(missingHome.code).toBe(1);
    expect(missingHome.stderr).toBe("fx mcp: HOME is not set to an absolute path\n");

    // A relative HOME counts as unset: fx fails the same way and saves
    // nothing under the folder it runs in.
    const cwd = mkdtempSync(join(tmpdir(), "fx-e2e-mcp-relative-home-"));
    try {
      const relativeHome = await runFx(["mcp", "add", "fixture", "--", "node"], {
        cwd,
        env: { HOME: "relative/home", ...NO_GATEWAY_AUTH },
      });
      expect(relativeHome.code).toBe(1);
      expect(relativeHome.stderr).toBe("fx mcp: HOME is not set to an absolute path\n");
      expect(readdirSync(cwd)).toEqual([]);
    } finally {
      rmSync(cwd, { recursive: true, force: true });
    }

    const flagged = await runFx(
      ["mcp", "add", "--transport", "sse", "fixture", "https://example.test"],
      { env: { HOME: tmpdir(), ...NO_GATEWAY_AUTH } },
    );
    expect(flagged.code).toBe(2);
    expect(flagged.stderr).toStartWith("fx mcp add: unknown flag --transport\nusage: fx mcp add");
  });
});

function shellAvailable(shell: string): boolean {
  return spawnSync("sh", ["-c", `command -v ${shell}`]).status === 0;
}

describe("cli: completion", () => {
  // The words on the command line, the last one under the cursor, and what
  // Tab offers there.
  const cases: [string[], string][] = [
    [["fx", "con"], "config"],
    [["fx", "config", ""], "list get set unset schema"],
    [["fx", "config", "schema", "--p"], "--project"],
    [["fx", "config", "get", "status_line.c"], "status_line.context"],
    [["fx", "config", "get", "theme", ""], ""],
    [["fx", "ask", "--permission-mode", ""], "ask auto full-access"],
    [["fx", "--model", "gpt-5", "ask", "--permission-m"], "--permission-mode"],
    [["fx", "mcp", ""], "list show add remove login logout approve reject call"],
    [["fx", "sessions", ""], "ls convert"],
    [["fx", "mcp", "add", "--g"], "--global"],
    [["fx", "usage", "--period", ""], "today 7d month"],
    [["fx", "login", ""], "vercel google codex grok"],
    [["fx", "completion", ""], "bash zsh fish"],
    [["fx", "-r", ""], "last"],
  ];

  async function writeScript(shell: string, dir: string): Promise<string> {
    const result = await runFx(["completion", shell], { env: { HOME: dir } });
    expect(result.code).toBe(0);
    expect(result.stderr).toBe("");
    const path = join(dir, `fx.${shell}`);
    writeFileSync(path, result.stdout);
    return path;
  }

  function quoted(words: string[]): string {
    return words.map((word) => `'${word}'`).join(" ");
  }

  test("fx completion takes one shell name", async () => {
    const home = mkdtempSync(join(tmpdir(), "fx-completion-usage-"));
    try {
      const unknown = await runFx(["completion", "tcsh"], { env: { HOME: home } });
      expect(unknown.code).toBe(2);
      expect(unknown.stdout).toBe("");
      expect(unknown.stderr).toBe("fx completion: unknown shell tcsh; choose bash, zsh, or fish\nusage: fx completion bash|zsh|fish\n");
      const none = await runFx(["completion"], { env: { HOME: home } });
      expect(none.code).toBe(2);
      expect(none.stderr).toBe("usage: fx completion bash|zsh|fish\n");
      const help = await runFx(["completion", "--help"], { env: { HOME: home } });
      expect(help.code).toBe(0);
      expect(help.stdout).toContain('Commands:\n  bash  Load it with: eval "$(fx completion bash)"\n');
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("fx completion bash completes words, flags, values, and setting keys", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-completion-bash-")));
    try {
      const script = await writeScript("bash", home);
      const harness = join(home, "harness.bash");
      writeFileSync(harness, [
        // The way help says to load it. bash 3.2 loads nothing through
        // source <(...), so eval is the line that works everywhere.
        `eval "$(cat '${script}')"`,
        'comp() { COMP_WORDS=("$@"); COMP_CWORD=$(( ${#COMP_WORDS[@]} - 1 )); COMPREPLY=(); _fx; echo "${COMPREPLY[*]}"; }',
        ...cases.map(([words]) => `comp ${quoted(words)}`),
        "",
      ].join("\n"));
      const run = spawnSync("bash", [harness], { cwd: home, encoding: "utf8" });
      expect(run.stderr).toBe("");
      expect(run.stdout.split("\n").slice(0, cases.length)).toEqual(cases.map(([, want]) => want));
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test.skipIf(!shellAvailable("zsh"))("fx completion zsh offers the same candidates", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-completion-zsh-")));
    try {
      const script = await writeScript("zsh", home);
      const harness = join(home, "harness.zsh");
      // compsys filters by the typed prefix itself, so the stubs do too.
      writeFileSync(harness, [
        "compdef() { :; }",
        `source '${script}'`,
        '_fx_test_print() { local prefix=${words[CURRENT]}; local -a out; out=(${(M)@:#${prefix}*}); print -r -- "${out[*]}"; }',
        '_describe() { local -a items; items=("${(@P)4}"); _fx_test_print "${(@)items%%:*}"; }',
        'compadd() { if [[ $1 == -a ]]; then _fx_test_print "${(@P)2}"; else _fx_test_print "$@"; fi; }',
        '_files() { print -r -- ""; }',
        'comp() { words=("$@"); CURRENT=${#words}; _fx; }',
        ...cases.map(([words]) => `comp ${quoted(words)}`),
        "",
      ].join("\n"));
      const run = spawnSync("zsh", ["-f", harness], { cwd: home, encoding: "utf8" });
      expect(run.stderr).toBe("");
      expect(run.stdout.split("\n").slice(0, cases.length)).toEqual(cases.map(([, want]) => want));
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test.skipIf(!shellAvailable("fish"))("fx completion fish offers the same candidates", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-completion-fish-")));
    try {
      const script = await writeScript("fish", home);
      for (const [words, want] of cases) {
        const line = words.join(" ");
        // As in the bash and zsh harnesses, file completion offers nothing,
        // so only the words fx itself offers are compared.
        const stubFiles = "function __fish_complete_path; end";
        const run = spawnSync("fish", ["--no-config", "-c", `source '${script}'; ${stubFiles}; complete -C '${line}'`], {
          cwd: home,
          encoding: "utf8",
        });
        expect(run.stderr).toBe("");
        const got = run.stdout.split("\n").filter(Boolean).map((row) => row.split("\t")[0]).sort();
        expect(got).toEqual(want.split(" ").filter(Boolean).sort());
      }
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);
});

type PickerTeam = { id: string; slug: string; name: string };

const PICKER_TEAMS: PickerTeam[] = [
  { id: "team_alpha", slug: "alpha", name: "Alpha" },
  { id: "team_beta", slug: "beta", name: "Beta" },
];

/// The form fields of one RFC 7009 revocation request.
type RevocationForm = Record<string, string>;

async function readRevocationForm(request: Request): Promise<RevocationForm> {
  const form = await request.formData();
  return Object.fromEntries([...form.entries()].map(([key, value]) => [key, String(value)]));
}

type GrantedLogin = { refreshToken: string; accessToken: string; issuerUrl: string };

/// Checks that fx kept the granted login it did not save as one unleased
/// record, with every field a later revocation needs.
function expectKeptUnsavedLogin(home: string, login: GrantedLogin) {
  const kept = JSON.parse(readFileSync(join(home, ".fx", "auth-revocations.json"), "utf8")) as { entries: Record<string, unknown>[] };
  expect(kept.entries).toHaveLength(1);
  const entry = kept.entries[0]!;
  expect(entry).not.toHaveProperty("sender_pid");
  expect(entry).not.toHaveProperty("sending_until_ms");
  expect(entry).toMatchObject({
    refresh_token: login.refreshToken,
    access_token: login.accessToken,
    issuer: login.issuerUrl,
    client_id: "test-client",
  });
}

/// Checks that the issuer revoked both tokens of the kept login and that fx removed its record.
function expectKeptLoginRevoked(home: string, revocations: RevocationForm[], login: GrantedLogin) {
  expect(revocations).toEqual([
    { client_id: "test-client", token: login.refreshToken, token_type_hint: "refresh_token" },
    { client_id: "test-client", token: login.accessToken, token_type_hint: "access_token" },
  ]);
  expect(existsSync(join(home, ".fx", "auth-revocations.json"))).toBe(false);
}

/// Answers a Vercel sign-in and its team list with `teams`. `onTeams` runs as fx asks for the list, before the list is sent.
function startTeamPickerIssuer(teams: PickerTeam[], onTeams: () => void | Promise<void>) {
  const revocations: RevocationForm[] = [];
  let grants = 0;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const url = new URL(request.url);
      const issuer = `http://127.0.0.1:${server.port}`;
      if (url.pathname === "/.well-known/openid-configuration") {
        return Response.json({
          issuer,
          device_authorization_endpoint: `${issuer}/oauth/device`,
          token_endpoint: `${issuer}/oauth/token`,
          revocation_endpoint: `${issuer}/oauth/revoke`,
        });
      }
      if (url.pathname === "/oauth/device") {
        return Response.json({
          device_code: "picker-device-code",
          user_code: "TEST-1234",
          verification_uri: `${issuer}/device`,
          verification_uri_complete: `${issuer}/device?code=TEST-1234`,
          expires_in: 300,
          interval: 1,
        });
      }
      if (url.pathname === "/oauth/token") {
        grants += 1;
        // Each later sign-in gets its own tokens, so a revocation names the grant it ends.
        const suffix = grants === 1 ? "" : `-${grants}`;
        return Response.json({
          access_token: `picker-login-token${suffix}`,
          refresh_token: `picker-refresh-token${suffix}`,
          expires_in: 3600,
          scope: "openid offline_access use:ai-gateway",
          token_type: "Bearer",
        });
      }
      if (url.pathname === "/v2/teams") {
        await onTeams();
        return Response.json({ teams });
      }
      if (url.pathname === "/oauth/revoke") {
        revocations.push(await readRevocationForm(request));
        return Response.json({ revoked: true });
      }
      return new Response("not found", { status: 404 });
    },
  });
  return {
    issuerUrl: `http://127.0.0.1:${server.port}`,
    revocations,
    stop() {
      server.stop(true);
    },
  };
}

describe.skipIf(process.platform !== "linux" || !PRELOADS_LIBRARIES)("fx login team picker on a revoked terminal", () => {
  test("fx login on a revoked terminal with its output piped ends quietly with 129 and saves no team", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-login-picker-eio-")));
    const dir = join(home, "pty");
    mkdirSync(dir);
    const library = join(dir, "stdin-eio-linux.so");
    const built = Bun.spawnSync(["cc", "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", join(import.meta.dirname, "fixtures", "stdin-eio-linux.c"), "-o", library, "-ldl"]);
    expect(built.stderr.toString()).toBe("");
    expect(built.exitCode).toBe(0);
    const arm = join(dir, "stdin-eio.arm");
    const record = join(dir, "stdin-eio.record");
    const errPath = join(dir, "fx.stderr");
    // The terminal fails from here on: the picker's read gets EIO, as a revoked terminal's does.
    const issuer = startTeamPickerIssuer(PICKER_TEAMS, () => writeFileSync(arm, ""));
    // A holder keeps the terminal open, as a shell does, so fx's stdin stays a live terminal until the shim fails it.
    mkdirSync(join(dir, "holder"));
    const holder = await PtySession.launch({ bin: "/bin/sleep", args: ["600"], env: {}, cwd: home, dir: join(dir, "holder") });
    const ttyPath = readFileSync(join(dir, "holder", "tty"), "utf8").trim();
    const fx = Bun.spawn(["/bin/sh", "-c", 'exec "$1" login vercel 0<"$2" 2>"$3"', "sh", FX_BIN, ttyPath, errPath], {
      cwd: home,
      env: {
        HOME: home,
        PATH: "/usr/bin:/bin",
        TERM: "xterm-256color",
        FX_HOME: join(home, ".fx"),
        FX_DISABLE_KEYCHAIN: "1",
        FX_SOUND: "0",
        FX_AUTO_UPGRADE: "0",
        FX_NO_OPEN_BROWSER: "1",
        FX_OAUTH_CLIENT_ID: "test-client",
        FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
        LD_PRELOAD: library,
        FX_STDIN_EIO_ARM: arm,
        FX_STDIN_EIO_RECORD: record,
      },
      stdin: "ignore",
      stdout: "pipe",
      stderr: "ignore",
    });
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      fx.kill("SIGKILL");
    }, 45_000);
    try {
      const exitCode = await fx.exited;
      const stdout = await new Response(fx.stdout).text();
      expect(timedOut).toBe(false);
      expect(exitCode).toBe(129);
      expect(readFileSync(errPath, "utf8")).toBe("");
      const passes = readFileSync(record, "utf8");
      expect(passes).toContain("readv-eio");
      expect(passes).toContain("isatty-0");
      expect(stdout).toContain("Team [1]: ");
      expect(anyFxLoginStored(home)).toBe(false);
    } finally {
      clearTimeout(timer);
      await holder.dispose();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, 60_000);
});

describe("fx login team picker on a hung-up terminal", () => {
  function startLoginGateway() {
    return startFakeGateway([], {
      models: () => [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }],
    });
  }

  function loginEnv(home: string, issuerUrl: string, gatewayBaseUrl: string): Record<string, string> {
    return {
      HOME: home,
      FX_HOME: join(home, ".fx"),
      PATH: "/usr/bin:/bin",
      TERM: "xterm-256color",
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_NO_OPEN_BROWSER: "1",
      FX_OAUTH_CLIENT_ID: "test-client",
      FX_TEST_OAUTH_ISSUER_URL: issuerUrl,
      FX_GATEWAY_BASE_URL: gatewayBaseUrl,
    };
  }

  /// Runs `fx login vercel` with stdin on a terminal that hangs up as fx asks for the team list. Stdout and stderr go to files.
  async function loginWithHungUpStdin(home: string, teams: PickerTeam[], gatewayBaseUrl: string) {
    const outPath = join(home, "fx.stdout");
    const errPath = join(home, "fx.stderr");
    const terminal = new Bun.Terminal({ cols: 100, rows: 30, data() {} });
    let hungUp = false;
    const issuer = startTeamPickerIssuer(teams, () => {
      hungUp = true;
      terminal.close();
    });
    const fx = Bun.spawn(["/bin/sh", "-c", 'exec "$1" login vercel 1>"$2" 2>"$3"', "sh", FX_BIN, outPath, errPath], {
      cwd: home,
      env: loginEnv(home, issuer.issuerUrl, gatewayBaseUrl),
      terminal,
      timeout: 45_000,
      killSignal: "SIGKILL",
    });
    try {
      const code = await fx.exited;
      return { code, stdout: readFileSync(outPath, "utf8"), stderr: readFileSync(errPath, "utf8") };
    } finally {
      if (!hungUp) terminal.close();
      issuer.stop();
    }
  }

  test("fx login vercel with two teams and stdin on a terminal that hangs up at the team list ends quietly with 129 and shows no team list", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-login-hangup-stdin-")));
    const gateway = startLoginGateway();
    try {
      const result = await loginWithHungUpStdin(home, PICKER_TEAMS, gateway.baseUrl);
      expect({ code: result.code, stderr: result.stderr }).toEqual({ code: 129, stderr: "" });
      expect(result.stdout).not.toContain("Select a Vercel team");
      expect(result.stdout).not.toContain("Team [");
      expect(anyFxLoginStored(home)).toBe(false);
    } finally {
      gateway.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, 60_000);

  test("fx login vercel with one team and stdin on a terminal that hangs up at the team list keeps main's outcome", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-login-hangup-one-team-")));
    const gateway = startLoginGateway();
    try {
      const result = await loginWithHungUpStdin(home, [PICKER_TEAMS[0]], gateway.baseUrl);
      expect({ code: result.code, stderr: result.stderr }).toEqual({ code: 0, stderr: "" });
      expect(result.stdout).not.toContain("Select a Vercel team");
      expect(storedKeyedFxLogin(home)?.team_id).toBe("team_alpha");
    } finally {
      gateway.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, 60_000);

  test("fx login vercel with two teams and stdin and stdout on a terminal that hangs up at the team list ends quietly with 129", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-login-hangup-pty-")));
    const dir = join(home, "pty");
    mkdirSync(dir);
    const gateway = startLoginGateway();
    let pty: PtySession | null = null;
    let resolvePty!: (session: PtySession) => void;
    let rejectPty!: (err: unknown) => void;
    const ptyReady = new Promise<PtySession>((resolve, reject) => {
      resolvePty = resolve;
      rejectPty = reject;
    });
    ptyReady.catch(() => {});
    // fx asks for the teams once the sign-in is done, so the hang-up comes right before the team choice.
    const issuer = startTeamPickerIssuer(PICKER_TEAMS, async () => {
      (await ptyReady).hangUp();
    });
    try {
      try {
        pty = await PtySession.launch({ bin: FX_BIN, args: ["login", "vercel"], env: loginEnv(home, issuer.issuerUrl, gateway.baseUrl), cwd: home, dir });
        resolvePty(pty);
      } catch (err) {
        rejectPty(err);
        throw err;
      }
      expect(await pty.waitForExit(45_000)).toEqual({ code: 129, signal: null });
      expect(pty.stderr()).toBe("");
      expect(pty.output()).not.toContain("Select a Vercel team");
      expect(pty.output()).not.toContain("Team [");
      expect(anyFxLoginStored(home)).toBe(false);
      // Vercel granted the login before the team list; fx keeps it for the next start to revoke.
      expect(readFileSync(join(home, ".fx", "auth-revocations.json"), "utf8")).toContain("picker-refresh-token");
    } finally {
      await pty?.dispose();
      issuer.stop();
      gateway.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, 60_000);

  test("fx login vercel with two teams, its answer on stdin, and stdout hung up at the team list ends quietly with 129", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-login-hangup-output-")));
    const gateway = startLoginGateway();
    const answer = join(home, "answer.txt");
    const errPath = join(home, "fx.stderr");
    writeFileSync(answer, "2\n");
    const terminal = new Bun.Terminal({ cols: 100, rows: 30, data() {} });
    let hungUp = false;
    const issuer = startTeamPickerIssuer(PICKER_TEAMS, () => {
      hungUp = true;
      terminal.close();
    });
    const fx = Bun.spawn(["/bin/sh", "-c", 'exec "$1" login vercel 0<"$2" 2>"$3"', "sh", FX_BIN, answer, errPath], {
      cwd: home,
      env: loginEnv(home, issuer.issuerUrl, gateway.baseUrl),
      terminal,
      timeout: 45_000,
      killSignal: "SIGKILL",
    });
    try {
      expect(await fx.exited).toBe(129);
      expect(readFileSync(errPath, "utf8")).toBe("");
      expect(anyFxLoginStored(home)).toBe(false);
    } finally {
      if (!hungUp) terminal.close();
      issuer.stop();
      gateway.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, 60_000);

  test("fx login vercel whose team picker is closed with Esc keeps the granted login for the next completed fx login to revoke", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-login-picker-esc-")));
    const dir = join(home, "pty");
    mkdirSync(dir);
    const gateway = startLoginGateway();
    const issuer = startTeamPickerIssuer(PICKER_TEAMS, () => {});
    const env = loginEnv(home, issuer.issuerUrl, gateway.baseUrl);
    const authPath = join(home, ".fx", "auth.json");
    const granted = { refreshToken: "picker-refresh-token", accessToken: "picker-login-token", issuerUrl: issuer.issuerUrl };
    let pty: PtySession | null = null;
    try {
      pty = await PtySession.launch({ bin: FX_BIN, args: ["login", "vercel"], env, cwd: home, dir });
      expect(await pty.waitForOutput((output) => output.includes("Select a Vercel team"), 30_000)).toBe(true);
      pty.write("\x1b");
      expect(await pty.waitForExit(30_000)).toEqual({ code: 1, signal: null });
      expect(anyFxLoginStored(home)).toBe(false);
      expectKeptUnsavedLogin(home, granted);
      expect(issuer.revocations).toEqual([]);

      // The next sign-in that completes revokes the kept grant and saves its own.
      const fx = bunSpawnFx(["login", "vercel"], {
        cwd: home,
        env,
        stdin: new Response("2\n"),
        stdout: "pipe",
        stderr: "pipe",
      });
      const [stderr, code] = await Promise.all([new Response(fx.stderr).text(), fx.exited]);
      expect({ code, stderr }).toEqual({ code: 0, stderr: "" });
      expect(JSON.stringify(storedKeyedFxLogin(home))).toContain("picker-refresh-token-2");
      expectKeptLoginRevoked(home, issuer.revocations, granted);
    } finally {
      await pty?.dispose();
      issuer.stop();
      gateway.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, 60_000);

  test("fx login vercel with two teams and a piped answer of 2 saves the second team", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-login-picker-pipe-")));
    const gateway = startLoginGateway();
    const issuer = startTeamPickerIssuer(PICKER_TEAMS, () => {});
    try {
      const fx = bunSpawnFx(["login", "vercel"], {
        cwd: home,
        env: loginEnv(home, issuer.issuerUrl, gateway.baseUrl),
        stdin: new Response("2\n"),
        stdout: "pipe",
        stderr: "pipe",
      });
      const [stdout, stderr, code] = await Promise.all([new Response(fx.stdout).text(), new Response(fx.stderr).text(), fx.exited]);
      expect(stderr).toBe("");
      expect(stdout).toContain("Team [1]: ");
      expect(code).toBe(0);
      expect(storedKeyedFxLogin(home)?.team_id).toBe("team_beta");
    } finally {
      issuer.stop();
      gateway.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, 60_000);

  test("fx login vercel with one team saves it without a team picker", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-login-one-team-")));
    const gateway = startLoginGateway();
    const issuer = startTeamPickerIssuer([PICKER_TEAMS[0]], () => {});
    try {
      const fx = bunSpawnFx(["login", "vercel"], {
        cwd: home,
        env: loginEnv(home, issuer.issuerUrl, gateway.baseUrl),
        stdin: new Response(""),
        stdout: "pipe",
        stderr: "pipe",
      });
      const [stdout, stderr, code] = await Promise.all([new Response(fx.stdout).text(), new Response(fx.stderr).text(), fx.exited]);
      expect(stderr).toBe("");
      expect(stdout).not.toContain("Select a Vercel team");
      expect(code).toBe(0);
      expect(storedKeyedFxLogin(home)?.team_id).toBe("team_alpha");
    } finally {
      issuer.stop();
      gateway.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, 60_000);

  test("SIGTERM during fx login provider and team pickers restores bracketed paste and raw terminal mode", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-login-picker-sigterm-")));
    const gateway = startLoginGateway();
    const issuer = startTeamPickerIssuer(PICKER_TEAMS, () => {});
    const env = loginEnv(home, issuer.issuerUrl, gateway.baseUrl);
    const script =
      'exec 3<&0; "$0" "$@" <&3 3<&- & pid=$!; printf "__FX_PID=%s__\\n" "$pid"; wait "$pid"; rc=$?; printf "\\n__STTY_BEGIN__\\n"; stty -a; printf "\\n__STTY_END__\\n__RC=%s__\\n" "$rc"';
    const cases: Array<{ label: string; args: string[]; readyText: string }> = [
      { label: "provider", args: ["login"], readyText: "Select a provider" },
      { label: "team", args: ["login", "vercel"], readyText: "Select a Vercel team" },
    ];
    try {
      for (const tc of cases) {
        const dir = join(home, `pty-${tc.label}`);
        mkdirSync(dir, { recursive: true });
        let pty: PtySession | null = null;
        try {
          pty = await PtySession.launch({
            bin: "/bin/sh",
            args: ["-c", script, FX_BIN, ...tc.args],
            env,
            cwd: home,
            dir,
          });
          expect(
            await pty.waitForOutput(
              (output) => output.includes("__FX_PID=") && output.includes(tc.readyText),
              30_000,
            ),
          ).toBe(true);
          const pidMatch = pty.output().match(/__FX_PID=(\d+)__/);
          expect(pidMatch).not.toBeNull();
          process.kill(Number(pidMatch![1]), "SIGTERM");
          expect(await pty.waitForOutput((output) => output.includes("__RC="), 15_000)).toBe(true);
          expect(await pty.waitForExit(15_000)).toEqual({ code: 0, signal: null });

          const out = pty.output();
          const rcMatch = out.match(/__RC=(\d+)__/);
          expect(rcMatch?.[1]).toBe("143");
          const onIdx = out.indexOf("\x1b[?2004h");
          const offIdx = out.lastIndexOf("\x1b[?2004l");
          expect(onIdx).toBeGreaterThanOrEqual(0);
          expect(offIdx).toBeGreaterThan(onIdx);

          const sttyMatch = out.match(/__STTY_BEGIN__\r?\n([\s\S]*?)\r?\n__STTY_END__/);
          expect(sttyMatch).not.toBeNull();
          const sttyTokens = new Set(sttyMatch![1].trim().split(/\s+/));
          for (const disabled of ["-icanon", "-echo", "-isig", "-icrnl", "-ixon"]) {
            expect(sttyTokens.has(disabled)).toBe(false);
          }
          for (const enabled of ["icanon", "echo", "isig", "icrnl", "ixon"]) {
            expect(sttyTokens.has(enabled)).toBe(true);
          }
        } finally {
          await pty?.dispose();
        }
      }
    } finally {
      issuer.stop();
      gateway.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, 60_000);

  test("fx login provider picker records auth trace drop logs for pasted bytes and discarded CSI", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-login-picker-trace-")));
    const dir = join(home, "pty");
    mkdirSync(dir, { recursive: true });
    const tracePath = join(home, "auth-trace.log");
    const env: Record<string, string> = {
      HOME: home,
      FX_HOME: join(home, ".fx"),
      PATH: "/usr/bin:/bin",
      TERM: "xterm-256color",
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: "auth",
    };
    let pty: PtySession | null = null;
    try {
      pty = await PtySession.launch({ bin: FX_BIN, args: ["login"], env, cwd: home, dir });
      expect(await pty.waitForOutput((output) => output.includes("Select a provider"), 30_000)).toBe(true);
      pty.write("\x1b[200~1\r\x1b[201~");
      pty.write("\x1b[");
      pty.write("\x1b");
      expect(await pty.waitForExit(15_000)).toEqual({ code: 1, signal: null });
      expect(existsSync(tracePath)).toBe(true);
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("login picker dropped pasted bytes=");
      expect(trace).toContain("login picker discarded pending csi bytes=");
    } finally {
      await pty?.dispose();
      rmSync(home, { recursive: true, force: true });
    }
  }, 60_000);
});

describe("fx login Token Pass status", () => {
  function startCliLoginIssuer(
    team: { id: string; slug: string; name: string; limited?: boolean; limitedBy?: string[]; saml?: { enforced: boolean } },
    options: { teamsStatus?: number; expiresIn?: number; revokeStatus?: number; noTeams?: boolean } = {},
  ) {
    const revocations: RevocationForm[] = [];
    const server = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      async fetch(request) {
        const url = new URL(request.url);
        const issuer = `http://127.0.0.1:${server.port}`;
        if (url.pathname === "/.well-known/openid-configuration") {
          return Response.json({
            issuer,
            device_authorization_endpoint: `${issuer}/oauth/device`,
            token_endpoint: `${issuer}/oauth/token`,
            revocation_endpoint: `${issuer}/oauth/revoke`,
          });
        }
        if (url.pathname === "/oauth/device") {
          return Response.json({
            device_code: "cli-device-code",
            user_code: "TEST-1234",
            verification_uri: `${issuer}/device`,
            verification_uri_complete: `${issuer}/device?code=TEST-1234`,
            expires_in: 300,
            interval: 1,
          });
        }
        if (url.pathname === "/oauth/token") {
          return Response.json({
            access_token: "cli-login-token",
            refresh_token: "cli-refresh-token",
            expires_in: options.expiresIn ?? 3600,
            scope: "openid offline_access use:ai-gateway",
            token_type: "Bearer",
          });
        }
        if (url.pathname === "/v2/teams") {
          if (options.teamsStatus) return new Response("teams unavailable", { status: options.teamsStatus });
          return Response.json({ teams: options.noTeams ? [] : [team] });
        }
        if (url.pathname === "/oauth/revoke") {
          revocations.push(await readRevocationForm(request));
          if (options.revokeStatus && options.revokeStatus !== 200) return new Response(null, { status: options.revokeStatus });
          return Response.json({ revoked: true });
        }
        return new Response("not found", { status: 404 });
      },
    });
    return {
      issuerUrl: `http://127.0.0.1:${server.port}`,
      /** The form of each revocation, in arrival order, refused ones too. */
      revocations,
      stop() {
        server.stop(true);
      },
    };
  }

  test("fx login confirms active Token Pass with remaining credit and omits the buy offer", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-tp-active-")));
    const issuer = startCliLoginIssuer({ id: "team_tp", slug: "tp-team", name: "Token Pass Team" });
    const gateway = startFakeGateway([], {
      models: () => [
        { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
        { id: "deepseek/deepseek-v4.1-flash", type: "language", tags: ["tool-use"], token_pass: true },
      ],
      usage: (url) => {
        if (url.pathname !== "/coding-agent/v1/credits") return null;
        return Response.json({
          balance: "12.50",
          token_pass: { remaining: "120.5", resets_at: "2026-12-05T08:00:00.000Z" },
        });
      },
    });
    try {
      const r = await runFx(["login"], {
        env: {
          ...NO_GATEWAY_AUTH,
          HOME: home,
          FX_DISABLE_KEYCHAIN: "1",
          FX_NO_OPEN_BROWSER: "1",
          FX_OAUTH_CLIENT_ID: "test-client",
          FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
        },
      });
      expect(r.code).toBe(0);
      expect(r.stdout).toContain("Signed in to Vercel.\nVercel Token Pass is active ($120.50 remaining).\n");
      expect(r.stdout).not.toContain("may still require billing");
      expect(r.stdout).not.toContain("Get Vercel Token Pass");
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  // AI Gateway lists first a model that Token Pass does not pay for.
  const OTHER_FIRST = { id: "anthropic/claude-fable-5.2", type: "language", tags: ["tool-use"] };
  const TOKEN_PASS_DEFAULT = "deepseek/deepseek-v4.1-flash";
  const ACTIVE_PASS_CREDITS = { balance: "0", token_pass: { remaining: "120.5", resets_at: "2026-12-05T08:00:00.000Z" } };

  /// `fx login` against an AI Gateway whose catalog lists `models` and whose
  /// credits reply is `credits`, after `settings` is saved, then one
  /// `fx ask --json` with the same profile. Returns the settings the login
  /// saved and the model of each request the ask sent.
  async function loginThenAsk(options: {
    models: Array<{ id: string; type: string; tags: string[]; token_pass?: boolean }>;
    credits: Record<string, unknown>;
    settings?: Record<string, unknown>;
  }) {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-start-model-")));
    if (options.settings) {
      mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify(options.settings));
    }
    const issuer = startCliLoginIssuer({ id: "team_tp", slug: "tp-team", name: "Token Pass Team" });
    const gateway = startFakeGateway([fakeGatewayFinalText("LOGIN_THEN_ASK_REPLY")], {
      models: () => options.models,
      usage: (url) => url.pathname === "/coding-agent/v1/credits" ? Response.json(options.credits) : null,
    });
    const env = {
      ...NO_GATEWAY_AUTH,
      HOME: home,
      FX_MODEL: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_NO_OPEN_BROWSER: "1",
      FX_OAUTH_CLIENT_ID: "test-client",
      FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    };
    try {
      const login = await runFx(["login"], { env });
      expect(login.code, login.stderr).toBe(0);
      const settings = JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8"));
      const ask = await runFx(["ask", "--json", "hi"], { env, timeoutMs: TIMEOUT });
      expect(ask.code, ask.stderr).toBe(0);
      expect(ask.stdout).toContain("LOGIN_THEN_ASK_REPLY");
      return { settings, sent: gateway.requests.map((request) => request.headers.get("ai-language-model-id")) };
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }

  test("a first fx login on a Token Pass team saves no AI Gateway model, so the first fx ask starts on the Token Pass default", async () => {
    const { settings, sent } = await loginThenAsk({
      models: [OTHER_FIRST, { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }, { id: TOKEN_PASS_DEFAULT, type: "language", tags: ["tool-use"], token_pass: true }],
      credits: ACTIVE_PASS_CREDITS,
    });
    expect(settings.provider).toBe("gateway");
    expect(settings.models?.gateway).toBeUndefined();
    expect(sent).toEqual([TOKEN_PASS_DEFAULT]);
  }, TIMEOUT);

  test("fx login on a team without Token Pass still saves the catalog's first model", async () => {
    const { settings, sent } = await loginThenAsk({
      models: [OTHER_FIRST, { id: TOKEN_PASS_DEFAULT, type: "language", tags: ["tool-use"] }],
      credits: { balance: "12.50", token_pass: null },
    });
    expect(settings.models?.gateway).toBe(OTHER_FIRST.id);
    expect(sent).toEqual([OTHER_FIRST.id]);
  }, TIMEOUT);

  test("fx login on a Token Pass team keeps a saved AI Gateway model", async () => {
    const { settings, sent } = await loginThenAsk({
      models: [OTHER_FIRST, { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }, { id: TOKEN_PASS_DEFAULT, type: "language", tags: ["tool-use"], token_pass: true }],
      credits: ACTIVE_PASS_CREDITS,
      settings: { models: { gateway: FAKE_GATEWAY_MODEL } },
    });
    expect(settings.models?.gateway).toBe(FAKE_GATEWAY_MODEL);
    expect(sent).toEqual([FAKE_GATEWAY_MODEL]);
  }, TIMEOUT);

  test("fx login says the Token Pass credit is used up until it resets instead of active with $0.00", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-tp-used-up-")));
    const issuer = startCliLoginIssuer({ id: "team_tp", slug: "tp-team", name: "Token Pass Team" });
    const gateway = startFakeGateway([], {
      models: () => [
        { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
        { id: "deepseek/deepseek-v4.1-flash", type: "language", tags: ["tool-use"], token_pass: true },
      ],
      usage: (url) => {
        if (url.pathname !== "/coding-agent/v1/credits") return null;
        return Response.json({
          balance: "0",
          token_pass: { granted: "18.87", remaining: "0", resets_at: "2027-01-14T08:00:00.000Z", window: null },
        });
      },
    });
    try {
      const r = await runFx(["login"], {
        env: {
          ...NO_GATEWAY_AUTH,
          HOME: home,
          FX_DISABLE_KEYCHAIN: "1",
          FX_NO_OPEN_BROWSER: "1",
          FX_OAUTH_CLIENT_ID: "test-client",
          FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
        },
      });
      expect(r.code).toBe(0);
      // Requests need AI Gateway credit until the pass resets, so the billing
      // line stays.
      expect(r.stdout).toContain(
        "Signed in to Vercel.\nAI Gateway access may still require billing or API setup for the selected account.\n" +
          "Vercel Token Pass credit is used up until 2027-01-14.\n",
      );
      expect(r.stdout).not.toContain("Vercel Token Pass is active");
      expect(r.stdout).not.toContain("Get $150 of tokens");
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("fx login shows the plain Token Pass offer when credits reports no active pass", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-tp-offer-")));
    const issuer = startCliLoginIssuer({ id: "team_plain", slug: "plain-team", name: "Plain Team" });
    const gateway = startFakeGateway([], {
      models: () => [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }],
      usage: (url) => {
        if (url.pathname !== "/coding-agent/v1/credits") return null;
        return Response.json({ balance: "12.50", token_pass: null });
      },
    });
    try {
      const r = await runFx(["login"], {
        env: {
          ...NO_GATEWAY_AUTH,
          HOME: home,
          FX_DISABLE_KEYCHAIN: "1",
          FX_NO_OPEN_BROWSER: "1",
          FX_OAUTH_CLIENT_ID: "test-client",
          FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
        },
      });
      expect(r.code).toBe(0);
      expect(r.stdout).toContain("Signed in to Vercel.\n");
      expect(r.stdout).toContain("Get Vercel Token Pass for $5 a month, or Token Pass Plus for $20 a month (https://vercel.com/get/token-pass).\n");
      expect(r.stdout).not.toContain("Vercel Token Pass is active");
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("fx login omits the buy offer when credits fails and catalog has no Token Pass marks", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-tp-unknown-")));
    const issuer = startCliLoginIssuer({ id: "team_unknown", slug: "unknown-team", name: "Unknown Team" });
    const gateway = startFakeGateway([], {
      models: () => [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }],
      usage: (url) => {
        if (url.pathname !== "/coding-agent/v1/credits") return null;
        return Response.json({ error: { message: "unavailable" } }, { status: 500 });
      },
    });
    try {
      const r = await runFx(["login"], {
        env: {
          ...NO_GATEWAY_AUTH,
          HOME: home,
          FX_DISABLE_KEYCHAIN: "1",
          FX_NO_OPEN_BROWSER: "1",
          FX_OAUTH_CLIENT_ID: "test-client",
          FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
        },
      });
      expect(r.code).toBe(0);
      expect(r.stdout).toContain("Signed in to Vercel.\nAI Gateway access may still require billing or API setup for the selected account.\n");
      expect(r.stdout).not.toContain("Get Vercel Token Pass");
      expect(r.stdout).not.toContain("Vercel Token Pass is active");
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("fx login fails and saves nothing when the Vercel team list cannot be loaded", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-teams-failed-")));
    const issuer = startCliLoginIssuer({ id: "team_x", slug: "x-team", name: "X Team" }, { teamsStatus: 500 });
    const gateway = startFakeGateway([], {
      models: () => [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }],
    });
    try {
      const r = await runFx(["login"], {
        env: {
          ...NO_GATEWAY_AUTH,
          HOME: home,
          FX_DISABLE_KEYCHAIN: "1",
          FX_NO_OPEN_BROWSER: "1",
          FX_OAUTH_CLIENT_ID: "test-client",
          FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
        },
      });
      expect(r.code).toBe(1);
      expect(r.stderr).toContain("fx login: Vercel teams could not be loaded");
      expect(r.stdout).not.toContain("Signed in to Vercel.");
      expect(anyFxLoginStored(home)).toBe(false);
      // The new login that fx did not save is kept for the next start to revoke.
      const granted = { refreshToken: "cli-refresh-token", accessToken: "cli-login-token", issuerUrl: issuer.issuerUrl };
      expectKeptUnsavedLogin(home, granted);
      expect(issuer.revocations).toEqual([]);

      const logout = await runFx(["logout"], {
        env: { ...NO_GATEWAY_AUTH, HOME: home, FX_DISABLE_KEYCHAIN: "1", FX_OAUTH_CLIENT_ID: "test-client", FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl },
      });
      expect(logout.code).toBe(0);
      expectKeptLoginRevoked(home, issuer.revocations, granted);
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("fx login keeps a granted login whose token reply has expires_in 0 for the next fx logout to revoke", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-expires-zero-")));
    const issuer = startCliLoginIssuer({ id: "team_x", slug: "x-team", name: "X Team" }, { expiresIn: 0 });
    const gateway = startFakeGateway([], {
      models: () => [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }],
    });
    const env = {
      ...NO_GATEWAY_AUTH,
      HOME: home,
      FX_DISABLE_KEYCHAIN: "1",
      FX_NO_OPEN_BROWSER: "1",
      FX_OAUTH_CLIENT_ID: "test-client",
      FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
    };
    try {
      const r = await runFx(["login"], { env });
      expect(r.code).toBe(1);
      expect(r.stdout).not.toContain("Signed in to Vercel.");
      expect(anyFxLoginStored(home)).toBe(false);
      // The issuer granted the login, but fx cannot save a session that has already expired.
      const granted = { refreshToken: "cli-refresh-token", accessToken: "cli-login-token", issuerUrl: issuer.issuerUrl };
      expectKeptUnsavedLogin(home, granted);
      expect(issuer.revocations).toEqual([]);

      const logout = await runFx(["logout"], { env });
      expect(logout.code).toBe(0);
      expectKeptLoginRevoked(home, issuer.revocations, granted);
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("a second fx login stopped before its save revokes the login the first one kept", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-stopped-twice-")));
    const issuer = startCliLoginIssuer({ id: "team_x", slug: "x-team", name: "X Team" }, { teamsStatus: 500 });
    const env = {
      ...NO_GATEWAY_AUTH,
      HOME: home,
      FX_DISABLE_KEYCHAIN: "1",
      FX_NO_OPEN_BROWSER: "1",
      FX_OAUTH_CLIENT_ID: "test-client",
      FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
    };
    try {
      const first = await runFx(["login"], { env });
      expect(first.code).toBe(1);
      expect(issuer.revocations).toEqual([]);
      const kept = join(home, ".fx", "auth-revocations.json");
      expect(readFileSync(kept, "utf8")).toContain("cli-refresh-token");

      // Stopped logins in a row would otherwise fill the record and drop the oldest unrevoked.
      const second = await runFx(["login"], { env });
      expect(second.code).toBe(1);
      expect(second.stderr).toContain("Vercel teams could not be loaded");
      // An fx login revocation sends the refresh token, then the access token.
      expect(issuer.revocations.map((form) => form.token)).toEqual(["cli-refresh-token", "cli-login-token"]);
    } finally {
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("fx login traces a kept sign-out its issuer refuses before the sign-in", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-kept-trace-")));
    const issuer = startCliLoginIssuer({ id: "team_x", slug: "x-team", name: "X Team" }, { teamsStatus: 500, revokeStatus: 503 });
    const trace = join(home, "trace.log");
    try {
      writeKeptFxLoginSignOut(home, issuer.issuerUrl);
      const r = await runFx(["login"], {
        env: {
          ...NO_GATEWAY_AUTH,
          HOME: home,
          FX_DISABLE_KEYCHAIN: "1",
          FX_NO_OPEN_BROWSER: "1",
          FX_OAUTH_CLIENT_ID: "test-client",
          FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          FX_TRACE_LOG: trace,
        },
      });
      expect(r.code).toBe(1);
      expect(r.stderr).toContain("Vercel teams could not be loaded");
      expect(issuer.revocations.map((form) => form.token)).toEqual(["kept-refresh-token", "kept-access-token"]);
      const traced = readFileSync(trace, "utf8");
      expect(traced).toContain("kept sign-out retry failed source=fx_login");
      expect(traced).not.toContain("kept-refresh-token");
      expect(traced).not.toContain("kept-access-token");
    } finally {
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("fx login keeps an older saved login byte for byte when the Vercel team list cannot be loaded", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-teams-kept-")));
    const issuer = startCliLoginIssuer({ id: "team_x", slug: "x-team", name: "X Team" }, { teamsStatus: 500 });
    const gateway = startFakeGateway([], {
      models: () => [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }],
    });
    try {
      writeSeededFxAuth(home, "team_old", issuer.issuerUrl);
      const authPath = join(home, ".fx", "auth.json");
      const before = readFileSync(authPath, "utf8");
      const r = await runFx(["login"], {
        env: {
          ...NO_GATEWAY_AUTH,
          HOME: home,
          FX_DISABLE_KEYCHAIN: "1",
          FX_NO_OPEN_BROWSER: "1",
          FX_OAUTH_CLIENT_ID: "test-client",
          FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
        },
      });
      expect(r.code).toBe(1);
      expect(r.stderr).toContain("Vercel teams could not be loaded");
      expect(readFileSync(authPath, "utf8")).toBe(before);
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  /** A gateway whose model list answers the new login's token with `reply`, and serves every other token. */
  function startGatewayAnsweringNewLogin(reply: () => Response | unknown[]) {
    const modelRequests: Array<{ authorization: string | null; teamId: string | null }> = [];
    const gateway = startFakeGateway([], {
      models: (request: Request) => {
        const authorization = request.headers.get("authorization");
        modelRequests.push({ authorization, teamId: new URL(request.url).searchParams.get("teamId") });
        if (authorization === "Bearer cli-login-token") return reply();
        return [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }];
      },
    });
    return { gateway, modelRequests };
  }

  /** A gateway whose model list answers the new login's token with `status`, and serves every other token. */
  function startGatewayRefusingNewLogin(status: number) {
    return startGatewayAnsweringNewLogin(() =>
      status === 200
        ? [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }]
        : Response.json({ error: { message: "Forbidden for this team" } }, { status }),
    );
  }

  /** A gateway that sends the headers of a model list and closes before the body ends, counting the requests. */
  async function startCutOffGateway() {
    let requests = 0;
    const server = createServer((socket) => {
      socket.once("data", () => {
        requests += 1;
        socket.end('HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 4096\r\n\r\n{"data":[{"id":');
      });
    });
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    const { port } = server.address() as { port: number };
    return { baseUrl: `http://127.0.0.1:${port}`, requests: () => requests, stop: () => server.close() };
  }

  /** An address where nothing listens, so each connection is refused. */
  async function refusedAddress() {
    const server = createServer();
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    const { port } = server.address() as { port: number };
    await new Promise<void>((resolve) => server.close(() => resolve()));
    return `http://127.0.0.1:${port}`;
  }

  function cliLoginEnv(home: string, issuerUrl: string, gatewayUrl: string) {
    return {
      ...NO_GATEWAY_AUTH,
      HOME: home,
      FX_DISABLE_KEYCHAIN: "1",
      FX_NO_OPEN_BROWSER: "1",
      FX_OAUTH_CLIENT_ID: "test-client",
      FX_TEST_OAUTH_ISSUER_URL: issuerUrl,
      FX_GATEWAY_BASE_URL: gatewayUrl,
    };
  }

  for (const refusal of [
    { name: "403", reply: () => Response.json({ error: { message: "Forbidden" } }, { status: 403 }), why: "the new login has no access to the team (HTTP 403)" },
    { name: "402", reply: () => Response.json({ error: { message: "Payment required" } }, { status: 402 }), why: "AI Gateway refused the team (HTTP 402)" },
    { name: "401", reply: () => Response.json({ error: { message: "Unauthorized" } }, { status: 401 }), why: "AI Gateway did not accept the new login for the team (HTTP 401)" },
    { name: "an empty model list", reply: () => [], why: "AI Gateway lists no models for the team" },
  ]) {
    test(`fx login vercel keeps the earlier login byte for byte when AI Gateway refuses the new login's team with ${refusal.name}, and says why`, async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-team-refused-")));
      const issuer = startCliLoginIssuer({ id: "team_denied", slug: "denied-team", name: "Denied Team" });
      const { gateway, modelRequests } = startGatewayAnsweringNewLogin(refusal.reply);
      try {
        writeSeededKeyedFxAuth(home, "team_old", issuer.issuerUrl);
        const before = fxLoginStoreSnapshot(home);
        const r = await runFx(["login"], { env: cliLoginEnv(home, issuer.issuerUrl, gateway.baseUrl) });
        expect(r.code).toBe(1);
        // Its entry, its credential, and the index's last key, byte for
        // byte, and no entry or credential for the new login.
        expect(fxLoginStoreSnapshot(home)).toEqual(before);
        expect(r.stdout).not.toContain("Signed in to Vercel.");
        expect(r.stderr).toBe(`fx login: Denied Team (denied-team) cannot use AI Gateway: ${refusal.why}. fx kept your earlier login.\n`);
        // fx asked about the new login's team with the new login before any save.
        expect(modelRequests).toEqual([{ authorization: "Bearer cli-login-token", teamId: "team_denied" }]);
        // The login fx did not save is signed out.
        expect(issuer.revocations.map((form) => form.token)).toContain("cli-refresh-token");
      } finally {
        gateway.stop();
        issuer.stop();
        rmSync(home, { recursive: true, force: true });
      }
    }, TIMEOUT);
  }

  test("fx login vercel leaves an old fx's one-login record in place and unchanged when AI Gateway refuses the new login's team", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-team-refused-old-")));
    const issuer = startCliLoginIssuer({ id: "team_denied", slug: "denied-team", name: "Denied Team" });
    const { gateway, modelRequests } = startGatewayRefusingNewLogin(403);
    try {
      writeSeededFxAuth(home, "team_old", issuer.issuerUrl);
      const r = await runFx(["login"], { env: cliLoginEnv(home, issuer.issuerUrl, gateway.baseUrl) });
      expect(r.code).toBe(1);
      expect(r.stderr).toBe("fx login: Denied Team (denied-team) cannot use AI Gateway: the new login has no access to the team (HTTP 403). fx kept your earlier login.\n");
      // The old record stays the old fx's, as it was, and the only login;
      // nothing of the new login is saved.
      expect(existsSync(join(home, ".fx", "auth.json"))).toBe(true);
      expect(lastFxLoginKey(home)).toBeNull();
      expect(oldFxRecord(home)).toMatchObject({
        issuer: issuer.issuerUrl,
        access_token: SEEDED_GATEWAY_TOKEN,
        refresh_token: "seeded-refresh-token",
        team_id: "team_old",
        team_slug: "vercel-labs",
      });
      const files = fxLoginStoreSnapshot(home);
      expect(Object.keys(files).filter((file) => file.startsWith("logins/"))).toEqual([]);
      expect(JSON.stringify(files)).not.toContain("cli-login-token");
      expect(JSON.stringify(files)).not.toContain("cli-refresh-token");
      expect(modelRequests).toEqual([{ authorization: "Bearer cli-login-token", teamId: "team_denied" }]);
      expect(issuer.revocations.map((form) => form.token)).toContain("cli-refresh-token");
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("fx login vercel keeps the earlier login when the new login's team needs its SAML sign-in, and sends that team no request", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-team-saml-")));
    const issuer = startCliLoginIssuer({ id: "team_saml", slug: "labs", name: "Labs", limited: true, limitedBy: ["scope"], saml: { enforced: true } });
    const { gateway, modelRequests } = startGatewayRefusingNewLogin(403);
    try {
      writeSeededKeyedFxAuth(home, "team_saml", issuer.issuerUrl);
      const before = fxLoginStoreSnapshot(home);
      const r = await runFx(["login"], { env: cliLoginEnv(home, issuer.issuerUrl, gateway.baseUrl) });
      expect(r.code).toBe(1);
      expect(fxLoginStoreSnapshot(home)).toEqual(before);
      expect(r.stderr).toBe(
        "fx login: Labs (labs) needs its own SAML sign-in for the new login, so fx kept your earlier login. Choose the team in the /login team list of fx to sign in to it.\n",
      );
      expect(modelRequests).toEqual([]);
      expect(issuer.revocations.map((form) => form.token)).toContain("cli-refresh-token");
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  /** Runs `fx login` with a saved login and `gatewayUrl` as AI Gateway, and checks that fx kept the saved login, signed out the new one, and said `stderr`. */
  async function expectEarlierLoginKept(gatewayUrl: string, stderr: string) {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-team-unchecked-")));
    const issuer = startCliLoginIssuer({ id: "team_busy", slug: "busy-team", name: "Busy Team" });
    try {
      writeSeededKeyedFxAuth(home, "team_old", issuer.issuerUrl);
      const before = fxLoginStoreSnapshot(home);
      const r = await runFx(["login"], { env: cliLoginEnv(home, issuer.issuerUrl, gatewayUrl) });
      expect({ code: r.code, stderr: r.stderr }).toEqual({ code: 1, stderr });
      expect(fxLoginStoreSnapshot(home)).toEqual(before);
      expect(r.stdout).not.toContain("Signed in to Vercel.");
      expect(issuer.revocations.map((form) => form.token)).toContain("cli-refresh-token");
    } finally {
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }

  const NOT_ANSWERED =
    "fx login: fx could not check Busy Team (busy-team) for the new login: AI Gateway did not answer, or fx could not read its answer, so fx kept your earlier login. Try fx login again later.\n";

  for (const status of [429, 503]) {
    test(`fx login vercel keeps the earlier login when AI Gateway answers the new login's team check with ${status} on every try`, async () => {
      const { gateway, modelRequests } = startGatewayRefusingNewLogin(status);
      try {
        await expectEarlierLoginKept(
          gateway.baseUrl,
          `fx login: fx could not check Busy Team (busy-team) for the new login: AI Gateway answered HTTP ${status} on every try, so fx kept your earlier login. Try fx login again later.\n`,
        );
        // Both tries of the check, and no model list after it.
        expect(modelRequests).toEqual([
          { authorization: "Bearer cli-login-token", teamId: "team_busy" },
          { authorization: "Bearer cli-login-token", teamId: "team_busy" },
        ]);
      } finally {
        gateway.stop();
      }
    }, TIMEOUT);
  }

  test("fx login vercel keeps the earlier login when the new login's team check gets a model list fx cannot read", async () => {
    const { gateway, modelRequests } = startGatewayAnsweringNewLogin(
      () => new Response("not json", { status: 200, headers: { "content-type": "application/json" } }),
    );
    try {
      await expectEarlierLoginKept(gateway.baseUrl, NOT_ANSWERED);
      expect(modelRequests).toHaveLength(2);
    } finally {
      gateway.stop();
    }
  }, TIMEOUT);

  test("fx login vercel keeps the earlier login when the new login's team check gets a cut-off model list", async () => {
    const gateway = await startCutOffGateway();
    try {
      await expectEarlierLoginKept(gateway.baseUrl, NOT_ANSWERED);
      expect(gateway.requests()).toBe(2);
    } finally {
      gateway.stop();
    }
  }, TIMEOUT);

  test("fx login vercel keeps the earlier login when AI Gateway refuses the connection for the new login's team check", async () => {
    await expectEarlierLoginKept(await refusedAddress(), NOT_ANSWERED);
  }, TIMEOUT);

  /** A gateway that takes each model list request and never answers it, so a team check waits until fx stops it. */
  async function startHeldGateway() {
    const sockets: import("node:net").Socket[] = [];
    let held!: () => void;
    const firstRequest = new Promise<void>((resolve) => (held = resolve));
    const server = createServer((socket) => {
      sockets.push(socket);
      socket.once("data", () => held());
    });
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    const { port } = server.address() as { port: number };
    return {
      baseUrl: `http://127.0.0.1:${port}`,
      firstRequest,
      stop() {
        for (const socket of sockets) socket.destroy();
        server.close();
      },
    };
  }

  /** Checks that fx kept the saved login byte for byte and kept the new login to revoke later, unsaved and unrevoked. */
  function expectEarlierLoginKeptAndNewKeptToRevoke(home: string, before: Record<string, string>, issuer: { issuerUrl: string; revocations: RevocationForm[] }) {
    expect(fxLoginStoreSnapshot(home)).toEqual(before);
    expectKeptUnsavedLogin(home, { refreshToken: "cli-refresh-token", accessToken: "cli-login-token", issuerUrl: issuer.issuerUrl });
    expect(issuer.revocations).toEqual([]);
  }

  for (const stop of [
    { signal: "SIGINT", code: 130, name: "Ctrl+C" },
    { signal: "SIGHUP", code: 129, name: "a hang-up signal" },
  ] as const) {
    test(`${stop.name} during the new login's team check keeps the earlier login, keeps the new one to revoke, and exits ${stop.code}`, async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-team-signal-")));
      const issuer = startCliLoginIssuer({ id: "team_held", slug: "held-team", name: "Held Team" });
      const gateway = await startHeldGateway();
      writeSeededKeyedFxAuth(home, "team_old", issuer.issuerUrl);
      const before = fxLoginStoreSnapshot(home);
      const fx = bunSpawnFx(["login"], {
        cwd: home,
        env: fxChildEnv({ ...cliLoginEnv(home, issuer.issuerUrl, gateway.baseUrl), FX_SOUND: "0" }),
        stdin: "ignore",
        stdout: "pipe",
        stderr: "pipe",
      });
      try {
        await gateway.firstRequest;
        process.kill(fx.pid, stop.signal);
        const [code, stdout, stderr] = await Promise.all([fx.exited, new Response(fx.stdout).text(), new Response(fx.stderr).text()]);
        expect({ code, signal: fx.signalCode ?? null, stderr }).toEqual({ code: stop.code, signal: null, stderr: "" });
        expect(stdout).not.toContain("Signed in to Vercel.");
        expectEarlierLoginKeptAndNewKeptToRevoke(home, before, issuer);
      } finally {
        fx.kill("SIGKILL");
        gateway.stop();
        issuer.stop();
        rmSync(home, { recursive: true, force: true });
      }
    }, TIMEOUT);
  }

  test("a terminal that hangs up during the new login's team check keeps the earlier login, keeps the new one to revoke, and exits 129", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-team-pty-hangup-")));
    const dir = join(home, "pty");
    mkdirSync(dir);
    const issuer = startCliLoginIssuer({ id: "team_held", slug: "held-team", name: "Held Team" });
    const gateway = await startHeldGateway();
    let pty: PtySession | null = null;
    try {
      writeSeededKeyedFxAuth(home, "team_old", issuer.issuerUrl);
      const before = fxLoginStoreSnapshot(home);
      pty = await PtySession.launch({
        bin: FX_BIN,
        args: ["login", "vercel"],
        env: {
          HOME: home,
          PATH: process.env.PATH ?? "",
          TERM: "xterm-256color",
          FX_SOUND: "0",
          FX_DISABLE_KEYCHAIN: "1",
          FX_NO_OPEN_BROWSER: "1",
          FX_OAUTH_CLIENT_ID: "test-client",
          FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
        },
        cwd: home,
        dir,
      });
      await gateway.firstRequest;
      pty.hangUp();
      expect(await pty.waitForExit(10_000)).toEqual({ code: 129, signal: null });
      expect(pty.stderr()).toBe("");
      expectEarlierLoginKeptAndNewKeptToRevoke(home, before, issuer);
    } finally {
      await pty?.dispose();
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("fx login vercel keeps the earlier login when Vercel lists no team for the new login", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-no-team-")));
    const issuer = startCliLoginIssuer({ id: "team_none", slug: "none", name: "None" }, { noTeams: true });
    const { gateway, modelRequests } = startGatewayRefusingNewLogin(200);
    try {
      writeSeededKeyedFxAuth(home, "team_old", issuer.issuerUrl);
      const before = fxLoginStoreSnapshot(home);
      const r = await runFx(["login"], { env: cliLoginEnv(home, issuer.issuerUrl, gateway.baseUrl) });
      expect({ code: r.code, stderr: r.stderr }).toEqual({ code: 1, stderr: "fx login: Vercel lists no team for the new login, so fx kept your earlier login.\n" });
      expect(fxLoginStoreSnapshot(home)).toEqual(before);
      expect(modelRequests).toEqual([]);
      expect(issuer.revocations.map((form) => form.token)).toContain("cli-refresh-token");
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("fx login vercel makes the new login the last choice when AI Gateway serves the new login's team, and the earlier team keeps its login", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-team-served-")));
    const issuer = startCliLoginIssuer({ id: "team_new", slug: "new-team", name: "New Team" });
    const { gateway, modelRequests } = startGatewayRefusingNewLogin(200);
    try {
      writeSeededFxAuth(home, "team_old", issuer.issuerUrl);
      const r = await runFx(["login"], { env: cliLoginEnv(home, issuer.issuerUrl, gateway.baseUrl) });
      expect(r.code, r.stderr).toBe(0);
      expect(r.stdout).toContain("Signed in to Vercel.");
      // The new login is filed under its own team and chosen last; the old
      // record stays the old fx's, unchanged.
      expect(lastFxLoginKey(home)).toBe("team_new");
      expect(storedKeyedFxLogin(home)).toMatchObject({ team_id: "team_new", access_token: "cli-login-token" });
      expect(oldFxRecord(home)).toMatchObject({ team_id: "team_old", access_token: SEEDED_GATEWAY_TOKEN });
      expect(issuer.revocations.map((form) => form.token)).not.toContain("cli-refresh-token");
      expect(modelRequests.length).toBeGreaterThanOrEqual(1);
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("fx login vercel with a gateway endpoint set saves the new login as the last choice without a team check, and says the endpoint is in use", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-endpoint-")));
    const issuer = startCliLoginIssuer({ id: "team_new", slug: "new-team", name: "New Team" });
    const { gateway, modelRequests } = startGatewayRefusingNewLogin(200);
    try {
      writeSeededFxAuth(home, "team_old", issuer.issuerUrl);
      chmodSync(join(home, ".fx"), 0o700);
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ gateway_endpoint: { base_url: gateway.baseUrl, key_file: "endpoint.key" } }) + "\n",
        { mode: 0o600 },
      );
      writeFileSync(join(home, ".fx", "endpoint.key"), "vck_endpoint_secret\n", { mode: 0o600 });
      const r = await runFx(["login"], { env: cliLoginEnv(home, issuer.issuerUrl, gateway.baseUrl) });
      expect({ code: r.code, stderr: r.stderr }).toEqual({ code: 0, stderr: "" });
      expect(r.stdout).toContain("Signed in to Vercel.");
      expect(r.stdout).toContain("A gateway endpoint in ~/.fx/settings.json is in use; this sign-in applies once it is removed.\n");
      // While the endpoint is set, the login goes to no Gateway address, so no
      // team is checked and the new login is saved for when it is removed.
      expect(lastFxLoginKey(home)).toBe("team_new");
      expect(storedKeyedFxLogin(home)).toMatchObject({ team_id: "team_new", access_token: "cli-login-token" });
      expect(issuer.revocations).toEqual([]);
      expect(modelRequests.filter((request) => request.authorization === "Bearer cli-login-token")).toEqual([]);
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("a first fx login vercel saves its login when AI Gateway refuses its team, as no other login is lost", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-login-first-refused-")));
    const issuer = startCliLoginIssuer({ id: "team_denied", slug: "denied-team", name: "Denied Team" });
    const { gateway } = startGatewayRefusingNewLogin(403);
    try {
      const r = await runFx(["login"], { env: cliLoginEnv(home, issuer.issuerUrl, gateway.baseUrl) });
      expect(r.code).toBe(1);
      expect(lastFxLoginKey(home)).toBe("team_denied");
      expect(storedKeyedFxLogin(home)).toMatchObject({ team_id: "team_denied", access_token: "cli-login-token" });
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("fx teams confirms active Token Pass with remaining credit", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-teams-tp-active-")));
    const issuer = startCliLoginIssuer({ id: "team_tp", slug: "tp-team", name: "Token Pass Team" });
    const gateway = startFakeGateway([], {
      models: () => [
        { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
        { id: "deepseek/deepseek-v4.1-flash", type: "language", tags: ["tool-use"], token_pass: true },
      ],
      usage: (url) => {
        if (url.pathname !== "/coding-agent/v1/credits") return null;
        return Response.json({
          balance: "12.50",
          token_pass: { remaining: "79.92906", resets_at: "2026-12-05T08:00:00.000Z" },
        });
      },
    });
    const env = {
      ...NO_GATEWAY_AUTH,
      HOME: home,
      FX_DISABLE_KEYCHAIN: "1",
      FX_NO_OPEN_BROWSER: "1",
      FX_OAUTH_CLIENT_ID: "test-client",
      FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
    };
    try {
      const login = await runFx(["login"], { env });
      expect(login.code).toBe(0);
      const teams = await runFx(["teams"], { env });
      expect(teams.code).toBe(0);
      expect(teams.stdout).toContain("Vercel Token Pass is active ($79.93 remaining).\n");
      expect(teams.stdout).not.toContain("Get Vercel Token Pass");
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("fx teams says when it switches new chats back to AI Gateway and stays quiet when it does not", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-teams-switch-")));
    const issuer = startCliLoginIssuer({ id: "team_sw", slug: "sw-team", name: "Switch Team" });
    const gateway = startFakeGateway([]);
    const env = {
      ...NO_GATEWAY_AUTH,
      HOME: home,
      FX_DISABLE_KEYCHAIN: "1",
      FX_NO_OPEN_BROWSER: "1",
      FX_OAUTH_CLIENT_ID: "test-client",
      FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
    };
    try {
      const login = await runFx(["login"], { env });
      expect(login.code).toBe(0);
      const settingsPath = join(home, ".fx", "settings.json");
      const settings = JSON.parse(readFileSync(settingsPath, "utf8"));
      settings.provider = "google";
      writeFileSync(settingsPath, JSON.stringify(settings) + "\n", { mode: 0o600 });

      const switched = await runFx(["teams"], { env });
      expect(switched.code).toBe(0);
      expect(switched.stdout).toContain("New chats now use Vercel AI Gateway with ");
      expect(switched.stdout).toContain("To go back, run fx provider google.\n");

      const again = await runFx(["teams"], { env });
      expect(again.code).toBe(0);
      expect(again.stdout).not.toContain("New chats now use");
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("fx teams draws escape bytes in the model it switches new chats to as text", async () => {
    const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-cli-teams-switch-safe-")));
    const issuer = startCliLoginIssuer({ id: "team_sw", slug: "sw-team", name: "Switch Team" });
    // The catalog's only model, with a C1 CSI and a BiDi override. fx
    // refuses to save a model id with an ASCII control byte.
    const gateway = startFakeGateway([], {
      models: [{ id: "acme/x\u009b31m\u202ey", type: "language", tags: ["tool-use"] }],
    });
    const env = {
      ...NO_GATEWAY_AUTH,
      HOME: home,
      FX_DISABLE_KEYCHAIN: "1",
      FX_NO_OPEN_BROWSER: "1",
      FX_OAUTH_CLIENT_ID: "test-client",
      FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
    };
    try {
      const login = await runFx(["login"], { env });
      expect(login.code, `stdout: ${login.stdout}\nstderr: ${login.stderr}`).toBe(0);
      const settingsPath = join(home, ".fx", "settings.json");
      const settings = JSON.parse(readFileSync(settingsPath, "utf8"));
      settings.provider = "google";
      writeFileSync(settingsPath, JSON.stringify(settings) + "\n", { mode: 0o600 });

      const switched = await runFx(["teams"], { env });
      expect(switched.code, `stdout: ${switched.stdout}\nstderr: ${switched.stderr}`).toBe(0);
      expect(switched.stdout).toContain(
        "New chats now use Vercel AI Gateway with acme/x\\u{009b}31m\\u{202e}y. To go back, run fx provider google.\n",
      );
      for (const raw of ["\u009b", "\u202e"]) expect(switched.stdout).not.toContain(raw);
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test(
    "fx ask --model names the requested model in turn context and keeps the stable prefix unchanged",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace);
      const modelA = "openai/gpt-5.5";
      const modelB = "anthropic/claude-opus-4.6";
      const modelC = "anthropic/claude-sonnet-4.6";
      const gateway = startFakeGateway([
        fakeGatewayFinalText("ASK_MODEL_A_OK"),
        fakeGatewayFinalText("ASK_MODEL_B_OK"),
        fakeGatewayFinalText("ASK_MODEL_C_OK"),
      ], {
        models: [
          { id: modelA, type: "language", tags: ["tool-use"] },
          { id: modelB, type: "language", tags: ["tool-use"] },
          { id: modelC, type: "language", tags: ["tool-use"] },
        ],
      });
      try {
        const env = {
          AI_GATEWAY_API_KEY: "fake-ask-model-id-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };
        const askA = await runFx(["ask", "--json", "--no-save", "--model", modelA, "Which model are you?"], {
          cwd: workspace,
          env,
          timeoutMs: TIMEOUT,
        });
        expect(askA.code, askA.stderr).toBe(0);
        const askB = await runFx(["ask", "--json", "--no-save", "--model", modelB, "Which model are you?"], {
          cwd: workspace,
          env,
          timeoutMs: TIMEOUT,
        });
        expect(askB.code, askB.stderr).toBe(0);
        const askC = await runFx(["ask", "--json", "--no-save", "--model", modelC, "Which model are you?"], {
          cwd: workspace,
          env,
          timeoutMs: TIMEOUT,
        });
        expect(askC.code, askC.stderr).toBe(0);
        expect(gateway.requests).toHaveLength(3);

        const reqA = JSON.parse(gateway.requests[0]!.body) as { prompt: Array<{ role: string; content: unknown; providerOptions?: unknown }> };
        const reqB = JSON.parse(gateway.requests[1]!.body) as { prompt: Array<{ role: string; content: unknown; providerOptions?: unknown }> };
        const reqC = JSON.parse(gateway.requests[2]!.body) as { prompt: Array<{ role: string; content: unknown; providerOptions?: unknown }> };
        const sysText = (content: unknown) => typeof content === "string" ? content : JSON.stringify(content);
        const turnIdxA = reqA.prompt.findIndex((m) => m.role === "system" && sysText(m.content).includes("<fx-turn-context>"));
        const turnIdxB = reqB.prompt.findIndex((m) => m.role === "system" && sysText(m.content).includes("<fx-turn-context>"));
        const turnIdxC = reqC.prompt.findIndex((m) => m.role === "system" && sysText(m.content).includes("<fx-turn-context>"));
        expect(turnIdxA).toBeGreaterThan(0);
        expect(turnIdxB).toBe(turnIdxA);
        expect(turnIdxC).toBe(turnIdxA);

        const turnA = sysText(reqA.prompt[turnIdxA]!.content);
        const turnB = sysText(reqB.prompt[turnIdxB]!.content);
        const turnC = sysText(reqC.prompt[turnIdxC]!.content);
        expect(turnA).toMatch(new RegExp(`date_utc: \\d{4}-\\d{2}-\\d{2}\\nmodel: ${modelA}\\n`));
        expect(turnB).toMatch(new RegExp(`date_utc: \\d{4}-\\d{2}-\\d{2}\\nmodel: ${modelB}\\n`));
        expect(turnC).toMatch(new RegExp(`date_utc: \\d{4}-\\d{2}-\\d{2}\\nmodel: ${modelC}\\n`));
        // The stable prefix text before <fx-turn-context> stays identical across model families,
        // and within the same caching family even the cache breakpoints stay byte-for-byte identical.
        expect(reqB.prompt.slice(0, turnIdxB).map((m) => m.content)).toEqual(reqA.prompt.slice(0, turnIdxA).map((m) => m.content));
        expect(JSON.stringify(reqC.prompt.slice(0, turnIdxC))).toBe(JSON.stringify(reqB.prompt.slice(0, turnIdxB)));
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask reports its version and channel without prescribing a product or release workflow",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace);
      const gateway = startFakeGateway([fakeGatewayFinalText("ASK_VERSION_OK")]);
      try {
        const ask = await runFx(["ask", "--json", "--no-save", "Explain this project's release process."], {
          cwd: workspace,
          env: {
            AI_GATEWAY_API_KEY: "fake-ask-version-key",
            VERCEL_OIDC_TOKEN: undefined,
            HOME: home,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_DISABLE_KEYCHAIN: "1",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          },
          timeoutMs: TIMEOUT,
        });
        expect(ask.code, ask.stderr).toBe(0);
        expect(gateway.requests).toHaveLength(1);

        const request = JSON.parse(gateway.requests[0]!.body) as { prompt: Array<{ role: string; content: unknown }> };
        const system = request.prompt
          .filter((message) => message.role === "system")
          .map((message) => (typeof message.content === "string" ? message.content : JSON.stringify(message.content)))
          .join("\n");
        expect(system).toContain(`<fx-turn-context>\nfx_version: ${expectedBuild().version}\nfx_channel: ${buildChannel}\nworkspace_root: `);
        expect(system).toContain("Check versions when they matter");
        expect(system).toContain("For help using fx, consult https://fx.sh/llms.txt when needed.");
        expect(system).not.toContain("fetch https://fx.sh/llms.txt first");
        expect(system).not.toContain("fx upgrade --channel dev");
        expect(system).not.toContain("patch, minor and major");
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );
});

describe("fx ask --json recovery", () => {
  test(
    "fx ask --json reports recovery.attempt and partial across content-filter outcomes",
    async () => {
      const sseContentFilter = (partialText?: string) =>
        fakeGatewaySse([
          ...(partialText ? [{ type: "text-delta", id: "t_cf", delta: partialText }] : []),
          { type: "finish", finishReason: { unified: "content-filter", raw: "content_filter" } },
        ]);

      // (a) blocked 4 times before output: attempt 4, no partial field
      {
        const home = createIsolatedTestHome();
        const workspace = join(home, "workspace");
        mkdirSync(workspace, { recursive: true });
        const gateway = startFakeGateway([
          sseContentFilter(),
          sseContentFilter(),
          sseContentFilter(),
          sseContentFilter(),
        ]);
        try {
          const env = {
            AI_GATEWAY_API_KEY: "fake-cf-a-key",
            VERCEL_OIDC_TOKEN: undefined,
            HOME: home,
            FX_MODEL: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          };
          const res = await runFx(["ask", "--json", "--no-save", "blocked 4x"], { cwd: workspace, env, timeoutMs: TIMEOUT });
          expect(res.code).toBe(1);
          const json = JSON.parse(res.stdout);
          expect(json.exit_code).toBe(1);
          expect(json.output).toBe("");
          expect(json.final_output).toBe("");
          expect(json.error).toBe("ModelError");
          expect(json.recovery).toMatchObject({ state: "failed", attempt: 4, cause: "content_filter" });
          expect("partial" in json).toBe(false);
        } finally {
          gateway.stop();
          cleanupIsolatedTestHome(home);
        }
      }

      // (b) partial text on all 4: attempt 4, "partial": true, exit 1 (both --json and --stream-events)
      {
        const home = createIsolatedTestHome();
        const workspace = join(home, "workspace");
        mkdirSync(workspace, { recursive: true });
        const gateway = startFakeGateway([
          sseContentFilter("PARTIAL_1 "),
          sseContentFilter("PARTIAL_2 "),
          sseContentFilter("PARTIAL_3 "),
          sseContentFilter("PARTIAL_4"),
          sseContentFilter("PARTIAL_1 "),
          sseContentFilter("PARTIAL_2 "),
          sseContentFilter("PARTIAL_3 "),
          sseContentFilter("PARTIAL_4"),
        ]);
        try {
          const env = {
            AI_GATEWAY_API_KEY: "fake-cf-b-key",
            VERCEL_OIDC_TOKEN: undefined,
            HOME: home,
            FX_MODEL: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          };
          const res = await runFx(["ask", "--json", "--no-save", "partial 4x"], { cwd: workspace, env, timeoutMs: TIMEOUT });
          expect(res.code).toBe(1);
          const json = JSON.parse(res.stdout);
          expect(json.exit_code).toBe(1);
          expect(json.output).toBe("PARTIAL_4");
          expect(json.final_output).toBe("");
          expect(json.partial).toBe(true);
          expect(json.error).toBe("ModelError");
          expect(json.recovery).toMatchObject({ state: "failed", attempt: 4, cause: "content_filter" });

          const streamRes = await runFx(["ask", "--stream-events", "--no-save", "partial 4x"], { cwd: workspace, env, timeoutMs: TIMEOUT });
          expect(streamRes.code).toBe(1);
          const streamLines = streamRes.stdout.trimEnd().split("\n");
          expect(streamLines).toHaveLength(2);
          expect(JSON.parse(streamLines[0]!).type).toBe("turn_start");
          const resultLine = streamLines[1]!;
          expect(resultLine.startsWith('{"type":"result",')).toBe(true);
          expect(`{${resultLine.slice('{"type":"result",'.length)}\n`).toBe(res.stdout);
          expect(JSON.parse(resultLine)).toMatchObject({
            type: "result",
            exit_code: 1,
            output: "PARTIAL_4",
            final_output: "",
            partial: true,
            error: "ModelError",
            recovery: { state: "failed", attempt: 4, cause: "content_filter" },
          });
        } finally {
          gateway.stop();
          cleanupIsolatedTestHome(home);
        }
      }

      // (c) partial then a good resend: exit 0, no partial field, recovery recovered
      {
        const home = createIsolatedTestHome();
        const workspace = join(home, "workspace");
        mkdirSync(workspace, { recursive: true });
        const gateway = startFakeGateway([
          sseContentFilter("PARTIAL_BEFORE_RECOVERY "),
          fakeGatewayFinalText("CLEAN_FINAL_ANSWER"),
        ]);
        try {
          const env = {
            AI_GATEWAY_API_KEY: "fake-cf-c-key",
            VERCEL_OIDC_TOKEN: undefined,
            HOME: home,
            FX_MODEL: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          };
          const res = await runFx(["ask", "--json", "--no-save", "partial then recovered"], { cwd: workspace, env, timeoutMs: TIMEOUT });
          expect(res.code, res.stderr).toBe(0);
          const json = JSON.parse(res.stdout);
          expect(json.exit_code).toBe(0);
          expect(json.output).toBe("CLEAN_FINAL_ANSWER");
          expect(json.final_output).toBe("CLEAN_FINAL_ANSWER");
          expect("partial" in json).toBe(false);
          expect(json.recovery).toMatchObject({ state: "recovered", attempt: 2, cause: "content_filter" });
        } finally {
          gateway.stop();
          cleanupIsolatedTestHome(home);
        }
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --json reports recovery.attempt for unsafe no-retry tool reconciliation",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace, { recursive: true });
      const gateway = startFakeGateway([
        fakeGatewaySse([
          {
            type: "tool-call",
            toolCallId: "provider_publish_unsafe_1",
            toolName: "provider_publish",
            input: { target: "prod" },
            providerExecuted: true,
          },
          { type: "finish", finishReason: { unified: "error", raw: "provider_error" } },
        ]),
        fakeGatewaySse([
          { type: "finish", finishReason: { unified: "error", raw: "MALFORMED_FUNCTION_CALL" } },
        ]),
      ]);
      try {
        const env = {
          AI_GATEWAY_API_KEY: "fake-unsafe-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };
        const res = await runFx(["ask", "--json", "--no-save", "unsafe reconciliation"], { cwd: workspace, env, timeoutMs: TIMEOUT });
        expect(res.code).toBe(1);
        const json = JSON.parse(res.stdout);
        expect(json.exit_code).toBe(1);
        expect(json.recovery).toMatchObject({
          state: "failed",
          attempt: 2,
          cause: "server",
          message: "⚠ Tool state needs review · malformed tool call during reconciliation · context preserved",
        });
        expect("partial" in json).toBe(false);
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --json after HTTP 400 with no model text has no partial field",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace, { recursive: true });
      const gateway = startFakeGateway([
        new Response(
          JSON.stringify({
            error: {
              type: "invalid_request_error",
              message: "bad request fixture",
            },
          }),
          {
            status: 400,
            headers: { "content-type": "application/json" },
          },
        ),
      ]);
      try {
        const env = {
          AI_GATEWAY_API_KEY: "fake-http-400-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };
        const res = await runFx(["ask", "--json", "--no-save", "http 400"], { cwd: workspace, env, timeoutMs: TIMEOUT });
        expect(res.code).toBe(1);
        const json = JSON.parse(res.stdout);
        expect(json.exit_code).toBe(1);
        expect(json.output).toContain("HTTP 400");
        expect(json.final_output).toBe("");
        expect("partial" in json).toBe(false);
        expect(gateway.requests).toHaveLength(1);
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --json keeps an unreplaced restarted preview and sets partial when the final content-filter block has no text",
    async () => {
      const sseContentFilter = (partialText?: string) =>
        fakeGatewaySse([
          ...(partialText ? [{ type: "text-delta", id: "t_cf", delta: partialText }] : []),
          { type: "finish", finishReason: { unified: "content-filter", raw: "content_filter" } },
        ]);
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace, { recursive: true });
      const gateway = startFakeGateway([
        sseContentFilter("OBSOLETE_PREVIEW "),
        sseContentFilter("OBSOLETE_PREVIEW "),
        sseContentFilter("OBSOLETE_PREVIEW "),
        sseContentFilter(),
        sseContentFilter("OBSOLETE_PREVIEW "),
        sseContentFilter("OBSOLETE_PREVIEW "),
        sseContentFilter("OBSOLETE_PREVIEW "),
        sseContentFilter(),
      ]);
      try {
        const env = {
          AI_GATEWAY_API_KEY: "fake-cf-empty-last-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };
        const res = await runFx(["ask", "--json", "--no-save", "restarted then empty"], { cwd: workspace, env, timeoutMs: TIMEOUT });
        expect(res.code).toBe(1);
        const json = JSON.parse(res.stdout);
        expect(json.exit_code).toBe(1);
        expect(json.output).toBe("OBSOLETE_PREVIEW ");
        expect(json.final_output).toBe("");
        expect(json.partial).toBe(true);
        expect(json.error).toBe("ModelError");
        expect(json.recovery).toMatchObject({ state: "failed", attempt: 4, cause: "content_filter" });

        const streamRes = await runFx(["ask", "--stream-events", "--no-save", "restarted then empty"], { cwd: workspace, env, timeoutMs: TIMEOUT });
        expect(streamRes.code).toBe(1);
        const streamLines = streamRes.stdout.trimEnd().split("\n");
        expect(streamLines).toHaveLength(2);
        const resultLine = streamLines[1]!;
        expect(`{${resultLine.slice('{"type":"result",'.length)}\n`).toBe(res.stdout);
        const streamJson = JSON.parse(resultLine);
        expect(streamJson.output).toBe("OBSOLETE_PREVIEW ");
        expect(streamJson.partial).toBe(true);
        expect(streamJson.recovery).toMatchObject({ state: "failed", attempt: 4, cause: "content_filter" });
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --json keeps an unreplaced restarted preview and sets partial when the retry fails with HTTP 400",
    async () => {
      const sseContentFilter = (partialText?: string) =>
        fakeGatewaySse([
          ...(partialText ? [{ type: "text-delta", id: "t_cf", delta: partialText }] : []),
          { type: "finish", finishReason: { unified: "content-filter", raw: "content_filter" } },
        ]);
      const badRequest = () =>
        new Response(
          JSON.stringify({
            error: {
              type: "invalid_request_error",
              message: "bad request fixture",
            },
          }),
          {
            status: 400,
            headers: { "content-type": "application/json" },
          },
        );
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace, { recursive: true });
      const gateway = startFakeGateway([
        sseContentFilter("OBSOLETE_PREVIEW "),
        badRequest(),
        sseContentFilter("OBSOLETE_PREVIEW "),
        badRequest(),
      ]);
      try {
        const env = {
          AI_GATEWAY_API_KEY: "fake-cf-then-400-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };
        const res = await runFx(["ask", "--json", "--no-save", "restarted then http 400"], { cwd: workspace, env, timeoutMs: TIMEOUT });
        expect(res.code).toBe(1);
        const json = JSON.parse(res.stdout);
        expect(json.exit_code).toBe(1);
        expect(json.output).toContain("OBSOLETE_PREVIEW ");
        expect(json.output).toContain("HTTP 400");
        expect(json.final_output).toBe("");
        expect(json.partial).toBe(true);

        const streamRes = await runFx(["ask", "--stream-events", "--no-save", "restarted then http 400"], { cwd: workspace, env, timeoutMs: TIMEOUT });
        expect(streamRes.code).toBe(1);
        const streamLines = streamRes.stdout.trimEnd().split("\n");
        expect(streamLines).toHaveLength(2);
        const resultLine = streamLines[1]!;
        expect(`{${resultLine.slice('{"type":"result",'.length)}\n`).toBe(res.stdout);
        const streamJson = JSON.parse(resultLine);
        expect(streamJson.output).toContain("OBSOLETE_PREVIEW ");
        expect(streamJson.partial).toBe(true);
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );
});

describe("fx session --id bidi escaping", () => {
  test("escapes bidi formatting controls while keeping directional marks and emoji joiners across fixed-seed messages", async () => {
    const home = createIsolatedTestHome("session-bidi");
    const ws = mkdtempSync(join(tmpdir(), "fx-session-bidi-ws-"));
    const traceLog = join(home, "trace.log");
    const forbidden = ["\u202a", "\u202b", "\u202c", "\u202d", "\u202e", "\u2066", "\u2067", "\u2068", "\u2069"];
    const replies: string[] = [
      "safe \u202etxet\u202c \u2066iso\u2069 mark\u200f emoji\u{1f469}\u200d\u{1f4bb} \u0645\u0631\u062d\u0628\u0627 \u05e9\u05dc\u05d5\u05dd",
    ];
    let seed = 0x74600022;
    const next = () => {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      return seed;
    };
    const parts = [...forbidden, "\u061c", "\u200e", "\u200f", "\u{1f469}\u200d\u{1f4bb}", "ok", "123"];
    for (let i = 0; i < 19; i++) {
      let s = `m${i}_`;
      for (let j = 0; j < 8; j++) s += parts[next() % parts.length]!;
      s += forbidden[i % forbidden.length]!;
      replies.push(s);
    }
    const gateway = startFakeGateway(replies.map((r) => fakeGatewayFinalText(r)));
    try {
      const env = {
        HOME: home,
        FX_SOUND: "0",
        FX_TRACE_LOG: traceLog,
        AI_GATEWAY_API_KEY: "test-bidi-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: gateway.model,
      };
      for (let i = 0; i < replies.length; i++) {
        const ask = await runFx(["ask", "--json", `p${i} \u202ex`], { cwd: ws, env });
        expect(ask.code, `i=${i} stderr=${ask.stderr} trace=${traceLog}`).toBe(0);
        const sid = JSON.parse(ask.stdout).session_id as string;
        const sess = await runFx(["session", "--id", sid], { cwd: ws, env });
        expect(sess.code, `i=${i} stderr=${sess.stderr}`).toBe(0);
        for (const ch of forbidden) {
          expect(sess.stdout.includes(ch), `i=${i} leaked U+${ch.codePointAt(0)!.toString(16)}`).toBe(false);
        }
        expect(sess.stdout, `i=${i}`).toContain("\\u{202e}");
        if (i === 0) {
          expect(sess.stdout).toContain("safe \\u{202e}txet\\u{202c} \\u{2066}iso\\u{2069} mark\u200f emoji\u{1f469}\u200d\u{1f4bb}");
        }
      }
    } finally {
      gateway.stop();
      rmSync(ws, { recursive: true, force: true });
      cleanupIsolatedTestHome(home);
    }
  }, 60_000);

  test("fx ask on a PTY keeps directional-mark entities decoded while leaving &#x202e; literal", async () => {
    const home = createIsolatedTestHome("ask-bidi-entities");
    const ws = mkdtempSync(join(tmpdir(), "fx-ask-bidi-entities-ws-"));
    const ptyDir = join(home, "pty");
    mkdirSync(ptyDir);
    const traceLog = join(home, "trace.log");
    const reply = "safe \u202etxet\u202c html&#x202e;h ent&#x200f;m dec&#8207;k lrm&#x200e;a alm&#x061c;b";
    const gateway = startFakeGateway([fakeGatewayFinalText(reply)]);
    let pty: PtySession | null = null;
    try {
      pty = await PtySession.launch({
        bin: FX_BIN,
        args: ["ask", "--no-save", "--no-color", "hi"],
        cwd: ws,
        dir: ptyDir,
        cols: 120,
        rows: 30,
        env: {
          HOME: home,
          PATH: "/usr/bin:/bin",
          TERM: "xterm-256color",
          FX_SOUND: "0",
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_NO_OPEN_BROWSER: "1",
          FX_TRACE_LOG: traceLog,
          AI_GATEWAY_API_KEY: "test-bidi-key",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
        },
      });
      const exit = await pty.waitForExit(15_000);
      expect(exit, `trace: ${traceLog} stderr: ${pty.stderr()}`).toEqual({ code: 0, signal: null });
      await pty.waitForOutput((o) => o.includes("alm"), 5_000);
      // Strip ANSI CSI/OSC sequences so cursor positioning never splits a token.
      const shown = pty.output().replace(/\x1b(?:\[[0-9;?]*[A-Za-z]|\][^\x1b\x07]*(?:\x1b\\|\x07))/g, "");
      const ctx = `trace: ${traceLog} shown: ${JSON.stringify(shown)}`;
      expect(shown, ctx).toContain("safe \\u{202e}txet\\u{202c}");
      expect(shown, ctx).toContain("html&#x202e;h");
      expect(shown, ctx).toContain("ent\u200fm");
      expect(shown, ctx).toContain("dec\u200fk");
      expect(shown, ctx).toContain("lrm\u200ea");
      expect(shown, ctx).toContain("alm\u061cb");
      expect(shown, ctx).not.toContain("\u202e");
      expect(shown, ctx).not.toContain("\u202c");
      for (const literal of ["&#x200f;", "&#8207;", "&#x200e;", "&#x061c;"]) {
        expect(shown, ctx).not.toContain(literal);
      }
    } finally {
      if (pty) await pty.dispose();
      gateway.stop();
      rmSync(ws, { recursive: true, force: true });
      cleanupIsolatedTestHome(home);
    }
  }, 60_000);
});

describe("cli: ask stream events", () => {
  test(
    "fx ask --stream-events emits turn_start, tool_start, tool_end, result in order and keeps --json the same apart from tool call times",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(workspace, "hello.txt"), "hello from disk\n", "utf8");

      let step = 0;
      const gateway = startDynamicFakeGateway(async () => {
        step += 1;
        if (step % 2 === 1) {
          return fakeGatewaySse([
            {
              type: "tool-call",
              toolCallId: `call_read_${step}`,
              toolName: "read_file",
              input: { path: "hello.txt" },
            },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        return fakeGatewayFinalText("DONE_STREAM_EVENTS");
      });

      try {
        const env = {
          AI_GATEWAY_API_KEY: "fake-ask-stream-events-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };

        const streamed = await runFx(
          ["ask", "--stream-events", "--full-access", "--model", FAKE_GATEWAY_MODEL, "Read hello.txt"],
          { cwd: workspace, env, timeoutMs: TIMEOUT },
        );
        expect(streamed.code, streamed.stderr).toBe(0);
        const rawLines = streamed.stdout.trimEnd().split("\n");
        expect(rawLines).toHaveLength(4);
        const events = rawLines.map((line) => JSON.parse(line));

        expect(events[0].type).toBe("turn_start");
        expect(typeof events[0].session_id).toBe("string");
        expect(events[0].session_id.length).toBeGreaterThan(0);
        expect(events[0].model).toBe(FAKE_GATEWAY_MODEL);
        expect(events[0].provider).toBe("gateway");

        expect(events[1]).toEqual({
          type: "tool_start",
          call_id: "call_read_1",
          name: "read_file",
          target: "hello.txt",
          arguments: { path: "hello.txt" },
          started_at: expect.stringMatching(ISO_UTC_MS),
        });

        expect(events[2]).toEqual({
          type: "tool_end",
          call_id: "call_read_1",
          name: "read_file",
          status: "completed",
          ended_at: expect.stringMatching(ISO_UTC_MS),
          duration_ms: Date.parse(events[2].ended_at) - Date.parse(events[1].started_at),
        });

        expect(events[3].type).toBe("result");
        expect(events[3].exit_code).toBe(0);
        expect(events[3].final_output).toBe("DONE_STREAM_EVENTS");
        expect(events[3].session_id).toBe(events[0].session_id);
        expect(withoutCallDetails(events[3].tool_calls)).toEqual([{ name: "read_file", status: "success" }]);
        const streamedCall = events[3].tool_calls[0];
        expect(streamedCall.call_id).toBe("call_read_1");
        expect(streamedCall.started_at).toBe(events[1].started_at);
        expect(streamedCall.ended_at).toBe(events[2].ended_at);

        // --json output with --no-save is the same across runs, apart from
        // each tool call's times.
        step = 0;
        const jsonRunA = await runFx(
          ["ask", "--json", "--no-save", "--full-access", "--model", FAKE_GATEWAY_MODEL, "Read hello.txt"],
          { cwd: workspace, env, timeoutMs: TIMEOUT },
        );
        expect(jsonRunA.code, jsonRunA.stderr).toBe(0);
        const withoutTimes = (result: Record<string, any>) => ({
          ...result,
          tool_calls: result.tool_calls.map(({ started_at: _s, ended_at: _e, duration_ms: _d, ...call }: Record<string, unknown>) => call),
        });
        const parsedJsonA = JSON.parse(jsonRunA.stdout);
        const { type: resultType, ...resultWithoutType } = events[3];
        expect(resultType).toBe("result");
        expect(withoutTimes({ ...resultWithoutType, session_id: "" })).toEqual(withoutTimes(parsedJsonA));
        const jsonCall = parsedJsonA.tool_calls[0];
        expect(jsonCall.started_at).toMatch(ISO_UTC_MS);
        expect(jsonCall.duration_ms).toBe(Date.parse(jsonCall.ended_at) - Date.parse(jsonCall.started_at));
        // Exact canonical shape and field order for --json stdout, with the
        // times set to fixed values.
        const fixedTimes = jsonRunA.stdout
          .replace(/"started_at":"[^"]+"/, '"started_at":"T0"')
          .replace(/"ended_at":"[^"]+"/, '"ended_at":"T1"')
          .replace(/"duration_ms":\d+/, '"duration_ms":0');
        expect(fixedTimes).toBe(
          JSON.stringify({
            output: "DONE_STREAM_EVENTS",
            final_output: "DONE_STREAM_EVENTS",
            exit_code: 0,
            model: FAKE_GATEWAY_MODEL,
            resolved_provider: null,
            session_id: "",
            steps: 1,
            tool_calls: [
              {
                name: "read_file",
                status: "success",
                call_id: "call_read_1",
                arguments: { path: "hello.txt" },
                started_at: "T0",
                ended_at: "T1",
                duration_ms: 0,
                result: { text: "<path>hello.txt</path>\n<content>\n1\thello from disk\n</content>", bytes: 61, truncated: false },
              },
            ],
            usage: { input_tokens: 3, output_tokens: 5 },
            notices: [],
          }) + "\n",
        );

        // Last flag wins between --json and --stream-events; --quiet preserves stream stdout.
        step = 1;
        const streamWins = await runFx(
          ["ask", "--json", "--stream-events", "--no-save", "--full-access", "--model", FAKE_GATEWAY_MODEL, "hi"],
          { cwd: workspace, env, timeoutMs: TIMEOUT },
        );
        expect(streamWins.code, streamWins.stderr).toBe(0);
        const streamWinsLines = streamWins.stdout.trimEnd().split("\n").map((l) => JSON.parse(l));
        expect(streamWinsLines.map((l) => l.type)).toEqual(["turn_start", "result"]);
        expect(streamWinsLines[1].final_output).toBe("DONE_STREAM_EVENTS");

        step = 1;
        const jsonWins = await runFx(
          ["ask", "--stream-events", "--json", "--no-save", "--full-access", "--model", FAKE_GATEWAY_MODEL, "hi"],
          { cwd: workspace, env, timeoutMs: TIMEOUT },
        );
        expect(jsonWins.code, jsonWins.stderr).toBe(0);
        const jsonWinsParsed = JSON.parse(jsonWins.stdout);
        expect("type" in jsonWinsParsed).toBe(false);
        expect(jsonWinsParsed.final_output).toBe("DONE_STREAM_EVENTS");

        step = 1;
        const streamQuiet = await runFx(
          ["ask", "--stream-events", "--quiet", "--no-save", "--full-access", "--model", FAKE_GATEWAY_MODEL, "hi"],
          { cwd: workspace, env, timeoutMs: TIMEOUT },
        );
        expect(streamQuiet.code, streamQuiet.stderr).toBe(0);
        const streamQuietLines = streamQuiet.stdout.trimEnd().split("\n").map((l) => JSON.parse(l));
        expect(streamQuietLines.map((l) => l.type)).toEqual(["turn_start", "result"]);
        expect(streamQuietLines[1].final_output).toBe("DONE_STREAM_EVENTS");
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --json and --stream-events give each tool call its id, masked and bounded arguments, times, and result",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace, { recursive: true });
      const longContent = "x".repeat(5000);
      const opaqueValues = ["opaque-api-value", "opaque-client-value", "opaque-access-value"];
      writeFileSync(
        join(workspace, "config.yaml"),
        `api_key: ${opaqueValues[0]}\nclient_secret: "${opaqueValues[1]}"\naccess_token = ${opaqueValues[2]}\nname: demo\n`,
        "utf8",
      );

      let step = 0;
      const gateway = startDynamicFakeGateway(async () => {
        step += 1;
        if (step % 4 === 1) {
          return fakeGatewaySse([
            {
              type: "tool-call",
              toolCallId: "call_shell",
              toolName: "shell",
              input: { action: "run", command: "API_KEY=FAKEVALUE77777 printf done" },
            },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (step % 4 === 3) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_read", toolName: "read_file", input: { path: "config.yaml" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (step % 4 === 2) {
          return fakeGatewaySse([
            {
              type: "tool-call",
              toolCallId: "call_write",
              toolName: "write_file",
              input: { path: "big.txt", content: longContent },
            },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        return fakeGatewayFinalText("DONE_TOOL_DETAILS");
      });

      try {
        const env = {
          AI_GATEWAY_API_KEY: "fake-ask-tool-details-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };
        const args = ["--no-save", "--full-access", "--model", FAKE_GATEWAY_MODEL, "Run and write"];

        const jsonRun = await runFx(["ask", "--json", ...args], { cwd: workspace, env, timeoutMs: TIMEOUT });
        expect(jsonRun.code, jsonRun.stderr).toBe(0);
        const calls = JSON.parse(jsonRun.stdout).tool_calls;
        for (const call of calls) {
          expect(JSON.stringify(call.arguments)).not.toContain("FAKEVALUE77777");
          expect(call.result.text).not.toContain("FAKEVALUE77777");
        }
        expect(calls.map((call: { call_id: string }) => call.call_id)).toEqual(["call_shell", "call_write", "call_read"]);
        withoutCallDetails(calls);
        const [shell, write, read] = calls;
        for (const value of opaqueValues) expect(jsonRun.stdout).not.toContain(value);
        // The file's first line names a secret, so the preview stops before it.
        expect(read.result.text).toContain("<content>\n" + SECRET_CUT_MARKER);
        expect(read.result.text).not.toContain("name: demo");
        expect(read.result.truncated).toBe(true);
        expect(shell.arguments.action).toBe("run");
        expectShownFreeText(shell.arguments.command, "API_KEY=[redacted] printf done");
        expect(shell.result.text).toContain("done");
        expect(shell.result.truncated).toBe(false);
        expect(write.arguments.path).toBe("big.txt");
        expect(write.arguments.content).toBe(`${"x".repeat(4096)}…[904 more bytes]`);
        expect(Date.parse(write.started_at)).toBeGreaterThanOrEqual(Date.parse(shell.ended_at));

        step = 0;
        const streamRun = await runFx(["ask", "--stream-events", ...args], { cwd: workspace, env, timeoutMs: TIMEOUT });
        expect(streamRun.code, streamRun.stderr).toBe(0);
        const events = streamRun.stdout.trimEnd().split("\n").map((line) => JSON.parse(line));
        for (const event of events.filter((event) => event.type === "tool_start" || event.type === "tool_end")) {
          expect(JSON.stringify(event)).not.toContain("FAKEVALUE77777");
        }
        expect(events.map((event) => event.type)).toEqual(["turn_start", "tool_start", "tool_end", "tool_start", "tool_end", "tool_start", "tool_end", "result"]);
        for (const value of opaqueValues) expect(streamRun.stdout).not.toContain(value);
        const [, shellStart, shellEnd, writeStart, writeEnd, , , result] = events;
        expectShownFreeText(shellStart.arguments.command, "API_KEY=[redacted] printf done");
        expect(writeStart.arguments.content).toBe(`${"x".repeat(4096)}…[904 more bytes]`);
        const streamCalls = result.tool_calls;
        for (const [start, end, call] of [
          [shellStart, shellEnd, streamCalls[0]],
          [writeStart, writeEnd, streamCalls[1]],
        ]) {
          expect(end.call_id).toBe(start.call_id);
          expect(call.call_id).toBe(start.call_id);
          expect(call.started_at).toBe(start.started_at);
          expect(call.ended_at).toBe(end.ended_at);
          expect(end.duration_ms).toBe(call.duration_ms);
        }
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask JSON hides secrets under compound key names in arguments and secret fields split over lines in results, in both modes",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace, { recursive: true });
      const opaque = ["opaque-arg-one", "opaque-arg-two", "opaque-json-three", "opaque-yaml-four", "opaque-yaml-five", "opaque-yaml-six", "opaque-yaml-seven", "opaque-multi-a", "opaque-multi-b", "opaque-multi-c", "opaque-multi-d", "opaque-nested-a", "opaque-nested-b", "opaque-comment-a", "opaque-comment-b", "opaque-comment-c", "opaque-comment-d", "opaque-toml-a", "opaque-shell-a", "opaque-shell-b", "opaque-deep-a", "opaque-py-a", "opaque-py-b", "opaque-array-a", "opaque-array-b", "opaque-cut-a", "opaque-cut-b", "opaque-cmd-a", "opaque-esc-a", "opaque-esc-b", "opaque-lit-a", "opaque-lit-b", "opaque-mix-a", "opaque-mix-b", "opaque-xkey-a", "opaque-passwd-a", "opaque-cookie-a", "opaque-combo-a", "opaque-rev-a", "opaque-both-a", "opaque-plus-a", "opaque-under-a", "opaque-outer-a", "opaque-outer-b", "opaque-synu-a", "opaque-synbs-a", "opaque-synhex-a", "opaque-synpct-a", "opaque-level3-a", "opaque-winpath-a", "opaque-winpath-b"];
      writeFileSync(join(workspace, "config.json"), `{\n  "api_key":\n    "${opaque[2]}",\n  "name": "demo"\n}\n`, "utf8");
      // A YAML double-quoted value whose whole secret sits on a backslash-continued line.
      writeFileSync(join(workspace, "config.yaml"), `deploy_token:\n  value: ${opaque[3]}\nclient_secret: "\\\n  ${opaque[4]}"\nsecret_path: 'C:\\${opaque[5]}\\'\napi_key: '${opaque[6]}'\nregion: us-east-1\n`, "utf8");
      // Closed multi-line quoted secrets with a line inside that reads like a field.
      writeFileSync(join(workspace, "multi.yaml"), `client_secret: 'part-one\n  token: ${opaque[7]} ${opaque[8]}\n  tail'\nsession_token: "part-two\n  api_key: ${opaque[9]} ${opaque[10]}"\nowner: demo\n`, "utf8");
      // A secret object whose child object holds strings, and an opaque sibling after it.
      const nested = (value: string) => `{"secrets": {"child": {"a": "b"}, "other": "${value}"}, "owner": "demo"}`;
      writeFileSync(join(workspace, "nested.json"), `${nested(opaque[12])}\n`, "utf8");
      // A secret array whose comment holds an apostrophe, then an element holding a closing bracket.
      const commented = (first: string, second: string) => `secrets: [  # the team's keys\n  'abc]${first}',\n  ${second}\n]\nowner: demo\n`;
      writeFileSync(join(workspace, "comment.yaml"), commented(opaque[15], opaque[16]), "utf8");
      // A TOML triple-quoted secret with a quote inside it before a \n escape.
      // Two spaced TOML assignments with single quotes, the second value starting with a comma, read by a command.
      writeFileSync(join(workspace, "creds.toml"), `api_key = '${opaque[18]}'\nclient_secret = ',${opaque[19]}'\nowner = 'demo'\n`, "utf8");
      // Many nested secret collections that never close, in a result a repository's own limit lets grow: masking must stay linear.
      writeFileSync(join(workspace, ".fx.json"), JSON.stringify({ max_tool_result_bytes: 512 * 1024 }), "utf8");
      writeFileSync(join(workspace, "deep.yaml"), `${`${"a_token: [ ".repeat(180)}\n`.repeat(390)}${opaque[20]}\n`, "utf8");
      // A spaced Python assignment whose single-quoted secret holds an escaped apostrophe and a comma.
      const python = (value: string) => `client_secret = 'abc\\', ${value}'\nowner = 'demo'\n`;
      writeFileSync(join(workspace, "settings.py"), python(opaque[21]), "utf8");
      // A secret array whose element ends in a literal backslash, then an element holding "], ", then a secret.
      const paths = (value: string) => `secrets: ['C:\\', 'x], y', ${value}]\nowner: demo\n`;
      writeFileSync(join(workspace, "paths.yaml"), paths(opaque[23]), "utf8");
      // A multi-line single-quoted secret cut before its closing quote, its second line ending in a backslash and a doubled quote (/165).
      const cut = (value: string) => `client_secret: 'part-one\n  part-two\\''\n  ${value}\nowner: demo\n`;
      writeFileSync(join(workspace, "cut.yaml"), cut(opaque[25]), "utf8");
      const secretCommand = `printf '%s\\n' "client_secret: ${opaque[27]}"`;
      // JSON whose secret key a \u escape spells, printed by a command and passed as a string argument (/171).
      const escapedKey = (value: string) => `{"\\u0061pi_key": "${value}"}`;
      const escapedCommand = `printf '%s\\n' '${escapedKey(opaque[28])}'`;
      // A literal JSON key with a % in it, which a URL decode would misread (/174).
      const literalKey = (value: string) => `{"%4api_key": "${value}"}\n`;
      writeFileSync(join(workspace, "literal.json"), literalKey(opaque[30]), "utf8");
      // A key that mixes a literal %4a and a JSON \u escape (/178).
      const mixedKey = (value: string) => `{"%4a\\u0070i_key": "${value}"}`;
      const mixedCommand = `printf '%s\\n' '${mixedKey(opaque[32])}'`;
      // A cookie header whose display mask would erase the word api_key, and a key whose literal backslashes sit beside a real escape.
      writeFileSync(join(workspace, "hostile.txt"), `head: ok\nCookie: "sid=1; api_key: "${opaque[36]}"\n{"\\\\u004api\\u005fkey": "${opaque[37]}"}\n`, "utf8");
      writeFileSync(join(workspace, "secret.toml"), `client_secret = """part-one"\\n${opaque[17]}"""\nowner = "demo"\n`, "utf8");
      // A JSON escape and a URL escape in either order, an escape with a non-hex digit in it, and JSON inside a JSON string whose outer writer spells a byte with an escape of its own.
      const reverseKey = (value: string) => `x: \\\\u004a%70i_key: ${value}`;
      const bothKey = (value: string) => `\\u0061pi%5Fkey=${value}`;
      const plusKey = (value: string) => `{"\\u+04a\\u0070i_key": "${value}"}`;
      const underKey = (value: string) => `{"\\u0_4a\\u0070i_key": "${value}"}`;
      const outerKey = (value: string) => `{"output_delta":"{\\"\\\\\\\\u004a\\\\u0070\\u0069_key\\": \\"${value}\\"}"}`;
      writeFileSync(join(workspace, "outer.json"), `head: ok\n${outerKey(opaque[43])}\n`, "utf8");
      // An escape that the decode before it writes, as a real JSON or URL decoder reads it; JSON nested three levels deep that a command prints, in its shell call's result; and a value before a doubled backslash on a nested key's line.
      const synUKey = (value: string) => String.raw`{"o":"{\"\\\u00750061pi_key\":\"${value}\"}"}`;
      const synBsKey = (value: string) => String.raw`{"o":"{\"\u005cu0061pi_key\":\"${value}\"}"}`;
      const synHexKey = (value: string) => String.raw`{"o":"{\"\\u00\u00361pi_key\":\"${value}\"}"}`;
      const synPctKey = (value: string) => String.raw`{"u":"https://example.com/?api\u00255Fkey=${value}"}`;
      const level3Key = (value: string) => String.raw`{"o":"{\"p\":\"{\\\"\\\\\\\\u004a\\\\u0070i_\u006bey\\\": \\\"${value}\\\"}\"}"}`;
      const winpathKey = (before: string, after: string) => String.raw`{"val":"${before}","p":"C:\\new","o":"{\"\\\\u004a\\u0070\u0069_key\":\"${after}\"}"}`;
      writeFileSync(join(workspace, "level3.json"), `head: ok\n${level3Key(opaque[48])}\n`, "utf8");

      let step = 0;
      const gateway = startDynamicFakeGateway(async () => {
        step += 1;
        const turn = step % 20;
        if (turn === 1) {
          return fakeGatewaySse([
            {
              type: "tool-call",
              toolCallId: "call_args",
              toolName: "read_file",
              input: { path: "config.json", api_token: opaque[0], "x-api-key": opaque[34], db_passwd: opaque[35], env: { AWS_SECRET_ACCESS_KEY: opaque[1], REGION: "us-east-1" }, note: nested(opaque[11]), script: commented(opaque[13], opaque[14]), source: python(opaque[22]), paths: paths(opaque[24]), cut: cut(opaque[26]), escaped: escapedKey(opaque[29]), literal: literalKey(opaque[31]), mixed: mixedKey(opaque[33]), reverse: reverseKey(opaque[38]), both: bothKey(opaque[39]), plus: plusKey(opaque[40]), under: underKey(opaque[41]), outer: outerKey(opaque[42]), synU: synUKey(opaque[44]), synBs: synBsKey(opaque[45]), synHex: synHexKey(opaque[46]), synPct: synPctKey(opaque[47]), winpath: winpathKey(opaque[49], opaque[50]) },
            },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (turn === 2) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_json", toolName: "read_file", input: { path: "config.json" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (turn === 3) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_yaml", toolName: "read_file", input: { path: "config.yaml" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (turn === 4) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_multi", toolName: "read_file", input: { path: "multi.yaml" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (turn === 5) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_nested", toolName: "read_file", input: { path: "nested.json" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (turn === 6) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_comment", toolName: "read_file", input: { path: "comment.yaml" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (turn === 7) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_toml", toolName: "read_file", input: { path: "secret.toml" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (turn === 8) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_shell", toolName: "shell", input: { command: "cat creds.toml" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (turn === 9) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_deep", toolName: "read_file", input: { path: "deep.yaml" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (turn === 10) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_python", toolName: "read_file", input: { path: "settings.py" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (turn === 11) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_paths", toolName: "read_file", input: { path: "paths.yaml" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (turn === 12) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_cut", toolName: "read_file", input: { path: "cut.yaml" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (turn === 13) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_cmd", toolName: "shell", input: { command: secretCommand } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (turn === 14) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_esc", toolName: "shell", input: { command: escapedCommand } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (turn === 15) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_literal", toolName: "read_file", input: { path: "literal.json" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (turn === 16) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_mixed", toolName: "shell", input: { command: mixedCommand } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (turn === 17) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_hostile", toolName: "read_file", input: { path: "hostile.txt" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (turn === 18) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_outer", toolName: "read_file", input: { path: "outer.json" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        if (turn === 19) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_level3", toolName: "shell", input: { command: "cat level3.json" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        return fakeGatewayFinalText("DONE_SECRET_FIELDS");
      });

      try {
        const env = {
          AI_GATEWAY_API_KEY: "fake-ask-secret-fields-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };
        for (const mode of ["--json", "--stream-events"]) {
          step = 0;
          const run = await runFx(["ask", mode, "--no-save", "--full-access", "--model", FAKE_GATEWAY_MODEL, "Read the configs"], { cwd: workspace, env, timeoutMs: TIMEOUT });
          expect(run.code, run.stderr).toBe(0);
          for (const value of opaque) expect(run.stdout).not.toContain(value);
          const lines = run.stdout.trimEnd().split("\n").map((line) => JSON.parse(line));
          const calls = lines.at(-1).tool_calls;
          const byId = (id: string) => calls.find((call: { call_id: string }) => call.call_id === id);
          // The argument redaction every client gets writes [REDACTED]; fx ask's own key mask writes [redacted].
          const masked = /^\[redacted\]$/i;
          expect(byId("call_args").arguments.api_token).toMatch(masked);
          expect(byId("call_args").arguments["x-api-key"]).toMatch(masked);
          expect(byId("call_args").arguments.db_passwd).toMatch(masked);
          expect(byId("call_args").arguments.env.AWS_SECRET_ACCESS_KEY).toMatch(masked);
          expect(byId("call_args").arguments.env.REGION).toBe("us-east-1");
          // Each file and string argument is cut before its first line with a secret-named word.
          expect(byId("call_json").result.text).toContain("<content>\n1\t{\n" + SECRET_CUT_MARKER);
          for (const id of ["call_yaml", "call_multi", "call_nested", "call_comment", "call_toml", "call_shell", "call_python", "call_paths", "call_cut", "call_cmd", "call_esc", "call_literal", "call_mixed", "call_hostile", "call_outer", "call_level3"]) {
            expect(byId(id).status, id).toBe("success");
            expect(byId(id).result.text, id).toContain(SECRET_CUT_MARKER);
            expect(byId(id).result.truncated, id).toBe(true);
          }
          expect(byId("call_deep").status).toBe("success");
          for (const name of ["note", "script", "source", "paths", "cut", "escaped", "literal", "mixed", "reverse", "both", "plus", "under", "outer", "synU", "synBs", "synHex", "winpath"]) {
            expect(byId("call_args").arguments[name].startsWith(SECRET_CUT_MARKER), name).toBe(true);
          }
          expect(byId("call_args").arguments.synPct).toBe('{"u":"https://example.com/?[redacted]"}');
          // A command that names a secret shows none of itself, in arguments and in command_result.
          expectShownFreeText(byId("call_cmd").arguments.command, secretCommand);
          expectShownFreeText(byId("call_cmd").command_result.command, secretCommand);
          expect(byId("call_cmd").command_result.exit_code).toBe(0);
          if (mode === "--stream-events") {
            const start = lines.find((line) => line.type === "tool_start" && line.call_id === "call_args");
            expect(start.arguments.api_token).toMatch(/^\[redacted\]$/i);
            const commandStart = lines.find((line) => line.type === "tool_start" && line.call_id === "call_cmd");
            expectShownFreeText(commandStart.target, secretCommand);
          }
        }
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask JSON and stderr cut a tool_end error, a question, a progress line, command output, and a diff that name a secret",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace, { recursive: true });
      const opaque = ["opaque-fail-a", "opaque-question-a", "opaque-diff-a", "opaque-output-a"];
      const failingCommand = `printf '%s\\n' "plain line" "client_secret: ${opaque[0]}"; printf '%s\\n' "api_key: ${opaque[3]}"; exit 1`;
      let step = 0;
      const gateway = startDynamicFakeGateway(async () => {
        step += 1;
        const turn = step % 4;
        const call = (toolCallId: string, toolName: string, input: unknown) =>
          fakeGatewaySse([
            { type: "tool-call", toolCallId, toolName, input },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        if (turn === 1) return call("call_fail", "shell", { command: failingCommand });
        if (turn === 2) return call("call_q", "ask_user_question", { questions: [{ question: `Use api_key: ${opaque[1]}?`, options: [{ label: "Yes" }, { label: "No" }] }] });
        if (turn === 3) return call("call_write", "write_file", { path: "app.env", content: `name=demo\napi_key=${opaque[2]}\n` });
        return fakeGatewayFinalText("DONE_SIBLINGS");
      });
      try {
        const env = {
          AI_GATEWAY_API_KEY: "fake-ask-siblings-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };
        for (const mode of ["--json", "--stream-events"]) {
          step = 0;
          rmSync(join(workspace, "app.env"), { force: true });
          const run = await runFx(["ask", mode, "--no-save", "--full-access", "--model", FAKE_GATEWAY_MODEL, "Do the steps"], { cwd: workspace, env, timeoutMs: TIMEOUT });
          expect(run.code, run.stderr).toBe(0);
          for (const value of opaque) {
            expect(run.stdout, `${mode} stdout ${value}`).not.toContain(value);
            expect(run.stderr, `${mode} stderr ${value}`).not.toContain(value);
          }
          // The command's first line names no secret, so it still shows on stderr.
          expect(run.stderr, mode).toContain("plain line");
          const lines = run.stdout.trimEnd().split("\n").map((line) => JSON.parse(line));
          const calls = lines.at(-1).tool_calls;
          const question = calls.find((entry: { call_id: string }) => entry.call_id === "call_q");
          expect(question.question.startsWith(SECRET_CUT_MARKER), mode).toBe(true);
          if (mode === "--stream-events") {
            const end = lines.find((line) => line.type === "tool_end" && line.call_id === "call_fail");
            expect(end.status).toBe("failed");
            expect(end.error).toContain(SECRET_CUT_MARKER);
          }
        }
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  function makeFifoGate(path: string): { release: () => void; close: () => void } {
    expect(spawnSync("mkfifo", [path]).status, `mkfifo ${path}`).toBe(0);
    const fd = openSync(path, constants.O_RDWR | constants.O_NONBLOCK | (constants.O_CLOEXEC ?? 0));
    let released = false;
    let closed = false;
    return {
      release: () => {
        if (released || closed) return;
        released = true;
        writeSync(fd, "go\n");
      },
      close: () => {
        if (closed) return;
        if (!released) {
          released = true;
          try {
            writeSync(fd, "go\n");
          } catch {}
        }
        closed = true;
        closeSync(fd);
      },
    };
  }

  function toolResultByCallId<T = { state?: string; session_id?: string; output_delta?: string; exit_code?: number }>(
    body: string,
    callId: string,
  ): T | undefined {
    const request = JSON.parse(body);
    const messages = request.prompt ?? request.messages ?? [];
    for (let i = messages.length - 1; i >= 0; i -= 1) {
      const msg = messages[i];
      if (msg?.role !== "tool" || !Array.isArray(msg.content)) continue;
      for (const part of msg.content) {
        if (part?.toolCallId === callId) return parseToolResultJson<T>(part.output);
      }
    }
    return undefined;
  }

  function cliAskTraceLines(tracePath: string): string[] {
    if (!existsSync(tracePath)) return [];
    return readFileSync(tracePath, "utf8")
      .split("\n")
      .filter((line) => line.includes("[cli_ask]"));
  }

  function writeShScript(path: string, body: string): void {
    writeFileSync(path, `#!/bin/sh\n${body}\n`, "utf8");
    chmodSync(path, 0o755);
  }

  test(
    "fx ask --json and --stream-events keep secret cut across shell yield, interact, stop, and exit",
    async () => {
      if (platform() === "win32") return;
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      const fxHome = join(home, ".fx");
      mkdirSync(workspace, { recursive: true });
      mkdirSync(fxHome, { recursive: true });

      const batch = (calls: Array<{ id: string; input: Record<string, unknown> }>) =>
        fakeGatewaySse([
          ...calls.map((c) => ({ type: "tool-call" as const, toolCallId: c.id, toolName: "shell", input: c.input })),
          { type: "finish" as const, finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);

      let handler: (body: string) => Promise<Response> | Response = () => fakeGatewayFinalText("UNSET");
      const gateway = startDynamicFakeGateway(async (body) => handler(body));

      try {
        const makeEnv = (tracePath: string) => ({
          AI_GATEWAY_API_KEY: "fake-ask-yield-cut-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_HOME: fxHome,
          FX_SOUND: "0",
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "cli_ask",
        });

        for (const mode of ["--json", "--stream-events"] as const) {
          const tag = mode === "--json" ? "json" : "stream";
          const dir = join(home, `case-${tag}`);
          mkdirSync(dir, { recursive: true });

          // (a) Yield + interact: post-yield output stays suppressed on stderr and stdout JSON, while model sees it.
          {
            const gate = makeFifoGate(join(dir, "a.gate"));
            try {
              const ready = join(dir, "a.ready");
              const script = join(dir, "a.sh");
              const tracePath = join(dir, "a.trace");
              writeShScript(
                script,
                [
                  "printf '%s\\n' 'before-cut' 'API_KEY=synth-one' 'after-cut-before-yield'",
                  `printf 'ready\\n' > ${shellQuote(ready)}`,
                  `IFS= read -r _ < ${shellQuote(join(dir, "a.gate"))} || true`,
                  "printf '%s\\n' 'post-yield-opaque'",
                ].join("\n"),
              );
              let step = 0;
              let modelSawPostYield = false;
              handler = async (body) => {
                step += 1;
                if (step === 1) {
                  return batch([
                    { id: "call_run", input: { action: "run", command: `/bin/sh ${shellQuote(script)}`, profile: "clean", yield_time_ms: 500 } },
                    { id: "call_pad", input: { action: "run", command: "echo pad", profile: "clean", yield_time_ms: 10_000 } },
                  ]);
                }
                if (step === 2) {
                  const runRes = toolResultByCallId(body, "call_run");
                  expect(runRes?.state, `${mode} (a) run state`).toBe("running");
                  expect(runRes?.session_id, `${mode} (a) session_id`).toBeTruthy();
                  expect(await waitForCondition(() => existsSync(ready), 5_000, 10), `${mode} (a) ready`).toBe(true);
                  gate.release();
                  return batch([
                    { id: "call_interact", input: { action: "interact", session_id: runRes!.session_id, yield_time_ms: 30_000 } },
                  ]);
                }
                const interactRes = toolResultByCallId(body, "call_interact");
                modelSawPostYield = Boolean(interactRes?.output_delta?.includes("post-yield-opaque"));
                return fakeGatewayFinalText("DONE_A");
              };

              const run = await runFx(
                ["ask", mode, "--no-save", "--full-access", "--model", FAKE_GATEWAY_MODEL, "Run yield interact"],
                { cwd: workspace, env: makeEnv(tracePath), timeoutMs: 20_000 },
              );
              const ctx = `${mode} (a) trace=${tracePath}`;
              expect(run.code, `${ctx}\n${run.stderr}`).toBe(0);
              expect(modelSawPostYield, ctx).toBe(true);
              expect(run.stderr, ctx).toContain("before-cut");
              expect(run.stderr, ctx).toContain(SECRET_CUT_MARKER);
              expect(run.stderr, ctx).not.toContain("after-cut-before-yield");
              expect(run.stderr, ctx).not.toContain("post-yield-opaque");
              expect(run.stderr, ctx).not.toContain("synth-one");

              const lines = run.stdout.trimEnd().split("\n").map((line) => JSON.parse(line));
              const calls = lines.at(-1).tool_calls;
              const runCall = calls.find((c: { call_id: string }) => c.call_id === "call_run");
              const interactCall = calls.find((c: { call_id: string }) => c.call_id === "call_interact");
              expect(JSON.stringify(runCall), ctx).not.toContain("post-yield-opaque");
              expect(JSON.stringify(runCall), ctx).not.toContain("synth-one");
              expect(JSON.stringify(interactCall), ctx).not.toContain("post-yield-opaque");
              expect(JSON.stringify(interactCall), ctx).not.toContain("synth-one");
              expect(interactCall.result.text.startsWith(SECRET_CUT_MARKER), ctx).toBe(true);
              expect(interactCall.result.truncated, ctx).toBe(true);
              expect(run.stdout, ctx).not.toContain("post-yield-opaque");
              expect(run.stdout, ctx).not.toContain("synth-one");

              const trace = cliAskTraceLines(tracePath).join("\n");
              expect(trace, ctx).toContain("event=held_command_output_retained");
              expect(trace, ctx).toContain("event=shell_result_cut_recorded");
              expect(trace, ctx).toContain("event=shell_result_cut_latched");
              expect(trace, ctx).not.toContain("synth-one");
              expect(trace, ctx).not.toContain("post-yield-opaque");
              expect(trace, ctx).not.toContain("shell-");
            } finally {
              gate.close();
            }
          }

          // (b) Yield + stop with concurrent clean sibling session: secret session stays cut, clean sibling stays uncut.
          {
            const gate1 = makeFifoGate(join(dir, "b1.gate"));
            const gate1Hold = makeFifoGate(join(dir, "b1h.gate"));
            const gate2 = makeFifoGate(join(dir, "b2.gate"));
            try {
              const ready1 = join(dir, "b1.ready");
              const post1 = join(dir, "b1.post");
              const ready2 = join(dir, "b2.ready");
              const script1 = join(dir, "b1.sh");
              const script2 = join(dir, "b2.sh");
              const tracePath = join(dir, "b.trace");
              writeShScript(
                script1,
                [
                  "printf '%s\\n' 'before-stop-cut' 'API_KEY=synth-stop'",
                  `printf 'ready\\n' > ${shellQuote(ready1)}`,
                  `IFS= read -r _ < ${shellQuote(join(dir, "b1.gate"))} || true`,
                  "printf '%s\\n' 'post-stop-opaque'",
                  `printf 'post\\n' > ${shellQuote(post1)}`,
                  `IFS= read -r _ < ${shellQuote(join(dir, "b1h.gate"))} || true`,
                ].join("\n"),
              );
              writeShScript(
                script2,
                [
                  "printf '%s\\n' 'clean-two-head'",
                  `printf 'ready\\n' > ${shellQuote(ready2)}`,
                  `IFS= read -r _ < ${shellQuote(join(dir, "b2.gate"))} || true`,
                  "printf '%s\\n' 'clean-two-tail'",
                ].join("\n"),
              );
              let step = 0;
              handler = async (body) => {
                step += 1;
                if (step === 1) {
                  return batch([
                    { id: "call_sec", input: { action: "run", command: `/bin/sh ${shellQuote(script1)}`, profile: "clean", yield_time_ms: 500 } },
                    { id: "call_clean", input: { action: "run", command: `/bin/sh ${shellQuote(script2)}`, profile: "clean", yield_time_ms: 500 } },
                    { id: "call_pad", input: { action: "run", command: "echo pad", profile: "clean", yield_time_ms: 10_000 } },
                  ]);
                }
                if (step === 2) {
                  const secRes = toolResultByCallId(body, "call_sec");
                  const cleanRes = toolResultByCallId(body, "call_clean");
                  expect(secRes?.session_id, `${mode} (b) sec session`).toBeTruthy();
                  expect(cleanRes?.session_id, `${mode} (b) clean session`).toBeTruthy();
                  expect(await waitForCondition(() => existsSync(ready1) && existsSync(ready2), 5_000, 10), `${mode} (b) ready`).toBe(true);
                  gate1.release();
                  gate2.release();
                  expect(await waitForCondition(() => existsSync(post1), 5_000, 10), `${mode} (b) post`).toBe(true);
                  return batch([
                    { id: "call_stop", input: { action: "stop", session_id: secRes!.session_id, force: true } },
                    { id: "call_clean_interact", input: { action: "interact", session_id: cleanRes!.session_id, yield_time_ms: 30_000 } },
                  ]);
                }
                return fakeGatewayFinalText("DONE_B");
              };

              const run = await runFx(
                ["ask", mode, "--no-save", "--full-access", "--model", FAKE_GATEWAY_MODEL, "Run yield stop"],
                { cwd: workspace, env: makeEnv(tracePath), timeoutMs: 20_000 },
              );
              const ctx = `${mode} (b) trace=${tracePath}`;
              expect(run.code, `${ctx}\n${run.stderr}`).toBe(0);
              expect(run.stderr, ctx).toContain("before-stop-cut");
              expect(run.stderr, ctx).toContain(SECRET_CUT_MARKER);
              expect(run.stderr, ctx).toContain("clean-two-head");
              expect(run.stderr, ctx).toContain("clean-two-tail");
              expect(run.stderr, ctx).not.toContain("synth-stop");
              expect(run.stderr, ctx).not.toContain("post-stop-opaque");

              const lines = run.stdout.trimEnd().split("\n").map((line) => JSON.parse(line));
              const calls = lines.at(-1).tool_calls;
              const stopCall = calls.find((c: { call_id: string }) => c.call_id === "call_stop");
              const cleanCall = calls.find((c: { call_id: string }) => c.call_id === "call_clean");
              const cleanInteract = calls.find((c: { call_id: string }) => c.call_id === "call_clean_interact");
              expect(stopCall.result.text.startsWith(SECRET_CUT_MARKER), ctx).toBe(true);
              expect(stopCall.result.truncated, ctx).toBe(true);
              expect(JSON.stringify(stopCall), ctx).not.toContain("post-stop-opaque");
              expect(JSON.stringify(stopCall), ctx).not.toContain("synth-stop");
              expect(cleanInteract.result.text.startsWith(SECRET_CUT_MARKER), ctx).toBe(false);
              expect(`${cleanCall.result.text}\n${cleanInteract.result.text}`, ctx).toContain("clean-two-head");
              expect(`${cleanCall.result.text}\n${cleanInteract.result.text}`, ctx).toContain("clean-two-tail");

              const trace = cliAskTraceLines(tracePath).join("\n");
              expect(trace, ctx).toContain("event=held_command_output_retained");
              expect(trace, ctx).toContain("event=shell_result_cut_recorded");
              expect(trace, ctx).toContain("event=shell_result_cut_latched");
              expect(trace, ctx).not.toContain("synth-stop");
              expect(trace, ctx).not.toContain("post-stop-opaque");
              expect(trace, ctx).not.toContain("shell-");
            } finally {
              gate1.close();
              gate1Hold.close();
              gate2.close();
            }
          }

          // (c) Partial >= 4 KiB line split across yield cuts without emitting premature prefix or secret.
          {
            const gate = makeFifoGate(join(dir, "c.gate"));
            try {
              const ready = join(dir, "c.ready");
              const prefixFile = join(dir, "c.prefix");
              const script = join(dir, "c.sh");
              const tracePath = join(dir, "c.trace");
              writeFileSync(prefixFile, `${"a".repeat(4096)}API_`, "utf8");
              writeShScript(
                script,
                [
                  `cat ${shellQuote(prefixFile)}`,
                  `printf 'ready\\n' > ${shellQuote(ready)}`,
                  `IFS= read -r _ < ${shellQuote(join(dir, "c.gate"))} || true`,
                  "printf '%s\\n' 'KEY=synth-split'",
                ].join("\n"),
              );
              let step = 0;
              handler = async (body) => {
                step += 1;
                if (step === 1) {
                  return batch([
                    { id: "call_split", input: { action: "run", command: `/bin/sh ${shellQuote(script)}`, profile: "clean", yield_time_ms: 500 } },
                    { id: "call_pad", input: { action: "run", command: "echo pad", profile: "clean", yield_time_ms: 10_000 } },
                  ]);
                }
                if (step === 2) {
                  const splitRes = toolResultByCallId(body, "call_split");
                  expect(splitRes?.session_id, `${mode} (c) session`).toBeTruthy();
                  expect(await waitForCondition(() => existsSync(ready), 5_000, 10), `${mode} (c) ready`).toBe(true);
                  gate.release();
                  return batch([
                    { id: "call_split_interact", input: { action: "interact", session_id: splitRes!.session_id, yield_time_ms: 30_000 } },
                  ]);
                }
                return fakeGatewayFinalText("DONE_C");
              };

              const run = await runFx(
                ["ask", mode, "--no-save", "--full-access", "--model", FAKE_GATEWAY_MODEL, "Run split line"],
                { cwd: workspace, env: makeEnv(tracePath), timeoutMs: 20_000 },
              );
              const ctx = `${mode} (c) trace=${tracePath}`;
              expect(run.code, `${ctx}\n${run.stderr}`).toBe(0);
              expect(run.stderr, ctx).toContain(SECRET_CUT_MARKER);
              expect(run.stderr, ctx).not.toContain("synth-split");
              expect(run.stderr, ctx).not.toContain("a".repeat(64));
              expect(run.stdout, ctx).not.toContain("synth-split");

              const trace = cliAskTraceLines(tracePath).join("\n");
              expect(trace, ctx).toContain("event=held_command_output_retained");
              expect(trace, ctx).not.toContain("synth-split");
              expect(trace, ctx).not.toContain("shell-");
            } finally {
              gate.close();
            }
          }

          // (d) Post-yield unterminated clean tail is flushed on exit.
          {
            const gate = makeFifoGate(join(dir, "d.gate"));
            try {
              const ready = join(dir, "d.ready");
              const script = join(dir, "d.sh");
              const tracePath = join(dir, "d.trace");
              writeShScript(
                script,
                [
                  "printf '%s\\n' 'head-ok'",
                  `printf 'ready\\n' > ${shellQuote(ready)}`,
                  `IFS= read -r _ < ${shellQuote(join(dir, "d.gate"))} || true`,
                  "printf '%s' 'tail-without-newline'",
                ].join("\n"),
              );
              let step = 0;
              handler = async (body) => {
                step += 1;
                if (step === 1) {
                  return batch([
                    { id: "call_tail", input: { action: "run", command: `/bin/sh ${shellQuote(script)}`, profile: "clean", yield_time_ms: 500 } },
                    { id: "call_pad", input: { action: "run", command: "echo pad", profile: "clean", yield_time_ms: 10_000 } },
                  ]);
                }
                if (step === 2) {
                  const tailRes = toolResultByCallId(body, "call_tail");
                  expect(tailRes?.session_id, `${mode} (d) session`).toBeTruthy();
                  expect(await waitForCondition(() => existsSync(ready), 5_000, 10), `${mode} (d) ready`).toBe(true);
                  gate.release();
                  return batch([
                    { id: "call_tail_interact", input: { action: "interact", session_id: tailRes!.session_id, yield_time_ms: 30_000 } },
                  ]);
                }
                return fakeGatewayFinalText("DONE_D");
              };

              const run = await runFx(
                ["ask", mode, "--no-save", "--full-access", "--model", FAKE_GATEWAY_MODEL, "Run tail flush"],
                { cwd: workspace, env: makeEnv(tracePath), timeoutMs: 20_000 },
              );
              const ctx = `${mode} (d) trace=${tracePath}`;
              expect(run.code, `${ctx}\n${run.stderr}`).toBe(0);
              expect(run.stderr, ctx).toContain("head-ok");
              expect(run.stderr, ctx).toContain("tail-without-newline");

              const trace = cliAskTraceLines(tracePath).join("\n");
              expect(trace, ctx).toContain("event=held_command_output_retained");
              expect(trace, ctx).not.toContain("shell-");
            } finally {
              gate.close();
            }
          }
        }
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    90_000,
  );

  test(
    "seeded fuzz keeps ask JSON secret cut latched across shuffled yield and interact orders",
    async () => {
      if (platform() === "win32") return;
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      const fxHome = join(home, ".fx");
      mkdirSync(workspace, { recursive: true });
      mkdirSync(fxHome, { recursive: true });

      const rng = new SeededRng(0x4c7a19d3);
      const shuffle = <T>(items: T[]): T[] => {
        for (let i = items.length - 1; i > 0; i -= 1) {
          const j = rng.int(0, i);
          [items[i], items[j]] = [items[j]!, items[i]!];
        }
        return items;
      };
      const placements = ["before", "line1", "split", "after", "none"] as const;
      const followUps = ["interact", "stop", "none"] as const;
      const splitPrefixPath = join(home, "fuzz-split-prefix");
      writeFileSync(splitPrefixPath, `${"a".repeat(4096)}API_`, "utf8");

      const batch = (calls: Array<{ id: string; input: Record<string, unknown> }>) =>
        fakeGatewaySse([
          ...calls.map((c) => ({ type: "tool-call" as const, toolCallId: c.id, toolName: "shell", input: c.input })),
          { type: "finish" as const, finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);

      let handler: (body: string) => Promise<Response> | Response = () => fakeGatewayFinalText("UNSET");
      const gateway = startDynamicFakeGateway(async (body) => handler(body));

      try {
        for (let trial = 0; trial < 20; trial += 1) {
          const dir = join(home, `trial-${trial}`);
          mkdirSync(dir, { recursive: true });
          const tracePath = join(dir, "trace.log");
          const mode = rng.chance(0.5) ? "--json" : "--stream-events";
          const sessionCount = rng.int(1, 2);

          type Spec = {
            index: number;
            callId: string;
            placement: (typeof placements)[number];
            trailingNewline: boolean;
            followUp: (typeof followUps)[number];
            script: string;
            ready: string;
            post: string;
            gatePath: string;
            holdPath: string;
            gate: ReturnType<typeof makeFifoGate>;
            holdGate?: ReturnType<typeof makeFifoGate>;
            headTok: string;
            tailTok: string;
            forbidden: string[];
          };

          const specs: Spec[] = [];
          try {
            for (let s = 0; s < sessionCount; s += 1) {
              const placement = placements[rng.int(0, placements.length - 1)]!;
              const trailingNewline = rng.chance(0.5);
              const followUp = followUps[rng.int(0, followUps.length - 1)]!;
              const gatePath = join(dir, `s${s}.gate`);
              const holdPath = join(dir, `s${s}.hold`);
              const ready = join(dir, `s${s}.ready`);
              const post = join(dir, `s${s}.post`);
              const script = join(dir, `s${s}.sh`);
              const headTok = `HEADT${trial}S${s}`;
              const tailTok = `TAILT${trial}S${s}`;
              const secTok = `VALT${trial}S${s}`;
              const preOpaque = `OPQPRET${trial}S${s}`;
              const postOpaque = `OPQPOSTT${trial}S${s}`;
              const forbidden: string[] = [];
              const nl = trailingNewline ? "\\n" : "";

              const lines: string[] = [];
              if (placement === "before") {
                lines.push(`printf '%s\\n' '${headTok}' 'API_KEY=${secTok}' '${preOpaque}'`);
                forbidden.push(secTok, preOpaque, postOpaque);
              } else if (placement === "line1") {
                lines.push(`printf '%s\\n' 'API_KEY=${secTok}' '${preOpaque}'`);
                forbidden.push(secTok, preOpaque, postOpaque);
              } else if (placement === "split") {
                lines.push(`cat ${shellQuote(splitPrefixPath)}`);
                forbidden.push(secTok, postOpaque);
              } else {
                lines.push(`printf '%s\\n' '${headTok}'`);
              }

              lines.push(`printf 'ready\\n' > ${shellQuote(ready)}`);
              lines.push(`IFS= read -r _ < ${shellQuote(gatePath)} || true`);

              if (placement === "split") {
                lines.push(`printf 'KEY=%s\\n' '${secTok}'`);
                lines.push(`printf '%s${nl}' '${postOpaque}'`);
              } else if (placement === "after") {
                lines.push(`printf 'API_KEY=%s\\n' '${secTok}'`);
                lines.push(`printf '%s${nl}' '${postOpaque}'`);
                forbidden.push(secTok, postOpaque);
              } else if (placement === "before" || placement === "line1") {
                lines.push(`printf '%s${nl}' '${postOpaque}'`);
              } else {
                lines.push(`printf '%s${nl}' '${tailTok}'`);
              }

              lines.push(`printf 'post\\n' > ${shellQuote(post)}`);
              const holdGate = followUp === "stop" ? makeFifoGate(holdPath) : undefined;
              if (holdGate) {
                lines.push(`IFS= read -r _ < ${shellQuote(holdPath)} || true`);
              }
              writeShScript(script, lines.join("\n"));

              specs.push({
                index: s,
                callId: `c_t${trial}_s${s}`,
                placement,
                trailingNewline,
                followUp,
                script,
                ready,
                post,
                gatePath,
                holdPath,
                gate: makeFifoGate(gatePath),
                holdGate,
                headTok,
                tailTok,
                forbidden,
              });
            }

            let step = 0;
            handler = async (body) => {
              step += 1;
              if (step === 1) {
                const runCalls = shuffle(
                  specs.map((spec) => ({
                    id: spec.callId,
                    input: { action: "run", command: `/bin/sh ${shellQuote(spec.script)}`, profile: "clean", yield_time_ms: 350 },
                  })),
                );
                runCalls.push({ id: `c_t${trial}_pad`, input: { action: "run", command: "echo pad", profile: "clean", yield_time_ms: 10_000 } });
                return batch(runCalls);
              }
              if (step === 2) {
                expect(
                  await waitForCondition(() => specs.every((spec) => existsSync(spec.ready)), 5_000, 10),
                  `trial=${trial} ready`,
                ).toBe(true);
                for (const spec of shuffle([...specs])) spec.gate.release();
                if (specs.some((spec) => spec.followUp === "stop")) {
                  expect(
                    await waitForCondition(
                      () => specs.filter((spec) => spec.followUp === "stop").every((spec) => existsSync(spec.post)),
                      5_000,
                      10,
                    ),
                    `trial=${trial} post`,
                  ).toBe(true);
                }
                const nextCalls: Array<{ id: string; input: Record<string, unknown> }> = [];
                for (const spec of shuffle([...specs])) {
                  const res = toolResultByCallId(body, spec.callId);
                  if (!res?.session_id) continue;
                  if (spec.followUp === "interact") {
                    nextCalls.push({ id: `f_${spec.callId}`, input: { action: "interact", session_id: res.session_id, yield_time_ms: 30_000 } });
                  } else if (spec.followUp === "stop") {
                    nextCalls.push({ id: `f_${spec.callId}`, input: { action: "stop", session_id: res.session_id, force: true } });
                  }
                }
                if (nextCalls.length > 0) return batch(nextCalls);
                return fakeGatewayFinalText(`DONE_T${trial}`);
              }
              return fakeGatewayFinalText(`DONE_T${trial}`);
            };

            const run = await runFx(
              ["ask", mode, "--no-save", "--full-access", "--model", FAKE_GATEWAY_MODEL, `Fuzz trial ${trial}`],
              {
                cwd: workspace,
                env: {
                  AI_GATEWAY_API_KEY: "fake-ask-yield-fuzz-key",
                  VERCEL_OIDC_TOKEN: undefined,
                  HOME: home,
                  FX_HOME: fxHome,
                  FX_SOUND: "0",
                  FX_MODEL: undefined,
                  FX_DISABLE_KEYCHAIN: "1",
                  FX_GATEWAY_BASE_URL: gateway.baseUrl,
                  FX_GATEWAY_CHAT_URL: gateway.chatUrl,
                  FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
                  FX_TRACE_LOG: tracePath,
                  FX_TRACE_SCOPES: "cli_ask",
                },
                timeoutMs: 20_000,
              },
            );

            const summary = `trial=${trial} mode=${mode} specs=${JSON.stringify(
              specs.map((s) => ({ p: s.placement, nl: s.trailingNewline, f: s.followUp })),
            )} trace=${tracePath}`;
            expect(run.code, `${summary}\n${run.stderr}`).toBe(0);

            const rawLines = run.stdout.trimEnd().split("\n").filter((l) => l.length > 0);
            if (mode === "--json") {
              expect(rawLines.length, summary).toBe(1);
            }
            const parsedLines = rawLines.map((line) => JSON.parse(line));
            const calls = parsedLines.at(-1).tool_calls;
            expect(Array.isArray(calls), summary).toBe(true);

            const trace = cliAskTraceLines(tracePath).join("\n");
            expect(trace, summary).not.toContain("shell-");

            for (const spec of specs) {
              for (const tok of spec.forbidden) {
                expect(run.stderr, `${summary} stderr ${tok}`).not.toContain(tok);
                expect(run.stdout, `${summary} stdout ${tok}`).not.toContain(tok);
                expect(trace, `${summary} trace ${tok}`).not.toContain(tok);
              }
              if (spec.placement === "none" && spec.followUp === "interact") {
                expect(run.stderr, `${summary} clean head`).toContain(spec.headTok);
                expect(run.stderr, `${summary} clean tail`).toContain(spec.tailTok);
                const runCall = calls.find((c: { call_id: string }) => c.call_id === spec.callId);
                const followCall = calls.find((c: { call_id: string }) => c.call_id === `f_${spec.callId}`);
                expect(followCall?.result?.text?.startsWith(SECRET_CUT_MARKER), summary).toBe(false);
                expect(`${runCall?.result?.text ?? ""}\n${followCall?.result?.text ?? ""}`, summary).toContain(spec.headTok);
                expect(`${runCall?.result?.text ?? ""}\n${followCall?.result?.text ?? ""}`, summary).toContain(spec.tailTok);
              }
            }
          } finally {
            for (const spec of specs) {
              spec.gate.close();
              spec.holdGate?.close();
            }
          }
        }
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    120_000,
  );

  test(
    "fx ask JSON keeps a secret masked when the tool-result budget cuts its key away, in both modes",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace, { recursive: true });
      // A key in the middle that a 4096-byte budget leaves out, with its
      // block running on into the tail the model reads.
      const head = Array.from({ length: 150 }, (_, index) => `name_${index}: value`).join("\n");
      const block = Array.from({ length: 300 }, (_, index) => `  opaque-tail-${index}`).join("\n");
      writeFileSync(join(workspace, "big.yaml"), `${head}\ndeploy_token:\n${block}\n`, "utf8");

      let step = 0;
      const gateway = startDynamicFakeGateway(async () => {
        step += 1;
        if (step % 2 === 1) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_big", toolName: "read_file", input: { path: "big.yaml" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        return fakeGatewayFinalText("DONE_BUDGET");
      });

      try {
        const env = {
          AI_GATEWAY_API_KEY: "fake-ask-budget-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };
        for (const mode of ["--json", "--stream-events"]) {
          step = 0;
          const run = await runFx(
            ["ask", mode, "--no-save", "--full-access", "--config", "max_tool_result_bytes=4096", "--model", FAKE_GATEWAY_MODEL, "Read big.yaml"],
            { cwd: workspace, env, timeoutMs: TIMEOUT },
          );
          expect(run.code, run.stderr).toBe(0);
          // The model read the cut output: block lines, and not their key.
          const modelRead = String(gateway.requests.at(-1)!.body);
          expect(modelRead).toContain("opaque-tail-248");
          expect(modelRead).not.toContain("deploy_token");
          expect(run.stdout).not.toContain("opaque-tail");
          const lines = run.stdout.trimEnd().split("\n").map((line) => JSON.parse(line));
          const call = lines.at(-1).tool_calls.find((entry: { call_id: string }) => entry.call_id === "call_big");
          expect(call.result.text).toContain("name_0: value");
          expect(call.result.text).toContain(SECRET_CUT_MARKER);
          expect(call.result.bytes).toBeGreaterThan(4096);
        }
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --stream-events tool_start shows null arguments for a non-object call, as its result entry does",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace, { recursive: true });
      let step = 0;
      const gateway = startDynamicFakeGateway(async () => {
        step += 1;
        if (step === 1) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "call_array", toolName: "read_file", input: "[1]" },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        return fakeGatewayFinalText("DONE_NON_OBJECT");
      });
      try {
        const env = {
          AI_GATEWAY_API_KEY: "fake-ask-non-object-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };
        const run = await runFx(["ask", "--stream-events", "--no-save", "--full-access", "--model", FAKE_GATEWAY_MODEL, "Read"], { cwd: workspace, env, timeoutMs: TIMEOUT });
        const events = run.stdout.trimEnd().split("\n").map((line) => JSON.parse(line));
        const start = events.find((event) => event.type === "tool_start" && event.call_id === "call_array");
        const entry = events.at(-1).tool_calls.find((call: { call_id: string }) => call.call_id === "call_array");
        expect(entry.arguments).toBeNull();
        expect(start.arguments).toBeNull();
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --stream-events keeps turn_start and tool_start on stdout and exits 143 on SIGTERM during a slow tool",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace, { recursive: true });
      const tracePath = join(home, "sigterm-trace.log");
      const gateway = startFakeGateway([
        fakeGatewaySse([
          {
            type: "tool-call",
            toolCallId: "call_slow_shell",
            toolName: "shell",
            input: { action: "run", command: "sleep 10", yield_time_ms: 10000 },
          },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]),
      ]);
      const proc = bunSpawnFx(
        ["ask", "--stream-events", "--full-access", "--model", FAKE_GATEWAY_MODEL, "Run sleep 10"],
        {
          cwd: workspace,
          env: fxChildEnv({
            AI_GATEWAY_API_KEY: "fake-ask-sigterm-key",
            VERCEL_OIDC_TOKEN: undefined,
            HOME: home,
            FX_MODEL: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            FX_TRACE_LOG: tracePath,
          }),
          stdout: "pipe",
          stderr: "pipe",
        },
      );

      try {
        const reader = proc.stdout.getReader();
        const decoder = new TextDecoder();
        let buffer = "";
        const lines: string[] = [];
        const deadline = AbortSignal.timeout(TIMEOUT);
        while (lines.length < 2) {
          if (deadline.aborted) throw new Error(`Timed out waiting for turn_start and tool_start; got: ${buffer}`);
          const { value, done } = await reader.read();
          if (done) break;
          buffer += decoder.decode(value, { stream: true });
          let nl = buffer.indexOf("\n");
          while (nl !== -1) {
            const line = buffer.slice(0, nl);
            if (line.length > 0) lines.push(line);
            buffer = buffer.slice(nl + 1);
            nl = buffer.indexOf("\n");
          }
        }
        expect(lines.length).toBeGreaterThanOrEqual(2);
        const turnStart = JSON.parse(lines[0]!);
        const toolStart = JSON.parse(lines[1]!);
        expect(turnStart.type).toBe("turn_start");
        expect(turnStart.session_id.length).toBeGreaterThan(0);
        expect(toolStart).toEqual({
          type: "tool_start",
          call_id: "call_slow_shell",
          name: "shell",
          target: "sleep 10",
          arguments: { action: "run", command: "sleep 10", yield_time_ms: 10000 },
          started_at: expect.stringMatching(ISO_UTC_MS),
        });

        proc.kill("SIGTERM");
        const exitCode = await proc.exited;
        expect(exitCode).toBe(143);
        expect(proc.signalCode).toBe("SIGTERM");
        // SIGTERM closes fx: the closer saves the turn and ends fx by the signal
        // (`tests/tla/recovery/HeadlessClose.tla` CloseResumes).
        expect(readFileSync(tracePath, "utf8")).toContain("event=closing signal=15");
      } finally {
        proc.kill("SIGKILL");
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  // A shell starts a background job with SIGINT ignored, and `nohup` and `trap '' <signal>` start a program with
  // the signal ignored; that parent expects fx not to take it (`src/core/shared/signal_disposition.zig`).
  for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"] as const) {
    test(
      `fx ask started with ${signal} ignored keeps running through a ${signal} and finishes its reply`,
      async () => {
        const home = createIsolatedTestHome();
        const workspace = join(home, "workspace");
        mkdirSync(workspace, { recursive: true });
        let reached: () => void = () => {};
        const requested = new Promise<void>((resolve) => (reached = resolve));
        let release: () => void = () => {};
        const released = new Promise<void>((resolve) => (release = resolve));
        const reply = `KEPT_THROUGH_${signal}`;
        const gateway = startDynamicFakeGateway(async () => {
          reached();
          await released;
          return fakeGatewayFinalText(reply);
        });
        // `exec` keeps the pid: the signal goes to fx itself, which starts with it ignored.
        const proc = Bun.spawn(
          [
            "/bin/sh",
            "-c",
            `trap '' ${signal.slice("SIG".length)}; exec "$0" "$@"`,
            FX_BIN,
            "ask",
            "--no-save",
            "--full-access",
            "--model",
            FAKE_GATEWAY_MODEL,
            "Answer once.",
          ],
          {
            cwd: workspace,
            env: fxChildEnv({
              AI_GATEWAY_API_KEY: "fake-ask-ignored-signal-key",
              VERCEL_OIDC_TOKEN: undefined,
              HOME: home,
              FX_MODEL: undefined,
              FX_DISABLE_KEYCHAIN: "1",
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            }),
            stdout: "pipe",
            stderr: "pipe",
          },
        );
        try {
          // The request proves the gateway's address reached fx itself.
          await requested;
          proc.kill(signal);
          release();
          const [exitCode, stdout, stderr] = await Promise.all([
            proc.exited,
            new Response(proc.stdout).text(),
            new Response(proc.stderr).text(),
          ]);
          expect(proc.signalCode, stderr).toBeNull();
          expect(exitCode, stderr).toBe(0);
          expect(stdout).toContain(reply);
        } finally {
          proc.kill("SIGKILL");
          gateway.stop();
          cleanupIsolatedTestHome(home);
        }
      },
      TIMEOUT,
    );
  }

  // The ignore is for fx alone: every program fx starts gets the close signals at their default, as it would from
  // fx's own handlers, since an exec keeps an ignored signal (`src/core/shared/signal_disposition.zig`
  // `child_default_signals`).
  describe("fx ask started with a close signal ignored", () => {
    // A program that prints which close signals it started with ignored: perl's %SIG reads each one as IGNORE, on
    // Linux and macOS alike, and reading it changes nothing. It runs as a command of its own, since an interactive
    // shell's subshell ignores the job-control signals itself. The marker is printed in two parts, so the echo of the
    // command in a terminal session cannot match it.
    const IGNORED_PROBE =
      `perl -e 'print "IGN", "ORED=", join(",", grep { ($SIG{$_} // "") eq "IGNORE" } qw(INT TERM HUP QUIT TSTP)), "\n"'`;

    function ignoredCloseSignals(output: string): string {
      const match = output.match(/IGNORED=([A-Z,]*)/);
      if (!match) throw new Error(`no ignored-signal report in: ${JSON.stringify(output)}`);
      return match[1]!;
    }

    /** What the shell tool returned to the model in the request `body`. */
    function lastShellAnswer(body: string): { state?: string; session_id?: string; output_delta?: string } {
      const request = JSON.parse(body);
      const last = (request.prompt ?? request.messages).at(-1);
      return parseToolResultJson(last.content[0].output);
    }

    /** Runs `fx ask` from a shell that ignores `signal`, against `gateway`, and waits for it to end. */
    async function askIgnoring(signal: string, home: string, gateway: ReturnType<typeof startDynamicFakeGateway>) {
      const workspace = join(home, "workspace");
      mkdirSync(workspace, { recursive: true });
      const proc = Bun.spawn(
        [
          "/bin/sh",
          "-c",
          `trap '' ${signal.slice("SIG".length)}; exec "$0" "$@"`,
          FX_BIN,
          "ask",
          "--full-access",
          "--model",
          FAKE_GATEWAY_MODEL,
          "Probe the signals.",
        ],
        {
          cwd: workspace,
          env: fxChildEnv({
            AI_GATEWAY_API_KEY: "fake-ask-child-signal-key",
            VERCEL_OIDC_TOKEN: undefined,
            HOME: home,
            FX_MODEL: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          }),
          stdout: "pipe",
          stderr: "pipe",
        },
      );
      try {
        const [exitCode, stderr] = await Promise.all([proc.exited, new Response(proc.stderr).text()]);
        return { exitCode, stderr };
      } finally {
        proc.kill("SIGKILL");
      }
    }

    for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"] as const) {
      test(
        `fx ask started with ${signal} ignored runs a shell command with no close signal ignored`,
        async () => {
          const home = createIsolatedTestHome();
          const answers: ReturnType<typeof lastShellAnswer>[] = [];
          // The request with the tool's answer proves the gateway's address reached fx itself.
          const gateway = startDynamicFakeGateway(async (body) => {
            if (answers.length === 0 && !body.includes("probe_signals")) return fakeShellRun("probe_signals", IGNORED_PROBE);
            answers.push(lastShellAnswer(body));
            return fakeGatewayFinalText("PROBED");
          });
          try {
            const { exitCode, stderr } = await askIgnoring(signal, home, gateway);
            expect(exitCode, stderr).toBe(0);
            expect(answers.length, stderr).toBe(1);
            expect(ignoredCloseSignals(answers[0]!.output_delta ?? "")).toBe("");
          } finally {
            gateway.stop();
            cleanupIsolatedTestHome(home);
          }
        },
        TIMEOUT,
      );

      test(
        `fx ask started with ${signal} ignored runs a terminal session with no close signal ignored, and Ctrl+C stops its command`,
        async () => {
          const home = createIsolatedTestHome();
          const answers: ReturnType<typeof lastShellAnswer>[] = [];
          const gateway = startDynamicFakeGateway(async (body) => {
            if (answers.length === 0 && !body.includes("tty_probe")) {
              return fakeShellRun("tty_probe", `${IGNORED_PROBE}; sleep 30 && echo SLEPT`, { tty: true, yield_time_ms: 2_000 });
            }
            const answer = lastShellAnswer(body);
            answers.push(answer);
            if (answers.length === 1) {
              return fakeGatewayToolCall("tty_interrupt", "shell", {
                request: { action: "interact", session_id: answer.session_id, chars: "\u0003", yield_time_ms: 5_000 },
              });
            }
            return fakeGatewayFinalText("PROBED");
          });
          try {
            const { exitCode, stderr } = await askIgnoring(signal, home, gateway);
            expect(exitCode, stderr).toBe(0);
            expect(answers.length, stderr).toBe(2);
            const [started, interrupted] = answers;
            expect(started!.state).toBe("running");
            expect(ignoredCloseSignals(started!.output_delta ?? "")).toBe("");
            // Ctrl+C reached `sleep` as SIGINT at its default, so the command ended before its 30 seconds. `&&` prints
            // SLEPT only after a sleep that ran out; a macOS shell goes on with the rest of a `;` list after Ctrl+C.
            expect(interrupted!.state).toBe("completed");
            expect(interrupted!.output_delta ?? "").not.toContain("SLEPT");
          } finally {
            gateway.stop();
            cleanupIsolatedTestHome(home);
          }
        },
        TIMEOUT,
      );
    }
  });

  test(
    "fx ask --stream-events emits result line on error exits with diagnostics on stderr",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace, { recursive: true });
      try {
        const env = {
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1",
        };

        // Usage error (--unknown-flag) exits 2 with stderr diagnostic and stream result line.
        const unknownFlag = await runFx(["ask", "--stream-events", "--unknown-flag", "hi"], { cwd: workspace, env, timeoutMs: TIMEOUT });
        expect(unknownFlag.code).toBe(2);
        expect(unknownFlag.stderr).toContain("--unknown-flag");
        const unknownLines = unknownFlag.stdout.trim().split("\n").map((l) => JSON.parse(l));
        expect(unknownLines).toHaveLength(1);
        expect(unknownLines[0]).toMatchObject({ type: "result", exit_code: 2, error: "InvalidAskArgs" });

        // Missing prompt exits 2 with stderr diagnostic and stream result line.
        const missingPrompt = await runFx(["ask", "--stream-events"], { cwd: workspace, env, timeoutMs: TIMEOUT });
        expect(missingPrompt.code).toBe(2);
        expect(missingPrompt.stderr).toContain("missing prompt");
        const missingLines = missingPrompt.stdout.trim().split("\n").map((l) => JSON.parse(l));
        expect(missingLines).toHaveLength(1);
        expect(missingLines[0]).toMatchObject({ type: "result", exit_code: 2, error: "MissingPrompt" });

        // Missing prompt with --stream-events --quiet also writes the stream result line.
        const missingQuiet = await runFx(["ask", "--stream-events", "--quiet"], { cwd: workspace, env, timeoutMs: TIMEOUT });
        expect(missingQuiet.code).toBe(2);
        expect(missingQuiet.stderr).toContain("missing prompt");
        const missingQuietLines = missingQuiet.stdout.trim().split("\n").map((l) => JSON.parse(l));
        expect(missingQuietLines).toHaveLength(1);
        expect(missingQuietLines[0]).toMatchObject({ type: "result", exit_code: 2, error: "MissingPrompt" });

        // Runtime failure (MissingCredentials) exits 1 with stderr diagnostic and stream result matching --json fields.
        const noAuthStream = await runFx(
          ["ask", "--stream-events", "--no-save", "--model", FAKE_GATEWAY_MODEL, "hello"],
          { cwd: workspace, env, timeoutMs: TIMEOUT },
        );
        expect(noAuthStream.code).toBe(1);
        expect(noAuthStream.stderr.length).toBeGreaterThan(0);
        const noAuthLines = noAuthStream.stdout.trim().split("\n").map((l) => JSON.parse(l));
        expect(noAuthLines).toHaveLength(1);
        expect(noAuthLines[0]).toMatchObject({ type: "result", exit_code: 1, error: "MissingCredentials" });

        const noAuthJson = await runFx(
          ["ask", "--json", "--no-save", "--model", FAKE_GATEWAY_MODEL, "hello"],
          { cwd: workspace, env, timeoutMs: TIMEOUT },
        );
        expect(noAuthJson.code).toBe(1);
        const { type: t, ...streamRest } = noAuthLines[0];
        expect(t).toBe("result");
        expect(streamRest).toEqual(JSON.parse(noAuthJson.stdout));
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --stream-events traces dropped results on closed stdout pipe and full stdout",
    async () => {
      // Case 1: `| head -n 1` closes stdout after turn_start, so final result fails with OutputReaderGone.
      {
        const home = createIsolatedTestHome();
        const workspace = join(home, "workspace");
        mkdirSync(workspace, { recursive: true });
        const tracePath = join(home, "pipe-trace.log");
        const headOutPath = join(home, "head.out");
        const headDonePath = join(home, "head.done");
        const errPath = join(home, "fx.err");
        const statusPath = join(home, "fx.status");
        // The case's end stops the head.done wait, so it does not poll a removed folder.
        const stopHeadWait = new AbortController();
        const gateway = startDynamicFakeGateway(async () => {
          await waitForPath(headDonePath, 5000, 25, stopHeadWait.signal);
          return fakeGatewayFinalText("DONE_AFTER_HEAD");
        });
        try {
          const env = {
            ...fxChildEnv({
              HOME: home,
              AI_GATEWAY_API_KEY: "fake-head-key",
              FX_MODEL: FAKE_GATEWAY_MODEL,
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
              FX_TRACE_LOG: tracePath,
              FX_ERR_PATH: errPath,
              FX_STATUS_PATH: statusPath,
              FX_HEAD_OUT: headOutPath,
              FX_HEAD_DONE: headDonePath,
            }),
          };
          const proc = Bun.spawn(
            [
              "sh",
              "-c",
              '("$0" "$@" 2>"$FX_ERR_PATH"; echo $? > "$FX_STATUS_PATH") | (head -n 1 > "$FX_HEAD_OUT"; exec <&-; touch "$FX_HEAD_DONE")',
              FX_BIN,
              "ask",
              "--stream-events",
              "--no-save",
              "--full-access",
              "--model",
              FAKE_GATEWAY_MODEL,
              "hello",
            ],
            { cwd: workspace, env: plainEnv(env), stdin: "ignore", stdout: "ignore", stderr: "ignore" },
          );
          await proc.exited;
          expect(Number(readFileSync(statusPath, "utf8").trim())).toBe(141);
          const headLine = JSON.parse(readFileSync(headOutPath, "utf8").trim());
          expect(headLine.type).toBe("turn_start");
          const trace = readFileSync(tracePath, "utf8");
          expect(trace).toContain("stream result dropped reason=OutputReaderGone");
        } finally {
          stopHeadWait.abort();
          gateway.stop();
          cleanupIsolatedTestHome(home);
        }
      }

      // Case 2: `> /dev/full` fails turn_start with OutputWriteFailed and logs one drop line.
      if (existsSync("/dev/full")) {
        const home = createIsolatedTestHome();
        const workspace = join(home, "workspace");
        mkdirSync(workspace, { recursive: true });
        const tracePath = join(home, "full-trace.log");
        const errPath = join(home, "full.err");
        const statusPath = join(home, "full.status");
        const gateway = startFakeGateway([fakeGatewayFinalText("UNREACHABLE")]);
        try {
          const env = {
            ...fxChildEnv({
              HOME: home,
              AI_GATEWAY_API_KEY: "fake-full-key",
              FX_MODEL: FAKE_GATEWAY_MODEL,
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
              FX_TRACE_LOG: tracePath,
              FX_ERR_PATH: errPath,
              FX_STATUS_PATH: statusPath,
            }),
          };
          const proc = Bun.spawn(
            [
              "sh",
              "-c",
              '"$0" "$@" >/dev/full 2>"$FX_ERR_PATH"; echo $? > "$FX_STATUS_PATH"',
              FX_BIN,
              "ask",
              "--stream-events",
              "--no-save",
              "--full-access",
              "--model",
              FAKE_GATEWAY_MODEL,
              "hello",
            ],
            { cwd: workspace, env: plainEnv(env), stdin: "ignore", stdout: "ignore", stderr: "ignore" },
          );
          await proc.exited;
          expect(Number(readFileSync(statusPath, "utf8").trim())).toBe(1);
          const stderr = readFileSync(errPath, "utf8");
          expect(stderr).not.toContain("OutputWriteFailed");
          expect(stderr).toContain("couldn't write the output");
          const trace = readFileSync(tracePath, "utf8");
          expect(trace.match(/stream result dropped reason=OutputWriteFailed/g)?.length).toBe(1);
        } finally {
          gateway.stop();
          cleanupIsolatedTestHome(home);
        }
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --system --stream-events skips --stream-events as value",
    async () => {
      const home = createIsolatedTestHome();
      try {
        const res = await runFx(["ask", "--system", "--stream-events"], {
          env: { FX_HOME: home },
          timeoutMs: TIMEOUT,
        });
        expect(res.code).toBe(2);
        expect(res.stdout).toBe("");
        expect(res.stderr).toContain("missing prompt");
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --stream-events abbreviates workspace paths for read_file and write_file",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      const outsideDir = join(home, "outside");
      mkdirSync(join(workspace, "sub"), { recursive: true });
      mkdirSync(outsideDir, { recursive: true });
      const insideRead = join(workspace, "sub", "a.txt");
      const insideWrite = join(workspace, "b.txt");
      const outsideRead = join(outsideDir, "ext.txt");
      writeFileSync(insideRead, "inside\n");
      writeFileSync(outsideRead, "outside\n");

      let step = 0;
      const gateway = startDynamicFakeGateway(async () => {
        step += 1;
        if (step === 1) {
          return fakeGatewaySse([
            { type: "tool-input-start", id: "call_r_in", toolName: "read_file" },
            {
              type: "tool-call",
              toolCallId: "call_r_in",
              toolName: "read_file",
              input: { path: insideRead },
            },
            { type: "tool-input-start", id: "call_w_in", toolName: "write_file" },
            {
              type: "tool-call",
              toolCallId: "call_w_in",
              toolName: "write_file",
              input: { path: insideWrite, content: "written\n" },
            },
            { type: "tool-input-start", id: "call_r_out", toolName: "read_file" },
            {
              type: "tool-call",
              toolCallId: "call_r_out",
              toolName: "read_file",
              input: { path: outsideRead },
            },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "STOP" } },
          ]);
        }
        return fakeGatewayFinalText("PATHS_DONE");
      });
      try {
        const env = {
          AI_GATEWAY_API_KEY: "test-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };
        const res = await runFx(
          ["ask", "--stream-events", "--no-save", "--full-access", "--model", FAKE_GATEWAY_MODEL, "paths"],
          { cwd: workspace, env, timeoutMs: TIMEOUT },
        );
        expect(res.code).toBe(0);
        const events = res.stdout.trimEnd().split("\n").map((line) => JSON.parse(line));
        const starts = events.filter((e) => e.type === "tool_start");
        expect(starts.map((e) => ({ call_id: e.call_id, target: e.target }))).toEqual([
          { call_id: "call_r_in", target: "sub/a.txt" },
          { call_id: "call_w_in", target: "b.txt" },
          { call_id: "call_r_out", target: outsideRead },
        ]);
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --stream-events abbreviates symlinked workspace paths for read_file and write_file",
    async () => {
      const home = createIsolatedTestHome();
      const realWorkspace = join(home, "real");
      const linkWorkspace = join(home, "link");
      const outsideDir = join(home, "outside");
      mkdirSync(join(realWorkspace, "sub"), { recursive: true });
      mkdirSync(outsideDir, { recursive: true });
      symlinkSync(realWorkspace, linkWorkspace);
      const realRead = join(realWorkspace, "sub", "a.txt");
      const linkRead = join(linkWorkspace, "sub", "a.txt");
      const linkWrite = join(linkWorkspace, "b.txt");
      const outsideRead = join(outsideDir, "ext.txt");
      writeFileSync(realRead, "inside\n");
      writeFileSync(outsideRead, "outside\n");

      let step = 0;
      const gateway = startDynamicFakeGateway(async () => {
        step += 1;
        if (step === 1) {
          return fakeGatewaySse([
            { type: "tool-input-start", id: "call_r_link", toolName: "read_file" },
            {
              type: "tool-call",
              toolCallId: "call_r_link",
              toolName: "read_file",
              input: { path: linkRead },
            },
            { type: "tool-input-start", id: "call_w_link", toolName: "write_file" },
            {
              type: "tool-call",
              toolCallId: "call_w_link",
              toolName: "write_file",
              input: { path: linkWrite, content: "written\n" },
            },
            { type: "tool-input-start", id: "call_r_out", toolName: "read_file" },
            {
              type: "tool-call",
              toolCallId: "call_r_out",
              toolName: "read_file",
              input: { path: outsideRead },
            },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "STOP" } },
          ]);
        }
        return fakeGatewayFinalText("SYMLINK_PATHS_DONE");
      });
      try {
        const env = {
          AI_GATEWAY_API_KEY: "test-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };
        const res = await runFx(
          ["ask", "--stream-events", "--no-save", "--full-access", "--model", FAKE_GATEWAY_MODEL, "paths"],
          { cwd: linkWorkspace, env, timeoutMs: TIMEOUT },
        );
        expect(res.code).toBe(0);
        const events = res.stdout.trimEnd().split("\n").map((line) => JSON.parse(line));
        const starts = events.filter((e) => e.type === "tool_start");
        expect(starts.map((e) => ({ call_id: e.call_id, target: e.target }))).toEqual([
          { call_id: "call_r_link", target: "sub/a.txt" },
          { call_id: "call_w_link", target: "b.txt" },
          { call_id: "call_r_out", target: outsideRead },
        ]);
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --stream-events emits tool_start before malformed or provisional tool_end",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(workspace, "notes.txt"), "note\n");

      let step = 0;
      const gateway = startDynamicFakeGateway(async () => {
        step += 1;
        if (step === 1) {
          return fakeGatewaySse([
            { type: "tool-input-start", id: "read_malformed", toolName: "read_file" },
            {
              type: "tool-call",
              toolCallId: "read_malformed",
              toolName: "read_file",
              input: { path: "notes.txt" },
            },
            { type: "finish", finishReason: { unified: "error", raw: "MALFORMED_FUNCTION_CALL" } },
          ]);
        }
        return fakeGatewayFinalText("RECOVERED_AFTER_MALFORMED");
      });
      try {
        const env = {
          AI_GATEWAY_API_KEY: "test-key",
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_DISABLE_KEYCHAIN: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        };
        const res = await runFx(
          ["ask", "--stream-events", "--no-save", "--auto", "--model", FAKE_GATEWAY_MODEL, "Read notes.txt."],
          { cwd: workspace, env, timeoutMs: TIMEOUT },
        );
        expect(res.code).toBe(0);
        const events = res.stdout.trimEnd().split("\n").map((line) => JSON.parse(line));
        const open = new Set<string>();
        let sawMalformedEnd = false;
        for (const ev of events) {
          if (ev.type === "tool_start") {
            expect(open.has(ev.call_id)).toBe(false);
            open.add(ev.call_id);
          } else if (ev.type === "tool_end") {
            expect(open.has(ev.call_id)).toBe(true);
            open.delete(ev.call_id);
            if (ev.call_id === "read_malformed") sawMalformedEnd = true;
          }
        }
        expect(sawMalformedEnd).toBe(true);
        expect(open.size).toBe(0);
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --stream-events closes tool_end and fills result fields on NonInteractivePermissionRequired",
    async () => {
      for (const mode of ["stream", "json"] as const) {
        const home = createIsolatedTestHome();
        const workspace = join(home, "workspace");
        mkdirSync(workspace, { recursive: true });
        const gateway = startDynamicFakeGateway(async () =>
          fakeGatewaySse([
            { type: "tool-input-start", id: "call_deny", toolName: "shell" },
            {
              type: "tool-call",
              toolCallId: "call_deny",
              toolName: "shell",
              input: { action: "run", command: "echo nope" },
            },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "STOP" } },
          ]),
        );
        try {
          const env = {
            AI_GATEWAY_API_KEY: "test-key",
            VERCEL_OIDC_TOKEN: undefined,
            HOME: home,
            FX_DISABLE_KEYCHAIN: "1",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          };
          const flag = mode === "stream" ? "--stream-events" : "--json";
          const res = await runFx(
            ["ask", flag, "--ask", "--model", FAKE_GATEWAY_MODEL, "run echo nope"],
            { cwd: workspace, env, timeoutMs: TIMEOUT },
          );
          expect(res.code).toBe(1);
          if (mode === "stream") {
            const events = res.stdout.trimEnd().split("\n").map((line) => JSON.parse(line));
            expect(events.map((e) => e.type)).toEqual(["turn_start", "tool_start", "tool_end", "result"]);
            expect(events[2]).toMatchObject({
              type: "tool_end",
              call_id: "call_deny",
              name: "shell",
              status: "denied",
            });
            expect(events[3]).toMatchObject({
              type: "result",
              exit_code: 1,
              model: FAKE_GATEWAY_MODEL,
              steps: 1,
              error: "NonInteractivePermissionRequired",
            });
            expect(events[3].session_id.length).toBeGreaterThan(0);
            expect(events[3].session_id).toBe(events[0].session_id);
          } else {
            const parsed = JSON.parse(res.stdout);
            expect(parsed).toMatchObject({
              exit_code: 1,
              model: FAKE_GATEWAY_MODEL,
              steps: 1,
              error: "NonInteractivePermissionRequired",
            });
            expect(parsed.session_id.length).toBeGreaterThan(0);
          }
        } finally {
          gateway.stop();
          cleanupIsolatedTestHome(home);
        }
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --stream-events matches --json stderr on content_filter recovery",
    async () => {
      const results: Record<"json" | "stream", { code: number; stderr: string; stdout: string }> = {
        json: { code: -1, stderr: "", stdout: "" },
        stream: { code: -1, stderr: "", stdout: "" },
      };
      for (const mode of ["json", "stream"] as const) {
        const home = createIsolatedTestHome();
        const workspace = join(home, "workspace");
        mkdirSync(workspace, { recursive: true });
        let req = 0;
        const gateway = startDynamicFakeGateway(async () => {
          req += 1;
          if (req <= 4) {
            return fakeGatewaySse([
              { type: "finish", finishReason: { unified: "content-filter", raw: "content_filter" } },
            ]);
          }
          return fakeGatewayFinalText("UNREACHABLE");
        });
        try {
          const env = {
            AI_GATEWAY_API_KEY: "test-key",
            VERCEL_OIDC_TOKEN: undefined,
            HOME: home,
            FX_DISABLE_KEYCHAIN: "1",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          };
          const flag = mode === "stream" ? "--stream-events" : "--json";
          const res = await runFx(
            ["ask", flag, "--no-save", "--model", FAKE_GATEWAY_MODEL, "trigger content filter"],
            { cwd: workspace, env, timeoutMs: TIMEOUT },
          );
          results[mode] = { code: res.code, stderr: res.stderr, stdout: res.stdout };
        } finally {
          gateway.stop();
          cleanupIsolatedTestHome(home);
        }
      }
      expect(results.json.code).toBe(1);
      expect(results.stream.code).toBe(1);
      expect(results.json.stderr).not.toContain("⚠ blocked");
      expect(results.stream.stderr).not.toContain("⚠ blocked");
      expect(results.stream.stderr).toBe(results.json.stderr);
    },
    TIMEOUT,
  );

  test(
    "fx ask --stream-events avoids a second write try on mid-turn OutputWriteFailed",
    async () => {
      const home = createIsolatedTestHome();
      const workspace = join(home, "workspace");
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(workspace, "q.txt"), "hello\n");
      const outPath = join(home, "out.txt");
      const errPath = join(home, "err.txt");
      const gateway = startFakeGateway([
        fakeGatewaySse([
          { type: "tool-input-start", id: "c1", toolName: "read_file" },
          { type: "tool-call", toolCallId: "c1", toolName: "read_file", input: { path: "q.txt" } },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]),
        fakeGatewayFinalText("DONE_AFTER_WRITE_FAIL"),
      ]);
      try {
        // The file-size limit below also cuts off an instrumented build's
        // profile, so LLVM_PROFILE_FILE points into this test's home: the
        // broken profile then stays out of the PGSO training profiles, as in
        // tui-startup.test.ts "a debug recording that cannot start says why".
        const env = fxChildEnv({
          HOME: home,
          AI_GATEWAY_API_KEY: "test-key",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_TRACE_STDERR: "1",
          FX_TRACE_SCOPES: "cli_ask,core",
          LLVM_PROFILE_FILE: join(home, "limited-%p.profraw"),
        });
        const pyScript = [
          "import resource, signal, subprocess, sys",
          "def limit():",
          "    signal.signal(signal.SIGXFSZ, signal.SIG_IGN)",
          "    resource.setrlimit(resource.RLIMIT_FSIZE, (150, 150))",
          "p = subprocess.Popen(sys.argv[3:], stdout=open(sys.argv[1], 'wb'), stderr=subprocess.PIPE, preexec_fn=limit)",
          "_, stderr_bytes = p.communicate()",
          "open(sys.argv[2], 'wb').write(stderr_bytes)",
          "sys.exit(p.returncode)",
        ].join("\n");
        const proc = Bun.spawn(
          [
            "python3",
            "-c",
            pyScript,
            outPath,
            errPath,
            FX_BIN,
            "ask",
            "--stream-events",
            "--no-save",
            "--full-access",
            "--model",
            FAKE_GATEWAY_MODEL,
            "read q.txt",
          ],
          { cwd: workspace, env: plainEnv(env), stdin: "ignore", stdout: "pipe", stderr: "pipe" },
        );
        const exitCode = await proc.exited;
        expect(exitCode).toBe(1);
        const stderr = readFileSync(errPath, "utf8");
        expect(stderr).toContain("couldn't write the output");
        expect(stderr.match(/ask output write failed/g)?.length).toBe(1);
        expect(stderr.match(/stream result dropped reason=OutputWriteFailed/g)?.length).toBe(1);
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --model --json skips --json as value and --quiet preserves stream parity and stderr progress",
    async () => {
      // D1: --model consumes --json as its value so missing prompt writes no JSON to stdout.
      {
        const home = createIsolatedTestHome();
        try {
          const res = await runFx(["ask", "--model", "--json"], {
            env: { FX_HOME: home },
            timeoutMs: TIMEOUT,
          });
          expect(res.code).toBe(2);
          expect(res.stdout).toBe("");
          expect(res.stderr).toContain("missing prompt");
        } finally {
          cleanupIsolatedTestHome(home);
        }
      }

      // D2: --stream-events --quiet keeps event order on stdout and tool progress on stderr.
      {
        const eventTypes: Record<"plain" | "quiet", string[]> = { plain: [], quiet: [] };
        let quietStderr = "";
        for (const quiet of [false, true]) {
          const home = createIsolatedTestHome();
          const workspace = join(home, "workspace");
          mkdirSync(workspace, { recursive: true });
          writeFileSync(join(workspace, "q.txt"), "hello\n");
          let step = 0;
          const gateway = startDynamicFakeGateway(async () => {
            step += 1;
            if (step === 1) {
              return fakeGatewaySse([
                { type: "tool-input-start", id: "c_q1", toolName: "read_file" },
                { type: "tool-call", toolCallId: "c_q1", toolName: "read_file", input: { path: "q.txt" } },
                { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
              ]);
            }
            return fakeGatewayFinalText("QUIET_OK");
          });
          try {
            const env = {
              AI_GATEWAY_API_KEY: "test-key",
              VERCEL_OIDC_TOKEN: undefined,
              HOME: home,
              FX_DISABLE_KEYCHAIN: "1",
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            };
            const args = ["ask", "--stream-events", "--no-save", "--full-access", "--model", FAKE_GATEWAY_MODEL];
            if (quiet) args.push("--quiet");
            args.push("read q.txt");
            const res = await runFx(args, { cwd: workspace, env, timeoutMs: TIMEOUT });
            expect(res.code).toBe(0);
            const events = res.stdout.trimEnd().split("\n").map((line) => JSON.parse(line));
            eventTypes[quiet ? "quiet" : "plain"] = events.map((e) => e.type);
            if (quiet) quietStderr = res.stderr;
          } finally {
            gateway.stop();
            cleanupIsolatedTestHome(home);
          }
        }
        expect(eventTypes.plain).toEqual(["turn_start", "tool_start", "tool_end", "result"]);
        expect(eventTypes.quiet).toEqual(eventTypes.plain);
        expect(quietStderr).toContain("Reading q.txt");
      }
    },
    TIMEOUT,
  );
});

describe.skipIf(process.platform !== "linux" || !PRELOADS_LIBRARIES)("fx ask on a revoked terminal, Linux", () => {
  const mcpTool = "mcp_fixture_echo";

  test("a revoked terminal at an MCP question ends the ask quietly with 129 and answers nothing", async () => {
    const home = realpathSync(createIsolatedTestHome());
    const dir = join(home, "pty");
    mkdirSync(dir);
    const library = join(dir, "stdin-eio-linux.so");
    const built = Bun.spawnSync(["cc", "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", join(import.meta.dirname, "fixtures", "stdin-eio-linux.c"), "-o", library, "-ldl"]);
    expect(built.stderr.toString()).toBe("");
    expect(built.exitCode).toBe(0);
    const arm = join(dir, "stdin-eio.arm");
    const record = join(dir, "stdin-eio.record");
    const trace = join(home, "trace.log");
    const wireLog = join(home, "mcp-wire.jsonl");
    mkdirSync(join(home, ".fx"), { recursive: true });
    writeFileSync(
      join(home, ".fx", "mcp.json"),
      JSON.stringify({
        mcp: {
          fixture: {
            type: "local",
            command: [process.execPath, join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs")],
            enabled: true,
            environment: {
              FX_MCP_WIRE_LOG: wireLog,
              FX_MCP_PID_PATH: join(home, "mcp.pid"),
              FX_MCP_MODE: "mrtr_input_required",
              FX_MCP_COMPACT_FIELD: JSON.stringify({
                type: "string",
                title: "Team",
                oneOf: [
                  { const: "design", title: "Design" },
                  { const: "ops", title: "Operations" },
                ],
              }),
              FX_STDIN_EIO_ARM: "/nonexistent-fx-mcp-eio",
              LD_PRELOAD: "",
            },
          },
        },
      }),
    );
    const gateway = startFakeGateway([
      fakeGatewayToolCall("select_mcp", "toolbox", { open: mcpTool }),
      () => {
        // The terminal fails from here on, when fx reads the question's answer.
        writeFileSync(arm, "");
        return fakeGatewayToolCall("call_mcp", "toolbox", { run: mcpTool, arguments: { text: "hello" } });
      },
      fakeGatewayFinalText("Team saved.\n"),
    ]);
    // The question needs a terminal on stdin, stdout and stderr, as fx ask asks for one only then.
    mkdirSync(join(dir, "holder"));
    mkdirSync(join(dir, "holder-err"));
    const holder = await PtySession.launch({ bin: "/bin/sleep", args: ["600"], env: {}, cwd: home, dir: join(dir, "holder") });
    const holderErr = await PtySession.launch({ bin: "/bin/sleep", args: ["600"], env: {}, cwd: home, dir: join(dir, "holder-err") });
    try {
      const ttyPath = readFileSync(join(dir, "holder", "tty"), "utf8").trim();
      const errTtyPath = readFileSync(join(dir, "holder-err", "tty"), "utf8").trim();
      const fx = Bun.spawn(["/bin/sh", "-c", 'exec "$1" ask --auto --no-save "Choose the team." 0<"$2" 1>"$3" 2>"$3"', "sh", FX_BIN, ttyPath, errTtyPath], {
        cwd: home,
        env: plainEnv(fxChildEnv({
          HOME: home,
          FX_HOME: join(home, ".fx"),
          AI_GATEWAY_API_KEY: "mcp-eio-key",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_PERMISSION_MODE: "auto",
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_NO_OPEN_BROWSER: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          LD_PRELOAD: library,
          FX_STDIN_EIO_ARM: arm,
          FX_STDIN_EIO_RECORD: record,
          FX_TRACE_LOG: trace,
          FX_TRACE_SCOPES: "mcp",
        })),
        stdin: "ignore",
        stdout: "ignore",
        stderr: "ignore",
      });
      let timedOut = false;
      const timer = setTimeout(() => {
        timedOut = true;
        fx.kill("SIGKILL");
      }, 45_000);
      try {
        const exitCode = await fx.exited;
        expect(timedOut).toBe(false);
        expect(exitCode).toBe(129);
        expect(readFileSync(record, "utf8")).toContain("readv-eio");
        expect(readFileSync(trace, "utf8")).toContain("MCP question not answered server=fixture err=TerminalHungUp");
        expect(gateway.requests.length).toBe(2);
      } finally {
        clearTimeout(timer);
      }
    } finally {
      await holder.dispose();
      await holderErr.dispose();
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 60_000);

  test("a revoked terminal at a 2025 elicitation ends the ask at once, cancels the tool, and asks nothing more", async () => {
    const elicitTool = "mcp_elicit2025_ask_twice";
    const home = realpathSync(createIsolatedTestHome());
    const dir = join(home, "pty");
    mkdirSync(dir);
    const library = join(dir, "stdin-eio-linux.so");
    const built = Bun.spawnSync(["cc", "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", join(import.meta.dirname, "fixtures", "stdin-eio-linux.c"), "-o", library, "-ldl"]);
    expect(built.stderr.toString()).toBe("");
    expect(built.exitCode).toBe(0);
    const arm = join(dir, "stdin-eio.arm");
    const record = join(dir, "stdin-eio.record");
    const trace = join(home, "trace.log");
    const serverLog = join(home, "elicit-2025.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    writeFileSync(
      join(home, ".fx", "mcp.json"),
      JSON.stringify({
        mcp: {
          elicit2025: {
            type: "local",
            command: [process.execPath, join(import.meta.dirname, "fixtures", "mcp-elicit-2025-stdio.mjs")],
            enabled: true,
            environment: {
              FX_MCP_ELICIT_LOG: serverLog,
              FX_MCP_ELICIT_SLOW_MS: "30000",
              FX_STDIN_EIO_ARM: "/nonexistent-fx-mcp-eio",
              LD_PRELOAD: "",
            },
          },
        },
      }),
    );
    const gateway = startFakeGateway([
      fakeGatewayToolCall("select_mcp", "toolbox", { open: elicitTool }),
      () => {
        // The terminal fails from here on, when fx reads the first question's answer.
        writeFileSync(arm, "");
        return fakeGatewayToolCall("call_mcp", "toolbox", { run: elicitTool, arguments: {} });
      },
      fakeGatewayFinalText("Done.\n"),
    ]);
    mkdirSync(join(dir, "holder"));
    mkdirSync(join(dir, "holder-err"));
    const holder = await PtySession.launch({ bin: "/bin/sleep", args: ["600"], env: {}, cwd: home, dir: join(dir, "holder") });
    const holderErr = await PtySession.launch({ bin: "/bin/sleep", args: ["600"], env: {}, cwd: home, dir: join(dir, "holder-err") });
    try {
      const ttyPath = readFileSync(join(dir, "holder", "tty"), "utf8").trim();
      const errTtyPath = readFileSync(join(dir, "holder-err", "tty"), "utf8").trim();
      const started = Date.now();
      const fx = Bun.spawn(["/bin/sh", "-c", 'exec "$1" ask --auto --no-save "Run ask_twice." 0<"$2" 1>"$3" 2>"$3"', "sh", FX_BIN, ttyPath, errTtyPath], {
        cwd: home,
        env: plainEnv(fxChildEnv({
          HOME: home,
          FX_HOME: join(home, ".fx"),
          AI_GATEWAY_API_KEY: "mcp-elicit2025-key",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_PERMISSION_MODE: "auto",
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_NO_OPEN_BROWSER: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          LD_PRELOAD: library,
          FX_STDIN_EIO_ARM: arm,
          FX_STDIN_EIO_RECORD: record,
          FX_TRACE_LOG: trace,
          FX_TRACE_SCOPES: "mcp",
        })),
        stdin: "ignore",
        stdout: "ignore",
        stderr: "ignore",
      });
      let timedOut = false;
      const timer = setTimeout(() => {
        timedOut = true;
        fx.kill("SIGKILL");
      }, 45_000);
      try {
        const exitCode = await fx.exited;
        const elapsed = Date.now() - started;
        expect(timedOut).toBe(false);
        expect(exitCode).toBe(129);
        // The tool would run for 30 s; fx must not wait for it.
        expect(elapsed).toBeLessThan(15_000);
        expect((readFileSync(record, "utf8").match(/readv-eio/g) || []).length).toBe(1);
        expect((readFileSync(trace, "utf8").match(/MCP question not answered server=elicit2025 err=TerminalHungUp/g) || []).length).toBe(1);
        // The server learns that the call was cancelled. The cancel can arrive after fx has exited.
        const deadline = Date.now() + 10_000;
        while (!(existsSync(serverLog) && readFileSync(serverLog, "utf8").includes("GOT_CANCEL")) && Date.now() < deadline) {
          await Bun.sleep(50);
        }
        const serverLines = existsSync(serverLog) ? readFileSync(serverLog, "utf8") : "";
        expect(serverLines).toContain("GOT_CANCEL");
        expect(serverLines).not.toContain("RETURNING_SLOW_RESULT");
      } finally {
        clearTimeout(timer);
      }
    } finally {
      await holder.dispose();
      await holderErr.dispose();
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 60_000);
});

describe.skipIf(process.platform !== "linux" || !PRELOADS_LIBRARIES)("fx mcp call on a revoked terminal, Linux", () => {
  test.each([
    ["a read error", {}, "readv-eio"],
    ["end of input", { FX_STDIN_HANGUP_EOF: "1" }, "readv-eof"],
  ])("fx mcp call with its arguments on stdin revoked as %s ends quietly with 129 and sends no call", async (_how, mode, recorded) => {
    const home = realpathSync(createIsolatedTestHome());
    const dir = join(home, "pty");
    mkdirSync(dir);
    const library = join(dir, "stdin-eio-linux.so");
    const built = Bun.spawnSync(["cc", "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", join(import.meta.dirname, "fixtures", "stdin-eio-linux.c"), "-o", library, "-ldl"]);
    expect(built.stderr.toString()).toBe("");
    expect(built.exitCode).toBe(0);
    const arm = join(dir, "stdin-eio.arm");
    const record = join(dir, "stdin-eio.record");
    const errPath = join(dir, "fx.stderr");
    const bridgePath = join(dir, "bridge.sock");
    let connections = 0;
    // A bridge that counts connections: a call that reaches it would show here.
    const bridge = Bun.listen({ unix: bridgePath, socket: { open() { connections += 1; }, data() {} } });
    // The terminal is revoked from the start, so fx's stdin reads fail or end, as the mode says.
    writeFileSync(arm, "");
    mkdirSync(join(dir, "holder"));
    const holder = await PtySession.launch({ bin: "/bin/sleep", args: ["600"], env: {}, cwd: home, dir: join(dir, "holder") });
    try {
      const ttyPath = readFileSync(join(dir, "holder", "tty"), "utf8").trim();
      const fx = Bun.spawn(["/bin/sh", "-c", 'exec "$1" mcp call mcp_fixture_echo - 0<"$2" 2>"$3"', "sh", FX_BIN, ttyPath, errPath], {
        cwd: home,
        env: plainEnv(fxChildEnv({
          HOME: home,
          FX_HOME: join(home, ".fx"),
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_MCP_CALL_SOCKET: bridgePath,
          ...mode,
          LD_PRELOAD: library,
          FX_STDIN_EIO_ARM: arm,
          FX_STDIN_EIO_RECORD: record,
        })),
        stdin: "ignore",
        stdout: "pipe",
        stderr: "ignore",
      });
      let timedOut = false;
      const timer = setTimeout(() => {
        timedOut = true;
        fx.kill("SIGKILL");
      }, 45_000);
      try {
        const exitCode = await fx.exited;
        const stdout = await new Response(fx.stdout).text();
        expect(timedOut).toBe(false);
        expect(exitCode).toBe(129);
        expect(stdout).toBe("");
        expect(readFileSync(errPath, "utf8")).toBe("");
        expect(readFileSync(record, "utf8")).toContain(recorded);
        expect(connections).toBe(0);
      } finally {
        clearTimeout(timer);
      }
    } finally {
      bridge.stop(true);
      await holder.dispose();
      cleanupIsolatedTestHome(home);
    }
  }, 60_000);
});

describe.skipIf(process.platform !== "linux" || !PRELOADS_LIBRARIES)("fx ask prompt on a revoked terminal, Linux", () => {
  test("fx ask --no-save with stdin revoked ends quietly with 129 and writes nothing to stderr", async () => {
    const home = realpathSync(createIsolatedTestHome());
    const dir = join(home, "pty");
    mkdirSync(dir);
    const library = join(dir, "stdin-eio-linux.so");
    const built = Bun.spawnSync(["cc", "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", join(import.meta.dirname, "fixtures", "stdin-eio-linux.c"), "-o", library, "-ldl"]);
    expect(built.stderr.toString()).toBe("");
    expect(built.exitCode).toBe(0);
    const arm = join(dir, "stdin-eio.arm");
    const record = join(dir, "stdin-eio.record");
    const errPath = join(dir, "fx.stderr");
    // The terminal is revoked from the start, so fx's stdin reads fail with EIO.
    writeFileSync(arm, "");
    const gateway = startFakeGateway([fakeGatewayFinalText("answer one\n")]);
    mkdirSync(join(dir, "holder"));
    const holder = await PtySession.launch({ bin: "/bin/sleep", args: ["600"], env: {}, cwd: home, dir: join(dir, "holder") });
    try {
      const ttyPath = readFileSync(join(dir, "holder", "tty"), "utf8").trim();
      const fx = Bun.spawn(["/bin/sh", "-c", 'exec "$1" ask --no-save 0<"$2" 2>"$3"', "sh", FX_BIN, ttyPath, errPath], {
        cwd: home,
        env: plainEnv(fxChildEnv({
          HOME: home,
          FX_HOME: join(home, ".fx"),
          AI_GATEWAY_API_KEY: "stdin-eio-key",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_NO_OPEN_BROWSER: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          LD_PRELOAD: library,
          FX_STDIN_EIO_ARM: arm,
          FX_STDIN_EIO_RECORD: record,
        })),
        stdin: "ignore",
        stdout: "pipe",
        stderr: "ignore",
      });
      let timedOut = false;
      const timer = setTimeout(() => {
        timedOut = true;
        fx.kill("SIGKILL");
      }, 45_000);
      try {
        const exitCode = await fx.exited;
        expect(timedOut).toBe(false);
        expect(exitCode).toBe(129);
        expect(readFileSync(errPath, "utf8")).toBe("");
        expect(readFileSync(record, "utf8")).toContain("readv-eio");
        expect(gateway.requests.length).toBe(0);
      } finally {
        clearTimeout(timer);
      }
    } finally {
      await holder.dispose();
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 60_000);
});

// A hang-up at a question ends `fx ask` at once: exit 129, nothing written after it, one question, and no
// further model request. The question is asked by an MCP tool or by a shell command's runner setup.
describe.skipIf(process.platform !== "linux")("fx ask hang-up ends the turn, Linux", () => {
  const MCP_QUESTION = "Choose a number or enter a value";
  const COPY_QUESTION = "Copy this repository";

  // CSI, OSC, then every other ECMA-35 escape, such as ESC 7 or ESC ( B,
  // so no byte of one is left as text.
  function plainText(text: string): string {
    return text
      .replace(/\x1b\[[0-9;?]*[ -\/]*[@-~]/g, "")
      .replace(/\x1b\][^\x07\x1b]*(\x07|\x1b\\)/g, "")
      .replace(/\x1b[ -\/]*[0-~]/g, "")
      .replace(/\r/g, "");
  }

  test("plainText leaves no byte of ESC 7 or ESC ( B", () => {
    expect(plainText("pa01\x1b7pa02\x1b(Bpa03\r\n")).toBe("pa01pa02pa03\n");
  });

  function countOf(text: string, needle: string): number {
    return text.split(needle).length - 1;
  }

  /** Runs `fx ask` with its stdin and its output on PTYs. The stdin master closes when `question` shows, as a hang-up does. With `callHold`, it closes once the MCP call has started, and the call is released after that. */
  async function askThenHangUp(
    home: string,
    workspace: string,
    env: Record<string, string>,
    question: string,
    gateway: { requests: unknown[]; stop(): void },
    askArgs = '--no-save "Run it."',
    siblingStarted?: string,
    beforeHangUp?: () => void,
    callHold?: { started: string; release: string },
  ) {
    const dir = join(home, "pty");
    mkdirSync(dir, { recursive: true });
    mkdirSync(join(dir, "holder"));
    mkdirSync(join(dir, "holder-err"));
    const holder = await PtySession.launch({ bin: "/bin/sleep", args: ["600"], env: {}, cwd: home, dir: join(dir, "holder") });
    const holderErr = await PtySession.launch({ bin: "/bin/sleep", args: ["600"], env: {}, cwd: home, dir: join(dir, "holder-err") });
    try {
      const ttyPath = readFileSync(join(dir, "holder", "tty"), "utf8").trim();
      const errTtyPath = readFileSync(join(dir, "holder-err", "tty"), "utf8").trim();
      const fx = Bun.spawn(["/bin/sh", "-c", `exec "$1" ask --full-access ${askArgs} 0<"$2" 1>"$3" 2>"$3"`, "sh", FX_BIN, ttyPath, errTtyPath], {
        cwd: workspace,
        env: plainEnv(env),
        stdin: "ignore",
        stdout: "ignore",
        stderr: "ignore",
      });
      let timedOut = false;
      const timer = setTimeout(() => {
        timedOut = true;
        fx.kill("SIGKILL");
      }, 30_000);
      try {
        if (callHold) {
          // The call is released only after the hang-up, so no question can be on screen before it.
          expect(await fileAppears(callHold.started)).toBe(true);
        } else {
          // Wait until both the question heading and the final input prompt
          // line have flushed; each line is a separate stderr write in cli_ask,
          // so hanging up as soon as the title appears can catch the trailing
          // option/prompt lines in `afterHangUp`.
          const shown = await holderErr.waitForOutput((output) => {
            const text = plainText(output);
            return text.includes(question) && text.includes(`${MCP_QUESTION}:`);
          }, 20_000);
          expect(shown).toBe(true);
        }
        if (siblingStarted) {
          // The sibling's shell command must be running when the hang-up tears the tree down.
          expect(await fileAppears(siblingStarted)).toBe(true);
        }
        const hungUpAt = Date.now();
        const outputAtHangUp = holderErr.output().length;
        const modelRequestsAtHangUp = gateway.requests.length;
        beforeHangUp?.();
        holder.hangUp();
        if (callHold) writeFileSync(callHold.release, "");
        const code = await fx.exited;
        const elapsedMs = Date.now() - hungUpAt;
        await holderErr.waitForQuietOutput(200, 5_000);
        return {
          code,
          timedOut,
          elapsedMs,
          // Escape sequences after the hang-up are the terminal's mode restore on exit (RULES D7, RULES P2). Only text counts.
          output: plainText(holderErr.output()),
          afterHangUp: plainText(holderErr.output().slice(outputAtHangUp)).trim(),
          questions: countOf(plainText(holderErr.output()), question),
          modelRequestsAtHangUp,
          modelRequests: gateway.requests.length,
        };
      } finally {
        clearTimeout(timer);
        if (fx.exitCode === null) fx.kill("SIGKILL");
      }
    } finally {
      await holder.dispose();
      await holderErr.dispose();
    }
  }

  test("[dev-experiment:sandbox_execution] a hang-up at the copy question of a shell command's runner setup ends the turn with 129", async () => {
    const home = realpathSync(createIsolatedTestHome());
    const workspace = join(home, "work");
    mkdirSync(workspace);
    writeFileSync(join(workspace, "a.txt"), "hello\n");
    spawnSync("git", ["init", "-q"], { cwd: workspace });
    spawnSync("git", ["add", "a.txt"], { cwd: workspace });
    spawnSync("git", ["-c", "user.name=fx", "-c", "user.email=fx@example.com", "commit", "-q", "-m", "initial"], { cwd: workspace });
    mkdirSync(join(home, ".fx", "sandbox"), { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ experimental: { sandbox_execution: true } }));
    writeFileSync(
      join(home, ".fx", "sandbox", "config.json"),
      JSON.stringify({
        rules: [
          { command: "echo isolated-one", runner: "isolated" },
          { command: "echo isolated-two", runner: "isolated" },
        ],
      }),
    );
    const setup = startRemoteSetupFixture({ macRoots: [home] });
    const gateway = startFakeGateway([
      fakeGatewayToolCall("call-1", "shell", { command: "echo isolated-one" }),
      fakeGatewayToolCall("call-2", "shell", { command: "echo isolated-two" }),
      fakeGatewayFinalText("FU1_DONE\n"),
    ]);
    try {
      const env = fxChildEnv({
        HOME: home,
        FX_HOME: join(home, ".fx"),
        AI_GATEWAY_API_KEY: "hangup-fake-gateway-key",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access",
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_NO_OPEN_BROWSER: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        ...setup.env,
      });
      const run = await askThenHangUp(home, workspace, env, COPY_QUESTION, gateway);
      expect(run.timedOut).toBe(false);
      expect(run.code).toBe(129);
      expect(run.elapsedMs).toBeLessThan(2_000);
      expect(run.afterHangUp).toBe("");
      expect(run.questions).toBe(1);
      expect(run.modelRequests).toBe(1);
    } finally {
      setup.stop();
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 60_000);

  test("a hang-up at an MCP question of a shell command's fx mcp call ends the turn with 129", async () => {
    const home = realpathSync(createIsolatedTestHome());
    mkdirSync(join(home, ".fx"), { recursive: true });
    writeFileSync(
      join(home, ".fx", "mcp.json"),
      JSON.stringify({
        mcp: {
          fixture: {
            type: "local",
            command: [process.execPath, join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs")],
            enabled: true,
            environment: {
              FX_MCP_WIRE_LOG: join(home, "mcp-wire.jsonl"),
              FX_MCP_PID_PATH: join(home, "mcp.pid"),
              FX_MCP_MODE: "mrtr_input_required",
              FX_MCP_COMPACT_FIELD: JSON.stringify({
                type: "string",
                title: "Team",
                oneOf: [
                  { const: "design", title: "Design" },
                  { const: "ops", title: "Operations" },
                ],
              }),
              LD_PRELOAD: "",
            },
          },
        },
      }),
    );
    const command =
      `"${FX_BIN}" mcp call mcp_fixture_echo '{"text":"hello"}' > out1.txt; echo "call1_exit=$?"; ` +
      `"${FX_BIN}" mcp call mcp_fixture_echo '{"text":"again"}' > out2.txt; echo "call2_exit=$?"`;
    const gateway = startFakeGateway([fakeGatewayToolCall("run_call", "shell", { action: "run", command }), fakeGatewayFinalText("FU2_DONE\n")]);
    try {
      const env = fxChildEnv({
        HOME: home,
        FX_HOME: join(home, ".fx"),
        AI_GATEWAY_API_KEY: "hangup-fake-gateway-key",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access",
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_NO_OPEN_BROWSER: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      });
      const run = await askThenHangUp(home, home, env, MCP_QUESTION, gateway);
      expect(run.timedOut).toBe(false);
      expect(run.code).toBe(129);
      expect(run.elapsedMs).toBeLessThan(2_000);
      expect(run.afterHangUp).toBe("");
      expect(run.questions).toBe(1);
      expect(run.modelRequests).toBe(1);
    } finally {
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 60_000);

  // The MCP call is held until after the hang-up, so the question would come only after the terminal is gone.
  test("a hang-up while an MCP call is out ends fx ask with 129 before its question, and asks nothing", async () => {
    const home = realpathSync(createIsolatedTestHome());
    mkdirSync(join(home, ".fx"), { recursive: true });
    const started = join(home, "mcp-call-started");
    const release = join(home, "mcp-call-release");
    writeFileSync(
      join(home, ".fx", "mcp.json"),
      JSON.stringify({
        mcp: {
          fixture: {
            type: "local",
            command: [process.execPath, join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs")],
            enabled: true,
            environment: {
              FX_MCP_WIRE_LOG: join(home, "mcp-wire.jsonl"),
              FX_MCP_PID_PATH: join(home, "mcp.pid"),
              FX_MCP_MODE: "mrtr_input_required",
              FX_MCP_COMPACT_FIELD: JSON.stringify({
                type: "string",
                title: "Team",
                oneOf: [
                  { const: "design", title: "Design" },
                  { const: "ops", title: "Operations" },
                ],
              }),
              FX_MCP_CALL_STARTED_PATH: started,
              FX_MCP_CALL_RELEASE_PATH: release,
              LD_PRELOAD: "",
            },
          },
        },
      }),
    );
    const gateway = startFakeGateway([
      fakeGatewayToolCall("select_mcp", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("call_mcp", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "hello" } }),
      fakeGatewayFinalText("FU3_DONE\n"),
    ]);
    try {
      const env = fxChildEnv({
        HOME: home,
        FX_HOME: join(home, ".fx"),
        AI_GATEWAY_API_KEY: "hangup-fake-gateway-key",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access",
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_NO_OPEN_BROWSER: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      });
      const run = await askThenHangUp(home, home, env, MCP_QUESTION, gateway, '--no-save "Run it."', undefined, undefined, {
        started,
        release,
      });
      expect(run.timedOut).toBe(false);
      expect(run.code).toBe(129);
      expect(run.elapsedMs).toBeLessThan(2_000);
      expect(run.afterHangUp).toBe("");
      expect(run.questions).toBe(0);
      expect(run.output.toLowerCase()).not.toContain("enter a value");
      expect(run.modelRequests).toBe(2);
      expect(run.modelRequests).toBe(run.modelRequestsAtHangUp);
    } finally {
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 60_000);

  /** Runs `fx ask` with `args`, its stdin on a PTY. The test hangs that PTY up while the model's first request is held, and the request then answers with a shell call that needs approval. */
  async function askHungUpBeforeApproval(args: string[]) {
    const home = realpathSync(createIsolatedTestHome());
    let gateway: ReturnType<typeof startFakeGateway> | undefined;
    let holder: Awaited<ReturnType<typeof PtySession.launch>> | undefined;
    let fx: ReturnType<typeof Bun.spawn> | undefined;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let bodyFailed = false;
    try {
      const workspace = join(home, "work");
      mkdirSync(workspace);
      mkdirSync(join(home, ".fx"), { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ permission_mode: "ask", sandbox: "none" }));
      const marker = join(workspace, "must-not-run.txt");
      const dir = join(home, "pty");
      mkdirSync(join(dir, "holder"), { recursive: true });
      let requestHeld!: () => void;
      const held = new Promise<void>((resolve) => {
        requestHeld = resolve;
      });
      let releaseAnswer!: () => void;
      const answerReady = new Promise<void>((resolve) => {
        releaseAnswer = resolve;
      });
      gateway = startFakeGateway([
        async () => {
          requestHeld();
          await answerReady;
          return fakeShellRun("hangup-approval-call", `touch ${JSON.stringify(marker)}`, { timeout_ms: 600_000 });
        },
        fakeGatewayFinalText("answered after the hang-up\n"),
      ]);
      holder = await PtySession.launch({ bin: "/bin/sleep", args: ["600"], env: {}, cwd: home, dir: join(dir, "holder") });
      const stdoutPath = join(dir, "stdout.txt");
      const stderrPath = join(dir, "stderr.txt");
      const ttyPath = readFileSync(join(dir, "holder", "tty"), "utf8").trim();
      fx = Bun.spawn(
        ["/bin/sh", "-c", 'bin="$1"; tty="$2"; out="$3"; err="$4"; shift 4; exec "$bin" ask "$@" 0<"$tty" 1>"$out" 2>"$err"', "sh", FX_BIN, ttyPath, stdoutPath, stderrPath, ...args],
        {
          cwd: workspace,
          env: plainEnv(fxChildEnv({
            HOME: home,
            FX_HOME: join(home, ".fx"),
            AI_GATEWAY_API_KEY: "hangup-fake-gateway-key",
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_AUTO_UPGRADE: "0",
            FX_SOUND: "0",
            FX_NO_OPEN_BROWSER: "1",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          })),
          stdin: "ignore",
          stdout: "ignore",
          stderr: "ignore",
        },
      );
      let timedOut = false;
      const activeFx = fx;
      timer = setTimeout(() => {
        timedOut = true;
        activeFx.kill("SIGKILL");
      }, 45_000);
      await Promise.race([held, activeFx.exited]);
      holder.hangUp();
      releaseAnswer();
      const code = await activeFx.exited;
      return {
        timedOut,
        code,
        ran: existsSync(marker),
        stderr: readFileSync(stderrPath, "utf8"),
        requests: gateway.requests.length,
      };
    } catch (err) {
      bodyFailed = true;
      throw err;
    } finally {
      await runTeardown(
        [
          ["clearTimeout", () => { if (timer) clearTimeout(timer); }],
          ["kill fx", () => { if (fx && fx.exitCode === null) fx.kill("SIGKILL"); }],
          ["holder.dispose", () => holder?.dispose()],
          ["gateway.stop", () => gateway?.stop()],
          ["cleanupIsolatedTestHome", () => cleanupIsolatedTestHome(home)],
        ],
        bodyFailed,
      );
    }
  }

  test("a hang-up before the approval prompt of fx ask ends the turn with 129, runs nothing, and asks the model no more", async () => {
    const run = await askHungUpBeforeApproval(["--ask", "--no-save", "Run it."]);
    expect(run.timedOut).toBe(false);
    expect(run.code).toBe(129);
    expect(run.ran).toBe(false);
    expect(run.stderr).not.toContain("blocked action");
    expect(run.requests).toBe(1);
  }, 60_000);

  test("a hang-up at an MCP question of a subagent's fx mcp call ends a saved fx ask with 129", async () => {
    const home = realpathSync(createIsolatedTestHome());
    mkdirSync(join(home, ".fx"), { recursive: true });
    writeFileSync(
      join(home, ".fx", "mcp.json"),
      JSON.stringify({
        mcp: {
          fixture: {
            type: "local",
            command: [process.execPath, join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs")],
            enabled: true,
            environment: {
              FX_MCP_WIRE_LOG: join(home, "mcp-wire.jsonl"),
              FX_MCP_PID_PATH: join(home, "mcp.pid"),
              FX_MCP_MODE: "mrtr_input_required",
              FX_MCP_COMPACT_FIELD: JSON.stringify({
                type: "string",
                title: "Team",
                oneOf: [
                  { const: "design", title: "Design" },
                  { const: "ops", title: "Operations" },
                ],
              }),
              LD_PRELOAD: "",
            },
          },
        },
      }),
    );
    const subagentCommand = `"${FX_BIN}" mcp call mcp_fixture_echo '{"text":"sub"}' > out_sub.txt 2>&1`;
    const bodies: string[] = [];
    let mainRequests = 0;
    let subagentRequests = 0;
    const gateway = startDynamicFakeGateway((body: string) => {
      bodies.push(body);
      if (body.includes("You are the subagent")) {
        subagentRequests += 1;
        if (subagentRequests === 1) return fakeGatewayToolCall("child_shell", "shell", { action: "run", command: subagentCommand });
        return fakeGatewayFinalText("SUB_DONE\n");
      }
      mainRequests += 1;
      if (mainRequests === 1) return fakeGatewayToolCall("sub_call", "subagent", { action: "message", agent: "worker", message: "Run the mcp call" });
      if (mainRequests === 2) return fakeGatewayFinalText("PARENT_WAITING\n");
      return fakeGatewayFinalText("PARENT_AFTER_REPORT\n");
    });
    try {
      const env = fxChildEnv({
        HOME: home,
        FX_HOME: join(home, ".fx"),
        AI_GATEWAY_API_KEY: "hangup-fake-gateway-key",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access",
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_NO_OPEN_BROWSER: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      });
      // A saved session (no --no-save) has a subagent host: its child's hang-up must end the ask too.
      const run = await askThenHangUp(home, home, env, MCP_QUESTION, { requests: bodies, stop: () => gateway.stop() }, '"Spawn worker."');
      expect(run.afterHangUp).toBe("");
      expect(run.timedOut).toBe(false);
      expect(run.code).toBe(129);
      expect(run.elapsedMs).toBeLessThan(5_000);
      expect(run.questions).toBe(1);
      expect(run.modelRequestsAtHangUp).toBe(3);
      expect(run.modelRequests).toBe(run.modelRequestsAtHangUp);
    } finally {
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 60_000);

  test("a hang-up at a subagent MCP question before parent output finishes prints nothing and sends no new model request", async () => {
    const home = realpathSync(createIsolatedTestHome());
    mkdirSync(join(home, ".fx"), { recursive: true });
    writeFileSync(
      join(home, ".fx", "mcp.json"),
      JSON.stringify({
        mcp: {
          fixture: {
            type: "local",
            command: [process.execPath, join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs")],
            enabled: true,
            environment: {
              FX_MCP_WIRE_LOG: join(home, "mcp-wire.jsonl"),
              FX_MCP_PID_PATH: join(home, "mcp.pid"),
              FX_MCP_MODE: "mrtr_input_required",
              FX_MCP_COMPACT_FIELD: JSON.stringify({
                type: "string",
                title: "Team",
                oneOf: [
                  { const: "design", title: "Design" },
                  { const: "ops", title: "Operations" },
                ],
              }),
              LD_PRELOAD: "",
            },
          },
        },
      }),
    );
    const subagentCommand = `"${FX_BIN}" mcp call mcp_fixture_echo '{"text":"sub"}' > out_sub.txt 2>&1`;
    const bodies: string[] = [];
    let mainRequests = 0;
    let subagentRequests = 0;
    const gateway = startDynamicFakeGateway(async (body: string) => {
      bodies.push(body);
      if (body.includes("You are the subagent")) {
        subagentRequests += 1;
        if (subagentRequests === 1) return fakeGatewayToolCall("child_shell", "shell", { action: "run", command: subagentCommand });
        return fakeGatewayFinalText("SUB_DONE\n");
      }
      mainRequests += 1;
      if (mainRequests === 1) return fakeGatewayToolCall("sub_call", "subagent", { action: "message", agent: "worker", message: "Run the mcp call" });
      if (mainRequests === 2) {
        // Delay main's second reply so the child deterministically reaches MCP_QUESTION
        // and holds presenter.beginOutsidePrompt() while main waits on presenter.mutex.
        await Bun.sleep(300);
        return fakeGatewayFinalText("PARENT_WAITING\n");
      }
      return fakeGatewayFinalText("PARENT_AFTER_REPORT\n");
    });
    try {
      const env = fxChildEnv({
        HOME: home,
        FX_HOME: join(home, ".fx"),
        AI_GATEWAY_API_KEY: "hangup-fake-gateway-key",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access",
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_NO_OPEN_BROWSER: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      });
      const run = await askThenHangUp(home, home, env, MCP_QUESTION, { requests: bodies, stop: () => gateway.stop() }, '"Spawn worker."');
      expect(run.afterHangUp).toBe("");
      expect(run.timedOut).toBe(false);
      expect(run.code).toBe(129);
      expect(run.elapsedMs).toBeLessThan(5_000);
      expect(run.questions).toBe(1);
      expect(run.modelRequestsAtHangUp).toBe(3);
      expect(run.modelRequests).toBe(run.modelRequestsAtHangUp);
    } finally {
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 60_000);

  // The asker's hang-up joins the ask's subagents while the sleeper's shell command still runs. Its cancel then
  // reports the command's end to the terminal presenter, which the ask must free only after that join.
  test("a hang-up at an MCP question ends a saved fx ask while a sibling subagent still runs a shell command, with 129", async () => {
    const home = realpathSync(createIsolatedTestHome());
    mkdirSync(join(home, ".fx"), { recursive: true });
    writeFileSync(
      join(home, ".fx", "mcp.json"),
      JSON.stringify({
        mcp: {
          fixture: {
            type: "local",
            command: [process.execPath, join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs")],
            enabled: true,
            environment: {
              FX_MCP_WIRE_LOG: join(home, "mcp-wire.jsonl"),
              FX_MCP_PID_PATH: join(home, "mcp.pid"),
              FX_MCP_MODE: "mrtr_input_required",
              FX_MCP_COMPACT_FIELD: JSON.stringify({
                type: "string",
                title: "Team",
                oneOf: [
                  { const: "design", title: "Design" },
                  { const: "ops", title: "Operations" },
                ],
              }),
              LD_PRELOAD: "",
            },
          },
        },
      }),
    );
    const siblingStarted = join(home, "sibling-started");
    const askerCommand = `"${FX_BIN}" mcp call mcp_fixture_echo '{"text":"sub"}' > out_sub.txt 2>&1`;
    const sleeperCommand = `touch '${siblingStarted}'; sleep 60`;
    const bodies: string[] = [];
    const gateway = startDynamicFakeGateway((body: string) => {
      bodies.push(body);
      if (body.includes("You are the subagent")) {
        if (body.includes("RUN_SLEEP")) {
          if (body.includes("sib_sleep_shell")) return fakeGatewayFinalText("SLEEP_DONE\n");
          return fakeGatewayToolCall("sib_sleep_shell", "shell", { action: "run", command: sleeperCommand });
        }
        if (body.includes("sib_ask_shell")) return fakeGatewayFinalText("ASK_DONE\n");
        return fakeGatewayToolCall("sib_ask_shell", "shell", { action: "run", command: askerCommand });
      }
      if (body.includes("sib_ask_call")) return fakeGatewayFinalText("PARENT_WAITING\n");
      if (body.includes("sib_sleep_call")) {
        return fakeGatewayToolCall("sib_ask_call", "subagent", { request: { action: "message", agent: "asker", message: "RUN_ASK" } });
      }
      return fakeGatewayToolCall("sib_sleep_call", "subagent", { request: { action: "message", agent: "sleeper", message: "RUN_SLEEP" } });
    });
    try {
      const env = fxChildEnv({
        HOME: home,
        FX_HOME: join(home, ".fx"),
        AI_GATEWAY_API_KEY: "hangup-fake-gateway-key",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access",
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_NO_OPEN_BROWSER: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      });
      const run = await askThenHangUp(
        home,
        home,
        env,
        MCP_QUESTION,
        { requests: bodies, stop: () => gateway.stop() },
        '"Spawn the sleeper and the asker."',
        siblingStarted,
      );
      expect(run.afterHangUp).toBe("");
      expect(run.timedOut).toBe(false);
      expect(run.code).toBe(129);
      expect(run.elapsedMs).toBeLessThan(5_000);
      expect(run.questions).toBe(1);
      expect(run.modelRequests).toBe(run.modelRequestsAtHangUp);
    } finally {
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 60_000);

  // The sibling calls an MCP tool directly, so its progress reaches the ask's presenter through onMcpProgress while
  // the asker's hang-up joins it. The tool never answers on its own, so progress flows until the teardown cancels it.
  test("a hang-up at an MCP question ends a saved fx ask while a sibling's MCP call streams progress, with 129", async () => {
    const home = realpathSync(createIsolatedTestHome());
    mkdirSync(join(home, ".fx"), { recursive: true });
    const fixture = (mode: string, environment: Record<string, string>) => ({
      type: "local",
      command: [process.execPath, join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs")],
      enabled: true,
      environment: {
        FX_MCP_WIRE_LOG: join(home, `mcp-wire-${mode}.jsonl`),
        FX_MCP_PID_PATH: join(home, `mcp-${mode}.pid`),
        FX_MCP_MODE: mode,
        ...environment,
        LD_PRELOAD: "",
      },
    });
    const tickerStarted = join(home, "ticker-started");
    const tickerGate = join(home, "ticker-gate");
    const traceLog = join(home, "trace.log");
    writeFileSync(
      join(home, ".fx", "mcp.json"),
      JSON.stringify({
        mcp: {
          fixture: fixture("mrtr_input_required", {
            FX_MCP_COMPACT_FIELD: JSON.stringify({
              type: "string",
              title: "Team",
              oneOf: [
                { const: "design", title: "Design" },
                { const: "ops", title: "Operations" },
              ],
            }),
          }),
          ticker: fixture("progress_forever", { FX_MCP_FOREVER_STARTED_PATH: tickerStarted, FX_MCP_FOREVER_GATE_PATH: tickerGate }),
        },
      }),
    );
    const askerCommand = `"${FX_BIN}" mcp call mcp_fixture_echo '{"text":"sub"}' > out_sub.txt 2>&1`;
    const bodies: string[] = [];
    const gateway = startDynamicFakeGateway((body: string) => {
      bodies.push(body);
      if (body.includes("You are the subagent")) {
        if (body.includes("RUN_TICK")) {
          if (body.includes("sib_tick_call")) return fakeGatewayFinalText("TICK_DONE\n");
          return fakeGatewayToolCall("sib_tick_call", "toolbox", { run: "mcp_ticker_echo", arguments: { text: "tick" } });
        }
        if (body.includes("sib_ask_shell")) return fakeGatewayFinalText("ASK_DONE\n");
        return fakeGatewayToolCall("sib_ask_shell", "shell", { action: "run", command: askerCommand });
      }
      if (body.includes("sib_ask_call")) return fakeGatewayFinalText("PARENT_WAITING\n");
      if (body.includes("sib_tick_spawn")) {
        return fakeGatewayToolCall("sib_ask_call", "subagent", { request: { action: "message", agent: "asker", message: "RUN_ASK" } });
      }
      return fakeGatewayToolCall("sib_tick_spawn", "subagent", { request: { action: "message", agent: "ticker", message: "RUN_TICK" } });
    });
    try {
      const env = fxChildEnv({
        HOME: home,
        FX_HOME: join(home, ".fx"),
        AI_GATEWAY_API_KEY: "hangup-fake-gateway-key",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access",
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_NO_OPEN_BROWSER: "1",
        FX_TRACE_LOG: traceLog,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      });
      const run = await askThenHangUp(
        home,
        home,
        env,
        MCP_QUESTION,
        { requests: bodies, stop: () => gateway.stop() },
        '"Spawn the ticker and the asker."',
        tickerStarted,
        // The progress starts with the hang-up, so the question is on screen before the flood begins.
        () => writeFileSync(tickerGate, ""),
      );
      expect(run.afterHangUp).toBe("");
      expect(run.timedOut).toBe(false);
      expect(run.code).toBe(129);
      expect(run.elapsedMs).toBeLessThan(5_000);
      expect(run.questions).toBe(1);
      expect(run.modelRequests).toBe(run.modelRequestsAtHangUp);
      const trace = readFileSync(traceLog, "utf8");
      // One tree stop, with a fixed format. Whether main had taken the asker's report depends on timing, so either
      // value can show; `src/core/cli/cli_ask.zig` "a hang-up closes the subagent tree and traces whether a queued
      // prompt was dropped" pins both.
      const treeStops = trace.split("\n").filter((line) => line.includes("closed the subagent tree"));
      expect(treeStops).toHaveLength(1);
      expect(treeStops[0]).toMatch(/\[cli_ask\] terminal hung up: closed the subagent tree, queued_prompt_dropped=(true|false) reason=terminal_hung_up$/);
      // The trace names what was dropped, never the words of a prompt.
      expect(trace).not.toContain("Spawn the ticker and the asker");
      expect(trace).not.toContain("RUN_TICK");
      expect(trace).not.toContain("RUN_ASK");
      // The teardown joins the subagents while the presenter they push to is still alive.
      expect(trace).not.toContain("the presentation was freed before the ask's subagents were joined");
    } finally {
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 60_000);
});

describe("fx status --json UTF-8", () => {
  test.skipIf(process.platform === "win32")(
    "status --json escapes invalid UTF-8 env bytes as \\ufffd across fixed-seed inputs",
    () => {
      const home = createIsolatedTestHome("status-invalid-utf8");
      const traceLog = join(home, "trace.log");
      try {
        const script = [
          "import json, os, random, subprocess, sys",
          "fx, home, trace_log = sys.argv[1], sys.argv[2], sys.argv[3]",
          "base = {'PATH': os.environ.get('PATH', ''), 'HOME': home, 'FX_SOUND': '0', 'FX_TRACE_LOG': trace_log}",
          "fixed = [b'a/b\\xff', b'\\xfe\\xff', b'\\x80\\xbf', b'\\xc0\\xaf', b'\\xe0\\x80\\xaf', b'\\xed\\xa0\\x80', b'\\xf4\\x90\\x80\\x80', b'caf\\xc3\\xa9\\xff', b'q\"s\\\\\\nbad\\xc3']",
          "rng = random.Random(0x74610022)",
          "for _ in range(25):",
          "    fixed.append(bytes(rng.randint(1, 255) for _ in range(rng.randint(1, 20))))",
          "for idx, raw_model in enumerate(fixed):",
          "    env = dict(base)",
          "    env[b'FX_MODEL'] = raw_model",
          "    p = subprocess.run([fx, 'status', '--json'], env=env, capture_output=True)",
          "    assert p.returncode == 0, f'case {idx} rc={p.returncode} err={p.stderr!r}'",
          "    text = p.stdout.decode('utf-8')",
          "    obj = json.loads(text)",
          "    assert obj['kind'] == 'status' and obj['model_origin'] == 'FX_MODEL'",
          "    if raw_model == b'a/b\\xff':",
          "        assert br'\"model\":\"a/b\\ufffd\"' in p.stdout, p.stdout[:120]",
          "        assert obj['model'] == 'a/b\\ufffd'",
          "env_home = dict(base)",
          "env_home[b'FX_HOME'] = os.fsencode(home) + b'/bad\\xfe'",
          "p2 = subprocess.run([fx, 'status', '--json'], env=env_home, capture_output=True)",
          "assert p2.returncode == 0, p2.stderr",
          "obj2 = json.loads(p2.stdout.decode('utf-8'))",
          "assert obj2['fx_home'].endswith('bad\\ufffd')",
          "print('OK')",
        ].join("\n");
        const run = spawnSync("python3", ["-c", script, FX_BIN, home, traceLog], {
          encoding: "utf8",
          timeout: 30_000,
        });
        expect(run.status, `trace=${traceLog}\nstderr=${run.stderr}`).toBe(0);
        expect(run.stdout.trim(), `trace=${traceLog}`).toBe("OK");
      } finally {
        cleanupIsolatedTestHome(home);
      }
    },
    45_000,
  );
});

describe("fx config nesting depth limit", () => {
  test("rejects settings and project config nested past 64 levels without crashing, while allowing 64 and startup", async () => {
    const home = createIsolatedTestHome("config-depth");
    const ws = mkdtempSync(join(tmpdir(), "fx-config-depth-ws-"));
    const traceLog = join(home, "trace.log");
    try {
      mkdirSync(join(home, ".fx"), { recursive: true });
      const nested = (key: string, brackets: number) => `{"${key}":${"[".repeat(brackets)}${"]".repeat(brackets)}}\n`;
      const env = { ...NO_GATEWAY_AUTH, HOME: home, FX_TRACE_LOG: traceLog };

      // 64 total levels (1 object + 63 arrays) is accepted.
      writeFileSync(join(home, ".fx", "settings.json"), nested("permission", 63));
      writeFileSync(join(ws, ".fx.json"), nested("context", 63));
      const ok = await runFx(["config", "list"], { cwd: ws, env });
      expect(ok.code, `trace=${traceLog}\nstderr=${ok.stderr}`).toBe(0);

      // 65 and 258 total levels are rejected cleanly with exit 1 (no SIGABRT 134).
      for (const brackets of [64, 257]) {
        writeFileSync(join(ws, ".fx.json"), nested("context", brackets));
        const proj = await runFx(["config", "list"], { cwd: ws, env });
        expect(proj.code, `brackets=${brackets}\ntrace=${traceLog}`).toBe(1);
        expect(proj.stderr).toContain(".fx.json is nested more than 64 levels deep; flatten it by hand first");
        const projJson = await runFx(["config", "list", "--json"], { cwd: ws, env });
        expect(projJson.code).toBe(1);
        expect(JSON.parse(projJson.stdout)).toMatchObject({ kind: "config", code: "SettingsTooDeep" });
      }
      rmSync(join(ws, ".fx.json"));

      for (const brackets of [64, 257]) {
        const original = nested("permission", brackets);
        writeFileSync(join(home, ".fx", "settings.json"), original);
        const list = await runFx(["config", "list"], { cwd: ws, env });
        expect(list.code, `brackets=${brackets}\ntrace=${traceLog}`).toBe(1);
        expect(list.stderr).toContain("is nested more than 64 levels deep; flatten it by hand first");
        const set = await runFx(["config", "set", "fast_mode", "true"], { cwd: ws, env });
        expect(set.code).toBe(1);
        expect(set.stderr).toContain("it is nested more than 64 levels deep; flatten it by hand first");
        expect(readFileSync(join(home, ".fx", "settings.json"), "utf8")).toBe(original);
        // Startup loading (fx status --json) stays permissive on deeply nested settings.
        const status = await runFx(["status", "--json"], { cwd: ws, env });
        expect(status.code, `status stderr=${status.stderr}`).toBe(0);
      }

      // Fixed-seed check across depths 1..300 for .fx.json.
      writeFileSync(join(home, ".fx", "settings.json"), "{}\n");
      let seed = 0x74590022;
      const next = () => {
        seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
        return seed;
      };
      for (let i = 0; i < 25; i++) {
        const brackets = (next() % 300) + 1;
        writeFileSync(join(ws, ".fx.json"), nested("context", brackets));
        const res = await runFx(["config", "list"], { cwd: ws, env });
        expect(res.code, `iter=${i} brackets=${brackets}`).toBe(brackets >= 64 ? 1 : 0);
      }
    } finally {
      rmSync(ws, { recursive: true, force: true });
      cleanupIsolatedTestHome(home);
    }
  }, 60_000);
});
