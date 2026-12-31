import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { userInfo } from "node:os";
import { join } from "node:path";
import { latestTraceReportPath, readTraceReport } from "./trace-report";
import { NONBLOCKING_TTY, owesTerminal, requireTerminalScope, stopBusyReader } from "./busy-terminal";
import { FX_BIN, makeSkillFixtureRoot, runFx } from "../evals/eval-helpers";
import { EVAL_ERROR_PREFIX } from "./shell-eval-error";
import { waitForCondition, waitForFileState } from "./fixtures/shared-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayPermissionDecision,
  fakeGatewaySse,
  fakeGatewaySerializedToolCall,
  fakeGatewayToolCall,
  fakeShellRun,
  heldFakeGatewayFinalText,
  shellQuote,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";
import { SECRET_CUT_MARKER, expectShownFreeText, namesSecret, withoutCallDetails } from "./ask-tool-calls";
import { PtySession } from "./pty-session";
import { PROVIDER_KEY_ERROR_SHOWN, PROVIDER_KEY_MARK, providerKeyErrorResponse, providerKeyTooLargeResponse } from "./provider-key-error";
import { terminalModeWithoutPendin } from "./terminal-mode";
import { contentText, parseToolResultJson } from "./tool-result-json";

const TIMEOUT = 30_000;
const MARKDOWN =
  "# Ask presentation\n\n" +
  "**bold** and [docs](https://example.com)\n\n" +
  "- first item\n- second item\n\n---\n\n" +
  "| Name | Value |\n| --- | --- |\n| one | two |\n\n" +
  "```zig\nconst answer: u8 = 42;\n```\n";
const WIDE_TABLE =
  "| # | Choice | Direct consequences |\n" +
  "|---|---|---|\n" +
  "| 1 | **Change:** on reopen, an unfinished turn gets `turn_interrupted{reason: crash}`; it's never cut | " +
  "`recovery.json` and `recovery.asked` go away. The adapter handles a turn that ends in a tool call with no result |\n" +
  "| 8 | **Keep:** forks start only at turn boundaries (or turn 0) | Mid-turn forks deferred |\n";
const TOKEN_BREAKS_TABLE =
  "| Check | Status | Notes |\n" +
  "|---|---|---|\n" +
  "| node tsec/scripts/seed.ts update && node tsec/scripts/seed.ts check | Pass (exit 0) | 63 .js files, byte-for-byte stage1 == stage2 == seed fixpoint |\n" +
  "| TSE_BUILD_JOBS=4 node tsec/scripts/native.ts | Pass (exit 0) | 58 C units compiled and linked cleanly into native tsec (8.0 MB) |\n" +
  "| TSE_BUILD_JOBS=4 node tsec/test/run.ts --only native-const-prim-arrays,native-cow-clone,native-export-inline,cache-gc,native-stats-line,native-fast-split,build-run305,d307 | Pass (exit 0) | All 8 sections passed (O2 -Werror, ASan+UBSan live 0, 8-thread TSan 0 races, --c-dir, nm -u inline proof, cache-gc 28/28, native-stats-line 213 checks) |\n" +
  "| node tsec/test/run.ts --only query | Pass (exit 0) | All query and query layout checks passed (nullable own + --cow-reachable) |\n";
const PATH_COLUMN_TABLE =
  "| Gap | Why it's needed | Where in the repository |\n" +
  "|---|---|---|\n" +
  "| 1. Close and label issues | The agent cannot close issues (completed / not_planned / duplicate) or add and remove labels to track triage state. It also needs a token profile that can write issues. | src/board-agent/github-writes.ts, src/board-agent/app/agent/tools/, src/board-agent/app/agent/lib/github-writes.ts |\n" +
  "| 2. Approval policy for scheduled writes | Scheduled runs block every write except comments and reviews. Closing issues on a schedule needs a channel-approved policy (for example, verified completed or duplicate issues up to a daily cap) plus Approve and Deny cards for not_planned or risky actions. | src/board-agent/app/agent/lib/github-writes.ts, src/board-agent/convention-approval.ts (pattern for Slack cards) |\n" +
  "| 3. Fix review friction | Reviewers must respect replies and dismissals. | src/review/github/ |\n";

const RISK_TABLE =
  "| Rank | Sev | Failure Mode (Sample-Reviewed on 1a2b3c4) | Exact Gap in kvs Today | Prior Art Parallel |\n" +
  "|---:|---|---|---|---|\n" +
  "| 1 | P0 | **GET /v1/kv Prefetch can trigger refreshes** | crates/kv-replica/src/http/kv.rs:142 opens warm fetch during Prefetch for key-reloading ops, including APPEND/RENAME/EXPIRE ... BROADCAST, *before* Confirm or tail Mark | KV deferred-response contract / Upstream CacheNode dry-run |\n" +
  "| 2 | P0 | **Manifest tag stays across pooled requests** | crates/store/src/revision.rs:204 holds the cached counter in a worker-local that outlasts connection reuse | Edge replica tagging / PoolProxy transaction mode |\n";

const SHORT_COLUMNS_TABLE =
  "| Model | In | Out | p50 | p95 | Err | Cost | Cache | Tools |\n" +
  "|---|---:|---:|---:|---:|---:|---:|---:|---|\n" +
  "| deep-5.5 | 12.1k | 2.3k | 1.8s | 4.2s | 0.1% | $0.41 | 62% | yes |\n" +
  "| quick-5 | 11.9k | 1.7k | 0.4s | 1.1s | 0.9% | $0.02 | 40% | partial |\n";

const roots: string[] = [];
const gateways: Array<{ stop(): void }> = [];
const sessions: TmuxSession[] = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

function createRoot() {
  // Keep the root under /tmp so the MCP owner socket stays within macOS's 103-byte Unix address limit.
  const root = makeSkillFixtureRoot("0-", "/tmp");
  roots.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(home);
  mkdirSync(workspace);
  return { root, home: realpathSync(home), workspace: realpathSync(workspace) };
}

/// A PATH whose `osascript` fails, so `/trace` on macOS saves its report and
/// names the file, as on Linux, instead of copying it to the clipboard.
function pathWithFailingOsascript(root: string): string {
  const bin = join(root, "clipboard-bin");
  mkdirSync(bin);
  writeFileSync(join(bin, "osascript"), "#!/bin/sh\nexit 1\n");
  chmodSync(join(bin, "osascript"), 0o755);
  return `${bin}:${process.env.PATH}`;
}

function createShortRoot() {
  const root = realpathSync(mkdtempSync("/tmp/fx-ask-terminal-"));
  roots.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(home);
  mkdirSync(workspace);
  return { root, home: realpathSync(home), workspace: realpathSync(workspace) };
}

function gatewayEnv(
  home: string,
  gateway: ReturnType<typeof startFakeGateway>,
): Record<string, string | undefined> {
  return {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-ask-presentation-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_DISABLE_KEYCHAIN: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_PERMISSION_MODE: "auto",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
}

test("[dev-experiment:respond_style_short] short response style keeps earlier prompts stable without changing saved text", async () => {
  const { home, workspace } = createRoot();
  mkdirSync(join(home, ".fx"));
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ session_titles: false }));
  writeFileSync(join(workspace, "note.txt"), "note");
  const gateway = startFakeGateway([
    fakeGatewayToolCall("read-note", "read_file", { path: "note.txt" }),
    fakeGatewayFinalText("First answer."),
    fakeGatewayFinalText("Second answer."),
    fakeGatewayFinalText("Third answer."),
    fakeGatewayFinalText("Fourth answer."),
    fakeGatewayFinalText("Fifth answer."),
  ]);
  gateways.push(gateway);
  const options = { cwd: workspace, env: gatewayEnv(home, gateway) };
  const key = "experimental.respond_style_short";
  const ask = async (...args: string[]) => {
    const result = await runFx(["ask", "--json", ...args], options);
    expect(result.code, result.stderr).toBe(0);
    return JSON.parse(result.stdout);
  };
  const prompt = "Read note.txt";
  const first = await ask("--config", `${key}=true`, prompt);
  expect(first.session_id).toBeTruthy();
  const saved = await runFx(["session", first.session_id, "--json"], options);
  expect(saved.code).toBe(0);
  expect(JSON.parse(saved.stdout).history[0].user.text).toBe(prompt);
  await ask("--resume", first.session_id, "--config", `${key}=true`, "Follow up");
  await ask("--resume", first.session_id, "Next question");
  const set = await runFx(["config", "set", key, "true"], options);
  expect(set.code, set.stderr).toBe(0);
  await ask("--no-save", "Summarize");
  await ask("--no-save", "--config", `${key}=false`, "Compare");
  expect(gateway.requests).toHaveLength(6);
  const prompts = gateway.requests.map(({ body }) => JSON.parse(body).prompt);
  const base = readFileSync(join(import.meta.dir, "../../src/builtins/system_prompt.md"), "utf8");
  for (const messages of prompts) expect(messages[0].content).toBe(base);
  const users = prompts.map(messages => messages.filter((m: { role: string }) => m.role === "user")
    .map((m: { content: { text: string }[] }) => m.content[0]!.text));
  expect(users).toEqual([
    [`${prompt}\n\nsimple`],
    [`${prompt}\n\nsimple`],
    [`${prompt}\n\nsimple`, "Follow up\n\nsimple"],
    [prompt, "Follow up", "Next question"],
    ["Summarize\n\nsimple"],
    ["Compare"],
  ]);
  const get = await runFx(["config", "get", key], options);
  expect(get.code).toBe(0);
  expect(get.stdout.trim()).toBe("true");
}, TIMEOUT);

function terminalCommand(args: string[], stdinFrom?: string): string {
  const fx = [FX_BIN, ...args].map(shellQuote).join(" ");
  const redirect = stdinFrom === undefined ? "" : ` < ${shellQuote(stdinFrom)}`;
  const script = `${fx}${redirect}; code=$?; printf '\\n__FX_EXIT_%s__\\n' "$code"; exit "$code"`;
  return `/bin/sh -c ${shellQuote(script)}`;
}

const MCP_FIXTURE = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
const MCP_TOOL = "mcp_fixture_echo";
const MCP_MODEL = "openai/gpt-5";
const MCP_TIMEOUT = 60_000;

/** A profile whose MCP fixture asks one form, with `field` as its only question. */
function writeMcpFormProfile(root: { root: string; home: string }, field: Record<string, unknown>): void {
  mkdirSync(join(root.home, ".fx"), { recursive: true });
  writeFileSync(
    join(root.home, ".fx", "mcp.json"),
    JSON.stringify({
      mcp: {
        fixture: {
          type: "local",
          command: [process.execPath, MCP_FIXTURE],
          enabled: true,
          environment: {
            FX_MCP_WIRE_LOG: join(root.root, "mcp-wire.jsonl"),
            FX_MCP_PID_PATH: join(root.root, "mcp.pid"),
            FX_MCP_MODE: "mrtr_input_required",
            FX_MCP_COMPACT_FIELD: JSON.stringify(field),
          },
        },
      },
    }),
  );
}

function directCommand(args: string[]): string {
  return [FX_BIN, ...args].map(shellQuote).join(" ");
}

/**
 * Resolves with the raw pane output once it holds `needle`. The pipe copies the
 * output to the file asynchronously, so the wait reads the file again until it
 * does, and fails with the file's end when it never does.
 */
async function readOutputUntil(path: string, needle: string): Promise<string> {
  const text = await waitForFileState(path, (state) => state?.includes(needle) ?? false, {
    describe: `output that holds ${JSON.stringify(needle)}`,
  });
  return text ?? "";
}

function fakeGatewayStreamingText(lines: string[], delayMs: number) {
  const encoder = new TextEncoder();
  return new Response(
    new ReadableStream<Uint8Array>({
      async start(controller) {
        for (const line of lines) {
          controller.enqueue(encoder.encode(
            `data: ${JSON.stringify({
              type: "text-delta",
              id: "answer_1",
              delta: `${line}\n`,
            })}\n\n`,
          ));
          if (delayMs > 0) await Bun.sleep(delayMs);
        }
        controller.enqueue(encoder.encode(
          `data: ${JSON.stringify({
            type: "finish",
            finishReason: { unified: "stop", raw: "stop" },
            usage: {
              inputTokens: { total: 3 },
              outputTokens: { total: lines.length },
            },
          })}\n\ndata: [DONE]\n\n`,
        ));
        controller.close();
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

/** A profile whose MCP fixture asks for one form field with the given schema. */
function createMcpFormRoot(field: Record<string, unknown>) {
  const root = createRoot();
  mkdirSync(join(root.home, ".fx"), { recursive: true });
  writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify({}));
  writeFileSync(
    join(root.home, ".fx", "mcp.json"),
    JSON.stringify({
      mcp: {
        fixture: {
          type: "local",
          command: [process.execPath, MCP_FIXTURE],
          enabled: true,
          environment: {
            FX_MCP_WIRE_LOG: join(root.root, "mcp-wire.jsonl"),
            FX_MCP_PID_PATH: join(root.root, "mcp.pid"),
            FX_MCP_MODE: "mrtr_input_required",
            FX_MCP_EXPECT_ELICITATION: "both",
            FX_MCP_COMPACT_FIELD: JSON.stringify(field),
          },
        },
      },
    }),
  );
  return root;
}

function mcpFormEnv(home: string, gateway: ReturnType<typeof startFakeGateway>) {
  return { ...gatewayEnv(home, gateway), FX_MODEL: MCP_MODEL, NO_COLOR: undefined };
}

/** Real permission prompts: the settings file picks "ask", so the env must not override it. */
function permissionAskEnv(home: string, gateway: ReturnType<typeof startFakeGateway>) {
  return { ...gatewayEnv(home, gateway), FX_PERMISSION_MODE: undefined, NO_COLOR: undefined };
}

function createAskPermissionRoot() {
  const root = createRoot();
  mkdirSync(join(root.home, ".fx"), { recursive: true });
  writeFileSync(
    join(root.home, ".fx", "settings.json"),
    JSON.stringify({ permission_mode: "ask", sandbox: "none" }),
  );
  return root;
}

/** Whitespace removed, so a sentence that wrapped at any column still matches. */
function withoutWhitespace(text: string): string {
  return text.replace(/\s+/g, "");
}

const THEME_BACKGROUND = "\x1b]11;#0b3d0b\x1b\\";
const THEME_FOREGROUND = "\x1b]10;#f4f0e0\x1b\\";
const BACKGROUND_RESET = "\x1b]111\x1b\\";
const FOREGROUND_RESET = "\x1b]110\x1b\\";

/// An interactive shell in a tmux server of the test's own, whose raw output
/// goes to a file, with a theme that sets the text color and the background
/// in an isolated HOME. The shell exports `env`, so the fx it starts gets it.
/// `settings` adds to the profile's settings, and `env` to the shell's
/// environment. `ask` runs `prelude` in the shell that then execs fx.
async function themedAskShell(
  gateway: ReturnType<typeof startDynamicFakeGateway>,
  options: { settings?: Record<string, unknown>; env?: Record<string, string | undefined>; prelude?: string } = {},
) {
  const root = createShortRoot();
  mkdirSync(join(root.home, ".fx", "themes"), { recursive: true });
  writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify({ theme: "holly", ...options.settings }));
  writeFileSync(
    join(root.home, ".fx", "themes", "holly.json"),
    JSON.stringify({ type: "dark", background: "#0b3d0b", colors: { foreground: "#f4f0e0" } }),
  );
  const wire = join(root.root, "wire.log");
  writeFileSync(wire, "");
  const session = await TmuxSession.create({
    isolated: true,
    cmd: "bash --norc --noprofile -i",
    cwd: root.workspace,
    env: { ...gatewayEnv(root.home, gateway), COLORFGBG: "15;0", NO_COLOR: undefined, PS1: "ready$ ", ...options.env },
    width: 100,
    height: 30,
  });
  sessions.push(session);
  await session.waitForText("ready$", TIMEOUT);
  session.startPaneOutputCapture(wire);
  const pidFile = join(root.root, "fx.pid");
  // `exec` makes the pid the shell writes fx's own.
  const ask = `/bin/sh -c ${shellQuote(`${options.prelude ?? ""}echo $$ > ${shellQuote(pidFile)}; exec ${shellQuote(FX_BIN)} ask --no-save 'deck the halls'`)}`;
  // tmux copies the pane's output to the file through `cat`, so a test reads
  // the file once it holds the text the pane shows, not when the pane does.
  const wireHas = async (text: string) => {
    expect(await waitForCondition(() => readFileSync(wire, "latin1").includes(text), TIMEOUT)).toBe(true);
    return readFileSync(wire, "latin1");
  };
  return { root, session, wire, wireHas, pidFile, ask };
}

describe("fx ask gives back the colors its theme set", () => {
  for (const [signal, status] of [["SIGTERM", 143], ["SIGHUP", 129]] as const) test.skipIf(!tmuxAvailable())(
    `${signal} during a reply gives the terminal its own text color and background back`,
    async () => {
      const gateway = startDynamicFakeGateway(() => new Promise<Response>(() => {}));
      gateways.push(gateway);
      const { session, wireHas, pidFile, ask } = await themedAskShell(gateway);
      await session.sendText(`${ask}; echo "__FX_EXIT_$?__"`);
      // The request proves the gateway's address reached fx itself.
      expect(await waitForCondition(() => gateway.requests.length > 0 && existsSync(pidFile), TIMEOUT)).toBe(true);
      await wireHas(THEME_BACKGROUND);
      process.kill(Number(readFileSync(pidFile, "utf8").trim()), signal);
      await session.waitForText(`__FX_EXIT_${status}__`, TIMEOUT);
      const written = await wireHas(`__FX_EXIT_${status}__`);
      const set = written.lastIndexOf(THEME_BACKGROUND);
      expect(written.indexOf(THEME_FOREGROUND)).toBeGreaterThanOrEqual(0);
      expect(written.lastIndexOf(BACKGROUND_RESET)).toBeGreaterThan(set);
      expect(written.lastIndexOf(FOREGROUND_RESET)).toBeGreaterThan(written.lastIndexOf(THEME_FOREGROUND));
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "Ctrl+Z gives the colors back at the suspend, and fg sets them again",
    async () => {
      let release: (() => void) | undefined;
      const released = new Promise<void>((resolve) => {
        release = resolve;
      });
      const gateway = startDynamicFakeGateway(async () => {
        await released;
        return fakeGatewayFinalText("HOLLY_AFTER_FG");
      });
      gateways.push(gateway);
      const { session, wireHas, ask } = await themedAskShell(gateway);
      await session.sendText(ask);
      expect(await waitForCondition(() => gateway.requests.length > 0, TIMEOUT)).toBe(true);
      await wireHas(THEME_BACKGROUND);

      await session.sendKeys("C-z");
      const atSuspend = await wireHas("Stopped");
      const stopped = atSuspend.lastIndexOf("Stopped");
      const beforeStop = atSuspend.slice(0, stopped);
      expect(beforeStop.lastIndexOf(BACKGROUND_RESET)).toBeGreaterThan(beforeStop.lastIndexOf(THEME_BACKGROUND));
      expect(beforeStop.lastIndexOf(FOREGROUND_RESET)).toBeGreaterThan(beforeStop.lastIndexOf(THEME_FOREGROUND));

      await session.sendText("fg");
      release!();
      await session.waitForText("HOLLY_AFTER_FG", TIMEOUT);
      // Typed ahead: the shell runs it once fx ends, so its output comes last.
      await session.sendText('echo "__FX_DONE_$?__"');
      const afterFg = (await wireHas("__FX_DONE_0__")).slice(stopped);
      const setAgain = afterFg.indexOf(THEME_BACKGROUND);
      expect(setAgain).toBeGreaterThanOrEqual(0);
      expect(afterFg.indexOf(THEME_FOREGROUND)).toBeGreaterThanOrEqual(0);
      expect(afterFg.lastIndexOf(BACKGROUND_RESET)).toBeGreaterThan(setAgain);
    },
    TIMEOUT,
  );

  // After the prompt fx draws nothing until the held reply comes, so only
  // what the presentation recorded at the prompt's end gives the colors back.
  for (const stop of ["SIGTERM", "Ctrl+Z"] as const) test.skipIf(!tmuxAvailable())(
    `${stop} after an approval prompt gives the terminal its own text color and background back`,
    async () => {
      let replies = 0;
      const gateway = startDynamicFakeGateway(() =>
        ++replies === 1 ? fakeShellRun("deny_shell", "echo hi") : new Promise<Response>(() => {})
      );
      gateways.push(gateway);
      const { session, wireHas, pidFile, ask } = await themedAskShell(gateway, {
        settings: { permission_mode: "ask", sandbox: "none" },
        env: { FX_PERMISSION_MODE: undefined },
      });
      await session.sendText(`${ask}; echo "__FX_EXIT_$?__"`);
      await session.waitForText("Approve? [y/N]", TIMEOUT);
      await session.sendText("n");
      // The request after the answer proves the prompt ended in fx itself.
      expect(await waitForCondition(() => gateway.requests.length === 2, TIMEOUT)).toBe(true);
      const pid = Number(readFileSync(pidFile, "utf8").trim());
      let end: string;
      if (stop === "SIGTERM") {
        process.kill(pid, "SIGTERM");
        end = "__FX_EXIT_143__";
      } else {
        await session.sendKeys("C-z");
        end = "Stopped";
      }
      const written = await wireHas(end);
      const before = written.slice(0, written.lastIndexOf(end));
      const prompt = before.lastIndexOf("Approve?");
      expect(prompt).toBeGreaterThan(before.indexOf(THEME_BACKGROUND));
      expect(before.lastIndexOf(BACKGROUND_RESET)).toBeGreaterThan(prompt);
      expect(before.lastIndexOf(FOREGROUND_RESET)).toBeGreaterThan(prompt);
      if (stop === "Ctrl+Z") process.kill(pid, "SIGKILL");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "a SIGTSTP that the parent shell ignores does not stop fx ask",
    async () => {
      let release: (() => void) | undefined;
      const released = new Promise<void>((resolve) => {
        release = resolve;
      });
      const gateway = startDynamicFakeGateway(async () => {
        await released;
        return fakeGatewayFinalText("HOLLY_KEPT_RUNNING");
      });
      gateways.push(gateway);
      const { session, wire, wireHas, pidFile, ask } = await themedAskShell(gateway, { prelude: "trap '' TSTP; " });
      await session.sendText(`${ask}; echo "__FX_EXIT_$?__"`);
      expect(await waitForCondition(() => gateway.requests.length > 0 && existsSync(pidFile), TIMEOUT)).toBe(true);
      await wireHas(THEME_BACKGROUND);
      await session.sendKeys("C-z");
      // kill(2) makes the signal pending before it returns, so fx takes it
      // before it can read the reply.
      process.kill(Number(readFileSync(pidFile, "utf8").trim()), "SIGTSTP");
      release!();
      const exited = () => /__FX_EXIT_\d+__/.test(readFileSync(wire, "latin1"));
      expect(await waitForCondition(exited, TIMEOUT)).toBe(true);
      const written = readFileSync(wire, "latin1");
      expect(written).toContain("HOLLY_KEPT_RUNNING");
      expect(written).toContain("__FX_EXIT_0__");
      expect(written).not.toContain("Stopped");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable() || !Bun.which("python3"))(
    "a stop sent to fx ask that leads its own session is forecast discarded in the trace, and fx ask goes on",
    async () => {
      let release: (() => void) | undefined;
      const released = new Promise<void>((resolve) => {
        release = resolve;
      });
      const gateway = startDynamicFakeGateway(async () => {
        await released;
        return fakeGatewayFinalText("HOLLY_LEADS_ITS_SESSION");
      });
      gateways.push(gateway);
      const { root, session, wire, wireHas } = await themedAskShell(gateway);
      const trace = join(root.root, "trace.log");
      const pidFile = join(root.root, "leader.pid");
      // A shell's job leads its process group, which setsid(2) refuses, so
      // a child of it leads the new session: the kernel then discards a stop
      // sent to fx, as it does for fx under setsid(1).
      const leader = [
        "import os, sys",
        "pid = os.fork()",
        "if pid == 0:",
        "    os.setsid()",
        "    open(sys.argv[1], 'w').write(str(os.getpid()))",
        "    os.execv(sys.argv[2], sys.argv[2:])",
        "sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))",
      ].join("\n");
      await session.sendText(
        `FX_TRACE_LOG=${shellQuote(trace)} FX_TRACE_SCOPES=ask python3 -c ${shellQuote(leader)} ${shellQuote(pidFile)} ${shellQuote(FX_BIN)} ask --no-save 'deck the halls'; echo "__FX_EXIT_$?__"`,
      );
      expect(await waitForCondition(() => gateway.requests.length > 0 && existsSync(pidFile) && readFileSync(pidFile, "utf8") !== "", TIMEOUT)).toBe(true);
      await wireHas(THEME_BACKGROUND);
      // Ctrl+Z reaches only the terminal's foreground group, in the shell's
      // session, so the stop goes to fx by its pid. kill(2) makes the signal
      // pending before it returns, so fx takes it before it can read the
      // reply, whose output restarts the presentation after the suspend.
      process.kill(Number(readFileSync(pidFile, "utf8")), "SIGTSTP");
      release!();
      const restart = "presentation restarts at the screen's top after a suspend";
      expect(await waitForCondition(() => /__FX_EXIT_\d+__/.test(readFileSync(wire, "latin1")), TIMEOUT)).toBe(true);
      const written = readFileSync(wire, "latin1");
      expect(written).toContain("HOLLY_LEADS_ITS_SESSION");
      expect(written).toContain("__FX_EXIT_0__");
      const traced = readFileSync(trace, "utf8");
      const forecast = traced.indexOf("[ask] event=suspend_stop_likely_discarded dropped=ctrl_z_stop reason=process_group_leads_session");
      expect(forecast).toBeGreaterThanOrEqual(0);
      expect(forecast).toBeLessThan(traced.indexOf(restart));
    },
    TIMEOUT,
  );
});

describe("fx ask presentation", () => {
  // Every gateway override points at the fake gateway or at a closed port, so no test request leaves the machine,
  // even when the base URL is refused and fx falls back to the default gateway.
  function envWithBaseUrl(
    home: string,
    gateway: ReturnType<typeof startFakeGateway>,
    base: string | undefined,
  ): Record<string, string | undefined> {
    return {
      ...gatewayEnv(home, gateway),
      FX_GATEWAY_BASE_URL: base,
      FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits",
    };
  }

  test("a refused FX_GATEWAY_BASE_URL warns once on stderr and the ask still answers", async () => {
    const root = createRoot();
    const gateway = startFakeGateway([fakeGatewayFinalText("Still answering.\n")]);
    gateways.push(gateway);

    const result = await runFx(
      ["ask", "--json", "--no-save", "--no-color", "Say hello."],
      {
        cwd: root.workspace,
        env: envWithBaseUrl(root.home, gateway, "https://example.com/v1"),
        timeoutMs: TIMEOUT,
      },
    );

    expect(result.code).toBe(0);
    const warnings = result.stderr.split("\n").filter((line) => line.includes("FX_GATEWAY_BASE_URL="));
    expect(warnings).toEqual([
      "fx ask: warning: FX_GATEWAY_BASE_URL=https://example.com/v1 is ignored: it is not an http:// address. fx uses the default gateway; this variable takes only a loopback http:// address with a port, such as http://127.0.0.1:8080.",
    ]);
    expect(JSON.parse(result.stdout).output).toBe("Still answering.\n");
  }, TIMEOUT);

  test("a context limit that cuts the skill list says so in words, with no tag or key=value", async () => {
    const root = createRoot();
    for (let index = 0; index < 8; index += 1) {
      const dir = join(root.home, ".fx", "skills", `demo-${index}`);
      mkdirSync(dir, { recursive: true });
      writeFileSync(join(dir, "SKILL.md"), `---\nname: demo-${index}\ndescription: Skill ${index} does a long job described in many words to fill the list.\n---\n\nBody ${index}.\n`);
    }
    const gateway = startFakeGateway([fakeGatewayFinalText("Answered.\n")]);
    gateways.push(gateway);

    const result = await runFx(
      ["--context-limit", "skill_catalog_bytes=300", "--context-limit", "skill_description_bytes=10", "ask", "--no-save", "--no-color", "Say hello."],
      { cwd: root.workspace, env: gatewayEnv(root.home, gateway), timeoutMs: TIMEOUT },
    );

    expect(result.code).toBe(0);
    const notices = result.stderr.split("\n").filter((line) => line.startsWith("[notice] "));
    expect(notices).toEqual([
      "[notice] 8 skill descriptions were cut to the skill_description_bytes limit set on the command line",
      "[notice] The list of skills and tools for the model was cut to fit 300 bytes, the skill_catalog_bytes limit set on the command line",
    ]);
    for (const code of ["[context]", "effective=", "source=", "toolbox"]) expect(result.stderr).not.toContain(code);
  }, TIMEOUT);

  test("an ignored proxy variable warns on stderr as a warning and the ask still answers", async () => {
    const root = createRoot();
    const gateway = startFakeGateway([fakeGatewayFinalText("Still answering.\n")]);
    gateways.push(gateway);

    const result = await runFx(
      ["ask", "--json", "--no-save", "--no-color", "Say hello."],
      {
        cwd: root.workspace,
        env: {
          ...envWithBaseUrl(root.home, gateway, undefined),
          HTTPS_PROXY: "socks5://127.0.0.1:1080",
          https_proxy: undefined,
          HTTP_PROXY: undefined,
          http_proxy: undefined,
          ALL_PROXY: undefined,
          all_proxy: undefined,
        },
        timeoutMs: TIMEOUT,
      },
    );

    expect(result.code).toBe(0);
    const warnings = result.stderr.split("\n").filter((line) => line.includes("names a socks5 proxy"));
    expect(warnings).toEqual([
      "fx ask: warning: HTTPS_PROXY names a socks5 proxy, which fx does not support, so fx connects directly. Use an http:// proxy URL.",
    ]);
    expect(JSON.parse(result.stdout).output).toBe("Still answering.\n");
  }, TIMEOUT);

  test("a FX_GATEWAY_BASE_URL whose password holds a slash shows no part of the credentials", async () => {
    const root = createRoot();
    const gateway = startFakeGateway([fakeGatewayFinalText("Still answering.\n")]);
    gateways.push(gateway);

    const result = await runFx(
      ["ask", "--json", "--no-save", "--no-color", "Say hello."],
      {
        cwd: root.workspace,
        env: envWithBaseUrl(root.home, gateway, "http://user:pa/ss@127.0.0.1:8080"),
        timeoutMs: TIMEOUT,
      },
    );

    expect(result.code).toBe(0);
    const warnings = result.stderr.split("\n").filter((line) => line.includes("FX_GATEWAY_BASE_URL="));
    expect(warnings).toHaveLength(1);
    const shown = warnings[0]!.slice(
      warnings[0]!.indexOf("FX_GATEWAY_BASE_URL=") + "FX_GATEWAY_BASE_URL=".length,
      warnings[0]!.indexOf(" is ignored:"),
    );
    // The '/' ends the authority, so "pa" reads as a port that is not a number, and no part of the value shows.
    expect(shown).toBe("[redacted URL]");
    expect(result.stderr).not.toContain("user:pa");
    expect(result.stderr).not.toContain("pa/ss");
    expect(JSON.parse(result.stdout).output).toBe("Still answering.\n");
  }, TIMEOUT);

  test("a FX_GATEWAY_BASE_URL whose host holds a key, whole or ended by a cut marker, shows none of the URL", async () => {
    for (const base of [
      "https://sk-proj-abc.../v1",
      "https://ghp_SplitSecret123456\u2026/v1?q=zig",
      "https://api.sk-proj-abc.../v1",
      "https://AKIAIOSFODNN7EXAMPLE.example.com/v1",
      "https://aizasydfake0fake1fake2fake3fake4fake56.example.com/v1",
      "https://YA29.a0AfBfakeAccessToken0123456789.example.com/v1",
      "https://ya29.a0AfBfake....example.com/v1",
    ]) {
      const root = createRoot();
      const gateway = startFakeGateway([fakeGatewayFinalText("Still answering.\n")]);
      gateways.push(gateway);

      const result = await runFx(["ask", "--json", "--no-save", "--no-color", "Say hello."], {
        cwd: root.workspace,
        env: envWithBaseUrl(root.home, gateway, base),
        timeoutMs: TIMEOUT,
      });

      expect(result.code, base).toBe(0);
      const warnings = result.stderr.split("\n").filter((line) => line.includes("FX_GATEWAY_BASE_URL="));
      expect(warnings, base).toHaveLength(1);
      expect(warnings[0], base).toStartWith("fx ask: warning: FX_GATEWAY_BASE_URL=[redacted URL] is ignored:");
      for (const secret of ["sk-proj", "SplitSecret", "IOSFODNN7", "fake0fake1", "fakeAccess", "a0AfBfake"]) expect(result.stderr + result.stdout, base).not.toContain(secret);
      expect(JSON.parse(result.stdout).output).toBe("Still answering.\n");
    }
  }, TIMEOUT * 2);

  // The warning follows the one URL rule: user info and credential values are hidden, and the rest shows.
  test("a FX_GATEWAY_BASE_URL warning shows its host, path, and plain query, and hides credential values", async () => {
    const root = createRoot();
    const gateway = startFakeGateway([fakeGatewayFinalText("Still answering.\n")]);
    gateways.push(gateway);

    const result = await runFx(
      ["ask", "--json", "--no-save", "--no-color", "Say hello."],
      {
        cwd: root.workspace,
        env: envWithBaseUrl(root.home, gateway, "https://user:tok_test_W0@example.com/v1?q=zig&token=tok_test_W1#sig=tok_test_W2"),
        timeoutMs: TIMEOUT,
      },
    );

    expect(result.code).toBe(0);
    const warnings = result.stderr.split("\n").filter((line) => line.includes("FX_GATEWAY_BASE_URL="));
    expect(warnings).toEqual([
      "fx ask: warning: FX_GATEWAY_BASE_URL=https://[redacted]@example.com/v1?q=zig&token=[redacted] is ignored: it is not an http:// address. fx uses the default gateway; this variable takes only a loopback http:// address with a port, such as http://127.0.0.1:8080.",
    ]);
    expect(result.stderr).not.toContain("tok_test_");
    expect(JSON.parse(result.stdout).output).toBe("Still answering.\n");
  }, TIMEOUT);

  // A URL inside the query or fragment shows by the same rule, so its user info stays hidden.
  test("a FX_GATEWAY_BASE_URL warning hides the user info of a URL inside its query or fragment", async () => {
    const root = createRoot();
    const gateway = startFakeGateway([fakeGatewayFinalText("Still answering.\n")]);
    gateways.push(gateway);

    const result = await runFx(
      ["ask", "--json", "--no-save", "--no-color", "Say hello."],
      {
        cwd: root.workspace,
        env: envWithBaseUrl(root.home, gateway, "https://example.com/v1?next=https://user:tok_test_WN1@other.com/x#HTTP://u:tok_test_WN2@o.com/"),
        timeoutMs: TIMEOUT,
      },
    );

    expect(result.code).toBe(0);
    const warnings = result.stderr.split("\n").filter((line) => line.includes("FX_GATEWAY_BASE_URL="));
    expect(warnings).toHaveLength(1);
    expect(warnings[0]).toStartWith(
      "fx ask: warning: FX_GATEWAY_BASE_URL=https://example.com/[redacted] is ignored:",
    );
    expect(result.stderr).not.toContain("tok_test_");
    expect(JSON.parse(result.stdout).output).toBe("Still answering.\n");
  }, TIMEOUT);

  // A host that holds a `;`, a credential `;` parameter in a nested path, and nested user info that holds a `&`
  // never show their secret.
  test("a FX_GATEWAY_BASE_URL warning hides a URL joined to the next one by `;`, and nested user info that holds a `&`", async () => {
    const cases = [
      { value: "https://example.com/v1?a=https://a.com;token=tok_test_WREG1", shown: "https://example.com/v1?a=[redacted]" },
      { value: "https://example.com/v1?a=https://a.com/x;token=tok_test_WREG2", shown: "https://example.com/v1?a=https://a.com/[redacted]" },
      { value: "https://example.com/v1?a=https://a.com;b=https://user:tok_test_WADV1@b.com/y", shown: "https://example.com/[redacted]" },
      { value: "https://example.com/v1?next=https://user:1234&tok_test_WADV2@other.com/x", shown: "https://example.com/[redacted]" },
      { value: "https://a.com;b=https://user:tok_test_WADV3@b.com/y", shown: "[redacted URL]" },
      // A host that holds a byte no host name holds, a path that starts with `//` after an empty port or a port, a
      // `%3B` parameter in a nested path, and a `&` after a numeric password never show their secret.
      { value: "https://a.com}https://user:tok_test_BYP1@b.com/y", shown: "[redacted URL]" },
      { value: "https://example.com/p?a=https://a.com}https://user:tok_test_BYP2@b.com/y", shown: "https://example.com/[redacted]" },
      { value: 'https://example.com/p?a=https://a.com"https://user:tok_test_BYP3@b.com/y', shown: "https://example.com/[redacted]" },
      { value: "https://example.com/p?a=https://a.com_https://user:tok_test_BYP4@b.com/y", shown: "https://example.com/[redacted]" },
      { value: "https://example.com/p?a=https://a.com~https://user:tok_test_BYP5@b.com/y", shown: "https://example.com/[redacted]" },
      { value: "https://example.com/p?a=https://a.com`https://user:tok_test_BYP6@b.com/y", shown: "https://example.com/[redacted]" },
      { value: "http://https://user:tok_test_BYP7@b.com/y", shown: "[redacted URL]" },
      { value: "https://a.com-https://user:tok_test_BYP8@b.com/y", shown: "[redacted URL]" },
      { value: "https://[::1]://user:tok_test_BYP9@b.com/y", shown: "[redacted URL]" },
      { value: "https://example.com/p?a=http://https://user:tok_test_BYP10@b.com/y", shown: "https://example.com/[redacted]" },
      { value: "https://example.com/p?a=https://a.com-https://user:tok_test_BYP11@b.com/y", shown: "https://example.com/[redacted]" },
      { value: "https://example.com/r/https://a.com-https://user:tok_test_BYP12@b.com/y", shown: "https://example.com/[redacted]" },
      { value: "https://example.com/p?a=https://a.com/x%3Btoken=tok_test_BYP13", shown: "https://example.com/p?a=[redacted]" },
      { value: "https://example.com/p#https://user:1234&tok_test_BYP14?@other.com/x", shown: "https://example.com/[redacted]" },
      { value: "https://a.com:443//user:tok_test_WRP1@b.com/y", shown: "[redacted URL]" },
      // Nested user info that a `&` cuts runs past a `/` or `?` to an `@` in the fragment, or past an earlier `@` to
      // the last one.
      { value: "https://example.com/p?next=https://user:1234&a/b&tok_test_LEAK1#@other.com/x", shown: "https://example.com/[redacted]" },
      { value: "https://example.com/p?next=https://user:1234&a?b&tok_test_LEAK2#@other.com/x", shown: "https://example.com/[redacted]" },
      { value: "https://example.com/p?next=https://user:pw&a/b&tok_test_LEAK3#@other.com/x", shown: "https://example.com/[redacted]" },
      { value: "https://example.com/p?next=https://user:1234&a@/b&tok_test_LEAK5@other.com/x", shown: "https://example.com/[redacted]" },
      { value: "https://example.com/p?next=https://user:1234&a@?b&tok_test_LEAK6@other.com/x", shown: "https://example.com/[redacted]" },
    ];
    for (const { value, shown } of cases) {
      const root = createRoot();
      const gateway = startFakeGateway([fakeGatewayFinalText("Still answering.\n")]);
      gateways.push(gateway);
      const result = await runFx(
        ["ask", "--json", "--no-save", "--no-color", "Say hello."],
        { cwd: root.workspace, env: envWithBaseUrl(root.home, gateway, value), timeoutMs: TIMEOUT },
      );
      expect(result.code, value).toBe(0);
      const warnings = result.stderr.split("\n").filter((line) => line.includes("FX_GATEWAY_BASE_URL="));
      expect(warnings, value).toHaveLength(1);
      expect(warnings[0], value).toStartWith(`fx ask: warning: FX_GATEWAY_BASE_URL=${shown} is ignored:`);
      expect(result.stderr, value).not.toContain("tok_test_");
    }
  }, TIMEOUT * 4);

  // A `://` later in a password or a query is no scheme, so no URL reader finds one host and none of the value shows.
  test("a FX_GATEWAY_BASE_URL with no scheme shows no credentials or query before a later ://", async () => {
    const root = createRoot();
    const gateway = startFakeGateway([fakeGatewayFinalText("Still answering.\n")]);
    gateways.push(gateway);

    const result = await runFx(
      ["ask", "--json", "--no-save", "--no-color", "Say hello."],
      {
        cwd: root.workspace,
        env: envWithBaseUrl(root.home, gateway, "user:SECRET_ALPHA@example.com/v1?cb=https://other.com"),
        timeoutMs: TIMEOUT,
      },
    );

    expect(result.code).toBe(0);
    const warnings = result.stderr.split("\n").filter((line) => line.includes("FX_GATEWAY_BASE_URL="));
    expect(warnings).toHaveLength(1);
    expect(warnings[0]).toStartWith("fx ask: warning: FX_GATEWAY_BASE_URL=[redacted URL] is ignored:");
    expect(result.stderr).not.toContain("SECRET_ALPHA");
    expect(result.stderr).not.toContain("other.com");
    expect(JSON.parse(result.stdout).output).toBe("Still answering.\n");
  }, TIMEOUT);

  // std.http writes a base URL's path into the request line as it is, so a CR LF there would start a header of the
  // value's own. fx refuses such a value even on a loopback host, and its warning keeps the bytes escaped on one line.
  // A control byte makes the value unreadable, so the warning shows none of it; a space in a path still reads.
  for (const [name, path, shownPath] of [
    ["a CR LF", "/v1\r\nX-Injected: 1", null],
    ["a space", "/v1 x", "/[redacted]"],
  ] as const) {
    test(`a loopback FX_GATEWAY_BASE_URL with ${name} in its path warns once and the ask still answers`, async () => {
      const root = createRoot();
      const gateway = startFakeGateway([fakeGatewayFinalText("Still answering.\n")]);
      gateways.push(gateway);

      const result = await runFx(
        ["ask", "--json", "--no-save", "--no-color", "Say hello."],
        {
          cwd: root.workspace,
          env: envWithBaseUrl(root.home, gateway, `${gateway.baseUrl}${path}`),
          timeoutMs: TIMEOUT,
        },
      );

      expect(result.code).toBe(0);
      const warnings = result.stderr.split("\n").filter((line) => line.includes("FX_GATEWAY_BASE_URL="));
      expect(warnings).toHaveLength(1);
      const shown = shownPath === null ? "[redacted URL]" : `${gateway.baseUrl}${shownPath}`;
      expect(warnings[0]).toStartWith(`fx ask: warning: FX_GATEWAY_BASE_URL=${shown} is ignored:`);
      expect(warnings[0]).toContain(" is ignored: it is not a valid URL. fx uses the default gateway;");
      expect(result.stderr).not.toContain("\r");
      expect(result.stderr.split("\n").some((line) => line.startsWith("X-Injected"))).toBe(false);
      expect(JSON.parse(result.stdout).output).toBe("Still answering.\n");
    }, TIMEOUT);
  }

  async function askWithBaseUrl(base: (gateway: ReturnType<typeof startFakeGateway>) => string | undefined) {
    const root = createRoot();
    const gateway = startFakeGateway([fakeGatewayFinalText("Quiet.\n")]);
    gateways.push(gateway);

    const result = await runFx(
      ["ask", "--json", "--no-save", "--no-color", "Say hello."],
      {
        cwd: root.workspace,
        env: envWithBaseUrl(root.home, gateway, base(gateway)),
        timeoutMs: TIMEOUT,
      },
    );

    expect(result.code).toBe(0);
    expect(result.stderr).not.toContain("FX_GATEWAY_BASE_URL=");
    expect(JSON.parse(result.stdout).output).toBe("Quiet.\n");
  }

  test("a loopback FX_GATEWAY_BASE_URL shows no gateway warning", async () => {
    await askWithBaseUrl((gateway) => gateway.baseUrl);
  }, TIMEOUT);

  test("an unset FX_GATEWAY_BASE_URL shows no gateway warning", async () => {
    await askWithBaseUrl(() => undefined);
  }, TIMEOUT);

  test("redirected command output separates the next tool header", async () => {
    const root = createRoot();
    const gateway = startFakeGateway([
      fakeGatewaySse([
        {
          type: "tool-call",
          toolCallId: "no-final-newline",
          toolName: "shell",
          input: { request: { action: "run", profile: "clean", yield_time_ms: 30_000, command: "printf no-final-newline" } },
        },
        {
          type: "tool-call",
          toolCallId: "next-command",
          toolName: "shell",
          input: { request: { action: "run", profile: "clean", yield_time_ms: 30_000, command: "printf 'next-output\\n'" } },
        },
        {
          type: "finish",
          finishReason: { unified: "tool-calls", raw: "tool-calls" },
        },
      ]),
      fakeGatewayFinalText("Commands complete.\n"),
    ]);
    gateways.push(gateway);

    const result = await runFx(
      ["ask", "--json", "--yolo", "--no-save", "--no-color", "Run both commands."],
      {
        cwd: root.workspace,
        env: gatewayEnv(root.home, gateway),
        timeoutMs: TIMEOUT,
      },
    );

    expect(result.code).toBe(0);
    expect(result.stderr).toContain("Running printf no-final-newline\n");
    expect(result.stderr).toContain("Running printf 'next-output\\n'\n");
    expect(JSON.parse(result.stdout).output).toBe("Commands complete.\n");
  }, TIMEOUT);

  test("no-save advertises process-local shell actions and preserves run profiles", async () => {
    const configuredShell = userInfo().shell;
    if (!configuredShell.endsWith("/bash") && !configuredShell.endsWith("/zsh")) return;

    const root = createRoot();
    if (configuredShell.endsWith("/zsh")) {
      writeFileSync(
        join(root.home, ".zprofile"),
        "export FX_PROFILE_LOGIN=login\nexport PATH=\"$HOME/profile-bin:$PATH\"\n",
      );
      writeFileSync(
        join(root.home, ".zshrc"),
        "export FX_PROFILE_RC=rc\nalias fx_profile_alias='printf alias-user'\n" +
          "fx_profile_function() { printf function-user; }\n",
      );
    } else {
      writeFileSync(
        join(root.home, ".bash_profile"),
        "export FX_PROFILE_LOGIN=login\nexport PATH=\"$HOME/profile-bin:$PATH\"\n" +
          "source \"$HOME/.bashrc\"\n",
      );
      writeFileSync(
        join(root.home, ".bashrc"),
        "export FX_PROFILE_RC=rc\nalias fx_profile_alias='printf alias-user'\n" +
          "fx_profile_function() { printf function-user; }\n",
      );
    }

    const profileCommand =
      "printf 'mode=%s:%s:' \"${FX_PROFILE_LOGIN-unset}\" \"${FX_PROFILE_RC-unset}\"; " +
      "case :\"$PATH\": in *:\"$HOME/profile-bin\":*) printf 'path-user:';; *) printf 'path-clean:';; esac; " +
      "if alias fx_profile_alias >/dev/null 2>&1; then fx_profile_alias; else printf no-alias; fi; printf ':'; " +
      "if command -v fx_profile_function >/dev/null; then fx_profile_function; else printf no-function; fi";
    const nestedExecMarker = join(root.workspace, "nested-no-save-ran");
    const gateway = startFakeGateway([
      fakeGatewayToolCall("shell-omitted", "shell", {
        request: { action: "run", command: profileCommand, yield_time_ms: 30_000 },
      }),
      fakeGatewayToolCall("shell-clean", "shell", {
        request: { action: "run", command: profileCommand, profile: "clean", yield_time_ms: 30_000 },
      }),
      fakeGatewayToolCall("shell-user", "shell", {
        request: { action: "run", command: profileCommand, profile: "user", yield_time_ms: 30_000 },
      }),
      fakeGatewayToolCall("shell-stale-tty", "shell", {
        request: {
          action: "run",
          command: "printf should-not-start",
          tty: true,
        },
      }),
      fakeGatewayToolCall("shell-nested-run", "shell", {
        request: {
          action: "run",
          profile: "clean",
          yield_time_ms: 30_000,
          command: `printf nested > ${JSON.stringify(nestedExecMarker)}`,
        },
      }),
      fakeGatewayToolCall("shell-neighbor-run", "shell", {
        request: { action: "run", profile: "clean", yield_time_ms: 30_000, command: "printf neighbor-exec" },
      }),
      fakeGatewayFinalText("Shell no-save profiles verified.\n"),
    ]);
    gateways.push(gateway);

    const result = await runFx(
      ["ask", "--json", "--yolo", "--no-save", "Verify shell run profiles."],
      {
        cwd: root.workspace,
        env: gatewayEnv(root.home, gateway),
        timeoutMs: TIMEOUT,
      },
    );

    expect(result.code).toBe(0);
    const output = JSON.parse(result.stdout) as {
      output: string;
      tool_calls: Array<{ name: string; status: string }>;
    };
    expect(output.output).toBe("Shell no-save profiles verified.\n");
    expect(output.tool_calls.map(({ name, status }) => ({ name, status }))).toEqual([
      { name: "shell", status: "success" },
      { name: "shell", status: "success" },
      { name: "shell", status: "success" },
      { name: "shell", status: "error" },
      { name: "shell", status: "success" },
      { name: "shell", status: "success" },
    ]);
    expect(gateway.requests).toHaveLength(7);

    const firstRequest = JSON.parse(gateway.requests[0]!.body) as {
      tools: Array<any>;
    };
    const shellTool = firstRequest.tools.find(({ name }) => name === "shell");
    const shellSchema = shellTool?.inputSchema;
    // No-save asks advertise the process-only fields, flat with one action enum.
    expect(Object.keys(shellSchema?.properties ?? {})).toEqual([
      "action",
      "command",
      "cwd",
      "profile",
      "yield_time_ms",
      "timeout_ms",
      "session_id",
      "force",
    ]);
    expect(shellSchema?.required).toEqual(["action"]);
    expect(shellSchema?.additionalProperties).toBe(false);
    expect(shellSchema?.properties?.action?.enum).toEqual(["run", "interact", "stop"]);
    const serializedShellTool = JSON.stringify(shellTool);
    expect(serializedShellTool).not.toContain('"tty"');
    expect(serializedShellTool).not.toContain('"write"');
    expect(serializedShellTool).not.toContain('"terminal"');

    for (const requestIndex of [1, 3]) {
      expect(gateway.requests[requestIndex]!.body).toContain("mode=login:rc:path-user:");
      expect(gateway.requests[requestIndex]!.body).toContain("alias-user:function-user");
    }
    expect(gateway.requests[2]!.body).toContain("mode=unset:unset:path-clean:");
    expect(gateway.requests[2]!.body).toContain("no-alias:no-function");
    expect(gateway.requests[4]!.body).toContain("tool_execution_failed");
    expect(gateway.requests[4]!.body).toContain("tool_execution_failed");
    expect(gateway.requests[4]!.body).not.toContain("authority_denied");
    expect(gateway.requests[4]!.body).not.toContain("tool_permission_denied");
    expect(gateway.requests[5]!.body).toContain("nested");
    expect(existsSync(nestedExecMarker)).toBe(true);
    expect(gateway.requests[6]!.body).toContain("neighbor-exec");
    // The refused tty run never reached the terminal store.
    expect(
      existsSync(join(root.home, ".fx"))
        ? Array.from(new Bun.Glob("**/terminal/state/record-*.json").scanSync({
          cwd: join(root.home, ".fx"),
          dot: true,
        }))
        : [],
    ).toEqual([]);
  }, TIMEOUT);

  test("a refused shell run with a null placeholder command names no command named null", async () => {
    // The shell drops a "null" command before it runs and refuses the call,
    // so no status line, row, or approval names a command called null.
    const root = createRoot();
    const gateway = startFakeGateway([
      fakeGatewayToolCall("null-run", "shell", { action: "run", command: "null" }),
      fakeGatewayFinalText("NULL_RUN_DONE"),
    ]);
    gateways.push(gateway);
    const result = await runFx(["ask", "--yolo", "--no-save", "Run nothing."], {
      cwd: root.workspace,
      env: gatewayEnv(root.home, gateway),
      timeoutMs: TIMEOUT,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("NULL_RUN_DONE");
    expect(result.stderr).not.toMatch(/\bnull\b/);
  });

  test("a shell interact and stop with a null placeholder session_id name no session called null", async () => {
    // The shell drops a "null" session_id before it runs, so no status line
    // names a session called null.
    const root = createRoot();
    const gateway = startFakeGateway([
      fakeGatewayToolCall("null-check", "shell", { action: "interact", session_id: "null" }),
      fakeGatewayToolCall("null-stop", "shell", { action: "stop", session_id: "null" }),
      fakeGatewayFinalText("NULL_SESSION_DONE"),
    ]);
    gateways.push(gateway);
    const result = await runFx(["ask", "--yolo", "--no-save", "Check nothing."], {
      cwd: root.workspace,
      env: gatewayEnv(root.home, gateway),
      timeoutMs: TIMEOUT,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("NULL_SESSION_DONE");
    expect(result.stderr).not.toMatch(/\bnull\b/);
  });

  test("a shell tty run under FX_HOME whose parent is a symlink runs and answers", async () => {
    const root = createRoot();
    const gateway = startFakeGateway([
      fakeGatewayToolCall("shell-tty-linked-home", "shell", {
        request: { action: "run", command: "printf 'TTY_%s_HOME' LINKED", tty: true, yield_time_ms: 30_000 },
      }),
      fakeGatewayFinalText("TTY_LINKED_HOME_DONE"),
    ]);
    gateways.push(gateway);
    // The folder above FX_HOME is a symlink to a real folder, as macOS's /tmp is to /private/tmp.
    mkdirSync(join(root.root, "real"));
    symlinkSync(join(root.root, "real"), join(root.root, "link"));
    const result = await runFx(["ask", "--json", "--yolo", "Run a tty command under a linked FX_HOME."], {
      cwd: root.workspace,
      env: { ...gatewayEnv(root.home, gateway), FX_HOME: join(root.root, "link", "home") },
      timeoutMs: TIMEOUT,
    });
    expect(result.code).toBe(0);
    const output = JSON.parse(result.stdout) as {
      output: string;
      tool_calls: Array<{ name: string; status: string }>;
    };
    expect(output.output).toBe("TTY_LINKED_HOME_DONE");
    expect(output.tool_calls.map(({ name, status }) => ({ name, status }))).toEqual([{ name: "shell", status: "success" }]);
    // The command's output reaches the model; the command text alone does not contain it.
    expect(gateway.requests.some((request) => request.body.includes("TTY_LINKED_HOME"))).toBe(true);
  }, TIMEOUT);

  test("a shell run returns a 35-second command as completed when it waits 45 seconds", async () => {
    const root = createRoot();
    const gateway = startFakeGateway([
      fakeGatewayToolCall("shell-slow", "shell", {
        request: { action: "run", command: "sleep 35; printf waited-done", yield_time_ms: 45_000 },
      }),
      fakeGatewayFinalText("Slow command verified.\n"),
    ]);
    gateways.push(gateway);

    const result = await runFx(["ask", "--json", "--yolo", "--no-save", "Run the slow fixture."], {
      cwd: root.workspace,
      env: { ...gatewayEnv(root.home, gateway), FX_SOUND: "0" },
      timeoutMs: 150_000,
    });

    expect(result.code).toBe(0);
    expect(gateway.requests).toHaveLength(2);
    // The follow-up request carries the shell result as JSON text, so its
    // quotes arrive escaped.
    const followUp = gateway.requests[1]!.body;
    expect(followUp).toContain("waited-done");
    expect(followUp).toContain(JSON.stringify('"state":"completed"').slice(1, -1));
    expect(followUp).not.toContain(JSON.stringify('"state":"running"').slice(1, -1));
  }, 150_000);

  test("redirected and JSON stdout preserve raw assistant Markdown", async () => {
    const root = createRoot();
    const rawGateway = startFakeGateway([fakeGatewayFinalText(MARKDOWN)]);
    gateways.push(rawGateway);
    const raw = await runFx(["ask", "--no-save", "Render the fixture."], {
      cwd: root.workspace,
      env: gatewayEnv(root.home, rawGateway),
      timeoutMs: TIMEOUT,
    });

    expect(raw.code).toBe(0);
    expect(raw.stdout).toBe(MARKDOWN);
    expect(raw.stdout).not.toContain("\x1b");
    expect(raw.stderr).toBe("");

    const jsonGateway = startFakeGateway([fakeGatewayFinalText(MARKDOWN)]);
    gateways.push(jsonGateway);
    const json = await runFx(
      ["ask", "--json", "--no-save", "Render the fixture."],
      {
        cwd: root.workspace,
        env: gatewayEnv(root.home, jsonGateway),
        timeoutMs: TIMEOUT,
      },
    );

    expect(json.code).toBe(0);
    expect(JSON.parse(json.stdout).output).toBe(MARKDOWN);
    expect(json.stdout).not.toContain("\x1b");
    expect(json.stderr).toBe("");
  }, TIMEOUT);

  // The provider runs the code itself and shows no tool row, so only the
  // text tells the two parts of the reply apart.
  function providerCodeReply(after: string[] = ["The answer is 2."]) {
    return fakeGatewaySse([
      { type: "text-start", id: "before" },
      { type: "text-delta", id: "before", delta: "Let me compute." },
      { type: "text-end", id: "before" },
      { type: "tool-input-start", id: "provider_code_1", toolName: "code_execution", providerExecuted: true },
      { type: "tool-input-end", id: "provider_code_1" },
      { type: "tool-call", toolCallId: "provider_code_1", toolName: "code_execution", input: { code: "1+1" }, providerExecuted: true },
      { type: "tool-result", toolCallId: "provider_code_1", result: { stdout: "2" } },
      { type: "text-start", id: "after" },
      ...after.map((delta) => ({ type: "text-delta", id: "after", delta })),
      { type: "text-end", id: "after" },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ]);
  }

  test("JSON keeps the paragraph break after a provider tool with no row in the output and the final output", async () => {
    const root = createRoot();
    const gateway = startFakeGateway([providerCodeReply()]);
    gateways.push(gateway);
    const result = await runFx(["ask", "--json", "--no-save", "Run 1+1."], {
      cwd: root.workspace,
      env: gatewayEnv(root.home, gateway),
      timeoutMs: TIMEOUT,
    });

    expect(result.code, result.stderr).toBe(0);
    const out = JSON.parse(result.stdout) as { output: string; final_output: string };
    expect(out.output).toBe("Let me compute.\n\nThe answer is 2.");
    expect(out.final_output).toBe("Let me compute.\n\nThe answer is 2.");
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())(
    "ask in a terminal shows the text after a provider tool with no row as its own paragraph",
    async () => {
      // The second case splits a CRLF over two chunks, which must stay one
      // line break and show no carriage return.
      for (const after of [["The answer is 2."], ["\r", "\nThe answer is 2."]]) {
        const root = createRoot();
        const gateway = startFakeGateway([providerCodeReply(after)]);
        gateways.push(gateway);
        const session = await TmuxSession.create({
          isolated: true,
          cmd: terminalCommand(["ask", "--auto", "--no-save", "Run 1+1."]),
          cwd: root.workspace,
          env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
          width: 120,
          height: 40,
          remainOnExit: true,
        });
        sessions.push(session);
        await session.waitForText("The answer is 2.", TIMEOUT);
        await session.waitForText("__FX_EXIT_0__", TIMEOUT);
        const scrollback = await session.captureFullScrollback();

        expect(scrollback, JSON.stringify(after)).not.toContain("compute.The answer");
        expect(scrollback, JSON.stringify(after)).not.toContain("\r");
        expect(scrollback, JSON.stringify(after)).toMatch(/Let me compute\.[ ]*\n[ ]*\n[ ]*The answer is 2\./);
      }
    },
    TIMEOUT * 4,
  );

  test("JSON separates accumulated assistant Markdown from the completed final response", async () => {
    const root = createRoot();
    writeFileSync(join(root.workspace, "fixture.txt"), "fixture contents\n");
    const intermediate = "I will inspect the fixture first.\n";
    const final = "The fixture inspection is complete.";
    const gateway = startFakeGateway([
      fakeGatewaySerializedToolCall(
        "read_fixture_for_final_output",
        "read_file",
        JSON.stringify({ path: "fixture.txt" }),
        intermediate,
      ),
      fakeGatewayFinalText(final),
    ]);
    gateways.push(gateway);

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Inspect fixture.txt."],
      {
        cwd: root.workspace,
        env: gatewayEnv(root.home, gateway),
        timeoutMs: TIMEOUT,
      },
    );

    expect(result.code).toBe(0);
    const output = JSON.parse(result.stdout) as {
      output: string;
      final_output: string;
      tool_calls: Array<{ name: string; status: string }>;
    };
    expect(output.output).toContain(intermediate.trim());
    expect(output.output).toContain(final.trim());
    expect(output.output.indexOf(intermediate.trim())).toBeLessThan(
      output.output.indexOf(final.trim()),
    );
    expect(output.final_output).toBe(final);
    expect(output.final_output).not.toContain(intermediate.trim());
    expect(withoutCallDetails(output.tool_calls)).toEqual([
      { name: "read_file", status: "success" },
    ]);
    expect(gateway.requests).toHaveLength(2);
    expect(result.stderr).toContain("Reading fixture.txt");
  }, TIMEOUT);

  test("JSON and stream-events preserve raw trimmed inline Markdown in final_output on unfenced replies", async () => {
    const root = createRoot();
    const fxHome = join(root.home, ".fx");
    const rawReply = "\nCheck `src/main.zig`, **bold**, *italic*, and **p\\***.\n";
    const expectedReply = "Check `src/main.zig`, **bold**, *italic*, and **p\\***.";
    const expectedBytes = Buffer.byteLength(expectedReply);

    const expectFinalTrace = (tracePath: string, bytes: number) => {
      const trace = readFileSync(tracePath, "utf8");
      const updatePattern = new RegExp(
        `\\[cli_ask\\] event=final_output_update\\b[^\\n]*outcome=completed reason=appended prev_bytes=0 segment_bytes=${bytes} next_bytes=${bytes}\\b`,
      );
      expect(trace, `missing final_output_update (${bytes} bytes); trace: ${tracePath}`).toMatch(updatePattern);
      expect(trace, `missing prompt_finish; trace: ${tracePath}`).toMatch(
        /\[agent\] event=prompt_finish\b[^\n]*outcome_kind=assistant\b/,
      );
    };

    const gateway = startFakeGateway([
      fakeGatewayFinalText(rawReply),
      fakeGatewayFinalText(rawReply),
      fakeGatewayFinalText(rawReply),
    ]);
    gateways.push(gateway);

    const rawTrace = join(root.home, "trace-raw.log");
    const rawRes = await runFx(["ask", "--no-save", "Inspect formatting."], {
      cwd: root.workspace,
      env: {
        ...gatewayEnv(root.home, gateway),
        FX_HOME: fxHome,
        FX_SOUND: "0",
        FX_TRACE_LOG: rawTrace,
        FX_TRACE_SCOPES: "cli_ask,agent",
      },
      timeoutMs: TIMEOUT,
    });
    expect(rawRes.code, `${rawRes.stderr}\ntrace: ${rawTrace}`).toBe(0);
    expect(rawRes.stdout, `trace: ${rawTrace}`).toBe(rawReply);
    expect(rawRes.stderr, `trace: ${rawTrace}`).toBe("");

    const jsonTrace = join(root.home, "trace-json.log");
    const jsonRes = await runFx(["ask", "--json", "--no-save", "Inspect formatting."], {
      cwd: root.workspace,
      env: {
        ...gatewayEnv(root.home, gateway),
        FX_HOME: fxHome,
        FX_SOUND: "0",
        FX_TRACE_LOG: jsonTrace,
        FX_TRACE_SCOPES: "cli_ask,agent",
      },
      timeoutMs: TIMEOUT,
    });
    expect(jsonRes.code, `${jsonRes.stderr}\ntrace: ${jsonTrace}`).toBe(0);
    const jsonOut = JSON.parse(jsonRes.stdout) as { output: string; final_output: string };
    expect(jsonOut.output, `trace: ${jsonTrace}`).toBe(rawReply);
    expect(jsonOut.final_output, `trace: ${jsonTrace}`).toBe(expectedReply);
    expectFinalTrace(jsonTrace, expectedBytes);

    const streamTrace = join(root.home, "trace-stream.log");
    const streamRes = await runFx(["ask", "--stream-events", "--no-save", "Inspect formatting."], {
      cwd: root.workspace,
      env: {
        ...gatewayEnv(root.home, gateway),
        FX_HOME: fxHome,
        FX_SOUND: "0",
        FX_TRACE_LOG: streamTrace,
        FX_TRACE_SCOPES: "cli_ask,agent",
      },
      timeoutMs: TIMEOUT,
    });
    expect(streamRes.code, `${streamRes.stderr}\ntrace: ${streamTrace}`).toBe(0);
    const events = streamRes.stdout
      .split("\n")
      .filter((line) => line.length > 0)
      .map((line) => JSON.parse(line) as { type: string; output?: string; final_output?: string });
    expect(events.length, `trace: ${streamTrace}`).toBeGreaterThan(0);
    const lastEvent = events[events.length - 1]!;
    expect(lastEvent.type, `trace: ${streamTrace}`).toBe("result");
    expect(lastEvent.final_output, `trace: ${streamTrace}`).toBe(expectedReply);
    expect(lastEvent.final_output, `trace: ${streamTrace}`).toBe(jsonOut.final_output);
    expect(lastEvent.output, `trace: ${streamTrace}`).toBe(jsonOut.output);
    expectFinalTrace(streamTrace, expectedBytes);

    // Multi-step tool loop keeps only the final trimmed Markdown reply in final_output.
    writeFileSync(join(root.workspace, "fixture.txt"), "fixture contents\n");
    const intermediate = "Checking `fixture.txt` with **bold** first.\n";
    const finalRaw = "\nDone reading `fixture.txt`: **ok**, *clean*.\n";
    const finalExpected = "Done reading `fixture.txt`: **ok**, *clean*.";
    const finalBytes = Buffer.byteLength(finalExpected);
    const toolGateway = startFakeGateway([
      fakeGatewaySerializedToolCall(
        "read_fixture_markdown",
        "read_file",
        JSON.stringify({ path: "fixture.txt" }),
        intermediate,
      ),
      fakeGatewayFinalText(finalRaw),
    ]);
    gateways.push(toolGateway);

    const toolTrace = join(root.home, "trace-tool.log");
    const toolRes = await runFx(["ask", "--json", "--auto", "--no-save", "Read fixture.txt and summarize."], {
      cwd: root.workspace,
      env: {
        ...gatewayEnv(root.home, toolGateway),
        FX_HOME: fxHome,
        FX_SOUND: "0",
        FX_TRACE_LOG: toolTrace,
        FX_TRACE_SCOPES: "cli_ask,agent",
      },
      timeoutMs: TIMEOUT,
    });
    expect(toolRes.code, `${toolRes.stderr}\ntrace: ${toolTrace}`).toBe(0);
    const toolOut = JSON.parse(toolRes.stdout) as {
      output: string;
      final_output: string;
      tool_calls: Array<{ name: string; status: string }>;
    };
    expect(toolOut.output, `trace: ${toolTrace}`).toContain(intermediate.trim());
    expect(toolOut.output, `trace: ${toolTrace}`).toContain(finalExpected);
    expect(toolOut.output.indexOf(intermediate.trim()), `trace: ${toolTrace}`).toBeLessThan(
      toolOut.output.indexOf(finalExpected),
    );
    expect(toolOut.final_output, `trace: ${toolTrace}`).toBe(finalExpected);
    expect(toolOut.final_output, `trace: ${toolTrace}`).not.toContain(intermediate.trim());
    expect(withoutCallDetails(toolOut.tool_calls), `trace: ${toolTrace}`).toEqual([
      { name: "read_file", status: "success" },
    ]);
    expect(toolGateway.requests, `trace: ${toolTrace}`).toHaveLength(2);
    expectFinalTrace(toolTrace, finalBytes);
  }, TIMEOUT * 2);

  test("seeded fuzz preserves inline Markdown in fx ask final_output across chunk boundaries", async () => {
    const seed = 0x2f6e2b1f;
    let state = seed >>> 0;
    const nextU32 = () => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return (t ^ (t >>> 14)) >>> 0;
    };
    const randInt = (min: number, max: number) => min + (nextU32() % (max - min + 1));
    const pick = <T,>(items: readonly T[]): T => items[nextU32() % items.length]!;

    const tokens = [
      "*",
      "**",
      "`",
      "``",
      "\\",
      "~",
      " ",
      " ",
      "\t",
      "\n",
      ".",
      ",",
      "-",
      ":",
      "/",
      "alpha",
      "beta",
      "code",
      "item",
      "node",
      "path",
      "val",
      "0",
      "1",
      "2",
      "9",
      "é",
      "—",
      "中",
    ] as const;
    const words = ["alpha", "beta", "gamma", "delta", "code", "node", "item", "val"] as const;
    const padTokens = ["", " ", "\t", "\n", "\r\n", "  \n\t"] as const;

    const hasFenceLine = (text: string) =>
      text.split("\n").some((line) => /^[ \t]*(?:```|~~~)/.test(line));
    const hasIntroLine = (text: string) => {
      const trimmed = text.replace(/^[ \r\n\t]+|[ \r\n\t]+$/g, "");
      const nl = trimmed.indexOf("\n");
      if (nl === -1) return false;
      const first = trimmed.slice(0, nl).toLowerCase();
      return first.includes("i'm fx") || first.includes("i am fx") || first.includes("local coding assistant");
    };
    const generateReply = (): string => {
      for (;;) {
        const targetLen = randInt(40, 250);
        const lead = pick(padTokens);
        const trail = pick(padTokens);
        const word = pick(words);
        const anchor = nextU32() % 2 === 0 ? ` **${word}** ` : ` \`${word}\` `;
        let body = anchor;
        while (lead.length + body.length + trail.length < targetLen) {
          const tok = pick(tokens);
          if (lead.length + body.length + tok.length + trail.length > 250) break;
          body += tok;
        }
        // Prevent any line from starting with a Markdown fence after optional spaces/tabs.
        body = body
          .split("\n")
          .map((line) => (/^[ \t]*(?:```|~~~)/.test(line) ? `x ${line}` : line))
          .join("\n");
        const raw = `${lead}${body}${trail}`;
        const expected = raw.replace(/^[ \r\n\t]+|[ \r\n\t]+$/g, "");
        if (raw.length < 40 || raw.length > 250) continue;
        if (expected.length === 0) continue;
        if (hasFenceLine(raw) || hasIntroLine(raw)) continue;
        return raw;
      }
    };
    const chunkUtf8 = (text: string): string[] => {
      const buf = Buffer.from(text, "utf8");
      const chunks: string[] = [];
      let offset = 0;
      while (offset < buf.length) {
        const step = randInt(1, 17);
        let end = Math.min(buf.length, offset + step);
        while (end > offset && end < buf.length && (buf[end]! & 0xc0) === 0x80) {
          end -= 1;
        }
        if (end === offset) {
          end = offset + 1;
          while (end < buf.length && (buf[end]! & 0xc0) === 0x80) {
            end += 1;
          }
        }
        chunks.push(buf.subarray(offset, end).toString("utf8"));
        offset = end;
      }
      return chunks;
    };

    const root = createRoot();
    const fxHome = join(root.home, ".fx");
    let nextResponse: Response | null = null;
    const gateway = startDynamicFakeGateway(() => {
      if (!nextResponse) throw new Error("unexpected fake gateway request");
      const response = nextResponse;
      nextResponse = null;
      return response;
    });
    gateways.push(gateway);

    const trials = 20;
    for (let trial = 0; trial < trials; trial += 1) {
      const mode = trial % 2 === 0 ? "--json" : "--stream-events";
      const raw = generateReply();
      const expected = raw.replace(/^[ \r\n\t]+|[ \r\n\t]+$/g, "");
      const expectedBytes = Buffer.byteLength(expected);
      const chunks = chunkUtf8(raw);
      expect(chunks.join("")).toBe(raw);

      nextResponse = fakeGatewaySse([
        ...chunks.map((delta) => ({ type: "text-delta", id: "answer_1", delta })),
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);

      const tracePath = join(root.home, `fuzz-trace-${trial}.log`);
      const label = `seed=0x${seed.toString(16)} trial=${trial} mode=${mode} trace=${tracePath}`;
      const result = await runFx(["ask", mode, "--no-save", `Trial ${trial}.`], {
        cwd: root.workspace,
        env: {
          ...gatewayEnv(root.home, gateway),
          FX_HOME: fxHome,
          FX_SOUND: "0",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "cli_ask",
        },
        timeoutMs: TIMEOUT,
      });

      expect(result.code, `${label}\n${result.stderr}`).toBe(0);
      let finalOutput: string | undefined;
      if (mode === "--json") {
        finalOutput = (JSON.parse(result.stdout) as { final_output: string }).final_output;
      } else {
        const events = result.stdout
          .split("\n")
          .filter((line) => line.length > 0)
          .map((line) => JSON.parse(line) as { type: string; final_output?: string });
        const lastEvent = events[events.length - 1];
        expect(lastEvent?.type, label).toBe("result");
        finalOutput = lastEvent?.final_output;
      }
      expect(finalOutput, `${label}\nraw=${JSON.stringify(raw)}`).toBe(expected);

      const trace = readFileSync(tracePath, "utf8");
      const updatePattern = new RegExp(
        `\\[cli_ask\\] event=final_output_update\\b[^\\n]*outcome=completed reason=appended prev_bytes=0 segment_bytes=${expectedBytes} next_bytes=${expectedBytes}\\b`,
      );
      expect(trace, `${label}\nmissing final_output_update (${expectedBytes} bytes)`).toMatch(updatePattern);
    }
    expect(gateway.requests).toHaveLength(trials);
  }, TIMEOUT * 3);

  test("tool recovery keeps progress updates ordered before the final response", async () => {
    const root = createRoot();
    writeFileSync(join(root.workspace, "fallback.txt"), "fallback contents\n");
    const initial = "I will inspect the requested file first.";
    const recovery = "The requested file was missing, so I will inspect fallback.txt next.";
    const final = "The fallback inspection is complete.";
    const gateway = startFakeGateway([
      fakeGatewaySerializedToolCall(
        "read_missing_for_progress",
        "read_file",
        JSON.stringify({ path: "missing.txt" }),
        initial,
      ),
      fakeGatewaySerializedToolCall(
        "read_fallback_for_progress",
        "read_file",
        JSON.stringify({ path: "fallback.txt" }),
        recovery,
      ),
      fakeGatewayFinalText(final),
    ]);
    gateways.push(gateway);

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Inspect missing.txt and recover with fallback.txt."],
      {
        cwd: root.workspace,
        env: gatewayEnv(root.home, gateway),
        timeoutMs: TIMEOUT,
      },
    );

    expect(result.code).toBe(0);
    expect(gateway.requests).toHaveLength(3);
    const firstPrompt = (JSON.parse(gateway.requests[0]!.body) as GatewayRequestBody)
      .prompt
      .filter((message) => message.role === "system")
      .map((message) => typeof message.content === "string" ? message.content : "")
      .join("\n");
    expect(firstPrompt).toContain("verify its outcome before repeating it");
    expect(firstPrompt).toContain("Continue work that does not need a user decision");
    expect(firstPrompt).toContain("Before the first tool call, always send one short update");
    expect(firstPrompt).toContain("tell the user what changed and what comes next");
    expect(firstPrompt).not.toContain("Retry only with new evidence");
    expect(firstPrompt).not.toContain("Do not write there");
    expect(firstPrompt).not.toContain("Use named skills and clearly matching skills");
    expect(firstPrompt).not.toContain("never for the repository you are working in");

    const output = JSON.parse(result.stdout) as {
      output: string;
      final_output: string;
      tool_calls: Array<{ name: string; status: string }>;
    };
    expect(output.output).toContain(initial);
    expect(output.output).toContain(recovery);
    expect(output.output).toContain(final);
    expect(output.output.indexOf(initial)).toBeLessThan(
      output.output.indexOf(recovery),
    );
    expect(output.output.indexOf(recovery)).toBeLessThan(
      output.output.indexOf(final),
    );
    expect(output.final_output).toBe(final);
    expect(withoutCallDetails(output.tool_calls)).toEqual([
      { name: "read_file", status: "error" },
      { name: "read_file", status: "success" },
    ]);
    expect(gateway.requests[1]!.body).toContain("Path not found: missing.txt");
    expect(gateway.requests[2]!.body).toContain(recovery);
    expect(result.stderr).toContain("Reading missing.txt");
    expect(result.stderr).toContain("Reading fallback.txt");
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())(
    "fx ask in a terminal past the render cell cap says what fits, ends with 1, and sends no request",
    async () => {
      const root = createShortRoot();
      const gateway = startFakeGateway([fakeGatewayFinalText("This answer is never asked for.")]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      // 512 x 513 is 262,656 cells, past the 262,144 that fx's grids hold.
      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--no-save", "Say hi."]),
        cwd: root.workspace,
        env: gatewayEnv(root.home, gateway),
        stderrPath,
        width: 512,
        height: 513,
        remainOnExit: true,
      });
      sessions.push(session);
      await session.waitForText("__FX_EXIT_1__", TIMEOUT);
      expect(readFileSync(stderrPath, "utf8")).toBe(
        "fx needs a smaller terminal: at most 262144 cells, rows times columns, and at most 65534 rows or columns.\n",
      );
      expect(gateway.requests).toHaveLength(0);
    },
    TIMEOUT,
  );

  // `fx ask` has no footer and no row minimum, so at 1 or 2 rows it takes
  // no footer rows from `rows - 3` and asks with no integer overflow.
  for (const rows of [1, 2]) {
    test.skipIf(!tmuxAvailable())(
      `fx ask in a terminal of ${rows} ${rows === 1 ? "row" : "rows"} answers and ends with 0`,
      async () => {
        const root = createShortRoot();
        const gateway = startFakeGateway([fakeGatewayFinalText("SHORT_TERMINAL_REPLY")]);
        gateways.push(gateway);
        const stderrPath = join(root.root, "stderr.log");
        const session = await TmuxSession.create({
          isolated: true,
          cmd: terminalCommand(["ask", "--no-save", "Say hi."]),
          cwd: root.workspace,
          env: gatewayEnv(root.home, gateway),
          stderrPath,
          width: 80,
          height: rows,
          remainOnExit: true,
        });
        sessions.push(session);
        // A pane this short scrolls the exit line away, so its state says when fx ends.
        await session.waitForPane(() => session.paneStatus().dead, TIMEOUT);
        expect(session.paneStatus().status).toBe(0);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        expect(gateway.requests).toHaveLength(1);
        expect(await session.captureFullScrollback()).toContain("SHORT_TERMINAL_REPLY");
      },
      TIMEOUT,
    );
  }

  // A failed call's row says why only when the turn ended on it, as in the
  // TUI (RULES A1); `fx ask` marks its turn's end when it finishes.
  test.skipIf(!tmuxAvailable())(
    "a shell request that fails last in the turn says why on its row",
    async () => {
      const root = createRoot();
      // A run that sets both tty and a shell is refused before it runs.
      const gateway = startFakeGateway([
        fakeGatewayToolCall("refused_run", "shell", {
          command: "ls -l . 2>/dev/null && printf ok | head -1",
          profile: "clean",
          tty: true,
          shell: { kind: "executable", path: "/bin/sh", clean_start: true },
        }),
        fakeGatewayFinalText("I could not list the folder."),
      ]);
      gateways.push(gateway);
      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--auto", "--no-save", "List the folder."]),
        cwd: root.workspace,
        env: gatewayEnv(root.home, gateway),
        width: 120,
        height: 30,
        remainOnExit: true,
      });
      sessions.push(session);
      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const pane = await session.capturePane();
      // The missing action and the profile and shell conflict, each once.
      expect(pane).toMatch(/^● Couldn't run ls, printf · 2 invalid fields ✗$/m);
      expect(pane).toContain("I could not list the folder.");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "NO_COLOR fx ask on a TTY writes a reply taller than the screen once and exits 0",
    async () => {
      // A neutral frame shows fx's cells with no style, so the screen proof
      // compares the shadow with neutral rows too; a recovery then starts its
      // append on the screen even when every row is proven.
      const root = createRoot();
      const rows = (from: number, count: number) =>
        Array.from({ length: count }, (_, i) => `plain-row-${String(from + i).padStart(2, "0")}`).join("\n") + "\n";
      const gateway = startFakeGateway([
        fakeGatewaySse([
          { type: "text-delta", id: "answer_1", delta: rows(1, 25) },
          { type: "text-delta", id: "answer_1", delta: rows(26, 5) },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
        ]),
      ]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--no-save", "say 30 lines"]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: "1" },
        width: 64,
        height: 12,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);
      await session.waitForText("__FX_EXIT_", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("__FX_EXIT_0__");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      for (let row = 1; row <= 30; row += 1) {
        const name = `plain-row-${String(row).padStart(2, "0")}`;
        expect(scrollback.split(name).length - 1, name).toBe(1);
      }
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "NO_COLOR and TERM=dumb fx ask write a styled reply taller than the screen with no style or link",
    async () => {
      // The reply's first rows reach scrollback through the document append,
      // which writes the flow's raw bytes; a neutral frame writes them with
      // no SGR and no OSC 8, as it paints its own rows.
      for (const env of [{ NO_COLOR: "1" }, { NO_COLOR: undefined, TERM: "dumb" }]) {
        const root = createRoot();
        const rows = (from: number, count: number) =>
          Array.from({ length: count }, (_, i) => {
            const n = String(from + i).padStart(2, "0");
            return `**bold-row-${n}** some *em* and \`code\` text <https://example.com/row-${n}>`;
          }).join("\n") + "\n";
        const gateway = startFakeGateway([
          fakeGatewaySse([
            { type: "text-delta", id: "answer_1", delta: rows(1, 25) },
            { type: "text-delta", id: "answer_1", delta: rows(26, 5) },
            { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
          ]),
        ]);
        gateways.push(gateway);
        const stderrPath = join(root.root, "stderr.log");
        const session = await TmuxSession.create({
          isolated: true,
          cmd: terminalCommand(["ask", "--no-save", "say 30 styled lines"]),
          cwd: root.workspace,
          env: { ...gatewayEnv(root.home, gateway), ...env },
          width: 64,
          height: 12,
          remainOnExit: true,
          stderrPath,
        });
        sessions.push(session);
        await session.waitForText("__FX_EXIT_", TIMEOUT);
        const scrollback = await session.captureFullScrollback();
        const escaped = await session.captureFullScrollbackEscapes();
        expect(scrollback).toContain("__FX_EXIT_0__");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        for (let row = 1; row <= 30; row += 1) {
          const name = `bold-row-${String(row).padStart(2, "0")}`;
          expect(scrollback.split(name).length - 1, `${JSON.stringify(env)} ${name}`).toBe(1);
        }
        expect(escaped, JSON.stringify(env)).not.toMatch(/\x1b\[[0-9;:]*m/);
        expect(escaped, JSON.stringify(env)).not.toContain("\x1b]8;");
      }
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY stdout uses the Minimal transcript and compact tool group",
    async () => {
      const root = createRoot();
      writeFileSync(join(root.workspace, "fixture.txt"), "fixture contents\n");
      let releaseFinal: (() => void) | undefined;
      const finalReady = new Promise<void>((resolve) => {
        releaseFinal = resolve;
      });
      const gateway = startFakeGateway([
        fakeGatewayToolCall("read_fixture", "read_file", { path: "fixture.txt" }),
        fakeGatewaySerializedToolCall(
          "read_missing",
          "read_file",
          JSON.stringify({ path: "missing.txt" }),
          "Between groups.\n",
        ),
        async () => {
          await finalReady;
          return fakeGatewayFinalText(MARKDOWN);
        },
      ]);
      gateways.push(gateway);

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand([
          "ask",
          "--auto",
          "--no-save",
          "Inspect fixture.txt and render the response.",
        ]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);

      await session.waitForText("Between groups.", TIMEOUT);
      await session.resizeWindow(104, 36);
      releaseFinal!();
      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const pane = await session.capturePane();
      const scrollback = await session.captureFullScrollback();
      const escaped = await session.captureFullScrollbackEscapes();
      expect(scrollback).toContain("𝒇x v");
      expect(scrollback).toContain(FAKE_GATEWAY_MODEL);
      expect(scrollback).not.toContain("Run /help for commands");
      expect(scrollback).not.toContain("Inspect fixture.txt and render the response.");
      // Each group's only call is its header, and the failed read is marked.
      // These rows came before the resize, and the reply after it starts on
      // the window's bottom row, so they can be above the screen now: each
      // shows once in the scrollback.
      const once = (text: string) => scrollback.split(text).length - 1;
      expect(once("● Reading fixture.txt")).toBe(1);
      expect(once("Between groups.")).toBe(1);
      expect(once("● Failed: Reading missing.txt: Path not found: missing.txt")).toBe(1);
      expect(pane).toContain("Ask presentation");
      expect(pane).toContain("bold and docs");
      expect(pane).toContain("first item");
      expect(pane).toContain("const answer: u8 = 42;");
      expect(pane).toContain("─ zig ─");
      expect(pane).not.toContain("│ const answer: u8 = 42;");
      expect(pane).not.toContain("# Ask presentation");
      expect(pane).not.toContain("**bold**");
      expect(escaped).toContain("\x1b[");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY stdout names each command by its program, also when the secret mask changes its arguments",
    async () => {
      // A message with escaped quotes after a key name the secret mask reads,
      // and a command with a secret before it: their rows read as the TUI's
      // and a resumed session's do, not as core's raw status line.
      const message =
        "Reviewer: fix the trace mask now. A double-quoted value (for example API_KEY=\\\"...\\\") stays in plain text.";
      for (const width of [60, 120]) {
        const root = createRoot();
        mkdirSync(join(root.workspace, "rexboard"));
        writeFileSync(join(root.workspace, "rexboard", "send.sh"), 'echo "sent to $1"\n');
        const gateway = startFakeGateway([
          fakeGatewayToolCall("send_message", "shell", {
            action: "run",
            command: `sh ./rexboard/send.sh 925 "${message}" | tail -1;`,
          }),
          fakeGatewayToolCall("send_secret", "shell", {
            action: "run",
            command: 'API_KEY=FAKEVALUE1234567890abc sh ./rexboard/send.sh 926 "hi there"',
          }),
          fakeGatewayFinalText("Both messages are sent."),
        ]);
        gateways.push(gateway);
        const session = await TmuxSession.create({
          isolated: true,
          cmd: terminalCommand(["ask", "--yolo", "--no-save", "Send both messages."]),
          cwd: root.workspace,
          env: gatewayEnv(root.home, gateway),
          width,
          height: 40,
          remainOnExit: true,
        });
        sessions.push(session);
        await session.waitForText("__FX_EXIT_0__", TIMEOUT);
        const rows = (await session.capturePane())
          .split("\n")
          .map((line) => line.trimEnd())
          .filter((line) => /^[●├└] /.test(line));
        // Distinct commands keep one row per call in call order (UI-4.2, UI-4.7).
        expect({ width, rows }).toEqual({
          width,
          rows: ["● Ran commands ✓", "├ Running sh send.sh", "└ Running sh send.sh"],
        });
      }
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY stdout names a session's interact and stop by the program the session runs, not its secret",
    async () => {
      // A background command with a secret before it, longer than a row, then
      // an interact and a stop on its session: their status lines name the
      // session's launch command, and the rows name its program, as the TUI's
      // do.
      const secret = "FAKEVALUE" + "1234567890".repeat(5);
      const root = createRoot();
      const gateway = startFakeGateway([
        fakeGatewayToolCall("start_sleep", "shell", { action: "run", command: `API_KEY=${secret} sleep 60`, yield_time_ms: 0 }),
        fakeGatewayToolCall("check_sleep", "shell", { action: "interact", session_id: "shell-1", yield_time_ms: 200 }),
        fakeGatewayToolCall("stop_sleep", "shell", { action: "stop", session_id: "shell-1" }),
        fakeGatewayFinalText("The sleep is stopped."),
      ]);
      gateways.push(gateway);
      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--yolo", "--no-save", "Start a sleep, then stop it."]),
        cwd: root.workspace,
        env: gatewayEnv(root.home, gateway),
        width: 100,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);
      await session.waitForText("__FX_EXIT_0__", TIMEOUT * 2);
      const scrollback = await session.captureFullScrollback();
      const rows = scrollback
        .split("\n")
        .map((line) => line.trimEnd())
        .filter((line) => /^[●├└] /.test(line));
      // The interact and the stop act on one session, so one row counts them.
      expect(rows).toEqual(["● Ran a command ✓", "├ Still running: Running sleep", "└ Stopping sleep · 2 calls"]);
      expect(scrollback).not.toContain("FAKEVALUE");
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY stdout names a session's interact and stop by the session's program also when they send a null or empty command",
    async () => {
      // Strict-schema models send null, "" or "null" for the fields an action
      // does not use, and the shell tool drops them before it runs, so these
      // calls act on the session as the ones above do.
      const secret = "FAKEVALUE" + "1234567890".repeat(5);
      const root = createRoot();
      const gateway = startFakeGateway([
        fakeGatewayToolCall("start_sleep", "shell", { action: "run", command: `API_KEY=${secret} sleep 120`, yield_time_ms: 0 }),
        fakeGatewayToolCall("check_null", "shell", { action: "interact", session_id: "shell-1", command: null, yield_time_ms: 200 }),
        fakeGatewayToolCall("check_empty", "shell", { action: "interact", session_id: "shell-1", command: "", yield_time_ms: 200 }),
        fakeGatewayToolCall("stop_text_null", "shell", { action: "stop", session_id: "shell-1", command: "null" }),
        fakeGatewayFinalText("The sleep is stopped."),
      ]);
      gateways.push(gateway);
      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--yolo", "--no-save", "Start a sleep, then stop it."]),
        cwd: root.workspace,
        env: gatewayEnv(root.home, gateway),
        width: 40,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);
      await session.waitForText("__FX_EXIT_0__", TIMEOUT * 3);
      const scrollback = await session.captureFullScrollback();
      const rows = scrollback
        .split("\n")
        .map((line) => line.trimEnd())
        .filter((line) => /^[●├└] /.test(line));
      expect(rows).toEqual(["● Ran a command ✓", "├ Still running: Running sleep", "└ Stopping sleep · 3 calls"]);
      expect(scrollback).not.toContain("FAKEVALUE");
    },
    TIMEOUT * 3,
  );

  test.skipIf(!tmuxAvailable())(
    "ask in a terminal stream error after a partial line keeps the committed text once",
    async () => {
      const root = createRoot();
      const finalText = "A complete replacement response.";
      const gateway = startFakeGateway([
        fakeGatewaySse([
          { type: "text-delta", id: "answer_1", delta: "Streaming **bold" },
          { type: "finish", finishReason: { unified: "error", raw: "provider_error" } },
        ]),
        fakeGatewayFinalText(finalText),
      ]);
      gateways.push(gateway);
      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--auto", "--no-save", "Fail mid line."]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);
      await session.waitForText(finalText, TIMEOUT);
      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const scrollback = await session.captureFullScrollback();

      expect(scrollback.split(finalText).length - 1).toBe(1);
      expect(scrollback.split("Streaming **bold").length - 1).toBe(1);
      expect(scrollback).not.toContain("Streaming bold");
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "ask in a terminal Ctrl+C on a partial line commits the held text once and leaves no tail",
    async () => {
      const root = createRoot();
      const held = heldFakeGatewayFinalText();
      const gateway = startFakeGateway([() => held.response]);
      gateways.push(gateway);
      // The terminal's own `^C` echo lands at the cursor, in a cell fx thinks
      // is blank, and stays there. This test is about fx's rows, so
      // the terminal does not echo the key.
      const fx = [FX_BIN, "ask", "--auto", "--no-save", "Cancel mid line."].map(shellQuote).join(" ");
      const session = await TmuxSession.create({
        isolated: true,
        cmd: `/bin/sh -c ${shellQuote(`stty -echoctl; exec ${fx}`)}`,
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);
      held.send("Streaming **bold");
      // The open bold run waits for its close, so only the word before it shows.
      await session.waitForText("Streaming", TIMEOUT);
      await session.sendKeys("C-c");
      await session.waitForText("Streaming **bold", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      held.dispose();

      expect(scrollback.split("Streaming **bold").length - 1).toBe(1);
      expect(scrollback).not.toContain("Streaming bold");
    },
    TIMEOUT * 2,
  );

  // tmux's "Pane is dead" row is not fx's output. tmux draws it only once
  // it has the command's exit status, which can come after it marks the
  // pane dead, and on CI it can still be missing when the capture runs.
  // So the rows leave it out, with the blank rows after fx's output. Only
  // the exact row goes, so another row that starts with the same words stays.
  const tmuxDeadPaneRow = /^Pane is dead \(status \d+, [^)]*\)$/;
  // tmux's default `remain-on-exit-format`, the same in tmux 3.4, 3.6 and
  // 3.6a. It draws the rows that `tmuxDeadPaneRow` matches.
  const tmuxDeadPaneFormat =
    "Pane is dead (#{?#{!=:#{pane_dead_status},},status #{pane_dead_status},}" +
    "#{?#{!=:#{pane_dead_signal},},signal #{pane_dead_signal},}, #{t:pane_dead_time})";
  const rowsOf = (text: string) => {
    const rows = text
      .replace(/\b\d+(?:h\d+m\d+s|m\d+s|s)\b/g, "Ns")
      .replace(/↑\d+(?:\.\d+)?k? ↓\d+(?:\.\d+)?k?/g, "↑N ↓N")
      .split("\n")
      .map((row) => row.trimEnd())
      .filter((row) => !tmuxDeadPaneRow.test(row));
    while (rows.length > 0 && rows[rows.length - 1] === "") rows.pop();
    return rows;
  };
  // A run is over once the shell prints its exit marker and tmux marks
  // the pane dead, which it does after it reads the last output. A
  // session that is gone can show no marker, so the wait fails at once
  // then, and it gives up well before the test's own timeout, so a
  // failure shows the pane.
  const waitForExit = async (target: TmuxSession) => {
    await target.waitForPane((pane) => {
      if (pane.includes("__FX_EXIT_0__")) return true;
      if (!target.isAlive()) throw new Error(`${target.name} ended before it showed its exit marker`);
      return false;
    }, 10_000);
    await target.waitForPane(() => target.paneStatus().dead, 10_000);
  };

  test("screen rows leave out only tmux's own Pane is dead row", () => {
    const ownRow = "Pane is dead is a row at column 0 that tmux did not draw.";
    // The rows tmux 3.4 and 3.6a draw when the pane's command exits.
    expect(rowsOf(`${ownRow}\n__FX_EXIT_0__\n\nPane is dead (status 0, Wed Nov 25 21:27:52 2026)\n\n`))
      .toEqual([ownRow, "__FX_EXIT_0__"]);
    expect(rowsOf(`${ownRow}\n__FX_EXIT_3__\n\nPane is dead (status 3, Thu Nov  5 09:07:02 2026)\n`))
      .toEqual([ownRow, "__FX_EXIT_3__"]);
    expect(rowsOf("")).toEqual([]);
    // A row for a pane that a signal ended stays. Each run in these tests
    // exits with status 0 after its exit marker, so a signal row means the run
    // did not end cleanly, and the comparison shows it instead of hiding it.
    const signalRow = "Pane is dead (signal 15, Wed Nov 25 21:27:52 2026)";
    expect(rowsOf(`${ownRow}\n\n${signalRow}\n`)).toEqual([ownRow, "", signalRow]);
  });

  test.skipIf(!tmuxAvailable())(
    "ask in a terminal keeps its own Pane is dead row and drops tmux's in the screen rows",
    async () => {
      const root = createRoot();
      const reply = "Pane is dead is a row fx wrote.";
      const gateway = startFakeGateway([fakeGatewayFinalText(`First row.\n\n${reply}\n`)]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--auto", "--no-save", "Write the row."]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 120,
        height: 40,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);
      await waitForExit(session);
      const rows = rowsOf(await session.captureFullScrollback());

      // fx indents its reply rows by two columns.
      expect(rows).toContain(`  ${reply}`);
      // tmux may not have drawn its row yet, so the format is checked as text.
      // Its expansion would not help: tmux fills in the status and time at the
      // same moment it draws the row.
      expect(session.remainOnExitFormat()).toBe(tmuxDeadPaneFormat);
      // A row tmux did draw matches the pattern, so it is not left.
      expect(rows.filter((row) => row.startsWith("Pane is dead ("))).toEqual([]);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "ask in a terminal shows streamed words formatted before their line ends",
    async () => {
      const root = createRoot();
      const prompt = "Stream the formatted reply.";
      const calibration = "Calibration **bold** line.\n\n";
      const openRun = "Streaming **bold";
      // The last two words wait: a later word could still move them to another row.
      const closedRun = " words** and then more";
      const streamedRest = " `code` here.\n\n| a | b |";
      const ending = "\n|---|---|\n| 1 | 2 |\n\nDone.\n";
      const fullReply = `${calibration}${openRun}${closedRun}${streamedRest}${ending}`;
      const boldSgr = /\x1b\[(?:[0-9;]*;)?1(?:;[0-9;]*)?m/;
      const sgrBeforeBold = (row: string) =>
        row.slice(0, row.indexOf("bold")).match(/(?:\x1b\[[0-9;]*m)+$/)?.[0] ?? "";
      const startAsk = async (
        gateway: ReturnType<typeof startFakeGateway>,
        label: string,
      ) => {
        const stderrPath = join(root.root, `${label}-stderr.log`);
        writeFileSync(stderrPath, "");
        const session = await TmuxSession.create({
          isolated: true,
          cmd: terminalCommand(["ask", "--auto", "--no-save", prompt]),
          cwd: root.workspace,
          env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
          width: 120,
          height: 40,
          remainOnExit: true,
          stderrPath,
        });
        sessions.push(session);
        return { session, stderrPath };
      };

      const held = heldFakeGatewayFinalText();
      const heldGateway = startFakeGateway([() => held.response]);
      gateways.push(heldGateway);
      const { session, stderrPath } = await startAsk(heldGateway, "streamed");
      held.send(calibration);
      await session.waitForText("Calibration bold line.", TIMEOUT);
      held.send(openRun);
      // An open bold run waits for its close, so no raw marker or unstyled word shows.
      // The screen settles once fx has shown all it will of the open run.
      const plainOpen = await session.waitForStableScrollback((value) => value.includes("Streaming"), 5_000, 300);
      expect(plainOpen).not.toContain("**");
      expect(plainOpen.split("\n").some((row) => row.includes("Streaming bold"))).toBe(false);

      held.send(closedRun);
      await session.waitForText("Streaming bold words", 5_000);

      const escapedMid = await session.captureFullScrollbackEscapes();
      const plainMid = await session.captureFullScrollback();
      expect(plainMid).not.toContain("**");
      const calibrationRow =
        escapedMid.split("\n").find((row) => row.includes("Calibration")) ?? "";
      const streamedRow =
        escapedMid.split("\n").find((row) => row.includes("Streaming")) ?? "";
      expect(sgrBeforeBold(calibrationRow)).toMatch(boldSgr);
      expect(sgrBeforeBold(streamedRow)).toBe(sgrBeforeBold(calibrationRow));

      held.send(streamedRest);
      await session.waitForText("words", TIMEOUT);
      await session.waitForText("code", TIMEOUT);
      const plainPartial = await session.captureFullScrollback();
      expect(plainPartial).not.toContain("**");
      expect(plainPartial).not.toContain("`");
      expect(
        plainPartial.split("\n").some((row) => row.trimStart().startsWith("| a")),
      ).toBe(false);

      held.send(ending);
      held.release("");
      await waitForExit(session);
      const streamed = await session.captureFullScrollback();
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      const onePieceGateway = startFakeGateway([fakeGatewayFinalText(fullReply)]);
      gateways.push(onePieceGateway);
      const onePiece = await startAsk(onePieceGateway, "one-piece");
      await waitForExit(onePiece.session);
      expect(rowsOf(streamed)).toEqual(
        rowsOf(await onePiece.session.captureFullScrollback()),
      );
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "inline code URL keeps its full target across wrapped transcript rows",
    async () => {
      const root = createRoot();
      const url = "http://localhost:3210/bench?run=https://github.com/vercel/e/actions/runs/36247033515";
      const gateway = startFakeGateway([fakeGatewayFinalText(`Open \`${url}.\`\n`)]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      const session = await TmuxSession.create({
        isolated: true,
        cmd: shellQuote(FX_BIN),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 82,
        height: 24,
        stderrPath,
      });
      sessions.push(session);

      await session.sendText("Show the URL.");
      await session.waitForText("3515.", TIMEOUT);
      const pane = await session.captureFullScrollback();
      const rows = pane.split("\n").filter((row) => row.includes("localhost:") || row.includes("3515."));
      expect(rows).toHaveLength(2);
      const escaped = await session.captureFullScrollbackEscapes();
      const target = `\x1b]8;id=fx-1;${url}\x1b\\`;
      const linkedRows = escaped.split("\n").filter((row) => row.includes(target));
      expect(linkedRows).toHaveLength(2);
      expect(linkedRows[0]).toContain("localhost:");
      expect(linkedRows[1]).toContain("3515\x1b]8;;\x1b\\.");
      expect(escaped).not.toContain(`\x1b]8;;${url}.\x1b\\`);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(gateway.requestCount()).toBe(1);
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "--no-color keeps the TTY layout without fx styles or hyperlinks",
    async () => {
      const root = createRoot();
      const gateway = startFakeGateway([fakeGatewayFinalText(MARKDOWN)]);
      gateways.push(gateway);

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand([
          "ask",
          "--no-color",
          "--no-save",
          "Render the no-color fixture.",
        ]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);

      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const pane = await session.captureFullScrollback();
      const escaped = await session.captureFullScrollbackEscapes();
      expect(pane).toContain("𝒇x v");
      expect(pane).toContain(FAKE_GATEWAY_MODEL);
      expect(pane).not.toContain("Run /help for commands");
      expect(pane).not.toContain("Render the no-color fixture.");
      expect(pane).toContain("Ask presentation");
      expect(pane).toContain("bold and docs");
      expect(pane).toContain("const answer: u8 = 42;");
      expect(escaped).not.toMatch(/\x1b\[[0-9;]*m/);
      expect(escaped).not.toContain("\x1b]8;");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "NO_COLOR and TERM=dumb render like --no-color",
    async () => {
      // Both standard variables turn fx ask's color off.
      for (const env of [{ NO_COLOR: "1" }, { NO_COLOR: undefined, TERM: "dumb" }]) {
        const root = createRoot();
        const gateway = startFakeGateway([fakeGatewayFinalText(MARKDOWN)]);
        gateways.push(gateway);

        const session = await TmuxSession.create({
          isolated: true,
          cmd: terminalCommand(["ask", "--no-save", "Render the standard no-color fixture."]),
          cwd: root.workspace,
          env: { ...gatewayEnv(root.home, gateway), ...env },
          width: 120,
          height: 40,
          remainOnExit: true,
        });
        sessions.push(session);

        await session.waitForText("__FX_EXIT_0__", TIMEOUT);
        const pane = await session.captureFullScrollback();
        const escaped = await session.captureFullScrollbackEscapes();
        expect(pane).toContain("Ask presentation");
        expect(pane).toContain("const answer: u8 = 42;");
        expect(escaped).not.toMatch(/\x1b\[[0-9;]*m/);
      }
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "light theme uses readable syntax colors in TTY code blocks with redirected stdin",
    async () => {
      const root = createRoot();
      const gateway = startFakeGateway([fakeGatewayFinalText(MARKDOWN)]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      const session = await TmuxSession.create({
        isolated: true,
        cmd: `${terminalCommand([
          "ask",
          "--no-save",
          "Render the light-theme fixture.",
        ])} </dev/null`,
        cwd: root.workspace,
        env: {
          ...gatewayEnv(root.home, gateway),
          FX_THEME: "light",
          NO_COLOR: undefined,
        },
        width: 120,
        height: 40,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);

      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const escaped = await session.captureFullScrollbackEscapes();
      expect(escaped).toContain("\x1b[38;5;238mconst\x1b[39m");
      expect(escaped).not.toContain("\x1b[38;5;252mconst\x1b[39m");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  for (const scenario of [
    {
      name: "a theme fx ask cannot load is named in a notice, and the reply shows in fx's own colors",
      theme: "nope",
      notice: "theme: FX_THEME names nope, which this fx doesn't have, so fx uses its own colors · unset FX_THEME, or set it to a theme /theme lists",
    },
    { name: "theme off draws fx ask in the terminal's own colors", theme: "off", notice: "" },
  ]) {
    test.skipIf(!tmuxAvailable())(
      scenario.name,
      async () => {
        const root = createRoot();
        const gateway = startFakeGateway([fakeGatewayFinalText(MARKDOWN)]);
        gateways.push(gateway);
        const stderrPath = join(root.root, "stderr.log");
        writeFileSync(stderrPath, "");

        const session = await TmuxSession.create({
          isolated: true,
          cmd: terminalCommand(["ask", "--no-save", "Render the theme fixture."]),
          cwd: root.workspace,
          env: { ...gatewayEnv(root.home, gateway), FX_THEME: scenario.theme, NO_COLOR: undefined },
          width: 120,
          height: 40,
          remainOnExit: true,
          stderrPath,
        });
        sessions.push(session);

        await session.waitForText("__FX_EXIT_0__", TIMEOUT);
        const escaped = await session.captureFullScrollbackEscapes();
        expect(escaped).toContain("answer");
        // Wrapping can break a line with no space to keep.
        const flat = escaped.replace(/\x1b\[[0-9;]*m/g, "").replace(/\s+/g, "");
        if (scenario.theme === "off") {
          expect(escaped).not.toMatch(/\x1b\[[0-9;]*[34]8;[25];/);
          expect(flat).not.toContain("theme:");
        } else {
          // fx's own keyword color, dark or light by the terminal.
          expect(escaped).toMatch(/\x1b\[38;5;(252|238)mconst\x1b\[39m/);
          expect(flat.split(scenario.notice.replace(/\s+/g, "")).length - 1).toBe(1);
        }
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      },
      TIMEOUT,
    );
  }

  test.skipIf(!tmuxAvailable())(
    "TTY tables wider than the pane wrap cells inside the grid",
    async () => {
      const root = createRoot();
      const gateway = startFakeGateway([fakeGatewayFinalText(WIDE_TABLE)]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--no-save", "Render the wide table fixture."]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 72,
        height: 40,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);

      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      const grid = scrollback
        .split("\n")
        .map((line) => line.trimEnd())
        .filter((line) => /^\s*[┌│├└]/.test(line));
      expect(grid[0]).toMatch(/^\s*┌───┬─+┬─+┐$/);
      expect(grid.at(-1)).toMatch(/^\s*└───┴─+┴─+┘$/);
      expect(new Set(grid.map((line) => line.length)).size).toBe(1);
      expect(grid.some((line) => /^\s*│ 1 │ Change:/.test(line))).toBe(true);
      expect(grid.some((line) => /^\s*│   │ \S/.test(line))).toBe(true);
      expect(scrollback).not.toContain("Choice: ");
      expect(scrollback).not.toContain("Direct consequences: ");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY tables break a long token instead of widening its column",
    async () => {
      const root = createRoot();
      const gateway = startFakeGateway([fakeGatewayFinalText(TOKEN_BREAKS_TABLE)]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--no-save", "Render the check table fixture."]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 100,
        height: 40,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);

      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      const lines = scrollback.split("\n").map((line) => line.trimEnd());
      const grid = lines.filter((line) => /^\s*[┌│├└]/.test(line));
      const top = lines.find((line) => line.includes("┌")) ?? "";
      const segments = top.trim().replace(/^┌/, "").replace(/┐$/, "").split("┬").map((segment) => segment.length);
      expect(segments).toEqual([42, 15, 37]);
      expect(new Set(grid.map((line) => line.length)).size).toBe(1);
      expect(Math.max(...grid.map((line) => line.length))).toBeLessThanOrEqual(100);
      expect(scrollback.split("Pass (exit 0)").length - 1).toBe(4);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY tables keep a path column's longest path whole beside wrapping prose",
    async () => {
      const root = createRoot();
      const gateway = startFakeGateway([fakeGatewayFinalText(PATH_COLUMN_TABLE)]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--no-save", "Render the path table fixture."]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 241,
        height: 40,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);

      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      const lines = scrollback.split("\n").map((line) => line.trimEnd());
      const grid = lines.filter((line) => /^\s*[┌│├└]/.test(line));
      const top = lines.find((line) => line.includes("┌")) ?? "";
      const segments = top.trim().replace(/^┌/, "").replace(/┐$/, "").split("┬").map((segment) => segment.length);
      expect(segments).toEqual([41, 145, 49]);
      const pathCells = grid.map((line) => line.split("│").at(-2)?.trim() ?? "");
      expect(pathCells.filter((cell) => cell.includes("github-writes.ts"))).toEqual([
        "src/board-agent/github-writes.ts,",
        "src/board-agent/app/agent/lib/github-writes.ts",
        "src/board-agent/app/agent/lib/github-writes.ts,",
      ]);
      expect(pathCells.filter((cell) => /^[,.;:)]+$/.test(cell))).toEqual([]);
      expect(new Set(grid.map((line) => line.length)).size).toBe(1);
      expect(Math.max(...grid.map((line) => line.length))).toBeLessThanOrEqual(241);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY tables on a phone-width pane show each row as fields with whole words",
    async () => {
      const root = createRoot();
      const gateway = startFakeGateway([fakeGatewayFinalText(RISK_TABLE)]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--no-save", "Render the risk table fixture."]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 44,
        height: 40,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);

      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      const lines = scrollback.split("\n").map((line) => line.trim());
      expect(scrollback).not.toMatch(/[┌┬│┼└]/);
      expect(lines).toContain("Rank: 1");
      expect(lines).toContain("Sev: P0");
      expect(lines).toContain("Failure Mode (Sample-Reviewed on 1a2b3c4)");
      expect(lines).toContain("GET /v1/kv Prefetch can trigger");
      expect(lines).toContain("crates/kv-replica/src/http/kv.rs:142");
      expect(lines.filter((line) => /^─{20,}$/.test(line))).toHaveLength(1);
      expect(Math.max(...scrollback.split("\n").map((line) => Bun.stringWidth(line.trimEnd())))).toBeLessThanOrEqual(44);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY tables on a four-column pane keep their styles and links out of the text after them",
    async () => {
      const root = createRoot();
      // At four columns a table gets two cells, so each field is cut to fit.
      // A cut that drops a close would carry the bold or the link into the
      // paragraph after the table.
      const answer = [
        "| **Alpha** | PlainCol |",
        "|---|---|",
        "",
        "After1",
        "",
        "| [Alpha](https://example.com) | PlainCol |",
        "|---|---|",
        "",
        "After2",
        "",
        "| **Gamma** | x |",
        "|---|---|",
        "| [Delta](https://example.com/d) | y |",
        "",
        "After3",
      ].join("\n");
      const gateway = startFakeGateway([fakeGatewayFinalText(answer)]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--no-save", "Render the narrow styled tables."]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 4,
        height: 8,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);

      // The exit marker wraps across rows on a four-column pane.
      await session.waitForPane((pane) => pane.replace(/\n/g, "").includes("__FX_EXIT_0__"), TIMEOUT);
      const lines = (await session.captureFullScrollbackEscapes()).split("\n");
      const visible = (line: string) =>
        line.replace(/\x1b\[[0-9;]*m|\x1b\]8;[^\x1b\x07]*(?:\x1b\\|\x07)/g, "").trim();
      // The paragraphs wrap two cells a row ("Af", "te", "r1"), and the plain
      // fields are cut to "Pl" and "x:". tmux may start a row with a reset;
      // any other escape on these rows is a style or link carried over.
      const plain = lines.filter((line) => ["Af", "te", "r1", "r2", "r3", "Pl", "x:"].includes(visible(line)));
      expect(plain).toHaveLength(12);
      expect(plain.filter((line) => line.replace(/\x1b\[0?m/g, "").includes("\x1b"))).toEqual([]);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY tables drop the frame when only the frame keeps many short columns from fitting",
    async () => {
      const root = createRoot();
      const gateway = startFakeGateway([fakeGatewayFinalText(SHORT_COLUMNS_TABLE)]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--no-save", "Render the short columns fixture."]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 72,
        height: 40,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);

      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      const lines = scrollback.split("\n").map((line) => line.trim());
      expect(scrollback).not.toMatch(/[┌┬│┼└]/);
      expect(lines).toContain("Model     In     Out   p50   p95   Err   Cost   Cache  Tools");
      expect(lines).toContain("deep-5.5  12.1k  2.3k  1.8s  4.2s  0.1%  $0.41    62%  yes");
      expect(lines).toContain("quick-5   11.9k  1.7k  0.4s  1.1s  0.9%  $0.02    40%  partial");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY output taller than the pane survives in native scrollback",
    async () => {
      const root = createRoot();
      const answerLines = Array.from(
        { length: 60 },
        (_, index) => `ANSWER_LINE_${String(index + 1).padStart(2, "0")}`,
      );
      const gateway = startFakeGateway([
        fakeGatewaySse([
          ...answerLines.map((line) => ({
            type: "text-delta",
            id: "answer_1",
            delta: `${line}\n`,
          })),
          {
            type: "finish",
            finishReason: { unified: "stop", raw: "stop" },
            usage: {
              inputTokens: { total: 3 },
              outputTokens: { total: 60 },
            },
          },
        ]),
      ]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand([
          "ask",
          "--no-save",
          "Render every answer line.",
        ]),
        cwd: root.workspace,
        env: gatewayEnv(root.home, gateway),
        width: 80,
        height: 12,
        minimumHistoryLines: 200,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);

      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      let previousIndex = -1;
      for (const line of answerLines) {
        const index = scrollback.indexOf(line);
        expect(index, line).toBeGreaterThan(previousIndex);
        previousIndex = index;
      }
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY says Working until the provider starts to reason, then Thinking, and clears the row for the answer",
    async () => {
      const root = createRoot();
      let sendReasoningStart = () => {};
      const reasoningGate = new Promise<void>((resolve) => {
        sendReasoningStart = resolve;
      });
      let sendAnswer = () => {};
      const answerGate = new Promise<void>((resolve) => {
        sendAnswer = resolve;
      });
      const gateway = startDynamicFakeGateway(() => {
        const encoder = new TextEncoder();
        const send = (controller: ReadableStreamDefaultController<Uint8Array>, event: object) =>
          controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
        return new Response(
          new ReadableStream<Uint8Array>({
            async start(controller) {
              await reasoningGate;
              // Encrypted reasoning: a start with no text.
              send(controller, {
                type: "reasoning-start",
                id: "reasoning_1",
                providerMetadata: { openai: { itemId: "rs_1", reasoningEncryptedContent: "opaque" } },
              });
              await answerGate;
              send(controller, { type: "reasoning-end", id: "reasoning_1" });
              send(controller, { type: "text-delta", id: "answer_1", delta: "ASK_REASONED_ANSWER\n" });
              send(controller, {
                type: "finish",
                finishReason: { unified: "stop", raw: "stop" },
                usage: { inputTokens: { total: 3 }, outputTokens: { total: 2 } },
              });
              controller.enqueue(encoder.encode("data: [DONE]\n\n"));
              controller.close();
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        );
      });
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--no-save", "Think it through."]),
        cwd: root.workspace,
        env: gatewayEnv(root.home, gateway),
        width: 80,
        height: 12,
        minimumHistoryLines: 200,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);

      try {
        await waitForCondition(() => gateway.requestCount() === 1, "the ask request");
        const working = await session.waitForText("• Working", TIMEOUT);
        expect(working).not.toContain("Thinking");
        sendReasoningStart();
        const thinking = await session.waitForText("• Thinking", TIMEOUT);
        expect(thinking).not.toContain("• Working");
        sendAnswer();
        await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      } finally {
        sendReasoningStart();
        sendAnswer();
      }

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("ASK_REASONED_ANSWER");
      expect(scrollback).not.toContain("• Working");
      expect(scrollback).not.toContain("• Thinking");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY prints the header before output and releases while the response is open",
    async () => {
      const root = createRoot();
      const answerLines = Array.from(
        { length: 40 },
        (_, index) => `OPEN_STREAM_LINE_${String(index + 1).padStart(2, "0")}`,
      );
      let releaseOutput = () => {};
      const outputGate = new Promise<void>((resolve) => {
        releaseOutput = resolve;
      });
      let releaseResponse = () => {};
      const responseGate = new Promise<void>((resolve) => {
        releaseResponse = resolve;
      });
      const gateway = startDynamicFakeGateway(() => {
        const encoder = new TextEncoder();
        return new Response(
          new ReadableStream<Uint8Array>({
            async start(controller) {
              await outputGate;
              for (const line of answerLines) {
                controller.enqueue(encoder.encode(
                  `data: ${JSON.stringify({
                    type: "text-delta",
                    id: "answer_1",
                    delta: `${line}\n`,
                  })}\n\n`,
                ));
              }
              await responseGate;
              controller.enqueue(encoder.encode(
                `data: ${JSON.stringify({
                  type: "finish",
                  finishReason: { unified: "stop", raw: "stop" },
                  usage: {
                    inputTokens: { total: 3 },
                    outputTokens: { total: answerLines.length },
                  },
                })}\n\ndata: [DONE]\n\n`,
              ));
              controller.close();
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        );
      });
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand([
          "ask",
          "--no-save",
          "Stream every answer line.",
        ]),
        cwd: root.workspace,
        env: gatewayEnv(root.home, gateway),
        width: 80,
        height: 12,
        minimumHistoryLines: 200,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);

      try {
        const requestDeadline = Date.now() + 5_000;
        while (gateway.requestCount() === 0 && Date.now() < requestDeadline) {
          await Bun.sleep(25);
        }
        expect(gateway.requestCount()).toBe(1);

        const headerDeadline = Date.now() + 5_000;
        let initialScrollback = "";
        while (Date.now() < headerDeadline) {
          initialScrollback = await session.captureFullScrollback();
          if (
            initialScrollback.includes("𝒇x v") &&
            initialScrollback.includes(`${FAKE_GATEWAY_MODEL} · fx ask --help`) &&
            initialScrollback.includes("• Working")
          ) break;
          await Bun.sleep(25);
        }
        expect(initialScrollback).toContain("𝒇x v");
        expect(initialScrollback).toContain(`${FAKE_GATEWAY_MODEL} · fx ask --help`);
        expect(initialScrollback).toContain("• Working");
        expect(initialScrollback).not.toContain("• Thinking");
        expect(initialScrollback).not.toContain("Run /help for commands");
        expect(initialScrollback).not.toContain("Stream every answer line.");
        expect(initialScrollback).not.toContain(answerLines[0]!);

        releaseOutput();
        const releaseDeadline = Date.now() + 5_000;
        let openScrollback = "";
        while (Date.now() < releaseDeadline) {
          openScrollback = await session.captureFullScrollback();
          if (openScrollback.includes(answerLines[0]!)) break;
          await Bun.sleep(25);
        }
        expect(openScrollback).toContain(answerLines[0]!);
      } finally {
        releaseOutput();
        releaseResponse();
      }

      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const finalScrollback = await session.captureFullScrollback();
      expect(finalScrollback.split(FAKE_GATEWAY_MODEL)).toHaveLength(2);
      expect(finalScrollback).not.toContain("• Working");
      expect(finalScrollback).not.toContain("• Thinking");
      expect(finalScrollback).not.toContain("Run /help for commands");
      expect(finalScrollback).not.toContain("Stream every answer line.");
      for (const line of answerLines) {
        expect(finalScrollback.split(line)).toHaveLength(2);
      }
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY wrapped output stays ordered and appears exactly once",
    async () => {
      const root = createRoot();
      const answerLines = Array.from(
        { length: 7 },
        (_, index) =>
          `WRAPPED_LINE_${String(index + 1).padStart(2, "0")} ${"x".repeat(190)}`,
      );
      const gateway = startFakeGateway([
        () => fakeGatewayStreamingText(answerLines, 3),
      ]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand([
          "ask",
          "--no-save",
          "Render every wrapped answer line.",
        ]),
        cwd: root.workspace,
        env: gatewayEnv(root.home, gateway),
        width: 100,
        height: 20,
        minimumHistoryLines: 100,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);

      await session.waitForText(/__FX_EXIT_[0-9]+__/, TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("__FX_EXIT_0__");
      let previousIndex = -1;
      for (const line of answerLines) {
        const marker = line.slice(0, "WRAPPED_LINE_00".length);
        const index = scrollback.indexOf(marker);
        expect(index, marker).toBeGreaterThan(previousIndex);
        expect(scrollback.split(marker)).toHaveLength(2);
        previousIndex = index;
      }
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY Minimal hides context and auto-approval notices",
    async () => {
      const root = createRoot();
      const instructions = join(root.root, "instructions.md");
      writeFileSync(instructions, "# Fixture instructions\n");
      symlinkSync(instructions, join(root.workspace, "AGENTS.md"));
      const gateway = startFakeGateway(
        [
          fakeShellRun("write_fixture", "printf notice-test > ask-notice.txt", {
            timeout_ms: 600_000,
          }),
          fakeGatewayFinalText("Notice filtering complete.\n"),
        ],
        { classifierResponses: [fakeGatewayPermissionDecision()] },
      );
      gateways.push(gateway);

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand([
          "ask",
          "--auto",
          "--no-save",
          "Run the notice filtering fixture.",
        ]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);

      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("𝒇x v");
      expect(scrollback).toContain(FAKE_GATEWAY_MODEL);
      expect(scrollback).not.toContain("Run /help for commands");
      expect(scrollback).not.toContain("Run the notice filtering fixture.");
      expect(scrollback).toContain("Notice filtering complete.");
      expect(scrollback).toContain("● Running printf notice-test > ask-notice.txt");
      expect(scrollback).not.toContain("project instructions");
      expect(scrollback).not.toContain("Auto agent approved this request");
      expect(scrollback).not.toMatch(/[*✓!✗⊘i] system:/);
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY fx ask shows a provider's refusal as an error line, as the TUI does",
    async () => {
      const root = createRoot();
      const gateway = startFakeGateway([
        fakeGatewaySse([
          {
            type: "error",
            error: { code: "cyber_policy", message: "This content was flagged for possible cybersecurity risk.", statusCode: 400 },
          },
          { type: "finish", finishReason: { unified: "error" } },
        ]),
      ]);
      gateways.push(gateway);

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--auto", "--no-save", "Review this code."]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);

      await session.waitForText("__FX_EXIT_1__", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain(`✗ The provider refused the request to ${FAKE_GATEWAY_MODEL}.`);
      expect(scrollback).toContain("cyber_policy: This content was flagged for possible cybersecurity risk.");
      expect(scrollback).not.toContain("model error");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY header shows plain white version and resolved CLI model, effort, and fast settings without echoing the prompt",
    async () => {
      const root = createRoot();
      const gateway = startFakeGateway([fakeGatewayFinalText("Header verified.\n")], {
        models: [
          {
            id: "anthropic/claude-sonnet-5.5",
            type: "language",
            tags: ["tool-use", "reasoning"],
            reasoning_options: [{ type: "effort", values: ["low", "medium", "high"] }],
            speed: { fast: true },
          },
        ],
      });
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand([
          "ask",
          "--no-save",
          "--model",
          "anthropic/claude-sonnet-5.5",
          "--effort",
          "high",
          "--fast",
          "Secret prompt text that must not echo.",
        ]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 120,
        height: 30,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);

      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      const escaped = await session.captureFullScrollbackEscapes();
      expect(scrollback).toContain("𝒇x v");
      expect(scrollback).toContain("· anthropic/claude-sonnet-5.5 · high · fast · fx ask --help");
      expect(scrollback).toContain("Header verified.");
      expect(scrollback).not.toContain("Run /help for commands");
      expect(scrollback).not.toContain("Secret prompt text that must not echo.");
      // The mark is bold in the terminal's own color, as on the welcome line;
      // the version carries the bright hint style and model metadata the dim style.
      expect(escaped).toMatch(
        /\x1b\[1m𝒇x\x1b\[0m \x1b\[38;5;255mv[^\x1b]+\x1b\[38;5;245m · anthropic\/claude-sonnet-5\.5 · high · fast · fx ask --help/,
      );
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "a shell snapshot fallback in terminal mode is a notice on its own row",
    async () => {
      const root = createRoot();
      // A 9 MB alias exceeds the 8 MiB capture limit, so the snapshot falls back once.
      writeStartupFiles(
        root.home,
        "alias fxbig=\"$(head -c 9000000 /dev/zero | tr '\\0' x)\"\n" +
          "alias fxsmall='printf FX_FULL_STARTUP_ALIAS'\n",
      );
      const gateway = startFakeGateway([
        userShellRun("first", "fxsmall"),
        fakeGatewayFinalText("Fallback checked.\n"),
      ]);
      gateways.push(gateway);

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--yolo", "--no-save", "Check the fallback."]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);

      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      const notice = "shell snapshot unavailable (the captured state exceeded 8 MiB)";
      expect(occurrences(scrollback, notice)).toBe(1);
      expect(scrollback).toMatch(/^! startup: shell snapshot unavailable /m);
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TTY resize mid-stream preserves prior scrollback without clearing the screen",
    async () => {
      const root = createRoot();
      writeFileSync(join(root.workspace, "resize-fixture.txt"), "ok\n");
      let releaseFinal: (() => void) | undefined;
      const finalGate = new Promise<void>((resolve) => {
        releaseFinal = resolve;
      });
      const gateway = startFakeGateway([
        fakeGatewayToolCall("read_resize", "read_file", { path: "resize-fixture.txt" }),
        async () => {
          await finalGate;
          return fakeGatewayFinalText("FINAL_AFTER_RESIZE\n");
        },
      ]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      const fxCmd = [FX_BIN, "ask", "--auto", "--no-save", "Read resize-fixture.txt."]
        .map(shellQuote)
        .join(" ");
      const script = `printf 'PRIOR_SCROLLBACK_SENTINEL\\n'; ${fxCmd}; code=$?; printf '\\n__FX_EXIT_%s__\\n' "$code"; exit "$code"`;
      const session = await TmuxSession.create({
        isolated: true,
        cmd: `/bin/sh -c ${shellQuote(script)}`,
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 100,
        height: 24,
        minimumHistoryLines: 200,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);

      try {
        await session.waitForText("● Reading resize-fixture.txt", TIMEOUT);
        await session.resizeWindow(76, 20);
        releaseFinal!();
        await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      } finally {
        releaseFinal!();
      }

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("PRIOR_SCROLLBACK_SENTINEL");
      expect(scrollback.split(FAKE_GATEWAY_MODEL)).toHaveLength(2);
      expect(scrollback).toContain("● Reading resize-fixture.txt");
      expect(scrollback).toContain("FINAL_AFTER_RESIZE");
      expect(scrollback).not.toContain("• Working");
      expect(scrollback).not.toContain("• Thinking");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  // A window resize while fx ask writes: the terminal moves the rows it
  // already has, so fx ask must not paint them again at the old row numbers.
  // It keeps every finished row as the terminal moved it and goes on below
  // the last one at the new size, and never clears the screen.
  const resizeRow = (part: string, n: number) => `${part}${n}_ROW ${"word ".repeat(10).trimEnd()}`;
  const resizeRows = (part: string, count: number) =>
    Array.from({ length: count }, (_, n) => resizeRow(part, n)).join("\n\n") + "\n\n";
  const shellRows = 30;
  /// Starts fx ask after `shellRows` rows of the shell's own, in a
  /// `width`x`height` window, with the given replies.
  async function startResizeAsk(width: number, height: number, replies: Parameters<typeof startFakeGateway>[0]) {
    const root = createRoot();
    writeFileSync(join(root.workspace, "resize-fixture.txt"), "ok\n");
    const gateway = startFakeGateway(replies);
    gateways.push(gateway);
    const stderrPath = join(root.root, "stderr.log");
    writeFileSync(stderrPath, "");
    const fxCmd = [FX_BIN, "ask", "--auto", "--no-save", "Write rows."].map(shellQuote).join(" ");
    const shell = Array.from({ length: shellRows }, (_, n) => `SHELL${n}_ROW`).join("\\n");
    const script = `printf '${shell}\\n'; ${fxCmd}; code=$?; printf '\\n__FX_EXIT_%s__\\n' "$code"; exit "$code"`;
    const session = await TmuxSession.create({
      isolated: true,
      cmd: `/bin/sh -c ${shellQuote(script)}`,
      cwd: root.workspace,
      env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
      width,
      height,
      minimumHistoryLines: 500,
      remainOnExit: true,
      stderrPath,
    });
    sessions.push(session);
    return { session, stderrPath };
  }
  /// Each of `tags` shows exactly once in `scrollback`, in this order.
  function expectEachOnceInOrder(scrollback: string, tags: string[]) {
    const counts = tags.filter((tag) => scrollback.split(tag).length - 1 !== 1).map((tag) => `${tag} x${scrollback.split(tag).length - 1}`);
    expect(counts).toEqual([]);
    const at = tags.map((tag) => scrollback.indexOf(tag));
    expect(at).toEqual([...at].sort((a, b) => a - b));
  }
  const shellTags = Array.from({ length: shellRows }, (_, n) => `SHELL${n}_ROW`);
  const rowTags = (part: string, count: number) => Array.from({ length: count }, (_, n) => `${part}${n}_ROW `);

  for (const cols of [60, 40, 25]) test.skipIf(!tmuxAvailable())(
    `a narrower window while a line is open keeps every row once and draws the open line once at ${cols} columns`,
    async () => {
      const held = heldFakeGatewayFinalText();
      const { session, stderrPath } = await startResizeAsk(100, 20, [() => held.response]);
      held.send(`${resizeRows("A", 25)}OPEN_LINE_START ${"word ".repeat(8)}`);
      await session.waitForText("OPEN_LINE_START", TIMEOUT);
      await session.resizeWindow(cols, 16);
      held.release(`${"more ".repeat(8)}OPEN_LINE_END\n\n${resizeRows("B", 25)}`);
      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expectEachOnceInOrder(scrollback, [
        ...shellTags,
        ...rowTags("A", 25),
        "OPEN_LINE_START",
        "OPEN_LINE_END",
        ...rowTags("B", 25),
        "__FX_EXIT_0__",
      ]);
      expect(scrollback.split(FAKE_GATEWAY_MODEL)).toHaveLength(2);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "a wider and taller window keeps every row once",
    async () => {
      const held = heldFakeGatewayFinalText();
      const { session, stderrPath } = await startResizeAsk(60, 16, [() => held.response]);
      held.send(resizeRows("A", 25));
      await session.waitForText("A24_ROW", TIMEOUT);
      await session.resizeWindow(100, 24);
      held.release(resizeRows("B", 25));
      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expectEachOnceInOrder(scrollback, [...shellTags, ...rowTags("A", 25), ...rowTags("B", 25), "__FX_EXIT_0__"]);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "a shorter window after a call, while the next reply waits, keeps every row once and leaves no Working row",
    async () => {
      let releaseFinal: (() => void) | undefined;
      const finalGate = new Promise<void>((resolve) => {
        releaseFinal = resolve;
      });
      const { session, stderrPath } = await startResizeAsk(100, 24, [
        fakeGatewaySerializedToolCall("read_resize", "read_file", JSON.stringify({ path: "resize-fixture.txt" }), resizeRows("A", 25)),
        async () => {
          await finalGate;
          return fakeGatewayFinalText(resizeRows("B", 25));
        },
      ]);
      try {
        await session.waitForText("● Reading resize-fixture.txt", TIMEOUT);
        await session.resizeWindow(100, 12);
        releaseFinal!();
        await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      } finally {
        releaseFinal!();
      }
      const scrollback = await session.captureFullScrollback();
      expectEachOnceInOrder(scrollback, [
        ...shellTags,
        ...rowTags("A", 25),
        "● Reading resize-fixture.txt",
        ...rowTags("B", 25),
        "__FX_EXIT_0__",
      ]);
      expect(scrollback).not.toContain("Working");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "a shorter window while the Working row shows keeps every row once and leaves no Working row",
    async () => {
      const held = heldFakeGatewayFinalText();
      const { session, stderrPath } = await startResizeAsk(100, 24, [() => held.response]);
      await session.waitForText("Working", TIMEOUT);
      await session.resizeWindow(100, 12);
      held.release(resizeRows("B", 25));
      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expectEachOnceInOrder(scrollback, [...shellTags, ...rowTags("B", 25), "__FX_EXIT_0__"]);
      expect(scrollback.split(FAKE_GATEWAY_MODEL)).toHaveLength(2);
      expect(scrollback).not.toContain("Working");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  // A reply with a letter that carries more marks than the terminal engine
  // keeps for one cell never ends a TTY `fx ask` with "combining pool
  // capacity exceeded", nor the TUI after it on a resize. The grids that read
  // the transcript's own bytes drop such marks, as a terminal does.
  test.skipIf(!tmuxAvailable())(
    "a TTY reply with more marks on a letter than the engine keeps answers",
    async () => {
      const root = createRoot();
      const flood = `e${"\u0301".repeat(40)}`;
      // Lines after the flood scroll it off the 14-row screen, which reads it
      // again (the failure needed that scroll).
      const tail = Array.from({ length: 30 }, (_, i) => `ask line ${i + 1}`).join("\n");
      const gateway = startFakeGateway([fakeGatewayFinalText(`MARKS_START ${flood} MARKS_END\n${tail}\n`)]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--auto", "--no-save", "Answer with the mark flood."]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 100,
        height: 14,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);
      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("MARKS_START");
      expect(scrollback).toContain("MARKS_END");
      expect(scrollback).toContain("ask line 30");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "the TUI keeps a reply with more marks on a letter than the engine keeps through resizes",
    async () => {
      const root = createRoot();
      const flood = `e${"\u0301".repeat(40)}`;
      // Lines after the flood push it into the terminal's scrollback.
      const tail = Array.from({ length: 40 }, (_, i) => `line ${i + 1} after the flood`).join("\n");
      const gateway = startFakeGateway([fakeGatewayFinalText(`MARKS_START ${flood} MARKS_END\n\n${tail}\nFLOOD_REPLY_DONE\n`)]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      const session = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 100,
        height: 24,
        minimumHistoryLines: 200,
        remainOnExit: true,
        stderrPath,
      });
      sessions.push(session);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Answer with the mark flood.");
      await session.waitForText("FLOOD_REPLY_DONE", TIMEOUT);
      await session.resizeWindow(60, 20);
      await session.resizeWindow(100, 24);
      await session.waitForComposer(TIMEOUT);
      // The pane stays after fx exits (remainOnExit), so its state says whether fx runs.
      expect(session.paneStatus().dead).toBe(false);
      expect(await session.captureFullScrollback()).toContain("MARKS_END");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      await session.waitForPane(() => session.paneStatus().dead, 15_000);
      expect(session.paneStatus().status).toBe(0);
    },
    TIMEOUT,
  );

  test(
    "a gateway error masks every key of fx's providers it quotes, in text and in --json",
    async () => {
      for (const json of [false, true]) {
        const root = createRoot();
        const gateway = startFakeGateway([providerKeyErrorResponse]);
        gateways.push(gateway);
        const args = json ? ["ask", "--json", "--no-save", "Say hi."] : ["ask", "--no-save", "Say hi."];
        const result = await runFx(args, { cwd: root.workspace, env: gatewayEnv(root.home, gateway), timeoutMs: TIMEOUT });

        expect([json, result.code]).toEqual([json, 1]);
        expect([json, result.stdout.includes(PROVIDER_KEY_MARK), result.stderr.includes(PROVIDER_KEY_MARK)]).toEqual([json, false, false]);
        expect([json, result.stderr]).toEqual([json, `fx ask: ${PROVIDER_KEY_ERROR_SHOWN}\n`]);
        if (json) expect((JSON.parse(result.stdout) as { output: string }).output).toContain(PROVIDER_KEY_ERROR_SHOWN);
      }
    },
    TIMEOUT,
  );

  test(
    "an HTTP 413 shown as its raw JSON body masks every key of fx's providers it quotes",
    async () => {
      const root = createRoot();
      const gateway = startFakeGateway([providerKeyTooLargeResponse]);
      gateways.push(gateway);
      const result = await runFx(["ask", "--no-save", "Say hi."], { cwd: root.workspace, env: gatewayEnv(root.home, gateway), timeoutMs: TIMEOUT });

      expect(result.code).toBe(1);
      expect(result.stderr).toStartWith("fx ask: HTTP 413: {");
      expect(result.stderr).toContain("lines\\n[redacted] tab\\t[redacted] cut\\n[redacted]...;");
      expect([result.stdout.includes(PROVIDER_KEY_MARK), result.stderr.includes(PROVIDER_KEY_MARK)]).toEqual([false, false]);
    },
    TIMEOUT,
  );

  test(
    "unicode-escaped secrets in a plain-text HTTP 400 error are masked while benign escapes stay",
    async () => {
      const decodeAsciiEscapes = (text: string) =>
        text.replace(/\\u00([0-9a-fA-F]{2})/g, (m, hex) => {
          const code = Number.parseInt(hex, 16);
          return code >= 0x20 && code <= 0x7e ? String.fromCharCode(code) : m;
        });
      const root = createRoot();
      const tracePath = join(root.home, "trace.log");
      const gateway = startFakeGateway([
        () =>
          new Response(
            "refused tok\\u005fheldEscMark91 and \\u0076\\u0063\\u0072_CanaryEsc1234567890 keep \\u0041",
            { status: 400, headers: { "content-type": "text/plain" } },
          ),
      ]);
      gateways.push(gateway);
      const result = await runFx(["ask", "--json", "--no-save", "Say hi."], {
        cwd: root.workspace,
        env: {
          ...gatewayEnv(root.home, gateway),
          AI_GATEWAY_API_KEY: "tok_heldEscMark91",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "gateway,core",
        },
        timeoutMs: TIMEOUT,
      });

      const traceText = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
      const parsed = JSON.parse(result.stdout) as { output: string };
      expect({ code: result.code, tracePath }).toEqual({ code: 1, tracePath });
      for (const surface of [result.stdout, result.stderr, parsed.output, traceText]) {
        for (const view of [surface, decodeAsciiEscapes(surface)]) {
          expect({ view, tracePath }.view).not.toContain("heldEscMark91");
          expect({ view, tracePath }.view).not.toContain("CanaryEsc1234567890");
        }
      }
      expect(parsed.output).toContain("\\u0041");
    },
    TIMEOUT,
  );

  test(
    "unicode-escaped secrets in a double-escaped JSON HTTP 400 error are masked while benign escapes stay",
    async () => {
      const decodeAsciiEscapes = (text: string) =>
        text.replace(/\\u00([0-9a-fA-F]{2})/g, (m, hex) => {
          const code = Number.parseInt(hex, 16);
          return code >= 0x20 && code <= 0x7e ? String.fromCharCode(code) : m;
        });
      const root = createRoot();
      const tracePath = join(root.home, "trace.log");
      const gateway = startFakeGateway([
        () =>
          Response.json(
            {
              error: {
                type: "invalid_request_error",
                message: "refused \\u0076ck_CanaryJsonEsc1234567 and tok\\u005fheldEscMark91 keep \\u0041",
              },
            },
            { status: 400 },
          ),
      ]);
      gateways.push(gateway);
      const result = await runFx(["ask", "--json", "--no-save", "Say hi."], {
        cwd: root.workspace,
        env: {
          ...gatewayEnv(root.home, gateway),
          AI_GATEWAY_API_KEY: "tok_heldEscMark91",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "gateway,core",
        },
        timeoutMs: TIMEOUT,
      });

      const traceText = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
      const parsed = JSON.parse(result.stdout) as { output: string };
      expect({ code: result.code, tracePath }).toEqual({ code: 1, tracePath });
      for (const surface of [result.stdout, result.stderr, parsed.output, traceText]) {
        for (const view of [surface, decodeAsciiEscapes(surface)]) {
          expect({ view, tracePath }.view).not.toContain("heldEscMark91");
          expect({ view, tracePath }.view).not.toContain("CanaryJsonEsc1234567");
        }
      }
      expect(parsed.output).toContain("\\u0041");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "a gateway error in terminal mode prints on its own row",
    async () => {
      const root = createRoot();
      const message = "The gateway refused this request for a test reason.";
      const gateway = startFakeGateway([
        () => Response.json({ error: { message, type: "invalid_request_error" } }, { status: 400 }),
      ]);
      gateways.push(gateway);

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--yolo", "--no-save", "Trigger the gateway error."]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);

      await session.waitForPane((pane) => /__FX_EXIT_\d+__/.test(pane), TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(occurrences(scrollback, message)).toBe(1);
      expect(scrollback).toMatch(
        /^fx ask: API request failed · HTTP 400 · invalid_request_error: The gateway refused this request for a test reason\.\s*$/m,
      );
    },
    TIMEOUT,
  );

  test("a gateway error that quotes Vercel and Google tokens shows each one masked, in text and JSON", async () => {
    const root = createRoot();
    const tokens = [
      "vck_fxsentinel0d7e2e0gatewaykey01",
      "vca_fxsentinel0d7e2e0accesstoken02",
      "AIzaSyfxsentinel0d7e2e0googleapikey0003",
      "ya29.a0fxsentinel0d7e2e0googleaccess04",
      "1//0gfxsentinel0d7e2e0googlerefresh05",
    ];
    const refusal = () =>
      Response.json({ error: { message: `rejected ${tokens.join(" ")}`, type: "invalid_request_error" } }, { status: 400 });
    const gateway = startFakeGateway([refusal, refusal]);
    gateways.push(gateway);
    const masked = "rejected [redacted] [redacted] [redacted] [redacted] [redacted]";
    const env = gatewayEnv(root.home, gateway);

    const text = await runFx(["ask", "--no-save", "--no-color", "Trigger the gateway error."], { cwd: root.workspace, env, timeoutMs: TIMEOUT });
    const json = await runFx(["ask", "--json", "--no-save", "--no-color", "Trigger the gateway error."], { cwd: root.workspace, env, timeoutMs: TIMEOUT });

    expect(gateway.requests.length).toBe(2);
    for (const token of tokens) expect(text.stdout + text.stderr + json.stdout + json.stderr).not.toContain(token);
    expect(text.code).toBe(1);
    expect(text.stderr).toContain(`fx ask: API request failed · HTTP 400 · invalid_request_error: ${masked}`);
    expect(json.code).toBe(1);
    expect(JSON.parse(json.stdout).output).toContain(masked);
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())(
    "TTY clears the Working row before printing HTTP error to stderr",
    async () => {
      const root = createRoot();
      let releaseError: () => void;
      const errorGate = new Promise<void>((resolve) => {
        releaseError = resolve;
      });
      const gateway = startDynamicFakeGateway(async () => {
        await errorGate;
        return new Response(
          JSON.stringify({ error: { message: "bad request test" } }),
          {
            status: 400,
            headers: { "content-type": "application/json" },
          },
        );
      });
      gateways.push(gateway);

      const fxCmd = [
        FX_BIN,
        "ask",
        "--auto",
        "--no-save",
        "Trigger an HTTP error.",
      ]
        .map(shellQuote)
        .join(" ");
      const script = `${fxCmd}; code=$?; printf '\\n__FX_EXIT_%s__\\n' "$code"; exit "$code"`;
      const session = await TmuxSession.create({
        isolated: true,
        cmd: `/bin/sh -c ${shellQuote(script)}`,
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 96,
        height: 24,
        minimumHistoryLines: 200,
        remainOnExit: true,
      });
      sessions.push(session);

      try {
        await session.waitForText("• Working", TIMEOUT);
        releaseError!();
        await session.waitForText("__FX_EXIT_1__", TIMEOUT);
      } finally {
        releaseError!();
      }

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("𝒇x v");
      expect(scrollback).toContain(
        "\nfx ask: API request failed · HTTP 400 · bad request test\n",
      );
      expect(scrollback).not.toContain("• Working");
      expect(scrollback).not.toContain("• Thinking");
    },
    TIMEOUT,
  );

  // `fx ask` shows no question, so the prose before one ends its line as it
  // does before any other tool.
  const ASK_QUESTION = { questions: [{ question: "Choose next step?", options: [{ label: "Run tests" }, { label: "Stop" }] }] };
  for (const [placement, settings, call] of [
    ["direct", {}, { name: "ask_user_question", input: ASK_QUESTION }],
    ["toolbox", { tool_placement: { ask_user_question: "on_demand" } }, { name: "toolbox", input: { run: "ask_user_question", arguments: ASK_QUESTION } }],
  ] as const) {
    test.skipIf(!tmuxAvailable())(
      `ask in a terminal ends the prose line before a ${placement} question`,
      async () => {
        const root = createShortRoot();
        mkdirSync(join(root.home, ".fx"), { recursive: true });
        writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify(settings));
        const gateway = startFakeGateway([
          fakeGatewaySse([
            { type: "text-delta", id: "prose_1", delta: "One question first." },
            { type: "tool-call", toolCallId: "ask_1", toolName: call.name, input: call.input },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]),
          fakeGatewayFinalText("Done after the question."),
        ]);
        gateways.push(gateway);

        const session = await TmuxSession.create({
          isolated: true,
          cmd: terminalCommand(["ask", "--no-save", "Ask me, then finish."]),
          cwd: root.workspace,
          env: { ...gatewayEnv(root.home, gateway), NO_COLOR: "1" },
          width: 100,
          height: 30,
          remainOnExit: true,
        });
        sessions.push(session);

        await session.waitForText("__FX_EXIT_0__", TIMEOUT);
        const rows = (await session.captureFullScrollback()).split("\n").map((row) => row.trimEnd());
        const prose = rows.indexOf("  One question first.");
        expect(prose, rows.join("\n")).toBeGreaterThan(0);
        expect(rows[prose + 1]).toBe("  Done after the question.");
      },
      TIMEOUT,
    );
  }

  // A profile that serves the MCP fixture under each name in `servers`,
  // with that server's own variables.
  function writeNamedMcpServers(root: { root: string; home: string }, servers: Record<string, Record<string, string>>): void {
    mkdirSync(join(root.home, ".fx"), { recursive: true });
    writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify({}));
    const mcp = Object.fromEntries(Object.entries(servers).map(([name, environment], index) => [name, {
      type: "local",
      command: [process.execPath, MCP_FIXTURE],
      enabled: true,
      environment: { FX_MCP_WIRE_LOG: join(root.root, `mcp-wire-${index}.jsonl`), ...environment },
    }]));
    writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify({ mcp }));
  }

  // The rows fx ask draws on a terminal, from the first marker on.
  function askRows(screen: string): string[] {
    return screen.split("\n").map((line) => line.trim()).filter((line) => /^[●├└▪] /.test(line));
  }

  const echoTool = (name: string) => ({ name, description: "Echo text", inputSchema: { type: "object", properties: { text: { type: "string" } }, required: ["text"] } });

  test.skipIf(!tmuxAvailable())(
    "fx ask on a terminal names MCP tools by the catalog's names, for a tool whose plain alias another tool's name spells too and a server whose name has a _",
    async () => {
      const root = createRoot();
      // get.item and get_item both spell mcp_fixture_get_item. Only get_item
      // needs no change, so it keeps that name though the list has get.item
      // first. my_srv's echo could be my's srv_echo, so only the catalog says
      // which it is.
      const list = { resultType: "complete", tools: [echoTool("get.item"), echoTool("get_item")], ttlMs: 60_000, cacheScope: "public" };
      writeNamedMcpServers(root, { fixture: { FX_MCP_LIST_REPLY: `"result":${JSON.stringify(list)}` }, my_srv: {} });
      const gateway = startFakeGateway([
        fakeGatewayToolCall("open_item", "toolbox", { open: "mcp_fixture_get_item" }),
        fakeGatewayToolCall("run_item", "toolbox", { run: "mcp_fixture_get_item", arguments: { text: "hello" } }),
        fakeGatewayToolCall("open_echo", "toolbox", { open: "mcp_my_srv_echo" }),
        fakeGatewayToolCall("run_echo", "toolbox", { run: "mcp_my_srv_echo", arguments: { text: "hello" } }),
        fakeGatewayFinalText("NAMED_MCP_ROWS_DONE\n"),
      ], { models: [{ id: MCP_MODEL, type: "language", tags: ["tool-use"] }] });
      gateways.push(gateway);
      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--auto", "--no-save", "Use the MCP tools."]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), FX_MODEL: MCP_MODEL, NO_COLOR: undefined },
        width: 120,
        height: 40,
        minimumHistoryLines: 200,
        remainOnExit: true,
      });
      sessions.push(session);
      await session.waitForText("__FX_EXIT_0__", MCP_TIMEOUT);
      // Each row without its marker, which says where it sits in its group.
      const rows = askRows(await session.captureFullScrollback()).map((line) => line.slice(2));
      expect(rows).toContain("Loading Fixture get item tool");
      expect(rows).toContain("Got Fixture item");
      expect(rows).toContain("Used My_srv to echo");
      expect(rows.filter((line) => line.includes("get item 2") || line.includes("an MCP tool") || line.includes("mcp_"))).toEqual([]);
    },
    90_000,
  );

  test.skipIf(!tmuxAvailable())(
    "fx ask on a terminal names an MCP tool the request didn't send by the catalog's names when the model calls it directly",
    async () => {
      const root = createRoot();
      writeNamedMcpServers(root, { my_srv: {} });
      const gateway = startFakeGateway([
        // The search loads my_srv's list, so the catalog knows its tool.
        fakeGatewayToolCall("search_echo", "toolbox", { search: "echo", server: "my_srv" }),
        fakeGatewayToolCall("direct_echo", "mcp_my_srv_echo", { text: "hello" }),
        fakeGatewayFinalText("UNSELECTED_MCP_DONE\n"),
      ], { models: [{ id: MCP_MODEL, type: "language", tags: ["tool-use"] }] });
      gateways.push(gateway);
      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--auto", "--no-save", "Echo hello."]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), FX_MODEL: MCP_MODEL, NO_COLOR: undefined },
        width: 160,
        height: 40,
        minimumHistoryLines: 200,
        remainOnExit: true,
      });
      sessions.push(session);
      await session.waitForText("__FX_EXIT_0__", MCP_TIMEOUT);
      const rows = askRows(await session.captureFullScrollback());
      expect(rows.some((line) => line.includes("My_srv to echo wasn't in this request's tools, so fx didn't run it"))).toBe(true);
      expect(rows.filter((line) => line.includes("an MCP tool") || line.includes("An MCP tool") || line.includes("mcp_"))).toEqual([]);
    },
    90_000,
  );

  test.skipIf(!tmuxAvailable())(
    "a titled MCP choice lists each option with one number and reviews its title",
    async () => {
      const root = createRoot();
      writeMcpFormProfile(root, {
        type: "string",
        title: "Team",
        oneOf: [
          { const: "design", title: "Design" },
          { const: "documentation", title: "Documentation" },
          { const: "operations", title: "Operations" },
          { const: "acme-playground", title: "Acme Playground" },
        ],
      });
      const gateway = startFakeGateway([
        fakeGatewayToolCall("select_mcp", "toolbox", { open: MCP_TOOL }),
        fakeGatewayToolCall("call_mcp", "toolbox", { run: MCP_TOOL, arguments: { text: "hello" } }),
        fakeGatewayFinalText("Team saved.\n"),
      ], { models: [{ id: MCP_MODEL, type: "language", tags: ["tool-use"] }] });
      gateways.push(gateway);

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--auto", "--no-save", "Choose the team."]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), FX_MODEL: MCP_MODEL, NO_COLOR: undefined },
        width: 100,
        height: 40,
        minimumHistoryLines: 200,
        remainOnExit: true,
      });
      sessions.push(session);

      await session.waitForText("Choose a number or enter a value:", 60_000);
      const menu = await session.captureFullScrollback();
      expect(menu).toMatch(/^ {2}1\. Design$/m);
      expect(menu).toMatch(/^ {2}4\. Acme Playground$/m);
      expect(menu).not.toContain("[4]");

      await session.sendText("4");
      await session.waitForText("Current values:", TIMEOUT);
      const review = await session.captureFullScrollback();
      expect(review).toMatch(/^- Team: Acme Playground$/m);
      expect(review).not.toContain("acme-playground");

      await session.sendText("1");
      // The reply starts at the screen's top after the form's prompt,
      // so the line tmux writes for a dead pane can scroll it
      // into the scrollback before a look at the screen finds it.
      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      expect(await session.captureFullScrollback()).toContain("Team saved.");
      expect(readFileSync(join(root.root, "mcp-wire.jsonl"), "utf8")).toContain(
        '"answer":"acme-playground"',
      );
    },
    90_000,
  );

  test.skipIf(!tmuxAvailable())(
    "a typed label that matches two titled choices asks again, and a number names its choice",
    async () => {
      const root = createRoot();
      writeMcpFormProfile(root, {
        type: "string",
        title: "Team",
        oneOf: [
          { const: "a", title: "Decline" },
          { const: "c", title: "Decline" },
          { const: "d", title: "Decline (c)" },
        ],
      });
      const gateway = startFakeGateway([
        fakeGatewayToolCall("select_mcp", "toolbox", { open: MCP_TOOL }),
        fakeGatewayToolCall("call_mcp", "toolbox", { run: MCP_TOOL, arguments: { text: "hello" } }),
        fakeGatewayFinalText("Team saved.\n"),
      ], { models: [{ id: MCP_MODEL, type: "language", tags: ["tool-use"] }] });
      gateways.push(gateway);
      const tracePath = join(root.root, "fx-trace.log");

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--auto", "--no-save", "Choose the team."]),
        cwd: root.workspace,
        env: {
          ...gatewayEnv(root.home, gateway),
          FX_MODEL: MCP_MODEL,
          NO_COLOR: undefined,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "mcp",
        },
        width: 100,
        height: 40,
        minimumHistoryLines: 200,
        remainOnExit: true,
      });
      sessions.push(session);

      await session.waitForText("Choose a number or enter a value:", 60_000);
      await session.sendText("Decline (c)");
      await session.waitForText("That matches more than one choice. Type its number.", 15_000);
      await session.sendText("3");
      await session.waitForText("Current values:", TIMEOUT);
      const review = await session.captureFullScrollback();
      expect(review).toMatch(/^- Team: Decline \(c\)$/m);

      await session.sendText("1");
      // The reply starts at the screen's top after the form's prompt,
      // so the line tmux writes for a dead pane can scroll it
      // into the scrollback before a look at the screen finds it.
      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      expect(await session.captureFullScrollback()).toContain("Team saved.");
      expect(readFileSync(join(root.root, "mcp-wire.jsonl"), "utf8")).toContain('"answer":"d"');
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("dropped an ambiguous typed choice answer");
      expect(trace).not.toContain("Decline (c)");
    },
    90_000,
  );

  test.skipIf(!tmuxAvailable())(
    "a typed title shaped like an option index names its own choice",
    async () => {
      const root = createRoot();
      writeMcpFormProfile(root, {
        type: "string",
        title: "Team",
        oneOf: [
          { const: "a", title: '{"option":1}' },
          { const: "b", title: "Beta" },
        ],
      });
      const gateway = startFakeGateway([
        fakeGatewayToolCall("select_mcp", "toolbox", { open: MCP_TOOL }),
        fakeGatewayToolCall("call_mcp", "toolbox", { run: MCP_TOOL, arguments: { text: "hello" } }),
        fakeGatewayFinalText("Team saved.\n"),
      ], { models: [{ id: MCP_MODEL, type: "language", tags: ["tool-use"] }] });
      gateways.push(gateway);

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--auto", "--no-save", "Choose the team."]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), FX_MODEL: MCP_MODEL, NO_COLOR: undefined },
        width: 100,
        height: 40,
        minimumHistoryLines: 200,
        remainOnExit: true,
      });
      sessions.push(session);

      await session.waitForText("Choose a number or enter a value:", 60_000);
      await session.sendText('{"option":1}');
      await session.waitForText("Current values:", TIMEOUT);
      const review = await session.captureFullScrollback();
      expect(review).toContain('- Team: {"option":1}');
      expect(review).not.toContain("- Team: Beta");

      await session.sendText("1");
      // The reply starts at the screen's top after the form's prompt,
      // so the line tmux writes for a dead pane can scroll it
      // into the scrollback before a look at the screen finds it.
      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      expect(await session.captureFullScrollback()).toContain("Team saved.");
      expect(readFileSync(join(root.root, "mcp-wire.jsonl"), "utf8")).toContain('"answer":"a"');
    },
    90_000,
  );

  test.skipIf(!tmuxAvailable())(
    "fx ask in a terminal offers no ask_user_question, answers a call to it as unavailable, and opens no choice prompt",
    async () => {
      const root = createRoot();
      const gateway = startFakeGateway([
        fakeGatewayToolCall("question", "ask_user_question", {
          questions: [{
            question: "Pick one",
            options: [{ label: "Alpha", description: "First" }, { label: "Beta", description: "Second" }],
          }],
        }),
        fakeGatewayFinalText("Question unavailable handled.\n"),
      ]);
      gateways.push(gateway);

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--auto", "--no-save", "Ask me a question."]),
        cwd: root.workspace,
        env: { ...gatewayEnv(root.home, gateway), NO_COLOR: undefined },
        width: 100,
        height: 40,
        minimumHistoryLines: 200,
        remainOnExit: true,
      });
      sessions.push(session);

      await session.waitForText("Question unavailable handled.", TIMEOUT);
      await session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const screen = await session.captureFullScrollback();
      expect(screen).not.toContain("Choose a number or enter a value:");
      expect(screen).not.toContain("Pick one");
      expect(gateway.requests[0]?.body).not.toContain('"name":"ask_user_question"');
      expect(gateway.requests[1]?.body).toContain("ask_user_question is not available in this run: no person or parent can answer a question here.");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "an MCP form answered mid-turn keeps its lines, and the next tool and the final reply stay visible",
    async () => {
      const root = createMcpFormRoot({ type: "string", title: "Release note" });
      const gateway = startFakeGateway([
        fakeGatewayToolCall("select_mcp", "toolbox", { open: MCP_TOOL }),
        fakeGatewayToolCall("call_mcp", "toolbox", { run: MCP_TOOL, arguments: { text: "hello" } }),
        fakeGatewayToolCall("after_form", "shell", {
          request: { action: "run", profile: "clean", yield_time_ms: 30_000, command: "printf after-form-output" },
        }),
        fakeGatewayFinalText("Form and shell complete.\n"),
      ], { models: [{ id: MCP_MODEL, type: "language", tags: ["tool-use"] }] });
      gateways.push(gateway);

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--auto", "--no-save", "Fill the form, then run a command."]),
        cwd: root.workspace,
        env: mcpFormEnv(root.home, gateway),
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);

      await session.waitForText("Enter a value:", MCP_TIMEOUT);
      await session.sendText("local-value");
      await session.waitForText("Current values:", MCP_TIMEOUT);
      await session.sendText("1");
      await session.waitForText("Form and shell complete.", MCP_TIMEOUT);
      await session.waitForText("__FX_EXIT_0__", MCP_TIMEOUT);

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("Enter a value: local-value");
      expect(scrollback).toContain("Running printf after-form-output");
      expect(scrollback).toContain("Form and shell complete.");
    },
    MCP_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "a long MCP form prompt line keeps its full text at 120 columns",
    async () => {
      const question =
        "Describe the release note for the ask presentation fix, keeping every word of this long prompt line " +
        "visible across the wrapped rows until the tail LONG_PROMPT_TAIL is printed.";
      const root = createMcpFormRoot({ type: "string", title: question });
      const gateway = startFakeGateway([
        fakeGatewayToolCall("select_mcp", "toolbox", { open: MCP_TOOL }),
        fakeGatewayToolCall("call_mcp", "toolbox", { run: MCP_TOOL, arguments: { text: "hello" } }),
        fakeGatewayFinalText("Long prompt answered.\n"),
      ], { models: [{ id: MCP_MODEL, type: "language", tags: ["tool-use"] }] });
      gateways.push(gateway);

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--auto", "--no-save", "Answer the long prompt."]),
        cwd: root.workspace,
        env: mcpFormEnv(root.home, gateway),
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);

      await session.waitForText("Enter a value:", MCP_TIMEOUT);
      await session.sendText("local-value");
      await session.waitForText("Current values:", MCP_TIMEOUT);
      await session.sendText("1");
      // The reply starts at the screen's top after the form's prompt,
      // so the line tmux writes for a dead pane can scroll it
      // into the scrollback before a look at the screen finds it.
      await session.waitForText("__FX_EXIT_0__", MCP_TIMEOUT);

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("Long prompt answered.");
      expect(withoutWhitespace(scrollback)).toContain(withoutWhitespace(question));
    },
    MCP_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "an approval prompt in terminal mode keeps its lines, and the next tool and the final reply stay visible",
    async () => {
      const root = createAskPermissionRoot();
      writeFileSync(join(root.workspace, "approval-fixture.txt"), "approval fixture contents\n");
      const marker = join(root.workspace, "approved-marker.txt");
      const gateway = startFakeGateway([
        fakeShellRun("approve_shell", `touch ${JSON.stringify(marker)}`, { timeout_ms: 600_000 }),
        fakeGatewayToolCall("after_approval", "read_file", { path: "approval-fixture.txt" }),
        fakeGatewayFinalText("Approval flow complete.\n"),
      ]);
      gateways.push(gateway);

      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--no-save", "Touch the marker, then read the fixture."]),
        cwd: root.workspace,
        env: permissionAskEnv(root.home, gateway),
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);

      await session.waitForText("Approve? [y/N]", MCP_TIMEOUT);
      await session.sendText("y");
      await session.waitForText("Approval flow complete.", MCP_TIMEOUT);
      await session.waitForText("__FX_EXIT_0__", MCP_TIMEOUT);

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toMatch(/^fx wants to run:\s*$/m);
      expect(scrollback).toContain("Approve? [y/N] y");
      expect(scrollback).toContain("Reading approval-fixture.txt");
      expect(scrollback).toContain("Approval flow complete.");
      expect(existsSync(marker)).toBe(true);
    },
    MCP_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "a theme's text color is reset at exit after an approval prompt, with no frame after the prompt",
    async () => {
      const root = createAskPermissionRoot();
      const themesDir = join(root.home, ".fx", "themes");
      mkdirSync(themesDir, { recursive: true });
      writeFileSync(join(themesDir, "fgtest.json"), JSON.stringify({ type: "dark", colors: { foreground: "#c80df5" } }));
      writeFileSync(
        join(root.home, ".fx", "settings.json"),
        JSON.stringify({ permission_mode: "ask", sandbox: "none", theme: "fgtest" }),
      );
      // The answer after the prompt is an error fx does not retry, so fx ask
      // ends without drawing its live area again.
      const gateway = startFakeGateway([
        fakeShellRun("deny_shell", "echo hi"),
        new Response(JSON.stringify({ error: { message: "stop after the prompt" } }), {
          status: 400,
          headers: { "content-type": "application/json" },
        }),
      ]);
      gateways.push(gateway);

      const rawPath = join(root.root, "pane-output.raw");
      const ready = join(root.root, "capture-ready");
      const fx = [FX_BIN, "ask", "--no-save", "Run echo hi."].map(shellQuote).join(" ");
      // fx starts only once the pane's raw output goes to the file, so the
      // file holds its first OSC 10.
      const script = `while [ ! -e ${shellQuote(ready)} ]; do sleep 0.05; done; ${fx}; code=$?; printf '\\n__FX_EXIT_%s__\\n' "$code"; exit "$code"`;
      const session = await TmuxSession.create({
        isolated: true,
        cmd: `/bin/sh -c ${shellQuote(script)}`,
        cwd: root.workspace,
        env: { ...permissionAskEnv(root.home, gateway), COLORTERM: "truecolor", COLORFGBG: "15;0" },
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);
      session.startPaneOutputCapture(rawPath);
      writeFileSync(ready, "");

      await session.waitForText("Approve? [y/N]", MCP_TIMEOUT);
      await session.sendText("n");
      await session.waitForText("__FX_EXIT_", MCP_TIMEOUT);
      const raw = () => (existsSync(rawPath) ? readFileSync(rawPath, "latin1") : "");
      expect(await waitForCondition(() => raw().includes("__FX_EXIT_"), 5_000)).toBe(true);

      const output = raw();
      const setColor = output.indexOf("\x1b]10;#c80df5\x1b\\");
      const prompt = output.indexOf("Approve?");
      const resetColor = output.lastIndexOf("\x1b]110\x1b\\");
      expect(setColor).toBeGreaterThanOrEqual(0);
      expect(prompt).toBeGreaterThan(setColor);
      expect(resetColor).toBeGreaterThan(prompt);
      expect(resetColor).toBeGreaterThan(output.lastIndexOf("\x1b]10;"));
    },
    MCP_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "a blocked tool in terminal mode shows its guidance on its own line",
    async () => {
      const root = createAskPermissionRoot();
      const gateway = startFakeGateway([
        fakeGatewayToolCall("blocked_install", "install_skill", { source: "owner/repo@blocked-skill" }),
        fakeGatewayFinalText("Blocked action handled.\n"),
      ]);
      gateways.push(gateway);

      // With stdin from /dev/null the approval prompt is unavailable, so the call is refused with guidance.
      const session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--no-save", "Install the blocked skill."], "/dev/null"),
        cwd: root.workspace,
        env: permissionAskEnv(root.home, gateway),
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);

      // A refused call ends the run with status 1, so no later reply prints.
      await session.waitForText("__FX_EXIT_1__", MCP_TIMEOUT);

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toMatch(
        /^! permission: fx ask: this action needs your approval, and fx ask can't ask you\s*$/m,
      );
      expect(scrollback).not.toContain("reason=");
      expect(scrollback).toContain("fx ask: rerun with --auto to let the safety review check this exact action");
    },
    MCP_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "Ctrl-C while an MCP form is open ends fx and turns autowrap back on",
    async () => {
      const root = createMcpFormRoot({ type: "string", title: "Release note" });
      const gateway = startFakeGateway([
        fakeGatewayToolCall("select_mcp", "toolbox", { open: MCP_TOOL }),
        fakeGatewayToolCall("call_mcp", "toolbox", { run: MCP_TOOL, arguments: { text: "hello" } }),
        fakeGatewayFinalText("Form was not answered.\n"),
      ], { models: [{ id: MCP_MODEL, type: "language", tags: ["tool-use"] }] });
      gateways.push(gateway);

      // fx is the pane's own process, so the Ctrl-C reaches fx and no wrapper shell.
      const session = await TmuxSession.create({
        isolated: true,
        cmd: directCommand(["ask", "--auto", "--no-save", "Fill the form, then cancel it."]),
        cwd: root.workspace,
        env: mcpFormEnv(root.home, gateway),
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      sessions.push(session);
      const outputPath = join(root.root, "pane-output.bin");
      session.startPaneOutputCapture(outputPath);

      await session.waitForText("Enter a value:", MCP_TIMEOUT);
      await session.sendKeys("C-c");
      await session.waitForText("Pane is dead", MCP_TIMEOUT);

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toMatch(/^MCP server fixture requests Release note \(required\)\s*$/m);
      expect(scrollback).toMatch(/^Reason: Choose the next step\s*$/m);
      expect(scrollback).toMatch(/^Enter a value: \^C\s*$/m);
      // fx ends by re-raising SIGINT, which a shell reports as exit 130. tmux 3.6 names the
      // signal "2" in its dead-pane line and tmux 3.6a names it "int".
      expect(session.paneStatus()).toEqual({ dead: true, status: null });
      expect(scrollback).toMatch(/Pane is dead \(signal (2|int),/);

      // The restore sequence comes after the last autowrap change, and it turns autowrap on.
      // The capture can start after fx's last autowrap change before the Ctrl-C.
      const output = await readOutputUntil(outputPath, "\x1b[?25h\x1b[?7h");
      const lastAutowrapOff = output.lastIndexOf("\x1b[?7l");
      expect(output.lastIndexOf("\x1b[?7h")).toBeGreaterThan(lastAutowrapOff);
      expect(output.lastIndexOf("\x1b[?25h\x1b[?7h")).toBeGreaterThan(lastAutowrapOff);
      // After the Ctrl-C, fx starts no new area below the form, which would ask the terminal
      // for its cursor first (RULES P2).
      const ctrlC = output.indexOf("^C");
      expect(ctrlC).toBeGreaterThanOrEqual(0);
      expect(output.slice(ctrlC)).not.toContain("\x1b[?7l");
    },
    MCP_TIMEOUT,
  );
});

// Both login shells read these files, so the tests hold for zsh and bash.
function writeStartupFiles(home: string, body: string): void {
  writeFileSync(join(home, ".zshrc"), body);
  writeFileSync(join(home, ".bash_profile"), body);
}

function startupLoads(home: string): number {
  const log = join(home, "rc.log");
  return existsSync(log) ? readFileSync(log, "utf8").split("\n").filter(Boolean).length : 0;
}

function userShellRun(id: string, command: string) {
  return fakeGatewayToolCall(id, "shell", {
    request: { action: "run", command, yield_time_ms: 30_000 },
  });
}

function filesContaining(dir: string, needle: string): string[] {
  if (!existsSync(dir)) return [];
  return readdirSync(dir).flatMap((name) => {
    const path = join(dir, name);
    if (statSync(path).isDirectory()) return filesContaining(path, needle);
    return readFileSync(path).includes(needle) ? [path] : [];
  });
}

function occurrences(text: string, needle: string): number {
  return text.split(needle).length - 1;
}

describe("fx ask shell startup files", () => {
  test("user-profile commands load startup files once and reload after an edit", async () => {
    const root = createRoot();
    writeStartupFiles(
      root.home,
      "printf 'loaded\\n' >> \"$HOME/rc.log\"\n" +
        "export PATH=\"$HOME/fx-startup-marker:$PATH\"\n",
    );
    const edit = "for f in ~/.zshrc ~/.bash_profile; do " +
      "printf '%s\\n' \"alias fxlate='printf FX_RELOADED_ALIAS'\" >> \"$f\"; done";
    const gateway = startFakeGateway([
      userShellRun("path-0", "echo \"PATH=$PATH\""),
      userShellRun("path-1", "echo \"PATH=$PATH\""),
      userShellRun("path-2", "echo \"PATH=$PATH\""),
      userShellRun("edit", edit),
      userShellRun("reloaded", "fxlate"),
      fakeGatewayFinalText("Startup files checked.\n"),
    ]);
    gateways.push(gateway);

    const result = await runFx(
      ["ask", "--json", "--yolo", "--no-save", "Check the startup files."],
      { cwd: root.workspace, env: gatewayEnv(root.home, gateway), timeoutMs: TIMEOUT },
    );

    expect(result.code).toBe(0);
    const marker = `${root.home}/fx-startup-marker:`;
    for (const index of [1, 2, 3]) {
      expect(gateway.requests[index]!.body).toContain(`PATH=${marker}`);
    }
    expect(gateway.requests[5]!.body).toContain("FX_RELOADED_ALIAS");
    // One capture, and one more after the edit: never once per command.
    expect(startupLoads(root.home)).toBe(2);
    expect(result.stderr).not.toContain("shell snapshot unavailable");
  }, TIMEOUT);

  // Wrappers such as Socket Firewall's `pnpm` call a helper whose name starts
  // with `_`, which completion functions share.
  test("a startup-file wrapper that calls an underscore helper runs through the snapshot", async () => {
    const root = createRoot();
    writeStartupFiles(
      root.home,
      "printf 'loaded\\n' >> \"$HOME/rc.log\"\n" +
        "_fx_wrap_helper() { printf 'FX_WRAPPED_HELPER_OK %s\\n' \"$*\"; }\n" +
        "fxwrapped() { _fx_wrap_helper fxwrapped \"$@\"; }\n",
    );
    const gateway = startFakeGateway([
      userShellRun("wrapped", "fxwrapped install"),
      fakeGatewayFinalText("Wrapper checked.\n"),
    ]);
    gateways.push(gateway);

    const result = await runFx(
      ["ask", "--json", "--yolo", "--no-save", "Run the wrapped command."],
      { cwd: root.workspace, env: { ...gatewayEnv(root.home, gateway), FX_SOUND: "0" }, timeoutMs: TIMEOUT },
    );

    expect(result.code).toBe(0);
    expect(gateway.requests[1]!.body).toContain("FX_WRAPPED_HELPER_OK fxwrapped install");
    expect(gateway.requests[1]!.body).not.toContain("command not found");
    // The capture is the only full startup, so the command ran from the snapshot.
    expect(startupLoads(root.home)).toBe(1);
    expect(result.stderr).not.toContain("shell snapshot unavailable");
  }, TIMEOUT);

  test("a user-profile command with a quoting error carries rewrite guidance", async () => {
    const root = createRoot();
    const gateway = startFakeGateway([
      userShellRun("unmatched", "echo \"oops"),
      fakeGatewayFinalText("Guidance checked.\n"),
    ]);
    gateways.push(gateway);

    const result = await runFx(
      ["ask", "--json", "--yolo", "--no-save", "Check the guidance."],
      { cwd: root.workspace, env: { ...gatewayEnv(root.home, gateway), FX_SOUND: "0" }, timeoutMs: TIMEOUT },
    );

    expect(result.code).toBe(0);
    // The snapshot runs the command through eval, so each shell reports the
    // error under `eval` instead of under its own name; see shell-eval-error.ts.
    expect(result.stderr).not.toContain("shell snapshot unavailable");
    expect(gateway.requests[1]!.body).toMatch(EVAL_ERROR_PREFIX);
    expect(gateway.requests[1]!.body).toContain("The shell could not parse this command");
  }, TIMEOUT);

  test("startup files the snapshot cannot capture fall back with one notice", async () => {
    const root = createRoot();
    // A 9 MB alias exceeds the 8 MiB capture limit, while full startup still
    // works for every command.
    writeStartupFiles(
      root.home,
      "printf 'loaded\\n' >> \"$HOME/rc.log\"\n" +
        "alias fxbig=\"$(head -c 9000000 /dev/zero | tr '\\0' x)\"\n" +
        "alias fxsmall='printf FX_FULL_STARTUP_ALIAS'\n",
    );
    const gateway = startFakeGateway([
      userShellRun("first", "fxsmall"),
      userShellRun("second", "fxsmall"),
      fakeGatewayFinalText("Fallback checked.\n"),
    ]);
    gateways.push(gateway);

    const result = await runFx(
      ["ask", "--json", "--yolo", "--no-save", "Check the fallback."],
      { cwd: root.workspace, env: gatewayEnv(root.home, gateway), timeoutMs: TIMEOUT },
    );

    expect(result.code).toBe(0);
    const notice = "shell snapshot unavailable (the captured state exceeded 8 MiB)";
    expect(occurrences(result.stderr, `fx ask: warning: ${notice}`)).toBe(1);
    expect(occurrences(gateway.requests[1]!.body, notice)).toBe(1);
    // The later request repeats the history, so one notice in total.
    expect(occurrences(gateway.requests[2]!.body, notice)).toBe(1);
    expect(occurrences(gateway.requests[2]!.body, "FX_FULL_STARTUP_ALIAS")).toBe(2);
    // The failed capture plus one full startup per command.
    expect(startupLoads(root.home)).toBe(3);
  }, TIMEOUT);

  test("a fallback notice still appears when the snapshot recovers in the same run", async () => {
    const root = createRoot();
    // The first startup run, the capture, kills its own shell; later runs work.
    writeStartupFiles(
      root.home,
      "if [ ! -e \"$HOME/fault-fired\" ]; then : > \"$HOME/fault-fired\"; kill -9 $$; fi\n" +
        "alias fxa='printf FX_RECOVERY_ALIAS'\n",
    );
    const gateway = startFakeGateway([
      userShellRun("fallback", "fxa"),
      userShellRun("edit", "printf '# edited\\n' >> ~/.zshrc; printf '# edited\\n' >> ~/.bash_profile"),
      userShellRun("recovered", "fxa"),
      fakeGatewayFinalText("Recovery checked.\n"),
    ]);
    gateways.push(gateway);

    const result = await runFx(
      ["ask", "--json", "--yolo", "--no-save", "Check recovery."],
      { cwd: root.workspace, env: gatewayEnv(root.home, gateway), timeoutMs: TIMEOUT },
    );

    expect(result.code).toBe(0);
    expect(existsSync(join(root.home, "fault-fired"))).toBe(true);
    const notice = "fx ask: warning: shell snapshot unavailable (the login shell exited before reporting its state)";
    expect(occurrences(result.stderr, notice)).toBe(1);
    expect(gateway.requests[3]!.body).toContain("FX_RECOVERY_ALIAS");
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())(
    "exported startup-file secrets stay out of traces, sessions, and trace reports",
    async () => {
      const root = createRoot();
      const secret = `FX_SENTINEL_${crypto.randomUUID()}`;
      writeStartupFiles(root.home, `export FX_E2E_SECRET=${secret}\n`);
      const tracePath = join(root.root, "fx-trace.log");
      const gateway = startFakeGateway([
        userShellRun("secret", "test -n \"$FX_E2E_SECRET\" && printf FX_SECRET_VISIBLE"),
        fakeGatewayFinalText("SECRET_CHECK_DONE"),
      ]);
      gateways.push(gateway);
      const session = await TmuxSession.create({
        cwd: root.workspace,
        width: 110,
        height: 34,
        stderrPath: join(root.root, "stderr.log"),
        env: {
          ...gatewayEnv(root.home, gateway),
          FX_PERMISSION_MODE: "full-access",
          FX_SOUND: "0",
          FX_AUTO_UPGRADE: "0",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "core,tool,agent,session",
          PATH: pathWithFailingOsascript(root.root),
          TMPDIR: root.root,
        },
      });
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Check the secret.");
        await session.waitForReplyAndTurnEnd("SECRET_CHECK_DONE", TIMEOUT);
        await session.sendText("/trace");
        await session.waitForText("Trace saved at", TIMEOUT);
      } finally {
        await session.kill();
      }

      expect(gateway.requests[1]!.body).toContain("FX_SECRET_VISIBLE");
      const report = readTraceReport(latestTraceReportPath(root.root));
      expect(report.all("tool_call").map((call) => call.name)).toContain("shell");
      expect(report.text).not.toContain(secret);
      expect(readFileSync(tracePath, "utf8")).toContain("shell snapshot ready");
      expect(readFileSync(tracePath, "utf8")).not.toContain(secret);
      expect(filesContaining(join(root.home, ".fx"), secret)).toEqual([]);
      for (const request of gateway.requests) expect(request.body).not.toContain(secret);
    },
    TIMEOUT,
  );
});

describe("fx ask web_fetch URLs", () => {
  // Each URL shows as the one URL reader shows it in every line fx ask writes: no user info, no credential value,
  // and none of a URL no reader reads the same way.
  const calls = [
    { id: "fetch_tail", url: "https://example.com/p?a&token=tok_test_A1&b=1#x&y", shown: "https://example.com/p?a&token=[redacted]" },
    { id: "fetch_fragment", url: "https://example.com/cb#access_token=tok_test_A2&state=x", shown: "https://example.com/cb#access_token=[redacted]" },
    { id: "fetch_user", url: "https://user:tok_test_A3@docs.example.org/p", shown: "https://[redacted]@docs.example.org/p" },
    { id: "fetch_port", url: "https://user:pw@host:tok_test_A4/x", shown: "[redacted URL]" },
    { id: "fetch_bracket", url: "https://[user:tok_test_A5]foo?x=@host/", shown: "[redacted URL]" },
    { id: "fetch_plain", url: "https://example.com/docs?q=zig", shown: "https://example.com/docs?q=zig" },
    { id: "fetch_user_query", url: "https://user:tok_test_123@example.com/p?q=zig", shown: "https://[redacted]@example.com/p?q=zig" },
    // A URL inside a query or fragment value is cut at the authority or parameter.
    { id: "fetch_nest_https", url: "https://example.com/p?next=https://user:tok_test_A6@other.com/x", shown: "https://example.com/[redacted]" },
    { id: "fetch_nest_frag", url: "https://example.com/p#http://user:tok_test_A7@other.com/x", shown: "https://example.com/[redacted]" },
    { id: "fetch_nest_db", url: "https://example.com/p?a=1;DATABASE_URL=postgres://user:tok_test_A8@db/prod", shown: "https://example.com/[redacted]" },
    // A url that is not a string shows none of it, and its error names no URL.
    { id: "fetch_nonstr_array", url: ["https://user:pw@host:tok_test_NONSTR1/x"], shown: "[redacted URL]", errorNamesUrl: false },
    { id: "fetch_nonstr_object", url: { u: "https://user:pw@host:tok_test_NONSTR2/x" }, shown: "[redacted URL]", errorNamesUrl: false },
    // A host that holds a `;` or `,`, a credential `;` parameter in a nested path, and nested user info that holds a
    // `&` never show their secret.
    { id: "fetch_semi_token", url: "https://example.com/p?a=https://a.com;token=tok_test_REG1", shown: "https://example.com/p?a=[redacted]" },
    { id: "fetch_semi_path", url: "https://example.com/p?a=https://a.com/x;token=tok_test_REG2", shown: "https://example.com/p?a=https://a.com/[redacted]" },
    { id: "fetch_semi_url", url: "https://example.com/p?a=https://a.com;b=https://user:tok_test_ADV1@b.com/y", shown: "https://example.com/[redacted]" },
    { id: "fetch_comma_url", url: "https://example.com/p?list=https://a.com,https://user:tok_test_ADV2@b.com/y", shown: "https://example.com/[redacted]" },
    { id: "fetch_semi_db", url: "https://example.com/p?a=https://a.com;DATABASE_URL=postgres://user:tok_test_ADV3@db/prod", shown: "https://example.com/[redacted]" },
    { id: "fetch_amp_query", url: "https://example.com/p?next=https://user:1234&tok_test_ADV4@other.com/x", shown: "https://example.com/[redacted]" },
    { id: "fetch_amp_frag", url: "https://example.com/p#https://user:pw&tok_test_ADV5@other.com/x", shown: "https://example.com/[redacted]" },
    { id: "fetch_path_comma", url: "https://example.com/r/https://a.com,https://user:tok_test_ADV6@b.com/x", shown: "https://example.com/[redacted]" },
    { id: "fetch_top_semi", url: "https://a.com;b=https://user:tok_test_ADV7@b.com/y", shown: "[redacted URL]" },
    // A host that holds a byte no host name holds, a path that starts with `//` after an empty port or a port, a
    // `%3B` parameter in a nested path, and a `&` after a numeric password never show their secret.
    { id: "fetch_byp1", url: "https://a.com}https://user:tok_test_BYP1@b.com/y", shown: "[redacted URL]" },
    { id: "fetch_byp2", url: "https://example.com/p?a=https://a.com}https://user:tok_test_BYP2@b.com/y", shown: "https://example.com/[redacted]" },
    { id: "fetch_byp3", url: 'https://example.com/p?a=https://a.com"https://user:tok_test_BYP3@b.com/y', shown: "https://example.com/[redacted]" },
    { id: "fetch_byp4", url: "https://example.com/p?a=https://a.com_https://user:tok_test_BYP4@b.com/y", shown: "https://example.com/[redacted]" },
    { id: "fetch_byp5", url: "https://example.com/p?a=https://a.com~https://user:tok_test_BYP5@b.com/y", shown: "https://example.com/[redacted]" },
    { id: "fetch_byp6", url: "https://example.com/p?a=https://a.com`https://user:tok_test_BYP6@b.com/y", shown: "https://example.com/[redacted]" },
    { id: "fetch_byp7", url: "http://https://user:tok_test_BYP7@b.com/y", shown: "[redacted URL]" },
    { id: "fetch_byp8", url: "https://a.com-https://user:tok_test_BYP8@b.com/y", shown: "[redacted URL]" },
    { id: "fetch_byp9", url: "https://[::1]://user:tok_test_BYP9@b.com/y", shown: "[redacted URL]" },
    { id: "fetch_byp10", url: "https://example.com/p?a=http://https://user:tok_test_BYP10@b.com/y", shown: "https://example.com/[redacted]" },
    { id: "fetch_byp11", url: "https://example.com/p?a=https://a.com-https://user:tok_test_BYP11@b.com/y", shown: "https://example.com/[redacted]" },
    { id: "fetch_byp12", url: "https://example.com/r/https://a.com-https://user:tok_test_BYP12@b.com/y", shown: "https://example.com/[redacted]" },
    { id: "fetch_byp13", url: "https://example.com/p?a=https://a.com/x%3Btoken=tok_test_BYP13", shown: "https://example.com/p?a=[redacted]" },
    { id: "fetch_byp14", url: "https://example.com/p#https://user:1234&tok_test_BYP14?@other.com/x", shown: "https://example.com/[redacted]" },
    { id: "fetch_rp1", url: "https://example.com:443//user:tok_test_RP1@b.com/y", shown: "[redacted URL]" },
    // Nested user info that a `&` cuts runs to an `@` in the fragment, or to the last `@`.
    { id: "c_leak_frag_at", url: "https://example.com/p?next=https://user:1234&a/b&tok_test_WF_LEAK1#@other.com/x", shown: "https://example.com/[redacted]" },
    { id: "c_leak_two_at", url: "https://example.com/p?next=https://user:1234&a@/b&tok_test_WF_LEAK2@other.com/x", shown: "https://example.com/[redacted]" },
  ];

  function fetchGateway() {
    return startFakeGateway([
      fakeGatewaySse([
        ...calls.map((call) => ({ type: "tool-call", toolCallId: call.id, toolName: "web_fetch", input: { url: call.url } })),
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]),
      fakeGatewayFinalText("TST3024_ASK_DONE\n"),
    ]);
  }

  function fetchRoot() {
    const root = createRoot();
    // A denied domain never reaches the network; web_fetch refuses the others before it sends anything.
    mkdirSync(join(root.home, ".fx"), { recursive: true });
    writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify({ permission: { web_fetch: { "domain:example.com": "deny" } } }));
    return root;
  }

  test("fx ask --json and --stream-events name no secret of a fetch's URL in stdout or stderr", async () => {
    for (const mode of ["--json", "--stream-events"]) {
      const root = fetchRoot();
      const gateway = fetchGateway();
      gateways.push(gateway);
      const result = await runFx(["ask", mode, "--no-save", "--no-color", "Fetch the pages."], {
        cwd: root.workspace,
        env: gatewayEnv(root.home, gateway),
        timeoutMs: TIMEOUT,
      });
      expect(result.code, `${mode}: ${result.stderr}`).toBe(0);
      expect(result.stdout, mode).not.toContain("tok_test_");
      expect(result.stderr, mode).not.toContain("tok_test_");
      if (mode !== "--stream-events") continue;
      const events = result.stdout.split("\n").filter((line) => line.length > 0).map((line) => JSON.parse(line));
      for (const call of calls) {
        const start = events.find((event) => event.type === "tool_start" && event.call_id === call.id);
        // The target is free text, so a URL that names a secret word, such as `token=`, is cut.
        expectShownFreeText(start?.target, call.shown, call.id);
        const end = events.find((event) => event.type === "tool_end" && event.call_id === call.id);
        expect(end, call.id).toBeDefined();
        // The error is free text too, so one whose URL names a secret word, such as `token=`, is cut.
        if (end.error !== undefined && call.errorNamesUrl !== false) expect(end.error, call.id).toContain(namesSecret(call.shown) ? SECRET_CUT_MARKER : call.shown);
      }
    }
  }, TIMEOUT * 2);

  // A key that a cut marker (`...` or `…`) ends, or that a terminal escape sequence styles, shows masked as a whole
  // key does, in a fetch's URL and in a tool's arguments.
  const cutShortCalls = [
    { id: "cut_path", toolName: "web_fetch", input: { url: "https://example.com/hooks/ghp_SplitSecret123456..." } },
    { id: "cut_query", toolName: "web_fetch", input: { url: "https://example.com/p?x=sk-proj-abc\u2026" } },
    { id: "cut_args", toolName: "grep_files", input: { pattern: "ghp_SplitSecret123456... \u001b(0sk-proj-abc..." } },
    // A key in a later label of a host, or one that a `.` ends.
    { id: "host_label", toolName: "web_fetch", input: { url: "https://api.sk-proj-abc.../x" } },
    { id: "host_aws", toolName: "web_fetch", input: { url: "https://AKIAIOSFODNN7EXAMPLE.example.com/x" } },
    { id: "host_nested", toolName: "web_fetch", input: { url: "https://example.com/p/https://api.sk-proj-abc.../x" } },
    // A Google access token's body holds dots, so it runs across labels.
    { id: "host_google", toolName: "web_fetch", input: { url: "https://ya29.a0AfBfakeAccessToken0123456789.example.com/x" } },
    // A URL in another URL's path, and a path's `//` authority, in a tool's free-text arguments.
    { id: "nested_args", toolName: "grep_files", input: { pattern: "https://example.com/p/https://api.sk-proj-abc.../x" } },
    { id: "netpath_args", toolName: "grep_files", input: { pattern: "https://example.com//AKIAIOSFODNN7EXAMPLE.example.com/x" } },
    // A host name that only starts like a key still shows.
    { id: "host_benign", toolName: "web_fetch", input: { url: "https://sk-docs.example.com/v1" } },
  ];

  function denyAllFetchRoot() {
    const root = createRoot();
    mkdirSync(join(root.home, ".fx"), { recursive: true });
    writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify({ permission: { web_fetch: { "domain:*": "deny" } } }));
    return root;
  }

  test("fx ask --json and --stream-events name no key that a cut marker ends in a fetch's URL or a tool's arguments", async () => {
    for (const mode of ["--json", "--stream-events"]) {
      const root = denyAllFetchRoot();
      const gateway = startFakeGateway([
        fakeGatewaySse([
          ...cutShortCalls.map((call) => ({ type: "tool-call", toolCallId: call.id, toolName: call.toolName, input: call.input })),
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]),
        fakeGatewayFinalText("FX6588_ASK_DONE\n"),
      ]);
      gateways.push(gateway);
      const result = await runFx(["ask", mode, "--no-save", "--no-color", "Fetch the pages."], {
        cwd: root.workspace,
        env: gatewayEnv(root.home, gateway),
        timeoutMs: TIMEOUT,
      });
      expect(result.code, `${mode}: ${result.stderr}`).toBe(0);
      expect(result.stdout, mode).toContain("FX6588_ASK_DONE");
      for (const secret of ["SplitSecret", "sk-proj", "IOSFODNN7", "fakeAccessToken"]) {
        expect(result.stdout, mode).not.toContain(secret);
        expect(result.stderr, mode).not.toContain(secret);
      }
      if (mode === "--json") {
        const records = JSON.parse(result.stdout).tool_calls;
        for (const call of cutShortCalls) {
          const record = records.find((entry: { call_id: string }) => entry.call_id === call.id);
          if (call.id === "host_benign") {
            expect(record?.arguments, call.id).toEqual({ url: "https://sk-docs.example.com/v1" });
            continue;
          }
          expect(JSON.stringify(record?.arguments), call.id).toContain("[redacted");
        }
        continue;
      }
      const events = result.stdout.split("\n").filter((line) => line.length > 0).map((line) => JSON.parse(line));
      for (const call of cutShortCalls) {
        expect(events.find((event) => event.type === "tool_end" && event.call_id === call.id), call.id).toBeDefined();
      }
    }
  }, TIMEOUT * 2);

  // A toolbox run of web_fetch shows its URL as a direct fetch's, whether toolbox carries the run or refuses it:
  // a field toolbox does not take, a URL outside `arguments`, spaces around the run's name, which
  // toolbox keeps, and a run of toolbox that carries the fetch.
  const httpUrl = "http://alice:hunter2@example.com/a";
  const toolboxRuns = [
    { id: "run_refused", input: { run: "web_fetch", arguments: { url: httpUrl }, note: 1 } },
    { id: "run_top_url", input: { run: "web_fetch", url: httpUrl } },
    { id: "run_nested_url", input: { run: "web_fetch", extra: { url: httpUrl } } },
    { id: "run_padded", input: { run: " web_fetch ", arguments: { url: httpUrl } } },
    { id: "run_nested_run", input: { run: "toolbox", arguments: { run: "web_fetch", arguments: { url: httpUrl } } } },
    { id: "run_nested_refused", input: { run: "toolbox", arguments: { run: "web_fetch", arguments: { url: httpUrl } }, note: 1 } },
  ];

  test("fx ask --json and --stream-events name no credential of a toolbox run of web_fetch, carried or refused", async () => {
    for (const mode of ["--json", "--stream-events"]) {
      const root = fetchRoot();
      const gateway = startFakeGateway([
        fakeGatewaySse([
          ...toolboxRuns.map((call) => ({ type: "tool-call", toolCallId: call.id, toolName: "toolbox", input: call.input })),
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]),
        fakeGatewayFinalText("TST4706_ASK_DONE\n"),
      ]);
      gateways.push(gateway);
      const result = await runFx(["ask", mode, "--no-save", "--no-color", "Fetch the page."], {
        cwd: root.workspace,
        env: gatewayEnv(root.home, gateway),
        timeoutMs: TIMEOUT,
      });
      expect(result.code, `${mode}: ${result.stderr}`).toBe(0);
      for (const secret of ["hunter2", "alice:"]) {
        expect(result.stdout, mode).not.toContain(secret);
        expect(result.stderr, mode).not.toContain(secret);
      }
      if (mode === "--json") {
        const records = JSON.parse(result.stdout).tool_calls;
        for (const call of toolboxRuns) {
          const record = records.find((entry: { call_id: string }) => entry.call_id === call.id);
          expect(JSON.stringify(record?.arguments), call.id).toContain("http://[redacted]@example.com/a");
        }
        continue;
      }
      const events = result.stdout.split("\n").filter((line) => line.length > 0).map((line) => JSON.parse(line));
      for (const call of toolboxRuns) {
        const start = events.find((event) => event.type === "tool_start" && event.call_id === call.id);
        expect(start, call.id).toBeDefined();
      }
    }
  }, TIMEOUT * 2);

  // A toolbox run of toolbox whose arguments text no reader can tell a run in shows none of it, and a URL's
  // credentials hide whatever the case of its scheme. Each secret here is one `maskSecrets` alone misses.
  const unreadRuns = [
    { id: "run_text_escaped", input: { run: "toolbox", arguments: '{"run":"web_fetch","arguments":{"url":"https:\\/\\/alice:tok_test_U1@example.com\\/a"}' } },
    { id: "run_text_user", input: { run: "toolbox", arguments: '{"run":"web_fetch","arguments":{"url":"https://tok_test_U2@example.com/a"}' } },
    { id: "run_text_array", input: { run: "toolbox", arguments: '["https://tok_test_U3@example.com/a"]' } },
    { id: "run_text_port", input: { run: "toolbox", arguments: '{"run":"web_fetch","arguments":{"url":"https://user:pw@host:tok_test_U4/x"}' } },
  ];
  const upperRun = { id: "run_upper", input: { run: "web_fetch", arguments: { url: "http://alice:okpass@example.com/a" }, extra: "HTTP://bob:tok_test_U5@example.com/b" } };

  test("fx ask --json and --stream-events name no credential of a toolbox run no reader can read, or of an uppercase scheme", async () => {
    for (const mode of ["--json", "--stream-events"]) {
      const root = fetchRoot();
      const gateway = startFakeGateway([
        fakeGatewaySse([
          ...[...unreadRuns, upperRun].map((call) => ({ type: "tool-call", toolCallId: call.id, toolName: "toolbox", input: call.input })),
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]),
        fakeGatewayFinalText("TST4944_ASK_DONE\n"),
      ]);
      gateways.push(gateway);
      const result = await runFx(["ask", mode, "--no-save", "--no-color", "Fetch the page."], {
        cwd: root.workspace,
        env: gatewayEnv(root.home, gateway),
        timeoutMs: TIMEOUT,
      });
      expect(result.code, `${mode}: ${result.stderr}`).toBe(0);
      for (const secret of ["tok_test_", "okpass"]) {
        expect(result.stdout, mode).not.toContain(secret);
        expect(result.stderr, mode).not.toContain(secret);
      }
      const records = mode === "--json"
        ? JSON.parse(result.stdout).tool_calls
        : result.stdout.split("\n").filter((line) => line.length > 0).map((line) => JSON.parse(line)).filter((event) => event.type === "tool_start");
      for (const call of unreadRuns) {
        const record = records.find((entry: { call_id: string }) => entry.call_id === call.id);
        expect(JSON.stringify(record?.arguments), call.id).toContain("[redacted URL]");
      }
      const upper = records.find((entry: { call_id: string }) => entry.call_id === upperRun.id);
      expect(JSON.stringify(upper?.arguments)).toContain("HTTP://[redacted]@example.com/b");
    }
  }, TIMEOUT * 2);

  test.skipIf(!tmuxAvailable())(
    "a trace report keeps no URL of a toolbox run of web_fetch that toolbox refuses, as of a web_fetch call",
    async () => {
      const root = createRoot();
      // `note` is a field toolbox refuses, so the run never reaches the network.
      const input = { run: "web_fetch", arguments: { url: "https://TRACE_USERONLY@secret-trace-domain.example.com/private" }, note: 1 };
      const gateway = startFakeGateway([
        fakeGatewaySse([
          { type: "tool-call", toolCallId: "run_refused", toolName: "toolbox", input },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]),
        fakeGatewayFinalText("TRACE_FETCH_DONE"),
      ]);
      gateways.push(gateway);
      const session = await TmuxSession.create({
        cwd: root.workspace,
        width: 110,
        height: 34,
        stderrPath: join(root.root, "stderr.log"),
        env: { ...gatewayEnv(root.home, gateway), FX_SOUND: "0", FX_AUTO_UPGRADE: "0", TMPDIR: root.root, PATH: pathWithFailingOsascript(root.root) },
      });
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Fetch the page.");
        await session.waitForReplyAndTurnEnd("TRACE_FETCH_DONE", TIMEOUT);
        await session.sendText("/trace");
        await session.waitForText("Trace saved at", TIMEOUT);
      } finally {
        await session.kill();
      }

      const report = readTraceReport(latestTraceReportPath(root.root));
      expect(report.all("tool_call").map((call) => call.name)).toContain("toolbox");
      for (const secret of ["secret-trace-domain", "TRACE_USERONLY"]) expect(report.text).not.toContain(secret);
    },
    TIMEOUT,
  );
});

describe("fx ask benign secret-like words", () => {
  test("benign_secret_words: fx ask --json keeps detokenizer.py and hides real secrets", async () => {
    const root = createRoot();
    const tracePath = join(root.root, "fx-trace.log");
    mkdirSync(join(root.workspace, "src"), { recursive: true });

    const benignFiles = [
      { id: "b_detok_py", path: "src/detokenizer.py", content: "def decode(ids):\n    return \"ok\"\n", expectText: "src/detokenizer.py" },
      { id: "b_file_eq", path: "case_file_eq.txt", content: "file=detokenizer.py\n", expectText: "file=detokenizer.py" },
      { id: "b_line_ref", path: "case_line_ref.txt", content: "detokenizer.py:12: ok\n", expectText: "detokenizer.py:12: ok" },
      { id: "b_tok_json", path: "case_tok_json.txt", content: "tokenizer.json\n", expectText: "tokenizer.json" },
      { id: "b_tok_cfg", path: "case_tok_cfg.txt", content: "tokenizer_config\n", expectText: "tokenizer_config" },
      { id: "b_tok_ion", path: "case_tok_ion.txt", content: "tokenization\n", expectText: "tokenization" },
      { id: "b_sec_rep", path: "case_sec_rep.txt", content: "secretary_report.txt\n", expectText: "secretary_report.txt" },
    ];
    for (const file of benignFiles) writeFileSync(join(root.workspace, file.path), file.content);

    writeFileSync(join(root.workspace, "case_mixed.txt"), "detokenizer.py\nGITHUB_TOKEN2=tok_test_RAW9\n");

    const secretKeys = [
      { id: "s_apitoken", path: "sec_1.txt", key: "apitoken", value: "tok_test_RAW1" },
      { id: "s_authtoken", path: "sec_2.txt", key: "authtoken", value: "tok_test_RAW2" },
      { id: "s_mytoken", path: "sec_3.txt", key: "mytoken", value: "tok_test_RAW3" },
      { id: "s_bottoken", path: "sec_4.txt", key: "bottoken", value: "tok_test_RAW4" },
      { id: "s_dbpassword", path: "sec_5.txt", key: "dbpassword", value: "tok_test_RAW5" },
      { id: "s_clientsecret", path: "sec_6.txt", key: "clientsecret", value: "tok_test_RAW6" },
      { id: "s_api_token", path: "sec_7.txt", key: "api_token", value: "tok_test_RAW7" },
      { id: "s_tok_token", path: "sec_8.txt", key: "tokenizer_token", value: "tok_test_RAW8" },
      { id: "s_tok_key", path: "sec_10.txt", key: "tokenizer_key", value: "tok_test_RAW10" },
      { id: "s_sec_pw", path: "sec_11.txt", key: "secretary_password", value: "tok_test_RAW11" },
    ];
    for (const item of secretKeys) writeFileSync(join(root.workspace, item.path), `${item.key}=${item.value}\n`);

    const toolCalls = [
      ...benignFiles.map((file) => ({ type: "tool-call", toolCallId: file.id, toolName: "read_file", input: { path: file.path } })),
      { type: "tool-call", toolCallId: "mixed_lines", toolName: "read_file", input: { path: "case_mixed.txt" } },
      ...secretKeys.map((item) => ({ type: "tool-call", toolCallId: item.id, toolName: "read_file", input: { path: item.path } })),
      {
        type: "tool-call",
        toolCallId: "shell_stderr",
        toolName: "shell",
        input: { request: { action: "run", command: "printf 'detokenizer.py\\n' >&2", yield_time_ms: 30_000 } },
      },
    ];

    const gateway = startFakeGateway([
      fakeGatewaySse([
        ...toolCalls,
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]),
      fakeGatewayFinalText("BENIGN_SECRET_WORDS_DONE\n"),
    ]);
    gateways.push(gateway);

    const result = await runFx(["ask", "--json", "--no-save", "--no-color", "--full-access", "Inspect the files."], {
      cwd: root.workspace,
      env: { ...gatewayEnv(root.home, gateway), FX_TRACE_LOG: tracePath },
      timeoutMs: TIMEOUT,
    });
    expect(result.code, `trace=${tracePath}: ${result.stderr}`).toBe(0);
    expect(result.stdout, `trace=${tracePath}`).toContain("BENIGN_SECRET_WORDS_DONE");

    expect(result.stdout, `trace=${tracePath}`).not.toContain("tok_test_RAW");
    expect(result.stderr, `trace=${tracePath}`).not.toContain("tok_test_RAW");

    const records = JSON.parse(result.stdout).tool_calls as Array<{
      call_id: string;
      status: string;
      arguments?: Record<string, unknown>;
      result?: { text: string; bytes: number; truncated: boolean };
    }>;
    const byId = (id: string) => {
      const found = records.find((entry) => entry.call_id === id);
      expect(found, `missing call ${id} (trace=${tracePath})`).toBeDefined();
      return found!;
    };

    for (const item of secretKeys) {
      const rec = byId(item.id);
      expect(rec.status, item.id).toBe("success");
      expect(rec.result?.truncated, item.id).toBe(true);
      expect(rec.result?.text, item.id).toContain(SECRET_CUT_MARKER);
    }

    for (const file of benignFiles) {
      const rec = byId(file.id);
      expect(rec.status, file.id).toBe("success");
      expect(rec.arguments?.path, `${file.id} path (trace=${tracePath})`).toBe(file.path);
      expect(rec.result?.truncated, `${file.id} truncated (trace=${tracePath})`).toBe(false);
      expect(rec.result?.text, `${file.id} marker (trace=${tracePath})`).not.toContain(SECRET_CUT_MARKER);
      expect(rec.result?.text, `${file.id} text (trace=${tracePath})`).toContain(file.expectText);
    }

    const mixed = byId("mixed_lines");
    expect(mixed.status, "mixed_lines").toBe("success");
    expect(mixed.result?.truncated, "mixed_lines").toBe(true);
    expect(mixed.result?.text, "mixed_lines").toContain("detokenizer.py");
    expect(mixed.result?.text, "mixed_lines").toContain(SECRET_CUT_MARKER);
    expect(mixed.result?.text, "mixed_lines").not.toContain("tok_test_RAW9");

    const shellRec = byId("shell_stderr");
    expect(shellRec.status, "shell_stderr").toBe("success");
    expect(shellRec.result?.truncated, "shell_stderr").toBe(false);
    expect(shellRec.result?.text, "shell_stderr").not.toContain(SECRET_CUT_MARKER);
    expect(shellRec.result?.text, "shell_stderr").toContain("detokenizer.py");
  }, TIMEOUT);

  test("benign_secret_words: outside seeded fuzz sends benign and secret keys to real fx", async () => {
    let state = 0x20266019 >>> 0;
    const nextU32 = () => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return (t ^ (t >>> 14)) >>> 0;
    };
    const pick = <T,>(items: readonly T[]): T => items[nextU32() % items.length]!;

    const benignRoots = ["detokenizer", "tokenizer", "tokenization", "secretary", "secretariat"] as const;
    const benignPrefixes = ["", "bpe_", "fast_", "my_", "app_", "default_", "v2_"] as const;
    const benignSuffixes = ["", "_config", "_path", "_name", "_file", "_mode", ".py", ".json", ".txt", "2", "Config", "Path", "File"] as const;
    const secretPool = [
      "api_token", "access_token", "refresh_token", "auth_token", "github_token",
      "apitoken", "authtoken", "mytoken", "bottoken", "dbpassword",
      "clientsecret", "secret_key", "api_key", "private_key", "access_key",
      "password", "passwd", "database_url", "tokenizer_token", "tokenizer_key",
      "secretary_password", "tokentokenizer", "secretArn", "tokenIssuer",
    ] as const;
    const secretPrefixes = ["", "my_", "app_", "prod_", "svc_"] as const;
    const secretSuffixes = ["", "_1", "_v2", "_val", "_raw"] as const;

    const root = createRoot();
    const tracePath = join(root.root, "fx-trace.log");

    const benignCases: Array<{ id: string; path: string; word: string }> = [];
    for (let i = 0; i < 20; i += 1) {
      const base = pick(benignRoots);
      const prefix = pick(benignPrefixes);
      const suffix = pick(benignSuffixes);
      const upperOk = suffix.length === 0 || !/^[A-Za-z]/.test(suffix);
      const mode = nextU32() % (upperOk ? 4 : 3);
      let styled = base;
      if (mode === 1) styled = base[0]!.toUpperCase() + base.slice(1);
      else if (mode === 2 && base === "detokenizer") styled = "deTokenizer";
      let word = `${prefix}${styled}${suffix}`;
      if (mode === 3) word = word.toUpperCase();
      const path = `fuzz_b_${i}.txt`;
      writeFileSync(join(root.workspace, path), `item_${i}: ${word}\n`);
      benignCases.push({ id: `fb_${i}`, path, word });
    }

    const secretCases: Array<{ id: string; path: string; sentinel: string }> = [];
    for (let i = 0; i < 20; i += 1) {
      const base = pick(secretPool);
      const prefix = pick(secretPrefixes);
      const suffix = pick(secretSuffixes);
      let key = `${prefix}${base}${suffix}`;
      const caseMode = nextU32() % 3;
      if (caseMode === 1) key = key.toUpperCase();
      else if (caseMode === 2) key = key.toLowerCase();
      const sentinel = `tok_test_FUZZ_${i}`;
      const path = `fuzz_s_${i}.txt`;
      writeFileSync(join(root.workspace, path), `${key}=${sentinel}\n`);
      secretCases.push({ id: `fs_${i}`, path, sentinel });
    }

    const gateway = startFakeGateway([
      fakeGatewaySse([
        ...benignCases.map((item) => ({ type: "tool-call", toolCallId: item.id, toolName: "read_file", input: { path: item.path } })),
        ...secretCases.map((item) => ({ type: "tool-call", toolCallId: item.id, toolName: "read_file", input: { path: item.path } })),
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]),
      fakeGatewayFinalText("BENIGN_FUZZ_DONE\n"),
    ]);
    gateways.push(gateway);

    const result = await runFx(["ask", "--json", "--no-save", "--no-color", "--full-access", "Read all fuzz files."], {
      cwd: root.workspace,
      env: { ...gatewayEnv(root.home, gateway), FX_TRACE_LOG: tracePath },
      timeoutMs: TIMEOUT,
    });
    expect(result.code, `trace=${tracePath}: ${result.stderr}`).toBe(0);
    expect(result.stdout, `trace=${tracePath}`).toContain("BENIGN_FUZZ_DONE");

    for (const item of secretCases) {
      expect(result.stdout, `${item.id} stdout`).not.toContain(item.sentinel);
      expect(result.stderr, `${item.id} stderr`).not.toContain(item.sentinel);
    }

    const records = JSON.parse(result.stdout).tool_calls as Array<{
      call_id: string;
      status: string;
      result?: { text: string; bytes: number; truncated: boolean };
    }>;
    const byId = (id: string) => {
      const found = records.find((entry) => entry.call_id === id);
      expect(found, `missing call ${id} (trace=${tracePath})`).toBeDefined();
      return found!;
    };

    for (const item of secretCases) {
      const rec = byId(item.id);
      expect(rec.status, item.id).toBe("success");
      expect(rec.result?.truncated, item.id).toBe(true);
      expect(rec.result?.text, item.id).toContain(SECRET_CUT_MARKER);
    }

    for (const item of benignCases) {
      const rec = byId(item.id);
      expect(rec.status, item.id).toBe("success");
      expect(rec.result?.truncated, `${item.id} (${item.word}) truncated`).toBe(false);
      expect(rec.result?.text, `${item.id} (${item.word}) marker`).not.toContain(SECRET_CUT_MARKER);
      expect(rec.result?.text, `${item.id} (${item.word}) path`).toContain(item.path);
      expect(rec.result?.text, `${item.id} (${item.word}) word`).toContain(item.word);
    }
  }, TIMEOUT);
});

// fx ask on a terminal that stops reading for a while, such as a stopped tmux
// or a slow terminal, on a TTY whose writes do not wait (`O_NONBLOCK`, as a
// program that shares the terminal can leave it). fx ask keeps what the
// terminal did not take and sends it once the terminal takes bytes again,
// with the TUI's one writer (`src/ui/transcript/io.zig` OwedBytes;
// `tests/tla/flow_ledger/OwedQueue.tla` OwedDrains), instead of ending with
// "frame commit failed".
describe.skipIf(!tmuxAvailable())("fx ask on a terminal that stops reading", () => {
  const ROWS = 4000;
  const ROW = /busy-row-(\d{5}) x{40}/;
  const SCOPES = "terminal,frame_commit,ask";
  /// The job-control shell's prompt, without the space that tmux trims.
  const PROMPT = "STOP_SHELL>";
  requireTerminalScope(SCOPES);
  const busyRow = (n: number) => `busy-row-${String(n).padStart(5, "0")} ${"x".repeat(40)}`;

  /// tmux servers a test stopped. A failed test may leave one stopped, and
  /// a stopped server would hang the session's kill, so each continues.
  const stoppedServers: number[] = [];
  afterEach(() => {
    for (const pid of stoppedServers.splice(0)) {
      try {
        process.kill(pid, "SIGCONT");
      } catch {
        // It ended.
      }
    }
  });
  const stopServer = (pid: number) => {
    stoppedServers.push(pid);
    process.kill(pid, "SIGSTOP");
  };

  /// Starts fx ask on a non-blocking terminal in tmux, once `go` exists, with
  /// a reply of `ROWS` numbered rows in chunks of 20. fx's pid and exit
  /// status go to files, so a test reads them while the terminal is stopped.
  /// The reply in chunks of 20 rows, from row `from` up to `to`.
  function rowChunks(from: number, to: number): string[] {
    const chunks: string[] = [];
    for (let first = from; first <= to; first += 20) {
      const lines: string[] = [];
      for (let n = first; n < first + 20 && n <= to; n += 1) lines.push(busyRow(n));
      chunks.push(lines.join("\n") + "\n");
    }
    return chunks;
  }

  /// A reply the test streams itself: `send` writes text as it comes, and
  /// `end` ends the reply, so a test acts between chunks.
  function heldReply() {
    const encoder = new TextEncoder();
    let controller!: ReadableStreamDefaultController<Uint8Array>;
    const response = new Response(new ReadableStream<Uint8Array>({ start(c) { controller = c; } }), {
      headers: { "content-type": "text/event-stream" },
    });
    const event = (value: object) => controller.enqueue(encoder.encode(`data: ${JSON.stringify(value)}\n\n`));
    return {
      response,
      send: (text: string) => event({ type: "text-delta", id: "answer_1", delta: text }),
      end: () => {
        event({ type: "finish", finishReason: { unified: "stop", raw: "stop" } });
        controller.enqueue(encoder.encode("data: [DONE]\n\n"));
        controller.close();
      },
    };
  }

  // Reopen the pane's device so stdin stays blocking. On macOS poll reports
  // POLLNVAL for /dev/tty even when the pane is still open.
  const NONBLOCKING_OWN_STDOUT = `use POSIX qw(ttyname); my $tty = ttyname(fileno(STDOUT)) or die; open(STDOUT, '>', $tty) or die; ${NONBLOCKING_TTY}`;

  /// After fx ask exits, reads what waits in the terminal's input, as the
  /// shell's next read would get it, and shows it as hex between
  /// `__LEFT_[` and `]__`. Echo stays off for the read, so the bytes show
  /// only there.
  const LEFTOVER_READ = `old=$(stty -g); stty -icanon -echo min 0 time 5; left=$(dd bs=256 count=1 2>/dev/null | od -An -tx1 | tr -d ' \\n'); stty "$old"; printf '\\n__LEFT_[%s]__\\n' "$left"`;
  const LEFTOVER = /__LEFT_\[([0-9a-f]*)\]__/;

  async function startBusyAsk(
    options: {
      jobControl?: boolean;
      held?: boolean;
      readLeftover?: boolean;
      modeCheck?: boolean;
      prompt?: boolean;
      /// The reply's rows; `ROWS` when unset.
      rows?: number;
      /// The pane's height; 20 when unset.
      height?: number;
      /// The reply comes in one text delta, not in chunks of 20 rows.
      onePiece?: boolean;
      /// Lines the shell prints before fx ask starts.
      linesBefore?: number;
      /// With `prompt`, stdout is an open of the terminal of its own whose
      /// writes do not wait, while stdin's reads still wait.
      ownStdout?: boolean;
    } = {},
  ) {
    const { root, home, workspace } = createShortRoot();
    const held = options.held ? heldReply() : null;
    const rows = options.rows ?? ROWS;
    const texts = options.onePiece ? [rowChunks(1, rows).join("")] : rowChunks(1, rows);
    const deltas: object[] = texts.map((delta) => ({ type: "text-delta", id: "answer_1", delta }));
    deltas.push({ type: "finish", finishReason: { unified: "stop", raw: "stop" } });
    const files = {
      trace: join(root, "trace.log"),
      stderr: join(root, "stderr.log"),
      exit: join(root, "exit"),
      pid: join(root, "fx.pid"),
      go: join(root, "go"),
      approved: join(root, "approved"),
      modeBefore: join(root, "stty.before"),
      modeAfter: join(root, "stty.after"),
    };
    // With `prompt`, the model first asks to run a command that the person
    // must approve at an outside prompt; the command marks the approval.
    const replies = [held ? held.response : fakeGatewaySse(deltas)];
    if (options.prompt) {
      replies.unshift(fakeShellRun("approve_shell", `touch ${shellQuote(files.approved)}`));
      mkdirSync(join(home, ".fx"), { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ permission_mode: "ask", sandbox: "none" }));
    }
    const gateway = startFakeGateway(replies);
    gateways.push(gateway);
    // An outside prompt reads a terminal whose reads wait, so with `prompt`
    // the terminal keeps its blocking reads, and its writes too unless
    // `ownStdout` gives stdout an open of its own that does not wait.
    const wrapper = options.prompt
      ? options.ownStdout ? `/usr/bin/perl -e ${shellQuote(NONBLOCKING_OWN_STDOUT)} ` : ""
      : `/usr/bin/perl -e ${shellQuote(NONBLOCKING_TTY)} `;
    const ask = `${wrapper}${shellQuote(FX_BIN)} ask --no-save "say many lines"`;
    // `exec` keeps the pid that the shell writes: perl and then fx run in it.
    // An outside prompt writes to stderr, so with `prompt` stderr stays on
    // the terminal.
    const stderr = options.prompt ? "" : ` 2>${shellQuote(files.stderr)}`;
    const fx = `/bin/sh -c ${shellQuote(`echo $$ > ${shellQuote(files.pid)}; exec ${ask}`)}${stderr}`;
    const wait = `while [ ! -f ${shellQuote(files.go)} ]; do sleep 0.05; done`;
    const leftover = options.readLeftover ? `${LEFTOVER_READ}; ` : "";
    // The terminal's mode, as `stty -g` prints it, before and after fx ask.
    const modeBefore = options.modeCheck ? `stty -g > ${shellQuote(files.modeBefore)}; ` : "";
    const modeAfter = options.modeCheck ? `stty -g > ${shellQuote(files.modeAfter)}; ` : "";
    const before = options.linesBefore ? `seq 1 ${options.linesBefore}; ` : "";
    const script = `${wait}; ${before}${modeBefore}${fx}; code=$?; ${modeAfter}${leftover}echo "$code" > ${shellQuote(files.exit)}; printf '\\n__FX_EXIT_%s__\\n' "$code"`;
    const session = await TmuxSession.create({
      width: 80,
      height: options.height ?? 20,
      cwd: workspace,
      isolated: true,
      remainOnExit: true,
      // Every reply row must stay in the scrollback for the check.
      minimumHistoryLines: rows + 200,
      env: {
        ...gatewayEnv(home, gateway),
        FX_SOUND: "0",
        FX_TRACE_LOG: files.trace,
        FX_TRACE_SCOPES: SCOPES,
        ...(options.jobControl ? { PS1: `${PROMPT} ` } : {}),
        // The settings' `ask` mode decides.
        ...(options.prompt ? { FX_PERMISSION_MODE: undefined } : {}),
      },
      // Under a shell's job control, Ctrl+Z stops fx ask's job; the test
      // types the command once the prompt shows.
      cmd: options.jobControl ? "/bin/sh -i" : `/bin/sh -c ${shellQuote(script)}`,
    });
    sessions.push(session);
    if (options.jobControl) {
      await session.waitForText(PROMPT, TIMEOUT);
      // A shell drops the rest of a list whose job stopped, so the exit
      // status comes after `fg`.
      await session.sendText(`${wait}; ${fx}`);
    }
    const serverPid = Number(session.run(["display-message", "-p", "#{pid}"], { encoding: "utf8" }).trim());
    const trace = () => (existsSync(files.trace) ? readFileSync(files.trace, "utf8") : "");
    const fxPid = async () => {
      const state = await waitForFileState(files.pid, (value) => value !== null && value.trim() !== "", { timeoutMs: TIMEOUT, describe: "fx ask's pid" });
      return Number(state!.trim());
    };
    return { session, serverPid, files, trace, fxPid, held };
  }

  /// What `ps` says of `pid`: its state letters, or "" once it is gone.
  function processState(pid: number): string {
    try {
      return execFileSync("ps", ["-o", "stat=", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 }).trim();
    } catch {
      return "";
    }
  }

  /// Whether `pid` ended: gone, or a zombie its parent has yet to reap.
  const ended = (pid: number) => {
    const state = processState(pid);
    return state === "" || state.startsWith("Z");
  };

  /// Starts fx ask with its terminal stopped for good, and returns once
  /// fx ask's end waits for the terminal to take what it owes.
  async function waitingOnStoppedTerminal(options: { readLeftover?: boolean } = {}) {
    const ask = await startBusyAsk(options);
    stopServer(ask.serverPid);
    writeFileSync(ask.files.go, "");
    expect(await waitForCondition(() => ask.trace().includes("[ask] waiting for the terminal owed="), TIMEOUT)).toBe(true);
    return { ...ask, pid: await ask.fxPid() };
  }

  /// The reply rows in `scrollback`, by number, in the order they show.
  function rowsShown(scrollback: string): number[] {
    const seen: number[] = [];
    for (const line of scrollback.split("\n")) {
      const match = ROW.exec(line);
      if (match) seen.push(Number(match[1]));
    }
    return seen;
  }

  /// The most bytes fx owed the terminal in a `terminal_state` line traced
  /// from `from` on, or 0 when none says it owed any.
  function mostOwedSince(trace: string, from: number): number {
    let most = 0;
    for (const match of trace.slice(from).matchAll(/terminal_state owed_bytes=(\d+)/g)) most = Math.max(most, Number(match[1]));
    return most;
  }

  test("rows the stopped terminal did not take all land once and in order after it reads again, and fx ask exits 0", async () => {
    const ask = await startBusyAsk({ held: true });
    const reply = ask.held!;
    let stopped = false;
    try {
      // fx ask starts on a terminal that reads, so its startup probe gets
      // its answers before the stop. Answers that come only after the probe
      // gave up have a test of their own below.
      writeFileSync(ask.files.go, "");
      reply.send(rowChunks(1, 20)[0]!);
      expect(await waitForCondition(() => /\[frame_commit\] wire_frame /.test(ask.trace()), TIMEOUT)).toBe(true);
      stoppedServers.push(ask.serverPid);
      const { stoppedAt } = await stopBusyReader(ask.serverPid, ask.trace, SCOPES);
      stopped = true;
      for (const chunk of rowChunks(21, ROWS)) reply.send(chunk);
      reply.end();
      // The stopped terminal cut a frame: fx owes it bytes.
      expect(await waitForCondition(() => mostOwedSince(ask.trace(), stoppedAt) > 0, TIMEOUT)).toBe(true);
      process.kill(ask.serverPid, "SIGCONT");
      stopped = false;
      const exit = await waitForFileState(ask.files.exit, (state) => state !== null && state.trim() !== "", {
        timeoutMs: TIMEOUT * 2,
        describe: "fx ask's exit status",
      });
      expect(exit?.trim()).toBe("0");
      expect(readFileSync(ask.files.stderr, "utf8")).toBe("");
      // The shell writes the marker after fx's last byte, through the same
      // terminal, so tmux has every row once it shows.
      await ask.session.waitForText("__FX_EXIT_0__", TIMEOUT);
      expect(rowsShown(await ask.session.captureFullScrollback())).toEqual(Array.from({ length: ROWS }, (_, i) => i + 1));
    } finally {
      if (stopped) process.kill(ask.serverPid, "SIGCONT");
    }
  }, TIMEOUT * 4);

  // A resize after a stopped terminal read again the frame it had cut: fx
  // ask sends what it owes first, and the next frame splits at the last
  // finished row at the new size. A terminal that resizes before
  // it reads a frame already in flight still lands that frame's rows at the
  // old row numbers, which no choice of fx's can undo; only frames that
  // never draw finished rows at fixed rows would.
  test("a resize after the stopped terminal took its cut frame keeps every row once and in order", async () => {
    const maxBeforeResize = 2000;
    const afterResizeRows = 200;
    const ask = await startBusyAsk({ held: true, rows: maxBeforeResize + afterResizeRows });
    const reply = ask.held!;
    let stopped = false;
    try {
      writeFileSync(ask.files.go, "");
      reply.send(rowChunks(1, 20)[0]!);
      expect(await waitForCondition(() => /\[frame_commit\] wire_frame /.test(ask.trace()), TIMEOUT)).toBe(true);
      stoppedServers.push(ask.serverPid);
      const { stoppedAt } = await stopBusyReader(ask.serverPid, ask.trace, SCOPES);
      stopped = true;
      // Send chunks until the stopped terminal's PTY buffer actually backs up
      // (a diffed scroll frame is much smaller than a full repaint, so 180 rows
      // can fit inside Linux's kernel PTY buffer without hitting WouldBlock).
      let sentBeforeResize = 20;
      while (sentBeforeResize < maxBeforeResize && mostOwedSince(ask.trace(), stoppedAt) === 0) {
        const nextEnd = Math.min(sentBeforeResize + 200, maxBeforeResize);
        for (const chunk of rowChunks(sentBeforeResize + 1, nextEnd)) reply.send(chunk);
        sentBeforeResize = nextEnd;
        await waitForCondition(() => mostOwedSince(ask.trace(), stoppedAt) > 0, 500);
      }
      expect(await waitForCondition(() => mostOwedSince(ask.trace(), stoppedAt) > 0, TIMEOUT)).toBe(true);
      process.kill(ask.serverPid, "SIGCONT");
      stopped = false;
      // The terminal read the last frame before the window changes: fx owes
      // it nothing, and the screen shows the last row that frame drew.
      expect(await waitForCondition(() => !owesTerminal(ask.trace()), TIMEOUT)).toBe(true);
      await ask.session.waitForText(busyRow(sentBeforeResize), TIMEOUT);
      await ask.session.resizeWindow(60, 14);
      const totalRows = sentBeforeResize + afterResizeRows;
      for (const chunk of rowChunks(sentBeforeResize + 1, totalRows)) reply.send(chunk);
      reply.end();
      const exit = await waitForFileState(ask.files.exit, (state) => state !== null && state.trim() !== "", {
        timeoutMs: TIMEOUT * 2,
        describe: "fx ask's exit status",
      });
      expect(exit?.trim()).toBe("0");
      expect(readFileSync(ask.files.stderr, "utf8")).toBe("");
      await ask.session.waitForText("__FX_EXIT_0__", TIMEOUT);
      expect(rowsShown(await ask.session.captureFullScrollback())).toEqual(Array.from({ length: totalRows }, (_, i) => i + 1));
    } finally {
      if (stopped) process.kill(ask.serverPid, "SIGCONT");
    }
  }, TIMEOUT * 4);

  test("answers to fx ask's startup probe that come after it gave up are not echoed into its output or left for the shell", async () => {
    // The terminal is stopped before fx ask starts, so the probe gives up
    // before any answer comes, and the terminal answers once it reads again.
    const ask = await waitingOnStoppedTerminal({ readLeftover: true });
    process.kill(ask.serverPid, "SIGCONT");
    const exit = await waitForFileState(ask.files.exit, (state) => state !== null && state.trim() !== "", {
      timeoutMs: TIMEOUT * 2,
      describe: "fx ask's exit status",
    });
    expect(exit?.trim()).toBe("0");
    expect(readFileSync(ask.files.stderr, "utf8")).toBe("");
    await ask.session.waitForText("__FX_EXIT_0__", TIMEOUT);
    const scrollback = await ask.session.captureFullScrollback();
    // The pty echoes an escape as `^[`; no answer shows in fx's output.
    expect(scrollback).not.toContain("^[");
    expect(scrollback).not.toMatch(/\[\?[0-9;]*c|\[[0-9]+;[0-9]+R|\]11;rgb/);
    expect(rowsShown(scrollback)).toEqual(Array.from({ length: ROWS }, (_, i) => i + 1));
    // The shell reads none of the answers. Keys typed around them have
    // tests of their own below.
    expect(LEFTOVER.exec(scrollback)?.[1]).toBe("");
    // fx ask held the quiet mode for the answers and read them at its end.
    expect(ask.trace()).toContain("[ask] late probe answers owed");
    expect(ask.trace()).toContain("[ask] late probe answers read at=finish");
    expect(ask.trace()).not.toContain("late probe answers: delivery dropped");
  }, TIMEOUT * 4);

  test("answers the startup probe gave up on are read before an outside prompt, so the prompt reads only the person's answer", async () => {
    const ask = await startBusyAsk({ prompt: true, readLeftover: true });
    let stopped = true;
    stopServer(ask.serverPid);
    try {
      writeFileSync(ask.files.go, "");
      // fx draws its first frame only after the probe gave up.
      expect(await waitForCondition(() => /\[frame_commit\]/.test(ask.trace()), TIMEOUT)).toBe(true);
      process.kill(ask.serverPid, "SIGCONT");
      stopped = false;
      await ask.session.waitForText("Approve? [y/N]", TIMEOUT);
      await ask.session.sendText("y");
      const exit = await waitForFileState(ask.files.exit, (state) => state !== null && state.trim() !== "", {
        timeoutMs: TIMEOUT * 2,
        describe: "fx ask's exit status",
      });
      expect(exit?.trim()).toBe("0");
      await ask.session.waitForText("__FX_EXIT_0__", TIMEOUT);
      const scrollback = await ask.session.captureFullScrollback();
      // The prompt read "y", so the command ran.
      expect(existsSync(ask.files.approved)).toBe(true);
      expect(scrollback).toContain("Approve? [y/N] y");
      expect(scrollback).not.toContain("^[");
      const left = LEFTOVER.exec(scrollback)?.[1];
      expect(left).toBeDefined();
      expect(left!.match(/../g) ?? []).not.toContain("1b");
      expect(ask.trace()).toContain("[ask] late probe answers read at=outside_prompt");
    } finally {
      if (stopped) process.kill(ask.serverPid, "SIGCONT");
    }
  }, TIMEOUT * 4);

  test("with every probe answer in time, fx ask reads no input and leaves the terminal's mode as it found it", async () => {
    const ask = await startBusyAsk({ readLeftover: true, modeCheck: true });
    writeFileSync(ask.files.go, "");
    await ask.session.waitForText("busy-row-", TIMEOUT);
    // Keys typed during the reply stay for the shell, as before.
    await ask.session.sendLiteralText("zq");
    const exit = await waitForFileState(ask.files.exit, (state) => state !== null && state.trim() !== "", {
      timeoutMs: TIMEOUT * 2,
      describe: "fx ask's exit status",
    });
    expect(exit?.trim()).toBe("0");
    await ask.session.waitForText("__FX_EXIT_0__", TIMEOUT);
    const scrollback = await ask.session.captureFullScrollback();
    const modeBefore = readFileSync(ask.files.modeBefore, "utf8").trim();
    const modeAfter = readFileSync(ask.files.modeAfter, "utf8").trim();
    expect(modeBefore).not.toBe("");
    expect(terminalModeWithoutPendin(modeAfter)).toBe(terminalModeWithoutPendin(modeBefore));
    // No answer was owed, so fx ask held no mode and read nothing at its end.
    expect(ask.trace()).not.toContain("late probe answers");
    const left = LEFTOVER.exec(scrollback)?.[1];
    expect((left!.match(/../g) ?? []).join(" ")).toContain("7a 71");
  }, TIMEOUT * 4);

  test("Ctrl+C while fx ask waits for a terminal that never reads again ends fx ask at once", async () => {
    const ask = await waitingOnStoppedTerminal();
    try {
      // The terminal driver sends a Ctrl+C as SIGINT; the stopped terminal
      // cannot read the key itself.
      process.kill(ask.pid, "SIGINT");
      expect(await waitForCondition(() => ended(ask.pid), 5_000)).toBe(true);
      const exit = await waitForFileState(ask.files.exit, (state) => state !== null && state.trim() !== "", { timeoutMs: 5_000, describe: "fx ask's exit status" });
      expect(exit?.trim()).toBe("130");
      expect(ask.trace()).toContain("[ask] wait for the terminal ended by a cancel");
      // The stopped terminal never answered the probe; the Ctrl+C skips the
      // wait for its answers.
      expect(ask.trace()).toContain("[ask] late probe answers owed");
      expect(ask.trace()).toMatch(/\[ask\] late probe answers not read at=(finish: a cancel stopped the read|teardown)/);
    } finally {
      process.kill(ask.serverPid, "SIGCONT");
    }
  }, TIMEOUT * 2);

  test("a terminal that hangs up while fx ask waits for it ends fx ask at once", async () => {
    const ask = await waitingOnStoppedTerminal();
    // The terminal's reader dies: its pty goes away, as a closed window's does.
    process.kill(ask.serverPid, "SIGKILL");
    expect(await waitForCondition(() => ended(ask.pid), 5_000)).toBe(true);
  }, TIMEOUT * 2);

  test("Ctrl+Z while fx ask owes a stopped terminal bytes stops fx ask at once, and fg ends the reply", async () => {
    const ask = await startBusyAsk({ jobControl: true, held: true });
    const reply = ask.held!;
    let stopped = false;
    try {
      // fx ask starts on a terminal that reads, so its startup probe gets
      // its answers before the stop.
      writeFileSync(ask.files.go, "");
      reply.send(rowChunks(1, 20)[0]!);
      expect(await waitForCondition(() => /\[frame_commit\] wire_frame /.test(ask.trace()), TIMEOUT)).toBe(true);
      stoppedServers.push(ask.serverPid);
      await stopBusyReader(ask.serverPid, ask.trace, SCOPES);
      stopped = true;
      for (const chunk of rowChunks(21, ROWS)) reply.send(chunk);
      expect(await waitForCondition(() => owesTerminal(ask.trace()), TIMEOUT)).toBe(true);
      const pid = await ask.fxPid();
      // The terminal driver sends a Ctrl+Z as SIGTSTP to the foreground job.
      process.kill(pid, "SIGTSTP");
      expect(await waitForCondition(() => processState(pid).startsWith("T"), 5_000)).toBe(true);
      process.kill(ask.serverPid, "SIGCONT");
      stopped = false;
      reply.end();
      // The shell took its job back when fx ask stopped. Its prompt can be
      // lost, since the terminal it shares with fx ask does not wait
      // (O_NONBLOCK) and was full; the typed line waits in the terminal
      // until the shell reads it, and the stopped fx ask reads nothing.
      await ask.session.sendText(`fg; echo "__FX_EXIT_$?__"`);
      await ask.session.waitForText("__FX_EXIT_0__", TIMEOUT * 2);
      expect(readFileSync(ask.files.stderr, "utf8")).toBe("");
    } finally {
      if (stopped) process.kill(ask.serverPid, "SIGCONT");
    }
  }, TIMEOUT * 4);

  /// Fills the input of the stopped terminal, which its reader takes once it
  /// reads again, with NUL bytes, which a terminal shows as nothing, so the
  /// next write of fx ask takes no byte, whatever the kernel's buffer holds.
  /// One byte each, so a short write never splits a sequence.
  function fillStoppedTerminal(tty: string) {
    // Bun's own writes wait out EAGAIN, so perl writes until the terminal
    // refuses. The kernel then moves bytes on to the line discipline's own
    // buffer, which frees room again, so it fills until a round writes none.
    const fill = "use Fcntl; sysopen(my $t, $ARGV[0], O_WRONLY | O_NONBLOCK | O_NOCTTY) or die $!; my $z = \"\\0\" x 4096; my $wrote; do { $wrote = 0; while (defined(my $n = syswrite($t, $z))) { $wrote += $n; } $!{EAGAIN} or die $!; select(undef, undef, undef, 0.1); } while ($wrote > 0);";
    execFileSync("/usr/bin/perl", ["-e", fill, tty], { timeout: 10_000 });
  }

  /// Ctrl+Z stops fx ask while its stopped terminal took only the reply's
  /// first `before` rows, and `fg` continues it once the terminal reads
  /// again: every row of the reply must show once, in order, and fx ask
  /// exits 0. With `fill`, the terminal takes no byte after
  /// those rows.
  async function ctrlZWhileOwed(options: { rows: number; height: number; before: number; fill: boolean }) {
    const ask = await startBusyAsk({ jobControl: true, held: true, rows: options.rows, height: options.height });
    const reply = ask.held!;
    let stopped = false;
    try {
      // tmux answers no command while it is stopped.
      const tty = ask.session.run(["display-message", "-p", "#{pane_tty}"], { encoding: "utf8" }).trim();
      writeFileSync(ask.files.go, "");
      reply.send(rowChunks(1, options.before).join(""));
      await ask.session.waitForText(busyRow(options.before), TIMEOUT);
      stoppedServers.push(ask.serverPid);
      await stopBusyReader(ask.serverPid, ask.trace, SCOPES);
      stopped = true;
      if (options.fill) fillStoppedTerminal(tty);
      reply.send(rowChunks(options.before + 1, options.rows).join(""));
      expect(await waitForCondition(() => owesTerminal(ask.trace()), TIMEOUT)).toBe(true);
      const pid = await ask.fxPid();
      process.kill(pid, "SIGTSTP");
      expect(await waitForCondition(() => processState(pid).startsWith("T"), 5_000)).toBe(true);
      process.kill(ask.serverPid, "SIGCONT");
      stopped = false;
      reply.end();
      await ask.session.sendText(`fg; echo "__FX_EXIT_$?__"`);
      await ask.session.waitForText("__FX_EXIT_0__", TIMEOUT * 2);
      expect(readFileSync(ask.files.stderr, "utf8")).toBe("");
      expect(rowsShown(await ask.session.captureFullScrollback())).toEqual(Array.from({ length: options.rows }, (_, i) => i + 1));
    } finally {
      if (stopped) process.kill(ask.serverPid, "SIGCONT");
    }
  }

  test("Ctrl+Z while fx ask owes a stopped terminal most of a 600-row reply: fg shows every row once", async () => {
    await ctrlZWhileOwed({ rows: 600, height: 20, before: 20, fill: false });
  }, TIMEOUT * 4);

  test("Ctrl+Z while fx ask owes a stopped terminal fewer rows than the screen holds: fg shows each row once", async () => {
    // The 24 rows the terminal lacks fit on its 30-row screen, so the
    // screen after `fg` starts at the first of them, not at the reply's
    // last 30 rows, which would show rows 31 to 36 twice.
    await ctrlZWhileOwed({ rows: 60, height: 30, before: 36, fill: true });
  }, TIMEOUT * 4);

  test("a long reply that comes in one piece to a stopped terminal after an answered approval prompt shows every row once", async () => {
    const ask = await startBusyAsk({ prompt: true, rows: 600, held: true, ownStdout: true });
    const reply = ask.held!;
    const tty = ask.session.run(["display-message", "-p", "#{pane_tty}"], { encoding: "utf8" }).trim();
    writeFileSync(ask.files.go, "");
    await ask.session.waitForText("Approve? [y/N]", TIMEOUT);
    await ask.session.sendText("y");
    expect(await waitForCondition(() => /presentation restarts .*outside prompt/.test(ask.trace()), TIMEOUT)).toBe(true);
    stoppedServers.push(ask.serverPid);
    await stopBusyReader(ask.serverPid, ask.trace, SCOPES);
    fillStoppedTerminal(tty);
    reply.send(rowChunks(1, 600).join(""));
    reply.end();
    expect(await waitForCondition(() => owesTerminal(ask.trace()), TIMEOUT)).toBe(true);
    process.kill(ask.serverPid, "SIGCONT");
    const exit = await waitForFileState(ask.files.exit, (state) => state !== null && state.trim() !== "", {
      timeoutMs: TIMEOUT * 2,
      describe: "fx ask's exit status",
    });
    expect(exit?.trim()).toBe("0");
    await ask.session.waitForText("__FX_EXIT_0__", TIMEOUT);
    const scrollback = await ask.session.captureFullScrollback();
    expect(scrollback).toContain("Approve? [y/N] y");
    expect(rowsShown(scrollback)).toEqual(Array.from({ length: 600 }, (_, i) => i + 1));
  }, TIMEOUT * 4);

  test("a terminal opened through /dev/tty that hangs up while fx ask waits for room ends fx ask at once", async () => {
    // stdout opens /dev/tty again, which macOS's poll cannot watch.
    const ask = await startBusyAsk({ prompt: true, rows: 600, held: true, ownStdout: true });
    const reply = ask.held!;
    const tty = ask.session.run(["display-message", "-p", "#{pane_tty}"], { encoding: "utf8" }).trim();
    writeFileSync(ask.files.go, "");
    await ask.session.waitForText("Approve? [y/N]", TIMEOUT);
    await ask.session.sendText("y");
    expect(await waitForCondition(() => /presentation restarts .*outside prompt/.test(ask.trace()), TIMEOUT)).toBe(true);
    stoppedServers.push(ask.serverPid);
    await stopBusyReader(ask.serverPid, ask.trace, SCOPES);
    fillStoppedTerminal(tty);
    reply.send(rowChunks(1, 600).join(""));
    reply.end();
    expect(await waitForCondition(() => owesTerminal(ask.trace()), TIMEOUT)).toBe(true);
    const pid = await ask.fxPid();
    expect(await waitForCondition(() => ask.trace().includes("[ask] room wait started"), TIMEOUT)).toBe(true);
    // fx ask sleeps in the wait until the terminal takes bytes: a wait that
    // ended at once traces its end first, and a wait that spins never sleeps.
    const roomWaitEnded = () => ask.trace().includes("[ask] room wait ended");
    expect(await waitForCondition(() => processState(pid).startsWith("S") && !roomWaitEnded(), TIMEOUT)).toBe(true);
    expect(roomWaitEnded()).toBe(false);
    // The terminal's reader dies: its pty goes away, as a closed window's does.
    process.kill(ask.serverPid, "SIGKILL");
    expect(await waitForCondition(() => ended(pid), 5_000)).toBe(true);
  }, TIMEOUT * 4);
});

// fx ask on a terminal this test plays. The late probe
// answers are taken only as whole deliveries of owed replies, so a reply
// forged inside pasted text never leaves the paste's tail for a prompt, and
// a paste never approves by itself.
describe("fx ask's late probe answers and pasted text", () => {
  const ptys: PtySession[] = [];
  afterEach(async () => {
    for (const pty of ptys.splice(0)) await pty.dispose();
  });

  test("assistant file links resolve a source location without changing the label", async () => {
    const { root, home, workspace } = createShortRoot();
    const folder = "packages/next/src/server/route-modules";
    const path = `${folder}/route-module.ts`;
    mkdirSync(join(workspace, folder), { recursive: true });
    writeFileSync(join(workspace, path), "\n".repeat(899));
    writeFileSync(join(workspace, "a #%é.ts"), "");
    writeFileSync(join(workspace, "run.command"), "");
    writeFileSync(join(root, "outside.ts"), "");
    symlinkSync("../outside.ts", join(workspace, "escape.ts"));
    symlinkSync("run.command", join(workspace, "alias.ts"));
    const gateway = startFakeGateway([fakeGatewayFinalText(
      `[RouteModule.prepare()](${path}#L899) [column](${path}:42:8) [range](${path}#L42-L58)\n` +
      `[absolute](${workspace}/${path}) [uri](file://${workspace}/${path}#L7)\n` +
      "[spaces](<a #%é.ts>) [encoded](a%20%23%25%C3%A9.ts#L5)\n" +
      "[unsafe](alias.ts) [escape](escape.ts) [missing](missing.ts) [web](https://example.com/#L42)",
    )]);
    gateways.push(gateway);
    const dir = join(root, "pty");
    mkdirSync(dir);
    const pty = await PtySession.launch({
      bin: FX_BIN, args: ["ask", "--no-save", "show links"], cwd: workspace, dir,
      env: ptyAskEnv(home, gateway, join(root, "trace.log")),
    });
    ptys.push(pty);
    await answerProbe(pty);
    await exitsZero(pty);
    const output = pty.output();
    expect(output).toContain("RouteModule.prepare()");
    const targets = [...output.matchAll(/\x1b\]8;[^;]*;([^\x1b\x07]+)/g)].map(match => match[1]);
    const file = `file://${workspace}/${path}`;
    const special = `file://${workspace}/a%20%23%25%C3%A9.ts`;
    expect(new Set(targets)).toEqual(new Set([
      `${file}#899`, `${file}#42:8`, `${file}#42`, file, `${file}#7`,
      special, `${special}#5`, "https://example.com/#L42",
    ]));
    expect(output).toContain("alias.ts");
    expect(output).toContain("missing.ts");
  }, TIMEOUT);

  test("assistant file links survive a saved reply, restart and terminal resize", async () => {
    const { root, home, workspace } = createShortRoot();
    writeFileSync(join(workspace, "app.ts"), "// source line\n".repeat(60));
    const reply = "[jump](app.ts:42:8) [range](app.ts#L42-L58)";
    const gateway = startFakeGateway([fakeGatewayFinalText(reply)]);
    gateways.push(gateway);
    const options = { cwd: workspace, env: gatewayEnv(home, gateway) };
    const result = await runFx(["ask", "--json", "show links"], options);
    expect(result.code, result.stderr).toBe(0);
    const saved = JSON.parse(result.stdout);
    expect(saved.output).toContain(reply);
    const dir = join(root, "pty");
    mkdirSync(dir);
    const pty = await PtySession.launch({
      bin: FX_BIN, args: ["--resume", saved.session_id], cwd: workspace, dir,
      env: { ...ptyAskEnv(home, gateway, join(root, "trace.log")), TERM_PROGRAM: "vscode" },
    });
    ptys.push(pty);
    const file = `file://${workspace}/app.ts`;
    const linked = (text: string) => text.includes(`${file}#42:8`) && text.includes(`${file}#42:1-58.1`);
    expect(await pty.waitForOutput(linked, TIMEOUT)).toBe(true);
    const before = pty.output().length;
    pty.resize(48, 20);
    // The PTY is not the controlling terminal, so also send the resize notification.
    process.kill(pty.pid, "SIGWINCH");
    expect(await pty.waitForOutput(output => linked(output.slice(before)), TIMEOUT)).toBe(true);
    const full = pty.output().length;
    pty.write("\x0f");
    expect(await pty.waitForOutput(output => linked(output.slice(full)), TIMEOUT)).toBe(true);
    pty.write("\x1b");
    expect(await pty.waitForOutput(output => output.slice(full).includes("\x1b[?1049l"), TIMEOUT)).toBe(true);
    pty.write("\x04");
    await exitsZero(pty);
  }, TIMEOUT * 3);

  /// The environment of fx ask on a test terminal: only these names reach it.
  function ptyAskEnv(home: string, gateway: ReturnType<typeof startFakeGateway>, trace: string): Record<string, string> {
    const env: Record<string, string> = {
      PATH: "/usr/bin:/bin",
      TERM: "xterm-256color",
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      FX_TRACE_LOG: trace,
      FX_TRACE_SCOPES: "ask,cli_ask,decision",
    };
    // The settings' permission mode decides.
    for (const [name, value] of Object.entries(gatewayEnv(home, gateway))) {
      if (value !== undefined && name !== "FX_PERMISSION_MODE") env[name] = value;
    }
    return env;
  }

  /// After fx ask ends, prints what waits in the terminal's input as hex
  /// between `__LEFT_[` and `]__`, with echo off for the read.
  const LEFT_IN_INPUT = `old=$(stty -g); stty -icanon -echo min 0 time 5; left=$(dd bs=256 count=1 2>/dev/null | od -An -tx1 | tr -d ' \\n'); stty "$old"; printf '\\n__LEFT_[%s]__\\n' "$left"`;
  const LEFT = /__LEFT_\[([0-9a-f]*)\]__/;

  /// Starts fx ask on a test terminal. Its first model reply waits until the
  /// test calls `release`, so the test can put bytes in the terminal's input
  /// before fx asks anything.
  async function startOnTestTerminal(options: { mcp?: boolean; replyOnly?: boolean; firstChoice?: boolean; printStatus?: boolean } = {}) {
    const { root, home, workspace } = createShortRoot();
    const files = { trace: join(root, "trace.log"), approved: join(root, "approved"), mcpLog: join(root, "elicit.log") };
    mkdirSync(join(home, ".fx"), { recursive: true });
    // With `mcp`, fx asks only the server's questions: its tool needs no approval.
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ permission_mode: options.mcp ? "full-access" : "ask", sandbox: "none" }));
    let release!: () => void;
    const released = new Promise<void>((resolve) => {
      release = resolve;
    });
    const replies: Parameters<typeof startFakeGateway>[0] = [];
    if (options.mcp) {
      writeFileSync(
        join(home, ".fx", "mcp.json"),
        JSON.stringify({
          mcp: {
            elicit2025: {
              type: "local",
              command: [process.execPath, join(import.meta.dirname, "fixtures", "mcp-elicit-2025-stdio.mjs")],
              enabled: true,
              // The tool's result waits until both questions had time to be answered.
              environment: {
                FX_MCP_ELICIT_LOG: files.mcpLog,
                FX_MCP_ELICIT_SLOW_MS: "6000",
                ...(options.firstChoice ? { FX_MCP_ELICIT_FIRST_CHOICE: "1" } : {}),
              },
            },
          },
        }),
      );
      replies.push(fakeGatewayToolCall("select_mcp", "toolbox", { open: "mcp_elicit2025_ask_twice" }));
      replies.push(async () => {
        await released;
        return fakeGatewayToolCall("call_mcp", "toolbox", { run: "mcp_elicit2025_ask_twice", arguments: {} });
      });
    } else if (!options.replyOnly) {
      replies.push(async () => {
        await released;
        return fakeShellRun("approve_shell", `touch ${shellQuote(files.approved)}`);
      });
    }
    replies.push(
      options.replyOnly
        ? async () => {
            await released;
            return fakeGatewayFinalText("Done.\n");
          }
        : fakeGatewayFinalText("Done.\n"),
    );
    const gateway = startFakeGateway(replies);
    gateways.push(gateway);
    const dir = join(root, "pty");
    mkdirSync(dir);
    // fx ask asks a server's questions only when stderr is a terminal too.
    // With `replyOnly`, a shell reads what fx left in the terminal's input
    // once it ends, as the next command would.
    const shellScript = options.mcp
      ? 'exec "$0" ask --no-save "do the task" 2>&1'
      : options.replyOnly
        ? `"$0" ask --no-save "do the task"; status=$?; ${LEFT_IN_INPUT}${options.printStatus ? "; printf '__STATUS_[%s]__\\n' \"$status\"" : ""}`
        : null;
    const pty = await PtySession.launch({
      bin: shellScript === null ? FX_BIN : "/bin/sh",
      args: shellScript === null ? ["ask", "--no-save", "do the task"] : ["-c", shellScript, FX_BIN],
      env: ptyAskEnv(home, gateway, files.trace),
      cwd: workspace,
      dir,
    });
    ptys.push(pty);
    const trace = () => (existsSync(files.trace) ? readFileSync(files.trace, "utf8") : "");
    return { pty, files, trace, release };
  }

  /// The late answers a terminal sends for the questions fx ask's probe asked.
  function lateAnswers(asked: string): string {
    let answer = "";
    if (asked.includes("\x1b]11;?")) answer += "\x1b]11;rgb:0000/0000/0000\x1b\\";
    if (asked.includes("\x1b[c")) answer += "\x1b[?62;22c";
    return `${answer}\x1b[1;1R`;
  }

  /// Waits until fx ask's probe gave up with its answers owed: the test
  /// terminal never answers it.
  async function probeGaveUp(trace: () => string) {
    expect(await waitForCondition(() => trace().includes("[ask] late probe answers owed"), TIMEOUT)).toBe(true);
  }

  /// Answers fx ask's probe at once, as a terminal does, so no answer is owed.
  async function answerProbe(pty: PtySession) {
    expect(await pty.waitForOutput((output) => output.includes("\x1b[6n"), TIMEOUT)).toBe(true);
    pty.write(lateAnswers(pty.output()));
  }

  /// Whether fx has bracketed paste mode on now, as the terminal knows it.
  function pasteModeOn(output: string): boolean {
    return output.lastIndexOf("\x1b[?2004h") > output.lastIndexOf("\x1b[?2004l");
  }

  /// Pastes `text` as a terminal does: between markers only while fx has
  /// bracketed paste mode on.
  function paste(pty: PtySession, text: string) {
    pty.write(pasteModeOn(pty.output()) ? `\x1b[200~${text}\x1b[201~` : text);
  }

  async function exitsZero(pty: PtySession) {
    const exit = await pty.waitForExit(TIMEOUT);
    expect(exit).toEqual({ code: 0, signal: null });
  }

  // A resize splits fx ask's live area without a question to the terminal,
  // so it reads no input: a paste that started before it keeps its start
  // marker for the paste guard, and a "y" in the paste's late rest answers
  // no question.
  test("a paste that starts before a resize and ends after the approval prompt shows approves nothing", async () => {
    const ask = await startOnTestTerminal();
    await answerProbe(ask.pty);
    // The header comes after the startup probe's read, so the paste reaches
    // no probe.
    expect(await ask.pty.waitForOutput((output) => output.includes("fx ask --help"), TIMEOUT)).toBe(true);
    ask.pty.write("\x1b[200~pasted words ");
    ask.pty.resize(60, 20);
    ask.release();
    expect(await waitForCondition(() => ask.pty.stderr().includes("Approve? [y/N]"), TIMEOUT)).toBe(true);
    ask.pty.write("y\r\x1b[201~");
    await pressEnterAtLineWait(ask.pty);
    await exitsZero(ask.pty);
    expect(existsSync(ask.files.approved)).toBe(false);
    // The only cursor questions are the startup probe's and the one after
    // the prompt: the resize asked none.
    expect(ask.pty.output().split("\x1b[6n").length - 1).toBe(2);
  });

  const OPEN_LINE_NOTICE = "Waiting for the end of a line before fx exits. Press enter to go on.";

  /// A paste's end marker may be forged, so fx ask reads the line after the
  /// last one it read to its end before it exits: waits
  /// until fx says so, then presses Enter.
  async function pressEnterAtLineWait(pty: PtySession) {
    expect(await pty.waitForOutput((output) => output.includes(OPEN_LINE_NOTICE), TIMEOUT)).toBe(true);
    pty.write("\r");
  }

  for (const [name, pasted] of [
    ["pasted text", "no thanks\x1b[1;1Ry\r"],
    ["a bracketed paste", "\x1b[200~no thanks\x1b[1;1Ry\r\x1b[201~"],
  ] as const) {
    test(`a cursor report forged in ${name} before the approval prompt does not approve, and no byte of it is left to answer`, async () => {
      const ask = await startOnTestTerminal();
      await probeGaveUp(ask.trace);
      ask.pty.write(pasted);
      ask.release();
      expect(await waitForCondition(() => ask.pty.stderr().includes("Approve? [y/N]"), TIMEOUT)).toBe(true);
      ask.pty.write("n\r");
      await exitsZero(ask.pty);
      // The prompt read only the "n" typed after it showed.
      expect(existsSync(ask.files.approved)).toBe(false);
      // The paste was one delivery with other bytes than owed replies, so
      // the late-answer read dropped all of it and took no answer from it.
      expect(ask.trace()).toContain(`[ask] late probe answers: delivery dropped bytes=${Buffer.byteLength(pasted)} reason=not only owed replies`);
      expect(ask.trace()).not.toContain("late probe answers read at=");
    }, TIMEOUT * 3);
  }

  test("a cursor report forged in pasted text before an MCP question does not answer it", async () => {
    const ask = await startOnTestTerminal({ mcp: true });
    await probeGaveUp(ask.trace);
    ask.pty.write("x\x1b[1;1Rmallory\r");
    ask.release();
    const count = (needle: string) => ask.pty.output().split(needle).length - 1;
    expect(await ask.pty.waitForOutput(() => count("Enter a value:") >= 1, MCP_TIMEOUT)).toBe(true);
    // The question waits for an answer: no byte of the paste answered it.
    expect(await ask.pty.waitForQuietOutput(500, TIMEOUT)).toBe(true);
    expect(ask.pty.output()).not.toContain("mallory");
    for (const [answer, nth] of [["alice", 1], ["bob", 2]] as const) {
      if (nth > 1) expect(await ask.pty.waitForOutput(() => count("Enter a value:") >= nth, MCP_TIMEOUT)).toBe(true);
      ask.pty.write(`${answer}\r`);
      expect(await ask.pty.waitForOutput(() => count("Choose a number or enter a value:") >= nth, MCP_TIMEOUT)).toBe(true);
      ask.pty.write("1\r");
    }
    await exitsZero(ask.pty);
    const log = readFileSync(ask.files.mcpLog, "utf8");
    expect(log).toContain('GOT_ELICIT_1_REPLY action=accept content={"name":"alice"}');
    expect(log).toContain('GOT_ELICIT_2_REPLY action=accept content={"name":"bob"}');
    expect(log).not.toContain("mallory");
  }, MCP_TIMEOUT * 2);

  test("late probe answers that come as their own delivery are read before the approval prompt", async () => {
    const ask = await startOnTestTerminal();
    await probeGaveUp(ask.trace);
    // The terminal answers late, in one delivery, as a terminal that read
    // the probe's questions after its deadline does.
    ask.pty.write(lateAnswers(ask.pty.output()));
    ask.release();
    expect(await waitForCondition(() => ask.pty.stderr().includes("Approve? [y/N]"), TIMEOUT)).toBe(true);
    ask.pty.write("y\r");
    await exitsZero(ask.pty);
    expect(existsSync(ask.files.approved)).toBe(true);
    expect(ask.trace()).toContain("[ask] late probe answers read at=outside_prompt");
    expect(ask.trace()).not.toContain("late probe answers: delivery dropped");
  }, TIMEOUT * 3);

  test("keys sent after fx ask took its late probe answers reach the shell", async () => {
    const ask = await startOnTestTerminal({ replyOnly: true });
    await probeGaveUp(ask.trace);
    ask.pty.write(lateAnswers(ask.pty.output()));
    ask.release();
    expect(await waitForCondition(() => ask.trace().includes("[ask] late probe answers read at=finish"), TIMEOUT)).toBe(true);
    ask.pty.write("zq");
    expect(await ask.pty.waitForOutput((output) => LEFT.test(output), TIMEOUT)).toBe(true);
    expect(LEFT.exec(ask.pty.output())?.[1]).toBe("7a71");
    expect(ask.trace()).not.toContain("late probe answers: delivery dropped");
  }, TIMEOUT * 3);

  test("keys that come in the same delivery as the late probe answers are dropped with them, and the drop is traced by count", async () => {
    const ask = await startOnTestTerminal({ replyOnly: true });
    await probeGaveUp(ask.trace);
    const delivery = `${lateAnswers(ask.pty.output())}zq`;
    ask.pty.write(delivery);
    ask.release();
    expect(await ask.pty.waitForOutput((output) => LEFT.test(output), TIMEOUT)).toBe(true);
    expect(LEFT.exec(ask.pty.output())?.[1]).toBe("");
    expect(ask.trace()).toContain(`[ask] late probe answers: delivery dropped bytes=${Buffer.byteLength(delivery)} reason=not only owed replies`);
    expect(ask.trace()).not.toContain("late probe answers read at=");
  }, TIMEOUT * 3);

  test("a cursor answer behind a late background reply and a long device attributes reply still reaches the probe, so no answer stays owed and keys reach the shell", async () => {
    const ask = await startOnTestTerminal({ replyOnly: true });
    expect(await ask.pty.waitForOutput((output) => output.includes("\x1b[6n"), TIMEOUT)).toBe(true);
    // 25 and 39 bytes: together they fill a 64-byte buffer, so a probe with
    // such a fixed buffer would cut the answer behind them.
    const background = "\x1b]11;rgb:0000/0000/0000\x1b\\";
    const attributes = "\x1b[?64;1;2;4;6;9;15;16;17;18;21;22;28;9c";
    expect(background.length + attributes.length).toBe(64);
    ask.pty.write(`${background}${attributes}\x1b[1;1R`);
    expect(await ask.pty.waitForOutput((output) => output.includes("Working"), TIMEOUT)).toBe(true);
    ask.pty.write("zq");
    ask.release();
    expect(await ask.pty.waitForOutput((output) => LEFT.test(output), TIMEOUT)).toBe(true);
    expect(LEFT.exec(ask.pty.output())?.[1]).toBe("7a71");
    expect(ask.trace()).not.toContain("late probe answers owed");
  }, TIMEOUT * 3);

  test("however many keys come while the probe waits, its cursor answer behind them still reaches it, and later keys reach the shell", async () => {
    const ask = await startOnTestTerminal({ replyOnly: true });
    expect(await ask.pty.waitForOutput((output) => output.includes("\x1b[6n"), TIMEOUT)).toBe(true);
    // More bytes than the probe ever held in a fixed buffer: it keeps only
    // the escape it reads now.
    ask.pty.write(`${"x".repeat(1024)}\x1b]11;rgb:0000/0000/0000\x1b\\\x1b[?62;22c\x1b[1;1R`);
    expect(await ask.pty.waitForOutput((output) => output.includes("Working"), TIMEOUT)).toBe(true);
    ask.pty.write("zq");
    ask.release();
    expect(await ask.pty.waitForOutput((output) => LEFT.test(output), TIMEOUT)).toBe(true);
    expect(LEFT.exec(ask.pty.output())?.[1]).toBe("7a71");
    expect(ask.trace()).not.toContain("late probe answers owed");
  }, TIMEOUT * 3);

  test("a y pasted while the approval prompt waits does not approve by itself, and a typed y does", async () => {
    const ask = await startOnTestTerminal();
    await answerProbe(ask.pty);
    ask.release();
    expect(await waitForCondition(() => ask.pty.stderr().includes("Approve? [y/N]"), TIMEOUT)).toBe(true);
    // A terminal marks a paste only while fx asks for it.
    await ask.pty.waitForOutput((output) => pasteModeOn(output), 5_000);
    paste(ask.pty, "y\r");
    await pressEnterAtLineWait(ask.pty);
    await exitsZero(ask.pty);
    expect(existsSync(ask.files.approved)).toBe(false);
    expect(ask.trace()).toContain("[cli_ask] approval line came in a paste: bytes=7 counts as no");
    // fx turned the mode off when it gave the terminal back at its end.
    expect(pasteModeOn(ask.pty.output())).toBe(false);

    const typed = await startOnTestTerminal();
    await answerProbe(typed.pty);
    typed.release();
    expect(await waitForCondition(() => typed.pty.stderr().includes("Approve? [y/N]"), TIMEOUT)).toBe(true);
    typed.pty.write("y\r");
    await exitsZero(typed.pty);
    expect(existsSync(typed.files.approved)).toBe(true);
    expect(typed.trace()).not.toContain("approval line came in a paste");
  }, TIMEOUT * 4);

  test("the rest of a paste counted as no at one approval prompt does not approve the next", async () => {
    // No presentation: stdout goes to a file, the prompts stay on the terminal.
    const { root, home, workspace } = createShortRoot();
    const files = { trace: join(root, "trace.log"), first: join(root, "approved-a"), second: join(root, "approved-b"), out: join(root, "out.txt") };
    mkdirSync(join(home, ".fx"), { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ permission_mode: "ask", sandbox: "none" }));
    const gateway = startFakeGateway([
      fakeShellRun("approve_a", `touch ${shellQuote(files.first)}`),
      fakeShellRun("approve_b", `touch ${shellQuote(files.second)}`),
      fakeGatewayFinalText("Done.\n"),
    ]);
    gateways.push(gateway);
    const dir = join(root, "pty");
    mkdirSync(dir);
    const pty = await PtySession.launch({
      bin: "/bin/sh",
      args: ["-c", `"$0" ask --no-save "do the task" 2>&1 >${shellQuote(files.out)}`, FX_BIN],
      env: ptyAskEnv(home, gateway, files.trace),
      cwd: workspace,
      dir,
    });
    ptys.push(pty);
    const prompts = () => pty.output().split("Approve? [y/N]").length - 1;
    expect(await pty.waitForOutput(() => prompts() >= 1, TIMEOUT)).toBe(true);
    // A terminal marks a paste only while fx asks for it.
    await pty.waitForOutput((output) => pasteModeOn(output), 5_000);
    paste(pty, "harmless\ry\r");
    expect(await pty.waitForOutput(() => prompts() >= 2, TIMEOUT)).toBe(true);
    // Not asserted: a prompt that took the paste's "y" ran the command and
    // fx ended; the checks below say which.
    await pty.waitForQuietOutput(300, TIMEOUT);
    if (!pty.exited()) pty.write("n\r");
    await exitsZero(pty);
    expect(existsSync(files.first)).toBe(false);
    expect(existsSync(files.second)).toBe(false);
  }, TIMEOUT * 3);

  /// After a prompt showed, answers it by typing "n" unless fx already ended:
  /// a prompt that took a pasted or queued "y" ran the command and fx ended,
  /// and the test's checks say which.
  async function typeNoUnlessEnded(pty: PtySession) {
    await pty.waitForQuietOutput(300, TIMEOUT);
    if (!pty.exited()) pty.write("n\r");
  }

  test("a y pasted while fx ask works, before the approval prompt shows, does not approve", async () => {
    const ask = await startOnTestTerminal();
    await answerProbe(ask.pty);
    expect(await ask.pty.waitForOutput((output) => output.includes("Working"), TIMEOUT)).toBe(true);
    // Made before the person saw the prompt.
    paste(ask.pty, "y\r");
    ask.release();
    expect(await waitForCondition(() => ask.pty.stderr().includes("Approve? [y/N]") || ask.pty.exited() !== null, TIMEOUT)).toBe(true);
    await typeNoUnlessEnded(ask.pty);
    await exitsZero(ask.pty);
    expect(existsSync(ask.files.approved)).toBe(false);
  }, TIMEOUT * 3);

  test("a choice typed while fx ask works answers no MCP yes/no question that shows later", async () => {
    const ask = await startOnTestTerminal({ mcp: true, firstChoice: true });
    await answerProbe(ask.pty);
    expect(await ask.pty.waitForOutput((output) => output.includes("Working"), TIMEOUT)).toBe(true);
    // Typed before the person saw the question.
    ask.pty.write("1\r");
    ask.release();
    expect(await ask.pty.waitForOutput((output) => output.includes("Choose a number or enter a value:"), MCP_TIMEOUT)).toBe(true);
    await ask.pty.waitForQuietOutput(500, MCP_TIMEOUT);
    // The server writes its log at its first reply.
    expect(existsSync(ask.files.mcpLog) ? readFileSync(ask.files.mcpLog, "utf8") : "").not.toContain("GOT_ELICIT_1_REPLY");
    expect(ask.trace()).toContain("[decision] decision input dropped bytes=2 reason=before a choice");
    process.kill(ask.pty.pid, "SIGTERM");
    await ask.pty.waitForExit(TIMEOUT);
  }, MCP_TIMEOUT * 2);

  test("a bracketed paste that pauses after its first line approves no later prompt, with no presentation", async () => {
    // No presentation: stdout goes to a file, the prompts stay on the terminal.
    const { root, home, workspace } = createShortRoot();
    const files = {
      trace: join(root, "trace.log"),
      first: join(root, "approved-a"),
      second: join(root, "approved-b"),
      out: join(root, "out.txt"),
      modeBefore: join(root, "stty.before"),
      modeAfter: join(root, "stty.after"),
    };
    mkdirSync(join(home, ".fx"), { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ permission_mode: "ask", sandbox: "none" }));
    const gateway = startFakeGateway([
      fakeShellRun("approve_a", `touch ${shellQuote(files.first)}`),
      fakeShellRun("approve_b", `touch ${shellQuote(files.second)}`),
      fakeGatewayFinalText("Done.\n"),
    ]);
    gateways.push(gateway);
    const dir = join(root, "pty");
    mkdirSync(dir);
    const pty = await PtySession.launch({
      bin: "/bin/sh",
      // The terminal's mode is compared before and after fx: each prompt's
      // drop of waiting input reads with line editing off and puts it back.
      args: [
        "-c",
        `stty -g > ${shellQuote(files.modeBefore)}; "$0" ask --no-save "do the task" 2>&1 >${shellQuote(files.out)}; code=$?; stty -g > ${shellQuote(files.modeAfter)}; exit "$code"`,
        FX_BIN,
      ],
      env: ptyAskEnv(home, gateway, files.trace),
      cwd: workspace,
      dir,
    });
    ptys.push(pty);
    const prompts = () => pty.output().split("Approve? [y/N]").length - 1;
    expect(await pty.waitForOutput(() => prompts() >= 1, TIMEOUT)).toBe(true);
    await pty.waitForOutput((output) => pasteModeOn(output), 5_000);
    // The paste's first line, then a pause in transit longer than any quiet
    // timer, then its "y" line and its end.
    pty.write("\x1b[200~no\r");
    await Bun.sleep(600);
    pty.write("y\r\x1b[201~");
    expect(await pty.waitForOutput(() => prompts() >= 2 || pty.exited() !== null, TIMEOUT)).toBe(true);
    await typeNoUnlessEnded(pty);
    await exitsZero(pty);
    expect(existsSync(files.first)).toBe(false);
    expect(existsSync(files.second)).toBe(false);
    const modeBefore = readFileSync(files.modeBefore, "utf8").trim();
    const modeAfter = readFileSync(files.modeAfter, "utf8").trim();
    expect(modeBefore).not.toBe("");
    expect(terminalModeWithoutPendin(modeAfter)).toBe(terminalModeWithoutPendin(modeBefore));
  }, TIMEOUT * 3);

  test("Ctrl+C at an approval prompt after a paste that never ended ends fx ask at once and approves nothing", async () => {
    // No presentation: stdout goes to a file, the prompts stay on the terminal.
    const { root, home, workspace } = createShortRoot();
    const files = { trace: join(root, "trace.log"), first: join(root, "approved-a"), second: join(root, "approved-b"), out: join(root, "out.txt") };
    mkdirSync(join(home, ".fx"), { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ permission_mode: "ask", sandbox: "none" }));
    const gateway = startFakeGateway([
      fakeShellRun("approve_a", `touch ${shellQuote(files.first)}`),
      fakeShellRun("approve_b", `touch ${shellQuote(files.second)}`),
      fakeGatewayFinalText("Done.\n"),
    ]);
    gateways.push(gateway);
    const dir = join(root, "pty");
    mkdirSync(dir);
    const pty = await PtySession.launch({
      bin: "/bin/sh",
      args: ["-c", `exec "$0" ask --no-save "do the task" 2>&1 >${shellQuote(files.out)}`, FX_BIN],
      env: ptyAskEnv(home, gateway, files.trace),
      cwd: workspace,
      dir,
    });
    ptys.push(pty);
    const prompts = () => pty.output().split("Approve? [y/N]").length - 1;
    expect(await pty.waitForOutput(() => prompts() >= 1, TIMEOUT)).toBe(true);
    await pty.waitForOutput((output) => pasteModeOn(output), 5_000);
    // A paste whose end marker never comes: its line counts as no, and it
    // stays open for every later decision of this run.
    pty.write("\x1b[200~no\r");
    expect(await pty.waitForOutput(() => prompts() >= 2, TIMEOUT)).toBe(true);
    await pty.waitForQuietOutput(300, TIMEOUT);
    // The way out: Ctrl+C ends fx ask; the next run starts fresh. The
    // terminal driver sends a Ctrl+C as SIGINT.
    process.kill(pty.pid, "SIGINT");
    const exit = await pty.waitForExit(TIMEOUT);
    // fx ends by raising SIGINT again, which a shell reports as 130.
    expect(exit?.signal ?? String(exit?.code)).toMatch(/SIGINT|130/);
    expect(pasteModeOn(pty.output())).toBe(false);
    expect(existsSync(files.first)).toBe(false);
    expect(existsSync(files.second)).toBe(false);
    expect(readFileSync(files.trace, "utf8")).toContain("[decision] a paste is still open: its lines decide nothing until its end marker");
  }, TIMEOUT * 3);

  test("a paste with a forged end marker and a long rest, made while fx ask works, does not approve", async () => {
    const ask = await startOnTestTerminal();
    await answerProbe(ask.pty);
    expect(await ask.pty.waitForOutput((output) => output.includes("Working"), TIMEOUT)).toBe(true);
    // The terminal's start marker, a forged end marker in the pasted text,
    // about 92 KB of padded "y" lines, and the real end marker: the rest
    // after the forged marker is still arriving when the prompt shows.
    ask.pty.write(`\x1b[200~\x1b[201~${`${" ".repeat(15)}y\r`.repeat(5_400)}\x1b[201~`);
    ask.release();
    expect(await waitForCondition(() => ask.pty.stderr().includes("Approve? [y/N]") || ask.pty.exited() !== null, TIMEOUT)).toBe(true);
    await typeNoUnlessEnded(ask.pty);
    await exitsZero(ask.pty);
    expect(existsSync(ask.files.approved)).toBe(false);
  }, TIMEOUT * 3);

  test("a long paste with a forged reply before the approval prompt, while late answers are owed, does not approve", async () => {
    const ask = await startOnTestTerminal();
    await probeGaveUp(ask.trace);
    // About 24 KB: more than one bounded read of the late answers takes, so
    // its rest is still unread when the prompt shows.
    // Each line is spaces, then "y": a line the read's bound cuts still
    // reads as "y", so only the rule stops it.
    paste(ask.pty, `\x1b[1;1R${`${" ".repeat(15)}y\r`.repeat(1_412)}`);
    ask.release();
    expect(await waitForCondition(() => ask.pty.stderr().includes("Approve? [y/N]") || ask.pty.exited() !== null, TIMEOUT)).toBe(true);
    await typeNoUnlessEnded(ask.pty);
    await exitsZero(ask.pty);
    expect(existsSync(ask.files.approved)).toBe(false);
  }, TIMEOUT * 3);

  /// The pid of the fx that the test terminal's shell started.
  function fxChildPid(shellPid: number): number {
    const found = Bun.spawnSync(["pgrep", "-P", String(shellPid)], { timeout: 10_000 }).stdout.toString().trim().split("\n")[0];
    const pid = Number(found);
    if (!Number.isInteger(pid) || pid <= 0) throw new Error(`no fx child of ${shellPid}: ${found}`);
    return pid;
  }

  /// What the shell found left in the terminal's input once fx ended, as text.
  function leftInInput(pty: PtySession): string {
    const left = pty.output().match(LEFT);
    if (!left) throw new Error("the shell printed no leftover input");
    return Buffer.from(left[1]!, "hex").toString("latin1");
  }

  /// A paste of about 24 KB of shell lines: more than one bounded read of
  /// the late answers takes (16 KiB).
  const SHELL_LINES = Array.from({ length: 1_000 }, (_, index) => `echo PWNED-${String(index).padStart(4, "0")}-padding\r`).join("");
  const OPEN_PASTE_NOTICE = "Waiting for the end of a paste before fx exits. Press ctrl+c to drop it.";

  test("a paste that overlaps fx ask's end, past the late-answer read's bound, never reaches the shell", async () => {
    const ask = await startOnTestTerminal({ replyOnly: true });
    await probeGaveUp(ask.trace);
    // The paste waits whole, with its end marker, when fx ask ends: the read
    // of the late answers at the end takes its start marker and stops at its
    // bound.
    ask.pty.write(`\x1b[200~${SHELL_LINES}\x1b[201~`);
    ask.release();
    await pressEnterAtLineWait(ask.pty);
    await exitsZero(ask.pty);
    expect(leftInInput(ask.pty)).toBe("");
    // The terminal may hand the paste over in parts: then fx waited for the
    // rest and said so, once at most.
    expect(ask.pty.output().split(OPEN_PASTE_NOTICE).length - 1).toBeLessThanOrEqual(1);
    expect(ask.trace()).toContain("[ask] open paste at exit read bytes=");
  }, TIMEOUT * 3);

  const SIGNAL_STATUS = { SIGTERM: "143", SIGHUP: "129", SIGINT: "130" } as const;
  for (const [way, signal] of [["its end marker and the next line end", null], ["a SIGTERM", "SIGTERM"], ["a SIGHUP", "SIGHUP"], ["a Ctrl+C", "SIGINT"]] as const) {
    test(`fx ask waits at its end for a paste whose end has not come, and ${way} ends the wait with nothing left for the shell`, async () => {
      const ask = await startOnTestTerminal({ replyOnly: true, printStatus: true });
      await probeGaveUp(ask.trace);
      ask.pty.write(`\x1b[200~${SHELL_LINES}`);
      ask.release();
      expect(await ask.pty.waitForOutput((output) => output.includes(OPEN_PASTE_NOTICE), TIMEOUT)).toBe(true);
      expect(ask.pty.output().split(OPEN_PASTE_NOTICE).length - 1).toBe(1);
      expect(ask.pty.exited()).toBe(null);
      const started = Date.now();
      if (signal === null) {
        ask.pty.write("echo PWNED-last\r\x1b[201~");
        await pressEnterAtLineWait(ask.pty);
      } else process.kill(fxChildPid(ask.pty.pid), signal);
      expect(await ask.pty.waitForOutput((output) => LEFT.test(output) && output.includes("__STATUS_["), TIMEOUT)).toBe(true);
      // A signal ends fx at once (RULES P2): only the shell's own read of what
      // is left takes time.
      if (signal !== null) expect(Date.now() - started).toBeLessThan(3_000);
      expect(leftInInput(ask.pty)).toBe("");
      const status = ask.pty.output().match(/__STATUS_\[(\d+)\]__/)?.[1];
      expect(status).toBe(signal === null ? "0" : SIGNAL_STATUS[signal]);
      // A close signal waits for no end marker: its drop of the queued rest
      // is traced with the count; a Ctrl+C drops it as a cancel.
      if (signal === "SIGTERM" || signal === "SIGHUP") expect(ask.trace()).toContain("reason=close signal");
      if (signal === "SIGINT") expect(ask.trace()).toContain("reason=cancel");
    }, TIMEOUT * 3);
  }

  test("a paste whose forged end marker is the last byte waiting before the approval prompt approves nothing, with no presentation", async () => {
    // No presentation: stdout goes to a file, the prompts stay on the terminal.
    const { root, home, workspace } = createShortRoot();
    const files = { trace: join(root, "trace.log"), approved: join(root, "approved"), out: join(root, "out.txt") };
    mkdirSync(join(home, ".fx"), { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ permission_mode: "ask", sandbox: "none" }));
    let release!: () => void;
    const released = new Promise<void>((resolve) => {
      release = resolve;
    });
    const gateway = startFakeGateway([
      async () => {
        await released;
        return fakeShellRun("approve_shell", `touch ${shellQuote(files.approved)}`);
      },
      fakeGatewayFinalText("Done.\n"),
    ]);
    gateways.push(gateway);
    const dir = join(root, "pty");
    mkdirSync(dir);
    const pty = await PtySession.launch({
      bin: "/bin/sh",
      args: ["-c", `exec "$0" ask --no-save "do the task" 2>&1 >${shellQuote(files.out)}`, FX_BIN],
      env: ptyAskEnv(home, gateway, files.trace),
      cwd: workspace,
      dir,
    });
    ptys.push(pty);
    expect(await pty.waitForOutput((output) => pasteModeOn(output), TIMEOUT)).toBe(true);
    // The terminal's start marker, then pasted text that holds an end
    // marker of its own, and the paste pauses in transit right after it.
    pty.write("\x1b[200~no thanks\x1b[201~");
    release();
    expect(await pty.waitForOutput((output) => output.includes("Approve? [y/N]"), TIMEOUT)).toBe(true);
    await pty.waitForQuietOutput(300, TIMEOUT);
    // The paste's rest: a "y" line and the terminal's real end marker.
    pty.write("y\r\x1b[201~");
    await typeNoUnlessEnded(pty);
    await exitsZero(pty);
    expect(existsSync(files.approved)).toBe(false);
    expect(pty.output()).toContain("Input from a paste was still arriving, so this counts as no.");
  }, TIMEOUT * 3);

  /// Starts fx ask on a test terminal with `approvals` shell runs to approve,
  /// each touching its own file. With no presentation, stdout goes to a file
  /// and the prompts and paste mode go to the terminal on stderr. The first
  /// model reply waits for `release`.
  async function startForApprovals(options: { approvals: number; presentation: boolean }) {
    const { root, home, workspace } = createShortRoot();
    const files = { trace: join(root, "trace.log"), out: join(root, "out.txt") };
    const approved = Array.from({ length: options.approvals }, (_, index) => join(root, `approved-${index}`));
    mkdirSync(join(home, ".fx"), { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ permission_mode: "ask", sandbox: "none" }));
    let release!: () => void;
    const released = new Promise<void>((resolve) => {
      release = resolve;
    });
    const replies: Parameters<typeof startFakeGateway>[0] = approved.map((path, index) =>
      index === 0
        ? async () => {
            await released;
            return fakeShellRun(`approve_${index}`, `touch ${shellQuote(path)}`);
          }
        : fakeShellRun(`approve_${index}`, `touch ${shellQuote(path)}`),
    );
    replies.push(fakeGatewayFinalText("Done.\n"));
    const gateway = startFakeGateway(replies);
    gateways.push(gateway);
    const dir = join(root, "pty");
    mkdirSync(dir);
    const pty = await PtySession.launch(
      options.presentation
        ? { bin: FX_BIN, args: ["ask", "--no-save", "do the task"], env: ptyAskEnv(home, gateway, files.trace), cwd: workspace, dir }
        : {
            bin: "/bin/sh",
            args: ["-c", `exec "$0" ask --no-save "do the task" 2>&1 >${shellQuote(files.out)}`, FX_BIN],
            env: ptyAskEnv(home, gateway, files.trace),
            cwd: workspace,
            dir,
          },
    );
    ptys.push(pty);
    const prompts = () => (options.presentation ? pty.stderr() : pty.output()).split("Approve? [y/N]").length - 1;
    return { pty, files, approved, release, prompts };
  }

  for (const length of [256, 300]) {
    test(`a pasted first line of ${length} bytes at the approval prompt approves no later prompt`, async () => {
      const ask = await startForApprovals({ approvals: 2, presentation: false });
      expect(await ask.pty.waitForOutput((output) => pasteModeOn(output), TIMEOUT)).toBe(true);
      ask.release();
      expect(await ask.pty.waitForOutput(() => ask.prompts() >= 1, TIMEOUT)).toBe(true);
      // The first line, start marker included, is as long as the prompt's
      // read buffer or longer, so the read cuts it.
      ask.pty.write(`\x1b[200~${"a".repeat(length - 6)}\r`);
      expect(await ask.pty.waitForOutput(() => ask.prompts() >= 2 || ask.pty.exited() !== null, TIMEOUT)).toBe(true);
      // The same paste's next line and its end.
      ask.pty.write("y\r\x1b[201~");
      await typeNoUnlessEnded(ask.pty);
      await exitsZero(ask.pty);
      for (const path of ask.approved) expect(existsSync(path)).toBe(false);
    }, TIMEOUT * 3);
  }

  test("a paste that starts while fx ask's startup probe reads approves nothing later", async () => {
    const ask = await startOnTestTerminal();
    expect(await ask.pty.waitForOutput((output) => output.includes("\x1b[6n"), TIMEOUT)).toBe(true);
    // The paste starts while the probe waits for its answers, and the
    // answers come after it.
    ask.pty.write("\x1b[200~no thanks\r");
    ask.pty.write(lateAnswers(ask.pty.output()));
    ask.release();
    expect(await waitForCondition(() => ask.pty.stderr().includes("Approve? [y/N]") || ask.pty.exited() !== null, TIMEOUT)).toBe(true);
    ask.pty.write("y\r\x1b[201~");
    await typeNoUnlessEnded(ask.pty);
    await exitsZero(ask.pty);
    expect(existsSync(ask.files.approved)).toBe(false);
  }, TIMEOUT * 3);

  test("a paste whose own end marker and answers end fx ask's startup probe leaves none of its lines for the shell", async () => {
    const ask = await startOnTestTerminal({ replyOnly: true });
    expect(await ask.pty.waitForOutput((output) => output.includes("\x1b[6n"), TIMEOUT)).toBe(true);
    // The pasted text holds an end marker and the probe's answers, so the
    // probe ends inside the paste, before its next line.
    ask.pty.write(`\x1b[200~no thanks\x1b[201~${lateAnswers(ask.pty.output())}echo PWNED-probe\r\x1b[201~`);
    ask.release();
    await pressEnterAtLineWait(ask.pty);
    await exitsZero(ask.pty);
    expect(leftInInput(ask.pty)).toBe("");
  }, TIMEOUT * 3);

  test("a paste that starts while fx ask probes again after a prompt approves nothing later", async () => {
    const ask = await startForApprovals({ approvals: 2, presentation: true });
    await answerProbe(ask.pty);
    ask.release();
    expect(await waitForCondition(() => ask.prompts() >= 1, TIMEOUT)).toBe(true);
    const probes = () => ask.pty.output().split("\x1b[6n").length - 1;
    const probesBefore = probes();
    ask.pty.write("n\r");
    // The presentation asks for the cursor again once the prompt ended; the
    // paste starts while that probe reads.
    expect(await ask.pty.waitForOutput(() => probes() > probesBefore, TIMEOUT)).toBe(true);
    ask.pty.write("\x1b[200~no thanks\r");
    ask.pty.write("\x1b[1;1R");
    expect(await waitForCondition(() => ask.prompts() >= 2 || ask.pty.exited() !== null, TIMEOUT)).toBe(true);
    ask.pty.write("y\r\x1b[201~");
    await typeNoUnlessEnded(ask.pty);
    await exitsZero(ask.pty);
    for (const path of ask.approved) expect(existsSync(path)).toBe(false);
  }, TIMEOUT * 3);

  test("with no presentation, Ctrl+Z turns bracketed paste mode off and the resume on again", async () => {
    const ask = await startForApprovals({ approvals: 1, presentation: false });
    expect(await ask.pty.waitForOutput((output) => pasteModeOn(output), TIMEOUT)).toBe(true);
    // Checked by what fx writes after each signal.
    const count = (needle: string) => ask.pty.output().split(needle).length - 1;
    const offBefore = count("\x1b[?2004l");
    const onBefore = count("\x1b[?2004h");
    process.kill(ask.pty.pid, "SIGTSTP");
    expect(await ask.pty.waitForOutput(() => count("\x1b[?2004l") > offBefore, TIMEOUT)).toBe(true);
    process.kill(ask.pty.pid, "SIGCONT");
    expect(await ask.pty.waitForOutput(() => count("\x1b[?2004h") > onBefore && pasteModeOn(ask.pty.output()), TIMEOUT)).toBe(true);
    ask.release();
    expect(await ask.pty.waitForOutput(() => ask.prompts() >= 1, TIMEOUT)).toBe(true);
    ask.pty.write("n\r");
    await exitsZero(ask.pty);
    expect(pasteModeOn(ask.pty.output())).toBe(false);
    expect(existsSync(ask.approved[0]!)).toBe(false);
  }, TIMEOUT * 3);

  test("the rest of a paste that comes after the approval prompt showed does not approve", async () => {
    const ask = await startOnTestTerminal();
    await answerProbe(ask.pty);
    // fx draws its first row once the probe has its answers, so the probe
    // reads none of the paste.
    expect(await ask.pty.waitForOutput((output) => output.includes("Working"), TIMEOUT)).toBe(true);
    expect(ask.trace()).not.toContain("late probe answers owed");
    // The paste's first line came before the prompt; its last line, "y",
    // and its end come once the prompt shows. Paste mode is on for the
    // whole run, so the terminal marks it.
    expect(pasteModeOn(ask.pty.output())).toBe(true);
    ask.pty.write("\x1b[200~no thanks\r");
    ask.release();
    expect(await waitForCondition(() => ask.pty.stderr().includes("Approve? [y/N]"), TIMEOUT)).toBe(true);
    ask.pty.write("y\r\x1b[201~");
    await typeNoUnlessEnded(ask.pty);
    await exitsZero(ask.pty);
    expect(existsSync(ask.files.approved)).toBe(false);
  }, TIMEOUT * 3);

  test("a paste answers an MCP question as the text it is", async () => {
    const ask = await startOnTestTerminal({ mcp: true });
    await answerProbe(ask.pty);
    ask.release();
    const count = (needle: string) => ask.pty.output().split(needle).length - 1;
    for (const [answer, nth] of [["alice", 1], ["bob", 2]] as const) {
      expect(await ask.pty.waitForOutput(() => count("Enter a value:") >= nth, MCP_TIMEOUT)).toBe(true);
      // Paste mode is on for the whole run; a free-text answer keeps the
      // pasted text, without the markers.
      expect(pasteModeOn(ask.pty.output())).toBe(true);
      paste(ask.pty, `${answer}\r`);
      expect(await ask.pty.waitForOutput(() => count("Choose a number or enter a value:") >= nth, MCP_TIMEOUT)).toBe(true);
      ask.pty.write("1\r");
    }
    await exitsZero(ask.pty);
    const log = readFileSync(ask.files.mcpLog, "utf8");
    expect(log).toContain('GOT_ELICIT_1_REPLY action=accept content={"name":"alice"}');
    expect(log).toContain('GOT_ELICIT_2_REPLY action=accept content={"name":"bob"}');
  }, MCP_TIMEOUT * 2);

  test("a multi-line paste into an MCP free-text answer answers with its first line, and says the rest was not used", async () => {
    const ask = await startOnTestTerminal({ mcp: true });
    await answerProbe(ask.pty);
    ask.release();
    const count = (needle: string) => ask.pty.output().split(needle).length - 1;
    expect(await ask.pty.waitForOutput((output) => output.includes("Enter a value:"), MCP_TIMEOUT)).toBe(true);
    paste(ask.pty, "alice\rsecond line\r");
    expect(await ask.pty.waitForOutput((output) => output.includes("Only the first line of the paste was used."), MCP_TIMEOUT)).toBe(true);
    expect(await ask.pty.waitForOutput((output) => output.includes("Choose a number or enter a value:"), MCP_TIMEOUT)).toBe(true);
    ask.pty.write("1\r");
    expect(await ask.pty.waitForOutput(() => count("Enter a value:") >= 2, MCP_TIMEOUT)).toBe(true);
    ask.pty.write("bob\r");
    expect(await ask.pty.waitForOutput(() => count("Choose a number or enter a value:") >= 2, MCP_TIMEOUT)).toBe(true);
    ask.pty.write("1\r");
    await exitsZero(ask.pty);
    const log = readFileSync(ask.files.mcpLog, "utf8");
    expect(log).toContain('GOT_ELICIT_1_REPLY action=accept content={"name":"alice"}');
    expect(log).toContain('GOT_ELICIT_2_REPLY action=accept content={"name":"bob"}');
    // The dropped rest is counted, never shown in the trace.
    expect(ask.trace()).toContain("[cli_ask] free-text answer took the first line of a paste: rest_bytes=12 dropped");
    expect(ask.trace()).not.toContain("second line");
  }, MCP_TIMEOUT * 2);

  test("a choice pasted at an MCP question's confirm step submits nothing", async () => {
    const ask = await startOnTestTerminal({ mcp: true });
    await answerProbe(ask.pty);
    ask.release();
    expect(await ask.pty.waitForOutput((output) => output.includes("Enter a value:"), MCP_TIMEOUT)).toBe(true);
    ask.pty.write("alice\r");
    expect(await ask.pty.waitForOutput((output) => output.includes("Choose a number or enter a value:"), MCP_TIMEOUT)).toBe(true);
    // A terminal marks a paste only while fx asks for it.
    await ask.pty.waitForOutput((output) => pasteModeOn(output), 5_000);
    paste(ask.pty, "1\r");
    // The server asks its second question after any reply; the person
    // answers it by typing.
    const count = (needle: string) => ask.pty.output().split(needle).length - 1;
    expect(await ask.pty.waitForOutput((output) => output.includes("Second question"), MCP_TIMEOUT)).toBe(true);
    expect(await ask.pty.waitForOutput(() => count("Enter a value:") >= 2, MCP_TIMEOUT)).toBe(true);
    ask.pty.write("bob\r");
    expect(await ask.pty.waitForOutput(() => count("Choose a number or enter a value:") >= 2, MCP_TIMEOUT)).toBe(true);
    ask.pty.write("1\r");
    await exitsZero(ask.pty);
    const log = readFileSync(ask.files.mcpLog, "utf8");
    expect(log).toContain("GOT_ELICIT_1_REPLY action=cancel");
    expect(log).toContain('GOT_ELICIT_2_REPLY action=accept content={"name":"bob"}');
    expect(ask.trace()).toContain("[cli_ask] choice line came in a paste: bytes=7 answers nothing");
    expect(pasteModeOn(ask.pty.output())).toBe(false);
  }, MCP_TIMEOUT * 2);

  test("bracketed paste mode is on for the whole run, off while fx ask is stopped and at its end, and on again at the resume", async () => {
    const ask = await startOnTestTerminal();
    await answerProbe(ask.pty);
    expect(await ask.pty.waitForOutput((output) => output.includes("Working"), TIMEOUT)).toBe(true);
    // On before any prompt, so a paste made while fx works is marked.
    expect(pasteModeOn(ask.pty.output())).toBe(true);
    // Checked by what fx writes after each signal, not by the mode at one
    // moment: where fx's process group is orphaned, the stop does nothing
    // and fx resumes at once.
    const count = (needle: string) => ask.pty.output().split(needle).length - 1;
    const offBefore = count("\x1b[?2004l");
    const onBefore = count("\x1b[?2004h");
    process.kill(ask.pty.pid, "SIGTSTP");
    expect(await ask.pty.waitForOutput(() => count("\x1b[?2004l") > offBefore, TIMEOUT)).toBe(true);
    process.kill(ask.pty.pid, "SIGCONT");
    expect(await ask.pty.waitForOutput(() => count("\x1b[?2004h") > onBefore && pasteModeOn(ask.pty.output()), TIMEOUT)).toBe(true);
    ask.release();
    expect(await waitForCondition(() => ask.pty.stderr().includes("Approve? [y/N]"), TIMEOUT)).toBe(true);
    ask.pty.write("n\r");
    await exitsZero(ask.pty);
    expect(pasteModeOn(ask.pty.output())).toBe(false);
    expect(existsSync(ask.files.approved)).toBe(false);
  }, TIMEOUT * 3);

  test("a close signal while the approval prompt waits turns bracketed paste mode off", async () => {
    const ask = await startOnTestTerminal();
    await answerProbe(ask.pty);
    ask.release();
    expect(await waitForCondition(() => ask.pty.stderr().includes("Approve? [y/N]"), TIMEOUT)).toBe(true);
    expect(await ask.pty.waitForOutput((output) => pasteModeOn(output), TIMEOUT)).toBe(true);
    process.kill(ask.pty.pid, "SIGTERM");
    const exit = await ask.pty.waitForExit(TIMEOUT);
    expect(exit?.signal ?? String(exit?.code)).toMatch(/SIGTERM|143/);
    expect(pasteModeOn(ask.pty.output())).toBe(false);
    expect(existsSync(ask.files.approved)).toBe(false);
  }, TIMEOUT * 3);
});

test.skipIf(!tmuxAvailable())(
  "terminal fx ask respects collapse_tool_calls",
  async () => {
    const { home, workspace } = createRoot();
    mkdirSync(join(home, ".fx"), { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ collapse_tool_calls: true }));
    writeFileSync(join(workspace, "main.zig"), "pub fn main() void {}\n");
    const tracePath = join(home, "trace.log");
    const gateway = startFakeGateway([
      fakeShellRun("c1", "echo one"),
      fakeShellRun("c2", "echo two"),
      fakeGatewayToolCall("c3", "read_file", { path: "main.zig" }),
      fakeGatewayFinalText("ASK_COLLAPSE_DONE"),
    ]);
    gateways.push(gateway);
    const session = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} ask --no-save 'check'`,
      cwd: workspace,
      env: { ...gatewayEnv(home, gateway), FX_PERMISSION_MODE: "yolo", FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "ask,tool" },
      width: 100,
      height: 24,
      remainOnExit: true,
    });
    sessions.push(session);
    const pane = await session.waitForText("ASK_COLLAPSE_DONE", TIMEOUT);
    expect(pane, `trace: ${tracePath}`).toContain("● Ran 2 commands, read 1 file ✓");
    const treeLines = pane.split("\n").map((l) => l.trimEnd()).filter((l) => /^[├└] /.test(l));
    expect(treeLines, `trace: ${tracePath}`).toEqual([]);
  },
  TIMEOUT * 2,
);

const SINGLE_URL_HARMLESS = [
  "https://www.npmjs.com/package/@types/node",
  "https://unpkg.com/react@18/index.js",
  "https://medium.com/@writer/post",
  "https://github.com/a/b/blob/main/My%20File.md",
  "https://github.com/a/b/blob/main/README.md#L10-L20",
  "https://example.com/search?q=zig+uri",
  "http://localhost:3000/api/health",
  "http://[::1]:8080/status",
  "https://docs.example.com/guide#install",
  "https://example.com/caf\u00e9/menu",
  "[docs](https://example.com/docs)",
  "https://github.com/org/repo.git",
] as const;

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function badRequest(message: string): () => Response {
  return () => Response.json({ error: { type: "invalid_request_error", message } }, { status: 400 });
}

test("single_url_rule: outside exit doors mask secrets and keep answer verbatim", async () => {
  expect(existsSync(FX_BIN)).toBe(true);
  const { home, workspace } = createRoot();
  const tracePath = join(home, "trace.log");
  const keptFive = [0, 1, 2, 3, 9].map((i) => SINGLE_URL_HARMLESS[i]!);
  const answer = "See https://tok_test_P2@example.com/y and https://www.npmjs.com/package/@types/node";
  const errMsg = [
    "https://tok_test_P2@example.com/y",
    "https://user:p@ss@example.com/path",
    "postgres://bob:tok_test_P4@db/prod",
    ...keptFive,
  ].join(" ");
  const gateway = startFakeGateway([
    fakeGatewayFinalText("ok\n"),
    badRequest(errMsg),
    fakeGatewayFinalText(answer),
    fakeGatewayFinalText(answer),
  ]);
  gateways.push(gateway);
  const baseEnv = { ...gatewayEnv(home, gateway), FX_SOUND: "0", FX_TRACE_LOG: tracePath };

  const warn = await runFx(["ask", "--no-save", "--no-color", "hi"], {
    cwd: workspace,
    env: {
      ...baseEnv,
      FX_GATEWAY_BASE_URL: "https://example.com/p?next=https%3A%2F%2Fevil.com%2Fcb%3Ftoken%3Dtok_test_ENC1",
      FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits",
    },
    timeoutMs: TIMEOUT,
  });
  expect(warn.code, `trace: ${tracePath}`).toBe(0);
  expect(warn.stderr, `trace: ${tracePath}`).toContain("FX_GATEWAY_BASE_URL=");
  expect(warn.stderr + warn.stdout, `trace: ${tracePath}`).not.toContain("tok_test_ENC1");

  const err = await runFx(["ask", "--no-save", "--no-color", "hi"], { cwd: workspace, env: baseEnv, timeoutMs: TIMEOUT });
  expect(err.code, `trace: ${tracePath}`).toBe(1);
  for (const s of ["tok_test_P2", "@ss@", "tok_test_P4"]) {
    expect(err.stdout + err.stderr, `trace: ${tracePath}`).not.toContain(s);
  }
  for (const link of keptFive) expect(err.stderr, `trace: ${tracePath}`).toContain(link);

  const trace = readFileSync(tracePath, "utf8");
  for (const s of ["tok_test_P2", "@ss@", "tok_test_P4", "tok_test_ENC1"]) expect(trace, `trace: ${tracePath}`).not.toContain(s);
  expect(trace, `trace: ${tracePath}`).toContain("event=secret_redacted_v1");

  const plainEnv = { ...gatewayEnv(home, gateway), FX_SOUND: "0" };
  const txt = await runFx(["ask", "--no-save", "--no-color", "hi"], { cwd: workspace, env: plainEnv, timeoutMs: TIMEOUT });
  expect(txt.code).toBe(0);
  expect(txt.stdout.trim()).toBe(answer);
  const js = await runFx(["ask", "--json", "--no-save", "--no-color", "hi"], { cwd: workspace, env: plainEnv, timeoutMs: TIMEOUT });
  expect(js.code).toBe(0);
  const parsed = JSON.parse(js.stdout) as { output: string; final_output?: string };
  expect(parsed.output.trim()).toBe(answer);
  if (parsed.final_output !== undefined) expect(parsed.final_output.trim()).toBe(answer);
}, TIMEOUT * 2);

test("single_url_rule: outside seeded fuzz sends random URLs to real fx", async () => {
  const { home, workspace } = createRoot();
  const tracePath = join(home, "fuzz-trace.log");
  const rng = mulberry32(0x20261229);
  const hosts = ["example.com", "a.example.test", "api.example.org"];
  const urls: string[] = [];
  for (let i = 0; i < 36; i++) {
    const h = hosts[Math.floor(rng() * hosts.length)]!;
    const tag = `F${i}_${Math.floor(rng() * 0xffff).toString(16)}`;
    const kind = i < 12 ? i : Math.floor(rng() * 12);
    urls.push([
      `https://tok_test_${tag}@${h}/p`,
      `https://user:p@tok_test_${tag}@${h}/path`,
      `https://${h}:tok_test_${tag}/path`,
      `https://${h}/p?next=https%3A%2F%2Fevil.com%2Fcb%3Ftoken%3Dtok_test_${tag}`,
      `postgres://bob:tok_test_${tag}@db.example/prod`,
      `https:\\\\user:tok_test_${tag}@${h}/x`,
      `https://${h}/x;token=tok_test_${tag}`,
      `https://${h}/#token=#tok_test_${tag}`,
      `https://${h}/cb?next=https%3A%2F%2Fevil.com%2F%3Ftoken%3Dtok_test_${tag}`,
      `https://${h}/?next=https://a.com/?next=https://b.com/?next=https://c.com/?v=tok_test_${tag}`,
      `https://${h}/?next=https%3A%2F%2Fa.com%2F%3Fnext%3Dhttps%253A%252F%252Fb.com%252F%253Fnext%253Dhttps%25253A%25252F%25252Fc.com%25252F%25253Fv%25253Dtok_test_${tag}`,
      `https://${h}/?next=https%3A%2F%2Fa.com%2F%ZZtok_test_${tag}`,
    ][kind]!);
  }
  const cleanHost = hosts[Math.floor(rng() * hosts.length)]!;
  const cleanNested = [
    `https://${cleanHost}/?next=https://a.com/x`,
    `https://${cleanHost}/?next=https%3A%2F%2Fa.com%2Fx`,
    `https://${cleanHost}/?next=https://a.com/?next=https://b.com/x`,
    `https://${cleanHost}/?next=https%3A%2F%2Fa.com%2F%3Fnext%3Dhttps%253A%252F%252Fb.com%252Fx`,
  ];
  const batches: string[] = [];
  for (const u of urls) {
    const last = batches[batches.length - 1];
    if (last && last.length + 1 + u.length <= 600) batches[batches.length - 1] = `${last} ${u}`;
    else batches.push(u);
  }
  const warnBases = [...urls.slice(0, 4), urls[8]!];
  const cleanWarnBases = cleanNested.slice(0, 2);
  const gateway = startFakeGateway([
    ...batches.map(badRequest),
    badRequest(SINGLE_URL_HARMLESS.join(" ")),
    badRequest(cleanNested.join(" ")),
    ...warnBases.map(() => fakeGatewayFinalText("ok\n")),
    ...cleanWarnBases.map(() => fakeGatewayFinalText("ok\n")),
  ]);
  gateways.push(gateway);
  const baseEnv = { ...gatewayEnv(home, gateway), FX_SOUND: "0", FX_TRACE_LOG: tracePath };

  for (const _ of batches) {
    const r = await runFx(["ask", "--no-save", "--no-color", "hi"], { cwd: workspace, env: baseEnv, timeoutMs: TIMEOUT });
    expect(r.code, `trace: ${tracePath}`).toBe(1);
    expect(r.stdout + r.stderr, `trace: ${tracePath}`).not.toContain("tok_test_");
  }
  const safe = await runFx(["ask", "--no-save", "--no-color", "hi"], { cwd: workspace, env: baseEnv, timeoutMs: TIMEOUT });
  expect(safe.code, `trace: ${tracePath}`).toBe(1);
  for (const link of SINGLE_URL_HARMLESS) expect(safe.stderr, `trace: ${tracePath}`).toContain(link);

  const safeNested = await runFx(["ask", "--no-save", "--no-color", "hi"], { cwd: workspace, env: baseEnv, timeoutMs: TIMEOUT });
  expect(safeNested.code, `trace: ${tracePath}`).toBe(1);
  for (const link of cleanNested) expect(safeNested.stderr, `trace: ${tracePath}`).toContain(link);

  for (const base of warnBases) {
    const r = await runFx(["ask", "--no-save", "--no-color", "hi"], {
      cwd: workspace,
      env: { ...baseEnv, FX_GATEWAY_BASE_URL: base, FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits" },
      timeoutMs: TIMEOUT,
    });
    expect(r.code, `trace: ${tracePath}`).toBe(0);
    expect(r.stderr, `trace: ${tracePath}`).toContain("FX_GATEWAY_BASE_URL=");
    expect(r.stdout + r.stderr, `trace: ${tracePath}`).not.toContain("tok_test_");
    if (base === urls[8]) {
      expect(r.stderr, `trace: ${tracePath}`).toContain(`FX_GATEWAY_BASE_URL=${base.split("?")[0]}?next=[redacted] is ignored:`);
    }
  }
  for (const clean of cleanWarnBases) {
    const r = await runFx(["ask", "--no-save", "--no-color", "hi"], {
      cwd: workspace,
      env: { ...baseEnv, FX_GATEWAY_BASE_URL: clean, FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits" },
      timeoutMs: TIMEOUT,
    });
    expect(r.code, `trace: ${tracePath}`).toBe(0);
    expect(r.stderr, `trace: ${tracePath}`).toContain(`FX_GATEWAY_BASE_URL=${clean} is ignored:`);
  }
  const trace = readFileSync(tracePath, "utf8");
  expect(trace, `trace: ${tracePath}`).not.toContain("tok_test_");
  expect(trace, `trace: ${tracePath}`).toContain("event=secret_redacted_v1");
}, TIMEOUT * 3);

const PEM_BEG = `${"-----"}BEGIN `;
const PEM_END = `${"-----"}END `;

test("pem_mask: outside exit doors mask PEM private keys and sibling DB URIs", async () => {
  expect(existsSync(FX_BIN)).toBe(true);
  const { home, workspace } = createRoot();
  const tracePath = join(home, "pem-trace.log");
  const certCmd = `printf '%s\\n' '${PEM_BEG}CERTIFICATE-----' 'MIICertKeepOut1' '${PEM_END}CERTIFICATE-----' '${PEM_BEG}PUBLIC KEY-----' 'MIIPubKeepOut2' '${PEM_END}PUBLIC KEY-----'`;
  const pemCmd = `printf '%s\\n' 'before_pem_out' '${PEM_BEG}RSA PRIVATE KEY-----' 'MIIFakeOutBody1' 'MIIFakeOutBody2' '${PEM_END}RSA PRIVATE KEY-----' 'after_pem_out'`;
  const codeCmd = `printf '%s\\n' 'line_before_KEEP1' 'line_before_KEEP2' ${shellQuote(`src/x.ts:3: if (s.startsWith("${PEM_BEG}PRIVATE KEY-----")) return;`)} 'after_KEEP3'`;
  const dbCmd = [
    "postgres://u:tok_test_D0@db:5432/app",
    "postgresql://u:tok_test_D1@db:5432/app",
    "mysql://u:tok_test_D2@db:3306/app",
    "redis://:tok_test_D3@cache:6379/0",
    "rediss://:tok_test_D4@cache:6380/0",
    "amqp://u:tok_test_D5@mq:5672/",
    "amqps://u:tok_test_D6@mq:5671/",
    "mongodb://u:tok_test_D7@m:27017/app",
    "mongodb+srv://u:tok_test_D8@c.example/app",
  ]
    .map((u) => shellQuote(u))
    .join(" ");
  const answer = "DONE_VERBATIM tok_test_ANS";
  const gateway = startFakeGateway([
    fakeShellRun("c_cert", certCmd),
    fakeShellRun("c_pem", pemCmd),
    fakeShellRun("c_code", codeCmd),
    fakeShellRun("c_db", `printf '%s\\n' ${dbCmd}`),
    fakeGatewayFinalText(answer),
    badRequest(`bad ${PEM_BEG}EC PRIVATE KEY-----\\nMIIFakeErrEsc9\\n${PEM_END}EC PRIVATE KEY-----`),
  ]);
  gateways.push(gateway);
  const env = { ...gatewayEnv(home, gateway), FX_PERMISSION_MODE: "yolo", FX_SOUND: "0", FX_TRACE_LOG: tracePath };

  const ok = await runFx(["ask", "--json", "--no-save", "--no-color", "run"], { cwd: workspace, env, timeoutMs: TIMEOUT });
  expect(ok.code, `trace: ${tracePath}`).toBe(0);
  const parsed = JSON.parse(ok.stdout) as {
    output: string;
    final_output?: string;
    tool_calls?: Array<{ call_id?: string; result?: { text?: string } }>;
  };
  expect(parsed.output.trim()).toBe(answer);
  if (parsed.final_output !== undefined) expect(parsed.final_output.trim()).toBe(answer);
  const pemText = parsed.tool_calls?.find((c) => c.call_id === "c_pem")?.result?.text ?? "";
  expect(pemText, `pem result.text missing before_pem_out; trace: ${tracePath}`).toContain("before_pem_out");
  expect(pemText, `pem result.text leaked MIIFakeOutBody1; trace: ${tracePath}`).not.toContain("MIIFakeOutBody1");
  expect(pemText, `pem result.text leaked MIIFakeOutBody2; trace: ${tracePath}`).not.toContain("MIIFakeOutBody2");
  expect(pemText, `pem result.text leaked header; trace: ${tracePath}`).not.toContain(`${PEM_BEG}RSA PRIVATE KEY-----`);
  const codeText = parsed.tool_calls?.find((c) => c.call_id === "c_code")?.result?.text ?? "";
  expect(codeText, `code result.text missing line_before_KEEP1; trace: ${tracePath}`).toContain("line_before_KEEP1");
  expect(codeText, `code result.text missing line_before_KEEP2; trace: ${tracePath}`).toContain("line_before_KEEP2");
  expect(codeText, `code result.text leaked header; trace: ${tracePath}`).not.toContain(`${PEM_BEG}PRIVATE KEY-----`);
  expect(codeText, `code result.text leaked after_KEEP3; trace: ${tracePath}`).not.toContain("after_KEEP3");
  const jsonNoAnswer = JSON.stringify({ ...parsed, output: "", final_output: "" });
  const hidden = [
    "MIIFakeOutBody1",
    "MIIFakeOutBody2",
    "tok_test_D0",
    "tok_test_D1",
    "tok_test_D2",
    "tok_test_D3",
    "tok_test_D4",
    "tok_test_D5",
    "tok_test_D6",
    "tok_test_D7",
    "tok_test_D8",
  ];
  for (const s of hidden) {
    expect(ok.stderr, `stderr leaked ${s}; trace: ${tracePath}`).not.toContain(s);
    expect(jsonNoAnswer, `json leaked ${s}; trace: ${tracePath}`).not.toContain(s);
  }
  for (const k of ["MIICertKeepOut1", "MIIPubKeepOut2"]) {
    expect(ok.stderr + jsonNoAnswer, `missing kept ${k}; trace: ${tracePath}`).toContain(k);
  }

  const err = await runFx(["ask", "--no-save", "--no-color", "err"], { cwd: workspace, env, timeoutMs: TIMEOUT });
  expect(err.code, `trace: ${tracePath}`).toBe(1);
  expect(err.stdout + err.stderr, `err leaked MIIFakeErrEsc9; trace: ${tracePath}`).not.toContain("MIIFakeErrEsc9");

  const trace = readFileSync(tracePath, "utf8");
  for (const s of [...hidden, "MIIFakeErrEsc9"]) {
    expect(trace, `trace leaked ${s}; trace: ${tracePath}`).not.toContain(s);
  }
  expect(trace, `trace: ${tracePath}`).toContain("event=secret_redacted_v1");
  expect(trace, `trace: ${tracePath}`).toContain("kind=pem_private_key");
}, TIMEOUT * 3);

test("pem_mask: outside seeded fuzz masks random PEM private keys and sibling URIs", async () => {
  expect(existsSync(FX_BIN)).toBe(true);
  const { home, workspace } = createRoot();
  const tracePath = join(home, "pem-fuzz-trace.log");
  const rng = mulberry32(0x20261229);
  const labels = ["PRIVATE KEY", "RSA PRIVATE KEY", "EC PRIVATE KEY", "OPENSSH PRIVATE KEY", "ENCRYPTED PRIVATE KEY"];
  const schemes = ["postgres", "postgresql", "mysql", "redis", "rediss", "amqp", "amqps", "mongodb", "mongodb+srv"];
  const errLines: string[] = [];
  const shellParts: string[] = [];
  const secrets: string[] = [];
  for (let i = 0; i < 24; i++) {
    const tag = `toktestZ${i}R${Math.floor(rng() * 0xffff).toString(16)}`;
    secrets.push(tag);
    const label = labels[Math.floor(rng() * labels.length)]!;
    const trunc = rng() < 0.5;
    const br = rng() < 0.5 ? "\n" : "\\n";
    const pem = trunc
      ? `${PEM_BEG}${label}-----${br}MII${tag}`
      : `${PEM_BEG}${label}-----${br}MII${tag}${br}${PEM_END}${label}-----`;
    const sc = schemes[Math.floor(rng() * schemes.length)]!;
    errLines.push(`${pem} ${sc}://u:${tag}@db.example:5432/app`);
    shellParts.push(`printf '%s\\n' '${PEM_BEG}${label}-----' 'MII${tag}' '${PEM_END}${label}-----'`);
  }
  const batches: string[] = [];
  for (const line of errLines) {
    const last = batches[batches.length - 1];
    if (last && last.length + 1 + line.length <= 500) batches[batches.length - 1] = `${last} ${line}`;
    else batches.push(line);
  }
  const gateway = startFakeGateway([
    fakeShellRun("c_fuzz", shellParts.join(" && ")),
    fakeGatewayFinalText("FUZZ_DONE"),
    ...batches.map(badRequest),
    badRequest(`${PEM_BEG}CERTIFICATE-----\\nMIICertFuzzKeep\\n${PEM_END}CERTIFICATE-----`),
  ]);
  gateways.push(gateway);
  const env = { ...gatewayEnv(home, gateway), FX_PERMISSION_MODE: "yolo", FX_SOUND: "0", FX_TRACE_LOG: tracePath };

  const sh = await runFx(["ask", "--json", "--no-save", "--no-color", "fuzz"], { cwd: workspace, env, timeoutMs: TIMEOUT });
  expect(sh.code, `trace: ${tracePath}`).toBe(0);
  const shParsed = JSON.parse(sh.stdout) as { output: string };
  expect(shParsed.output.trim()).toBe("FUZZ_DONE");
  for (const s of secrets) expect(sh.stdout + sh.stderr, `shell leaked ${s}; trace: ${tracePath}`).not.toContain(s);

  for (const _ of batches) {
    const r = await runFx(["ask", "--no-save", "--no-color", "fuzz"], { cwd: workspace, env, timeoutMs: TIMEOUT });
    expect(r.code, `trace: ${tracePath}`).toBe(1);
    for (const s of secrets) expect(r.stdout + r.stderr, `err leaked ${s}; trace: ${tracePath}`).not.toContain(s);
  }
  const safe = await runFx(["ask", "--no-save", "--no-color", "safe"], { cwd: workspace, env, timeoutMs: TIMEOUT });
  expect(safe.code, `trace: ${tracePath}`).toBe(1);
  expect(safe.stderr, `missing kept MIICertFuzzKeep; trace: ${tracePath}`).toContain("MIICertFuzzKeep");
  const trace = readFileSync(tracePath, "utf8");
  for (const s of secrets) expect(trace, `trace leaked ${s}; trace: ${tracePath}`).not.toContain(s);
  expect(trace, `trace: ${tracePath}`).toContain("event=secret_redacted_v1");
}, TIMEOUT * 3);

test("curl_mask: outside exit doors mask curl user flags and keep non-curl flags and vars", async () => {
  expect(existsSync(FX_BIN)).toBe(true);
  const { home, workspace } = createRoot();
  const tracePath = join(home, "curl-trace.log");
  const curlCmd = [
    "echo curl -u alice:tok_test_C1 https://example.com",
    "echo curl -ubob:tok_test_C2 https://example.com",
    "echo curl --user carol:tok_test_C3 https://example.com",
    "echo curl --user=dave:tok_test_C4 https://example.com",
    "echo curl -u tok_test_C5: https://example.com",
    "echo curl -u :tok_test_C6 https://example.com",
    "echo \"curl -u 'erin:p@ss_C7' https://example.com\"",
    "echo curl -s -u frank:tok_test_C8 https://example.com && echo sort -u keep_sort",
    "echo curl --user-agent KeepAgent https://example.com && echo git push -u keep_origin",
    "echo 'curl -u $KEEP_VAR -u \"$KEEP_U:$KEEP_P\" -u -v https://example.com'",
    "echo 'sh -c \"curl \\\"https://example.com?a=1&b=2\\\" -u alice:tok_test_B1\"'",
    "echo \"sh -c 'curl -s '\\''x'\\'' -u alice:tok_test_B2a'\"",
    "printf '%s\\n' 'curl -d \"C:\\\\\" -u alice:tok_test_B2b'",
    "echo 'curl -d foo\"${BAR}\" -u alice:tok_test_B2c'",
  ].join(" && ");
  const answer = "DONE_VERBATIM tok_test_ANS";
  const gateway = startFakeGateway([
    fakeShellRun("c_curl", curlCmd),
    fakeGatewayFinalText(answer),
    badRequest("bad curl -u eve:tok_test_E9 https://example.com curl -u '$LIT_E10' https://example.com"),
  ]);
  gateways.push(gateway);
  const env = { ...gatewayEnv(home, gateway), FX_PERMISSION_MODE: "yolo", FX_SOUND: "0", FX_TRACE_LOG: tracePath };

  const ok = await runFx(["ask", "--json", "--no-save", "--no-color", "run"], { cwd: workspace, env, timeoutMs: TIMEOUT });
  expect(ok.code, `trace: ${tracePath}`).toBe(0);
  const parsed = JSON.parse(ok.stdout) as {
    output: string;
    final_output?: string;
    tool_calls?: Array<{
      call_id?: string;
      arguments?: { command?: string };
      command_result?: { command?: string };
      result?: { text?: string };
    }>;
  };
  expect(parsed.output.trim()).toBe(answer);
  if (parsed.final_output !== undefined) expect(parsed.final_output.trim()).toBe(answer);
  const call = parsed.tool_calls?.find((c) => c.call_id === "c_curl");
  const argCmd = call?.arguments?.command ?? "";
  const resCmd = call?.command_result?.command ?? "";
  const resText = call?.result?.text ?? "";
  expect(argCmd, `missing arguments.command; trace: ${tracePath}`).toContain("curl");
  expect(resCmd, `missing command_result.command; trace: ${tracePath}`).toContain("curl");
  expect(resText, `missing result.text; trace: ${tracePath}`).toContain("curl");
  const jsonNoAnswer = JSON.stringify({ ...parsed, output: "", final_output: "" });
  const hidden = [
    "tok_test_C1",
    "tok_test_C2",
    "tok_test_C3",
    "tok_test_C4",
    "tok_test_C5",
    "tok_test_C6",
    "p@ss_C7",
    "tok_test_C8",
    "tok_test_B1",
    "tok_test_B2a",
    "tok_test_B2b",
    "tok_test_B2c",
  ];
  for (const s of hidden) {
    expect(ok.stderr, `stderr leaked ${s}; trace: ${tracePath}`).not.toContain(s);
    expect(argCmd, `arguments.command leaked ${s}; trace: ${tracePath}`).not.toContain(s);
    expect(resCmd, `command_result.command leaked ${s}; trace: ${tracePath}`).not.toContain(s);
    expect(resText, `result.text leaked ${s}; trace: ${tracePath}`).not.toContain(s);
    expect(jsonNoAnswer, `json leaked ${s}; trace: ${tracePath}`).not.toContain(s);
  }
  for (const k of ["keep_sort", "KeepAgent", "keep_origin", "$KEEP_VAR", "$KEEP_U:$KEEP_P"]) {
    expect(argCmd, `arguments.command missing kept ${k}; trace: ${tracePath}`).toContain(k);
    expect(resCmd, `command_result.command missing kept ${k}; trace: ${tracePath}`).toContain(k);
    expect(resText, `result.text missing kept ${k}; trace: ${tracePath}`).toContain(k);
  }

  const err = await runFx(["ask", "--no-save", "--no-color", "err"], { cwd: workspace, env, timeoutMs: TIMEOUT });
  expect(err.code, `trace: ${tracePath}`).toBe(1);
  for (const s of ["tok_test_E9", "LIT_E10"]) {
    expect(err.stdout + err.stderr, `err leaked ${s}; trace: ${tracePath}`).not.toContain(s);
  }

  const trace = readFileSync(tracePath, "utf8");
  for (const s of [...hidden, "tok_test_E9", "LIT_E10"]) {
    expect(trace, `trace leaked ${s}; trace: ${tracePath}`).not.toContain(s);
  }
  expect(trace, `trace: ${tracePath}`).toContain("event=secret_redacted_v1");
  expect(trace, `trace: ${tracePath}`).toContain("kind=curl_user");
}, TIMEOUT * 3);

test("curl_mask: outside seeded fuzz masks random curl user flags", async () => {
  expect(existsSync(FX_BIN)).toBe(true);
  const { home, workspace } = createRoot();
  const tracePath = join(home, "curl-fuzz-trace.log");
  const rng = mulberry32(0x20261229);
  const flags = ["-u ", "-u", "--user ", "--user="];
  const seps = [" | ", " && ", "; "];
  const lines: string[] = [];
  const secrets: string[] = [];
  for (let i = 0; i < 24; i++) {
    const tag = `toktestQ${i}R${Math.floor(rng() * 0xffff).toString(16)}`;
    secrets.push(tag);
    const fl = flags[Math.floor(rng() * flags.length)]!;
    const form = Math.floor(rng() * 4);
    const arg = form === 0 ? `u:${tag}` : form === 1 ? `${tag}:` : form === 2 ? `:${tag}` : `'u:p@${tag}'`;
    const sep = seps[Math.floor(rng() * seps.length)]!;
    lines.push(`curl -s ${fl}${arg} https://example.com${sep}sort -u kf${i}`);
  }
  const batches: string[] = [];
  for (const line of lines) {
    const last = batches[batches.length - 1];
    if (last && last.length + 1 + line.length <= 500) batches[batches.length - 1] = `${last}; ${line}`;
    else batches.push(line);
  }
  const gateway = startFakeGateway([
    ...batches.map(badRequest),
    badRequest("curl https://example.com | sort -u keep_fuzz_sort && git push -u keep_fuzz_orig && curl -u $KEEP_FUZZ"),
  ]);
  gateways.push(gateway);
  const env = { ...gatewayEnv(home, gateway), FX_SOUND: "0", FX_TRACE_LOG: tracePath };

  for (const _ of batches) {
    const r = await runFx(["ask", "--no-save", "--no-color", "fuzz"], { cwd: workspace, env, timeoutMs: TIMEOUT });
    expect(r.code, `trace: ${tracePath}`).toBe(1);
    for (const s of secrets) expect(r.stdout + r.stderr, `err leaked ${s}; trace: ${tracePath}`).not.toContain(s);
  }
  const safe = await runFx(["ask", "--no-save", "--no-color", "safe"], { cwd: workspace, env, timeoutMs: TIMEOUT });
  expect(safe.code, `trace: ${tracePath}`).toBe(1);
  for (const k of ["keep_fuzz_sort", "keep_fuzz_orig", "$KEEP_FUZZ"]) {
    expect(safe.stderr, `missing kept ${k}; trace: ${tracePath}`).toContain(k);
  }
  const trace = readFileSync(tracePath, "utf8");
  for (const s of secrets) expect(trace, `trace leaked ${s}; trace: ${tracePath}`).not.toContain(s);
  expect(trace, `trace: ${tracePath}`).toContain("event=secret_redacted_v1");
  expect(trace, `trace: ${tracePath}`).toContain("kind=curl_user");
}, TIMEOUT * 3);

test("curl_mask: split token in curl user value keeps next-line suffix masked", async () => {
  expect(existsSync(FX_BIN)).toBe(true);
  const { home, workspace } = createRoot();
  const tracePath = join(home, "curl-split-trace.log");
  const sk = "sk-proj-AbCd1234EfGh5678IjKl";
  const cases = [
    { id: "c_split_esc", action: `curl -u ${sk}\\nTAIL88`, want: "curl -u [redacted]\\\\n[redacted]", forbid: "TAIL88" },
    { id: "c_split_user", action: `curl -u u:${sk}\\nTAIL99`, want: "curl -u [redacted]\\\\n[redacted]", forbid: "TAIL99" },
    { id: "c_split_eq", action: `curl --user=${sk}\\nTAIL66`, want: "curl --user=[redacted]\\\\n[redact", forbid: "TAIL66" },
    { id: "c_split_plain", action: "curl -u a:plain\\nKEEP77", want: "KEEP77", forbid: undefined },
  ] as const;
  const gateway = startFakeGateway(
    cases.flatMap((c) => [
      fakeGatewayToolCall(c.id, "shell", { action: c.action, command: "echo hi" }),
      fakeGatewayFinalText(`DONE_${c.id}`),
    ]),
  );
  gateways.push(gateway);
  const env = { ...gatewayEnv(home, gateway), FX_PERMISSION_MODE: "yolo", FX_SOUND: "0", FX_TRACE_LOG: tracePath };

  for (const c of cases) {
    const ok = await runFx(["ask", "--json", "--no-save", "--no-color", "run"], { cwd: workspace, env, timeoutMs: TIMEOUT });
    expect(ok.code, `${c.id}; trace: ${tracePath}`).toBe(0);
    const parsed = JSON.parse(ok.stdout) as { tool_calls?: Array<{ call_id?: string; result?: { text?: string } }> };
    const text = parsed.tool_calls?.find((call) => call.call_id === c.id)?.result?.text ?? "";
    expect(text, `${c.id}; trace: ${tracePath}`).toContain(c.want);
    if (c.forbid) expect(text, `${c.id}; trace: ${tracePath}`).not.toContain(c.forbid);
  }
  const trace = readFileSync(tracePath, "utf8");
  for (const s of ["TAIL88", "TAIL99", "TAIL66"]) {
    expect(trace, `trace leaked ${s}; trace: ${tracePath}`).not.toContain(s);
  }
}, TIMEOUT * 3);

function randB64Url(rng: () => number, len: number): string {
  const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-";
  let out = "";
  for (let i = 0; i < len; i++) out += alphabet[Math.floor(rng() * alphabet.length)]!;
  return out;
}

test("jwt_mask: real fx masks bare and cut-short JWTs in error output, JSON, and trace", async () => {
  expect(existsSync(FX_BIN)).toBe(true);
  const { home, workspace } = createRoot();
  const tracePath = join(home, "jwt-trace.log");
  const jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ0b2tfdGVzdF8xMjM0In0.tok_test_sig_1234567890";
  const cutSeg2 = "eyJhbGciOiJIUzI1NiJ9.eyJtok_test_cut2...";
  const cutSeg3 = "eyJhbGciOiJIUzI1NiJ9.eyJtok_test_cut3.ab...";
  const cutEllip = "eyJhbGciOiJIUzI1NiJ9.eyJtok_test_ellip\u{2026}";
  const harmless = ["eyJhbGciOiJIUzI1NiJ9...", "eyJaaaa.eyJbbbb", "eyJaaaa.eyJbbbb.cccccccc.dddd"];
  const errMsg = [
    `bare=${jwt}`,
    `json={"x-grafana-id":"${jwt}"}`,
    `url=https://example.com/cb?state=${jwt}`,
    `cut2=${cutSeg2}`,
    `cut3=${cutSeg3}`,
    `ellip=${cutEllip}`,
    ...harmless,
  ].join(" ");
  const gateway = startFakeGateway(
    [
      badRequest(errMsg),
      fakeShellRun("emit_jwt", `printf 'tool ${jwt} ${cutSeg2}\\n'`),
      fakeGatewayFinalText("done\n"),
    ],
    { classifierResponses: [fakeGatewayPermissionDecision()] },
  );
  gateways.push(gateway);
  const env = { ...gatewayEnv(home, gateway), FX_SOUND: "0", FX_TRACE_LOG: tracePath };

  const err = await runFx(["ask", "--no-save", "--no-color", "hi"], { cwd: workspace, env, timeoutMs: TIMEOUT });
  expect(err.code, `trace: ${tracePath}`).toBe(1);
  const errOut = err.stdout + err.stderr;
  for (const leak of ["eyJzdWIiOiJ0b2tfdGVzdF8xMjM0In0", "tok_test_sig_1234567890", "tok_test_cut2", "tok_test_cut3", "tok_test_ellip"]) {
    expect(errOut, `trace: ${tracePath}`).not.toContain(leak);
  }
  expect(errOut, `trace: ${tracePath}`).toContain("bare=[redacted]");
  expect(errOut, `trace: ${tracePath}`).toContain('json={"x-grafana-id":"[redacted]"}');
  expect(errOut, `trace: ${tracePath}`).toContain("cut2=[redacted]...");
  expect(errOut, `trace: ${tracePath}`).toContain("cut3=[redacted]...");
  expect(errOut, `trace: ${tracePath}`).toContain("ellip=[redacted]\u{2026}");
  for (const keep of harmless) expect(err.stderr, `trace: ${tracePath}`).toContain(keep);

  const tool = await runFx(["ask", "--json", "--no-save", "--no-color", "run"], { cwd: workspace, env, timeoutMs: TIMEOUT });
  expect(tool.code, `trace: ${tracePath}`).toBe(0);
  for (const leak of [jwt, cutSeg2, "eyJhbGciOiJIUzI1NiJ9", "eyJzdWIiOiJ0b2tfdGVzdF8xMjM0In0", "tok_test_sig_1234567890", "tok_test_cut2"]) {
    expect(tool.stdout, `trace: ${tracePath}`).not.toContain(leak);
    expect(tool.stderr, `trace: ${tracePath}`).not.toContain(leak);
  }
  expect(tool.stdout, `trace: ${tracePath}`).toContain("[redacted]");

  const trace = readFileSync(tracePath, "utf8");
  for (const leak of ["eyJzdWIiOiJ0b2tfdGVzdF8xMjM0In0", "tok_test_sig_1234567890", "tok_test_cut2", "tok_test_cut3", "tok_test_ellip"]) {
    expect(trace, `trace: ${tracePath}`).not.toContain(leak);
  }
  expect(trace, `trace: ${tracePath}`).toContain("event=secret_redacted_v1");
  expect(trace, `trace: ${tracePath}`).toContain("kind=jwt");
}, TIMEOUT * 2);

test("jwt_mask: outside seeded fuzz masks random bare and cut-short JWTs", async () => {
  expect(existsSync(FX_BIN)).toBe(true);
  const { home, workspace } = createRoot();
  const tracePath = join(home, "jwt-fuzz-trace.log");
  const rng = mulberry32(0x20261230);
  const batches: string[] = [];
  const benign: string[] = [];
  let cur = "";
  for (let i = 0; i < 24; i++) {
    const hdr = `eyJ${randB64Url(rng, 4 + Math.floor(rng() * 10))}`;
    const tag = `tok_test_j${i}_${Math.floor(rng() * 0xffff).toString(16)}`;
    const pay = `eyJ${tag}${randB64Url(rng, 2 + Math.floor(rng() * 8))}`;
    const sig = `sig${tag}${randB64Url(rng, 2 + Math.floor(rng() * 10))}`;
    const jwt = `${hdr}.${pay}.${sig}`;
    const item = [
      jwt,
      `{"x-custom-id":"${jwt}"}`,
      `https://example.com/cb?state=${jwt}`,
      `${hdr}.eyJ${tag}...`,
      `${hdr}.${pay}.ab\u{2026}`,
    ][i % 5]!;
    if (cur.length + 1 + item.length > 500) {
      batches.push(cur);
      cur = item;
    } else {
      cur = cur ? `${cur} ${item}` : item;
    }
    if (i < 6) {
      benign.push(
        [`${hdr}...`, `${hdr}.eyJkeep${i}a`, `${hdr}.eyJkeep${i}a.cccccccc.dddd`, `foo_${hdr}.eyJkeep${i}a.cccccccc`][i % 4]!,
      );
    }
  }
  if (cur) batches.push(cur);
  const gateway = startFakeGateway([...batches.map(badRequest), badRequest(benign.join(" "))]);
  gateways.push(gateway);
  const env = { ...gatewayEnv(home, gateway), FX_SOUND: "0", FX_TRACE_LOG: tracePath };

  for (const _ of batches) {
    const r = await runFx(["ask", "--no-save", "--no-color", "hi"], { cwd: workspace, env, timeoutMs: TIMEOUT });
    expect(r.code, `trace: ${tracePath}`).toBe(1);
    expect(r.stdout + r.stderr, `trace: ${tracePath}`).not.toContain("tok_test_j");
    expect(r.stderr, `trace: ${tracePath}`).toContain("[redacted]");
  }
  const safe = await runFx(["ask", "--no-save", "--no-color", "hi"], { cwd: workspace, env, timeoutMs: TIMEOUT });
  expect(safe.code, `trace: ${tracePath}`).toBe(1);
  for (const keep of benign) expect(safe.stderr, `trace: ${tracePath}`).toContain(keep);

  const trace = readFileSync(tracePath, "utf8");
  expect(trace, `trace: ${tracePath}`).not.toContain("tok_test_j");
  expect(trace, `trace: ${tracePath}`).toContain("event=secret_redacted_v1");
  expect(trace, `trace: ${tracePath}`).toContain("kind=jwt");
}, TIMEOUT * 3);

type CleanShellResult = {
  state: string;
  exit_code?: number;
  signal?: string;
  output_delta: string;
};

type CleanFuzzKind =
  | "quotes"
  | "backslashes"
  | "whitespace"
  | "newlines"
  | "heredoc_no_nl"
  | "crlf"
  | "multiline_cat"
  | "read_eof"
  | "empty_path"
  | "leading_dash"
  | "large_inline_plus"
  | "large_multi_chunk";

type CleanFuzzCase = {
  id: string;
  kind: CleanFuzzKind;
  nonce: string;
  command: string;
  expectedExitCode: number;
  expectedSentinel: string;
};

const CLEAN_FUZZ_ALPHABET = "abcdefghijklmnopqrstuvwxyz0123456789";
const CLEAN_FUZZ_SEED = 0x13572468;
const CLEAN_PKILL_FLAG = process.platform === "darwin" ? "-af" : "-f";

function cleanShellMulberry32(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function cleanShellRandInt(rng: () => number, maxExclusive: number): number {
  return Math.floor(rng() * maxExclusive);
}

function cleanShellToken(rng: () => number, length: number): string {
  let out = "";
  for (let i = 0; i < length; i += 1) {
    out += CLEAN_FUZZ_ALPHABET[cleanShellRandInt(rng, CLEAN_FUZZ_ALPHABET.length)];
  }
  return out;
}

function cleanShellGuardNonce(label: string | number): string {
  return `fx_clean_argv_guard_${process.pid}_${label}_${randomBytes(6).toString("hex")}`;
}

function cleanShellEnv(
  root: { root: string; home: string },
  gateway: ReturnType<typeof startFakeGateway>,
  tracePath: string,
  extra: Record<string, string | undefined> = {},
): Record<string, string | undefined> {
  const fxHome = join(root.root, "fx-home");
  mkdirSync(fxHome, { recursive: true });
  return {
    ...gatewayEnv(root.home, gateway),
    FX_HOME: fxHome,
    FX_SOUND: "0",
    FX_E2E_BUILD_CHANNEL: "dev",
    FX_TRACE_LOG: tracePath,
    FX_TRACE_SCOPES: "core",
    ...extra,
  };
}

function readCleanShellResult(body: string, callId: string): CleanShellResult {
  const request = JSON.parse(body) as { prompt: Array<{ content: unknown }> };
  const parts = request.prompt.flatMap((message) =>
    Array.isArray(message.content) ? message.content : []
  ) as Array<Record<string, unknown>>;
  const result = parts.find((part) => part.type === "tool-result" && part.toolCallId === callId);
  if (!result) throw new Error(`Missing tool result for ${callId}`);
  try {
    return parseToolResultJson<CleanShellResult>(result.output);
  } catch (err) {
    throw new Error(`Non-JSON tool result for ${callId}: ${contentText(result.output)}`, { cause: err });
  }
}

function expectCleanExplicitTrace(tracePath: string, expectedCount: number): number[] {
  const trace = readFileSync(tracePath, "utf8");
  const lines = trace.split("\n").filter((line) => line.includes("command runner explicit environment=clean"));
  const scriptBytes: number[] = [];
  for (const line of lines) {
    const match = /\bscript_bytes=(\d+)\b/.exec(line);
    if (match) scriptBytes.push(Number(match[1]));
  }
  expect(lines, `trace: ${tracePath}`).toHaveLength(expectedCount);
  expect(scriptBytes, `trace: ${tracePath}`).toHaveLength(expectedCount);
  for (const bytes of scriptBytes) {
    expect(bytes, `trace: ${tracePath}`).toBeGreaterThan(0);
  }
  expect(trace, `trace: ${tracePath}`).not.toContain("command runner snapshot");
  return scriptBytes;
}

function cleanShellArgvGuard(nonce: string, psBin = "ps", pkBin = "pkill"): string {
  return [
    `__fx_g_self=$(${psBin} -ww -o args= -p $$)`,
    `__fx_g_parent=$(${psBin} -ww -o args= -p $PPID)`,
    `test -n "$__fx_g_self" && test -n "$__fx_g_parent" && printf 'PS_NONEMPTY\\n' || printf 'PS_EMPTY\\n'`,
    `${pkBin} ${CLEAN_PKILL_FLAG} ${nonce}`,
    `__fx_g_rc=$?`,
    `case "$__fx_g_self $__fx_g_parent" in *${nonce}*) printf 'ARGV_LEAK\\n';; *) printf 'ARGV_OK\\n';; esac`,
    `printf 'PKILL_RC=%s\\n' "$__fx_g_rc"`,
  ].join("\n");
}

function buildCleanFuzzCase(rng: () => number, index: number, kind: CleanFuzzKind): CleanFuzzCase {
  const id = `clean-fuzz-${index}-${kind}`;
  const nonce = cleanShellGuardNonce(index);
  const guard = cleanShellArgvGuard(nonce);
  switch (kind) {
    case "quotes": {
      const qSingle = cleanShellToken(rng, 8);
      const qDouble = cleanShellToken(rng, 8);
      return {
        id,
        kind,
        nonce,
        expectedExitCode: 0,
        expectedSentinel: `Q=[${qSingle}${qDouble}_lit|in"${qDouble}"out|it's]\n`,
        command: `qv='${qDouble}'\nprintf 'Q=[%s|%s|%s]\\n' '${qSingle}'"$qv"'_lit' "in\\"$qv\\"out" 'it'\\''s'\n${guard}`,
      };
    }
    case "backslashes": {
      const tok = cleanShellToken(rng, 8);
      return {
        id,
        kind,
        nonce,
        expectedExitCode: 0,
        expectedSentinel: `BS=[a\\b\\\\c\\n\\t\\$${tok}|d\\e"${tok}]\n`,
        command: `printf 'BS=[%s|%s]\\n' 'a\\b\\\\c\\n\\t\\$${tok}' "d\\\\e\\"${tok}"\n${guard}`,
      };
    }
    case "whitespace": {
      const wsChars = [" ", "\t", "\n"];
      const tok = cleanShellToken(rng, 10);
      let lead = " \t\n";
      let trail = "\n\t ";
      for (let i = 0; i < 1 + cleanShellRandInt(rng, 4); i += 1) {
        lead += wsChars[cleanShellRandInt(rng, wsChars.length)];
      }
      for (let i = 0; i < 1 + cleanShellRandInt(rng, 4); i += 1) {
        trail += wsChars[cleanShellRandInt(rng, wsChars.length)];
      }
      return {
        id,
        kind,
        nonce,
        expectedExitCode: 0,
        expectedSentinel: `WS=[${tok}]\n`,
        command: `${lead}printf 'WS=[%s]\\n' '${tok}'\n${guard}${trail}`,
      };
    }
    case "newlines": {
      const a = cleanShellToken(rng, 6);
      const b = cleanShellToken(rng, 6);
      const c = cleanShellToken(rng, 6);
      return {
        id,
        kind,
        nonce,
        expectedExitCode: 0,
        expectedSentinel: `NL=[${a}:${b}:${c}]\n`,
        command: `n_a='${a}'\nn_b='${b}'\nn_c='${c}'\nprintf 'NL=[%s:%s:%s]\\n' "$n_a" "$n_b" "$n_c"\n${guard}`,
      };
    }
    case "heredoc_no_nl": {
      const tag = `EOF_${cleanShellToken(rng, 6).toUpperCase()}`;
      const l1 = cleanShellToken(rng, 8);
      const l2 = cleanShellToken(rng, 8);
      return {
        id,
        kind,
        nonce,
        expectedExitCode: 0,
        expectedSentinel: `HD=[${l1}]\nHD2=[${l2}]\n`,
        command: `${guard}\ncat <<'${tag}'\nHD=[${l1}]\nHD2=[${l2}]\n${tag}`,
      };
    }
    case "crlf": {
      const a = cleanShellToken(rng, 6);
      const b = cleanShellToken(rng, 6);
      const raw = `${a}\r\n${b}`;
      return {
        id,
        kind,
        nonce,
        expectedExitCode: 0,
        expectedSentinel: `CRLF=[YES:${raw.length}]\n`,
        command:
          `cr_v='${raw}'\n` +
          `case "$cr_v" in *$'\\r'*) cr_seen=YES;; *) cr_seen=NO;; esac\n` +
          `printf 'CRLF=[%s:%s]\\n' "$cr_seen" "\${#cr_v}"\n` +
          guard,
      };
    }
    case "multiline_cat": {
      const tok = cleanShellToken(rng, 8);
      return {
        id,
        kind,
        nonce,
        expectedExitCode: 0,
        expectedSentinel: `MCAT=[:${tok}]\n`,
        command: `mc=$(cat)\nprintf 'MCAT=[%s:%s]\\n' "$mc" '${tok}'\n${guard}`,
      };
    }
    case "read_eof": {
      const tok = cleanShellToken(rng, 8);
      return {
        id,
        kind,
        nonce,
        expectedExitCode: 0,
        expectedSentinel: `READ=EOF:${tok}\n`,
        command: `if read -r rl; then printf 'READ=[%s]\\n' "$rl"; else printf 'READ=EOF:%s\\n' '${tok}'; fi\n${guard}`,
      };
    }
    case "empty_path": {
      const tok = cleanShellToken(rng, 8);
      return {
        id,
        kind,
        nonce,
        expectedExitCode: 0,
        expectedSentinel: `EP=[0:${tok}]\n`,
        command:
          `ps_bin=$(command -v ps)\n` +
          `pk_bin=$(command -v pkill)\n` +
          `PATH=""\n` +
          `printf 'EP=[%s:%s]\\n' "\${#PATH}" '${tok}'\n` +
          cleanShellArgvGuard(nonce, '"$ps_bin"', '"$pk_bin"'),
      };
    }
    case "leading_dash": {
      const tok = cleanShellToken(rng, 8);
      return {
        id,
        kind,
        nonce,
        expectedExitCode: 127,
        expectedSentinel: `DASH=[127:${tok}]\n`,
        command:
          `-not-a-cmd-${tok}\n` +
          `dash_rc=$?\n` +
          `${guard}\n` +
          `printf 'DASH=[%s:%s]\\n' "$dash_rc" '${tok}'\n` +
          `exit "$dash_rc"`,
      };
    }
    case "large_inline_plus":
    case "large_multi_chunk": {
      const head = cleanShellToken(rng, 12);
      const tail = cleanShellToken(rng, 12);
      const multiline = kind === "large_multi_chunk";
      const bodyLen = multiline ? 9200 + cleanShellRandInt(rng, 1800) : 4600 + cleanShellRandInt(rng, 1200);
      let body = "";
      for (let i = 0; i < bodyLen; i += 1) {
        if (multiline && i > 0 && i % 80 === 0) {
          body += "\n";
        } else if (multiline && i % 97 === 0) {
          body += "\\";
        } else {
          body += CLEAN_FUZZ_ALPHABET[cleanShellRandInt(rng, CLEAN_FUZZ_ALPHABET.length)];
        }
      }
      const pad = `${head}${body}${tail}`;
      return {
        id,
        kind,
        nonce,
        expectedExitCode: 0,
        expectedSentinel: `LARGE=[${pad.length}:OK]\n`,
        command:
          `pad='${pad}'\n` +
          `case "$pad" in '${head}'*'${tail}') ends=OK;; *) ends=BAD;; esac\n` +
          `printf 'LARGE=[%s:%s]\\n' "\${#pad}" "$ends"\n` +
          guard,
      };
    }
  }
}

test.skipIf(process.platform === "win32")(
  "profile=clean runs shell command from stdin without exposing it to pkill -f or ps",
  async () => {
    const root = createRoot();
    const tracePath = join(root.root, "clean-stdin-trace.log");
    const pkillNonce = cleanShellGuardNonce("pkill");
    const envNonce = cleanShellGuardNonce("env");

    const pkillCommand = [
      "SELF=$(ps -ww -o args= -p $$)",
      "PARENT=$(ps -ww -o args= -p $PPID)",
      `pkill ${CLEAN_PKILL_FLAG} ${pkillNonce}`,
      "rc=$?",
      `printf 'SELF=%s\\nPARENT=%s\\nSURVIVED rc=%s\\n' "$SELF" "$PARENT" "$rc"`,
    ].join("\n");
    const catCommand = `x=$(cat)\nprintf 'CAT=[%s]\\nAFTER\\n' "$x"`;
    const envCommand = [
      `# ${envNonce}`,
      `/bin/sh -c 'printf "CHILD_VAL=[%s]\\n" "\${__fx_cmd-UNSET}"'`,
      `if env | grep -q '^__fx_cmd='; then printf 'ENV_LEAKED\\n'; else printf 'ENV_CLEAN\\n'; fi`,
      `if env | grep -q ${envNonce}; then printf 'MARKER_LEAKED\\n'; else printf 'MARKER_CLEAN\\n'; fi`,
    ].join("\n");
    const heredocCommand = "cat <<'EOF'\nHEREDOC_ALPHA\nHEREDOC_BETA\nEOF";

    const gateway = startFakeGateway(
      [
        fakeShellRun("clean-pkill", pkillCommand, { profile: "clean" }),
        fakeShellRun("clean-stdin-cat", catCommand, { profile: "clean" }),
        fakeShellRun("clean-env-leak", envCommand, { profile: "clean" }),
        fakeShellRun("clean-heredoc-no-nl", heredocCommand, { profile: "clean" }),
        fakeGatewayFinalText("CLEAN_SHELL_STDIN_DONE\n"),
      ],
      { classifierDecision: "clear" },
    );
    gateways.push(gateway);

    const result = await runFx(
      ["ask", "--permission-mode", "auto", "--json", "--no-save", "Run clean shell stdin checks."],
      {
        cwd: root.workspace,
        env: cleanShellEnv(root, gateway, tracePath, { __fx_cmd: "LEAKED" }),
        timeoutMs: TIMEOUT,
      },
    );

    expect(result.code, `stderr: ${result.stderr}\ntrace: ${tracePath}`).toBe(0);
    expect(JSON.parse(result.stdout).output, `trace: ${tracePath}`).toBe("CLEAN_SHELL_STDIN_DONE\n");
    expect(gateway.requests, `trace: ${tracePath}`).toHaveLength(5);

    const pkillRes = readCleanShellResult(gateway.requests[1]!.body, "clean-pkill");
    const pkillDiag = `res=${JSON.stringify(pkillRes)} trace=${tracePath}`;
    expect(pkillRes.state, pkillDiag).toBe("completed");
    expect(pkillRes.signal, pkillDiag).toBeUndefined();
    expect(pkillRes.exit_code, pkillDiag).toBe(0);
    expect(pkillRes.output_delta, pkillDiag).toContain("SURVIVED rc=1\n");
    const selfLine = pkillRes.output_delta.split("\n").find((line) => line.startsWith("SELF="));
    const parentLine = pkillRes.output_delta.split("\n").find((line) => line.startsWith("PARENT="));
    expect(selfLine, pkillDiag).toBeDefined();
    expect(parentLine, pkillDiag).toBeDefined();
    expect(selfLine!.slice("SELF=".length).trim().length, pkillDiag).toBeGreaterThan(0);
    expect(parentLine!.slice("PARENT=".length).trim().length, pkillDiag).toBeGreaterThan(0);
    expect(selfLine, pkillDiag).not.toContain(pkillNonce);
    expect(parentLine, pkillDiag).not.toContain(pkillNonce);
    expect(pkillRes.output_delta, pkillDiag).not.toContain(pkillNonce);

    const catRes = readCleanShellResult(gateway.requests[2]!.body, "clean-stdin-cat");
    expect(catRes.state, `trace: ${tracePath}`).toBe("completed");
    expect(catRes.exit_code, `trace: ${tracePath}`).toBe(0);
    expect(catRes.output_delta, `trace: ${tracePath}`).toBe("CAT=[]\nAFTER\n");

    const envRes = readCleanShellResult(gateway.requests[3]!.body, "clean-env-leak");
    expect(envRes.state, `trace: ${tracePath}`).toBe("completed");
    expect(envRes.exit_code, `trace: ${tracePath}`).toBe(0);
    expect(envRes.output_delta, `trace: ${tracePath}`).toBe("CHILD_VAL=[UNSET]\nENV_CLEAN\nMARKER_CLEAN\n");

    const heredocRes = readCleanShellResult(gateway.requests[4]!.body, "clean-heredoc-no-nl");
    expect(heredocRes.state, `trace: ${tracePath}`).toBe("completed");
    expect(heredocRes.exit_code, `trace: ${tracePath}`).toBe(0);
    expect(heredocRes.output_delta, `trace: ${tracePath}`).toContain("HEREDOC_ALPHA\nHEREDOC_BETA\n");

    expectCleanExplicitTrace(tracePath, 4);
  },
  TIMEOUT,
);

test.skipIf(process.platform === "win32")(
  "profile=clean stdin command transport preserves output and hides marker across fuzzed commands",
  async () => {
    const iterations = 20;
    const rng = cleanShellMulberry32(CLEAN_FUZZ_SEED);
    const requiredKinds: CleanFuzzKind[] = [
      "quotes",
      "backslashes",
      "whitespace",
      "newlines",
      "heredoc_no_nl",
      "crlf",
      "multiline_cat",
      "read_eof",
      "empty_path",
      "leading_dash",
      "large_inline_plus",
      "large_multi_chunk",
    ];
    const cases: CleanFuzzCase[] = [];
    for (let i = 0; i < iterations; i += 1) {
      const kind = i < requiredKinds.length
        ? requiredKinds[i]!
        : requiredKinds[cleanShellRandInt(rng, requiredKinds.length)]!;
      cases.push(buildCleanFuzzCase(rng, i, kind));
    }
    expect(cases.filter((item) => Buffer.byteLength(item.command, "utf8") > 4096).length).toBeGreaterThanOrEqual(2);

    const root = createRoot();
    const tracePath = join(root.root, "clean-stdin-fuzz-trace.log");
    const gateway = startFakeGateway(
      [
        ...cases.map((item) => fakeShellRun(item.id, item.command, { profile: "clean" })),
        fakeGatewayFinalText("CLEAN_SHELL_FUZZ_DONE\n"),
      ],
      { classifierDecision: "clear" },
    );
    gateways.push(gateway);

    const result = await runFx(
      ["ask", "--permission-mode", "auto", "--json", "--no-save", "Run fuzzed clean shell stdin checks."],
      {
        cwd: root.workspace,
        env: cleanShellEnv(root, gateway, tracePath),
        timeoutMs: TIMEOUT * 2,
      },
    );

    expect(result.code, `stderr: ${result.stderr}\ntrace: ${tracePath}`).toBe(0);
    expect(JSON.parse(result.stdout).output, `trace: ${tracePath}`).toBe("CLEAN_SHELL_FUZZ_DONE\n");
    expect(gateway.requests, `trace: ${tracePath}`).toHaveLength(iterations + 1);

    for (let i = 0; i < cases.length; i += 1) {
      const item = cases[i]!;
      const res = readCleanShellResult(gateway.requests[i + 1]!.body, item.id);
      const diag = `case=${item.id} res=${JSON.stringify(res)} trace=${tracePath}`;
      expect(res.state, diag).toBe("completed");
      expect(res.signal, diag).toBeUndefined();
      expect(res.exit_code, diag).toBe(item.expectedExitCode);
      expect(res.output_delta, diag).toContain("PS_NONEMPTY\n");
      expect(res.output_delta, diag).toContain("ARGV_OK\n");
      expect(res.output_delta, diag).toContain("PKILL_RC=1\n");
      expect(res.output_delta, diag).toContain(item.expectedSentinel);
      expect(res.output_delta, diag).not.toContain("ARGV_LEAK");
      expect(res.output_delta, diag).not.toContain("PS_EMPTY");
      expect(res.output_delta, diag).not.toContain(item.nonce);
    }

    const scriptBytes = expectCleanExplicitTrace(tracePath, iterations);
    expect(scriptBytes.filter((bytes) => bytes > 4096).length, `trace: ${tracePath}`).toBeGreaterThanOrEqual(2);
  },
  TIMEOUT * 2,
);
