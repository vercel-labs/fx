import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync, spawnSync } from "node:child_process";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  FX_BIN,
  HAS_API_KEY,
  makeSkillFixtureRoot,
  REPO_ROOT,
} from "../evals/eval-helpers";
import { waitForCondition } from "./fixtures/shared-helpers";
import { runTrace, traceEndNoticeCount } from "./trace-report";
import { catalogMenuItemCount, catalogMenuShown, readTrace } from "./tui-render-assertions";
import {
  composerContains,
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayTitleDefault,
  fakeGatewayToolCall,
  type FakeGatewayResponse,
  hasEmptyComposer,
  heldFakeGatewayFinalText,
  isComposerLine,
  shellQuote,
  startDynamicFakeGateway,
  startFakeGateway,
  startUpgradeServer,
  TITLE_GENERATION_MARKER,
  nonRepeatingText,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const SKIP = !tmuxAvailable() || !HAS_API_KEY;
const TIMEOUT = 30_000;
const LONG_TIMEOUT = 120_000;
const TRACE_SCOPES = "agent,worker,gateway,tool,permission,history,interrupt,prompt";
const CLIPBOARD_PROGRAM = process.platform === "darwin"
  ? "pbcopy"
  : process.platform === "linux"
    ? "xclip"
    : null;

let session: TmuxSession | null = null;

afterEach(async () => {
  if (session) { await session.kill(); session = null; }
});

async function launchAndWait(): Promise<TmuxSession> {
  const s = await TmuxSession.create();
  await s.waitForComposer(10_000);
  return s;
}

describe.skipIf(!tmuxAvailable())("tui: skills command recovery", () => {
  test(
    "invalid /skills create name reports an inline error and preserves the session",
    async () => {
      const root = makeSkillFixtureRoot();
      const home = join(root, "home");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home);

      try {
        session = await TmuxSession.create({
          cwd: root,
          stderrPath,
          env: { HOME: home },
          width: 100,
          height: 28,
        });
        await session.waitForComposer(10_000);

        await session.sendText("/skills create ../escape-attempt");
        const rejected = await session.waitForText("Invalid skill name.", 5_000);
        expect(rejected).toContain(
          "Use a single directory name without '/' or '\\'.",
        );
        expect(session.isAlive()).toBe(true);
        expect(hasEmptyComposer(rejected)).toBe(true);
        expect(existsSync(join(home, ".fx", "escape-attempt"))).toBe(false);

        await session.sendText("/skills path");
        const recovered = await session.waitForText("fx managed install root:", 5_000);
        expect(hasEmptyComposer(recovered)).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/skills install clones off the input loop: typed text shows while the clone waits, Esc twice stops it, and a local clone installs",
    async () => {
      const fixture = createLocalGitFixture("fx-skills-install-clone-");
      try {
        session = await TmuxSession.create({
          cwd: fixture.root,
          stderrPath: fixture.stderrPath,
          env: { HOME: fixture.home },
          width: 140,
          height: 30,
        });
        await session.waitForComposer(10_000);
        const fx = session.processPid();

        // TmuxSession runs fx with the strict input loop guard, so a clone the
        // input loop waits for ends fx (RULES.md H3).
        await session.sendText(`/skills install ${fixture.heldUrl}`);
        await session.waitForText(`Installing from ${fixture.heldUrl}...`, 5_000);
        await session.waitForPane(() => fixture.heldRequests() > 0 && cloneProcesses(fixture.heldUrl).length > 0, 10_000);
        const heldClone = cloneProcesses(fixture.heldUrl);
        const typedAt = Date.now();
        await session.sendLiteralText("typed while cloning");
        await session.waitForText("typed while cloning", 1_000);
        expect(Date.now() - typedAt).toBeLessThan(1_000);

        // Esc twice stops the clone and its helpers, as it stops other work,
        // and keeps the draft.
        await session.sendInterruptEscapePair();
        await session.waitForText(`Stopped installing from ${fixture.heldUrl}.`, 5_000);
        expect(await waitForCondition(() => heldClone.every((pid) => !processRuns(pid)), 5_000)).toBe(true);
        expect(await session.capturePane()).toContain("typed while cloning");
        await session.sendKeys("C-u");
        await session.waitForPane((pane) => !pane.includes("typed while cloning"), 5_000);

        await session.sendText(`/skills install ${fixture.url}`);
        await session.waitForText("Installed: e2e-clone-skill", 15_000);
        expect(existsSync(join(fixture.home, ".fx", "skills", "pack", "SKILL.md"))).toBe(true);
        expect(cloneProcesses(fixture.url)).toEqual([]);
        expect(processRuns(fx)).toBe(true);
        expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        fixture.stop();
      }
    },
    TIMEOUT * 2,
  );

  test(
    "/quit while /skills install waits on a held clone ends fx at once and stops the clone",
    async () => {
      const fixture = createLocalGitFixture("fx-skills-install-quit-");
      try {
        session = await TmuxSession.create({
          cwd: fixture.root,
          stderrPath: fixture.stderrPath,
          env: { HOME: fixture.home },
          width: 140,
          height: 30,
        });
        await session.waitForComposer(10_000);
        const fx = session.processPid();
        await session.sendText(`/skills install ${fixture.heldUrl}`);
        await session.waitForPane(() => fixture.heldRequests() > 0 && cloneProcesses(fixture.heldUrl).length > 0, 10_000);
        const heldClone = cloneProcesses(fixture.heldUrl);

        // The exit stops the clone through the process door and does not wait
        // for its time limit (RULES.md P2).
        const quitAt = Date.now();
        await session.sendText("/quit");
        expect(await waitForCondition(() => !processRuns(fx), TIMEOUT)).toBe(true);
        expect(Date.now() - quitAt).toBeLessThan(3_000);
        expect(await waitForCondition(() => heldClone.every((pid) => !processRuns(pid)), 5_000)).toBe(true);
        expect(await session.waitForSessionEnd()).toBe(true);
        expect(existsSync(join(fixture.home, ".fx", "skills", "pack"))).toBe(false);
        expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        fixture.stop();
      }
    },
    TIMEOUT * 2,
  );

  test(
    "/skills install prefers the HTTP repository over a matching folder name in the working directory",
    async () => {
      const fixture = createLocalGitFixture("fx-skills-install-http-folder-");
      const tracePath = join(fixture.root, "trace.log");
      try {
        const parsed = new URL(fixture.url);
        const matchingDir = join(fixture.root, "http:", parsed.host, "pack.git");
        mkdirSync(matchingDir, { recursive: true });
        writeFileSync(
          join(matchingDir, "SKILL.md"),
          "---\nname: local-folder-skill\ndescription: Local folder in the working directory\n---\n\nlocal\n",
        );

        session = await TmuxSession.create({
          cwd: fixture.root,
          stderrPath: fixture.stderrPath,
          env: {
            HOME: fixture.home,
            FX_DISABLE_KEYCHAIN: "1",
            FX_TRACE_LOG: tracePath,
          },
          width: 140,
          height: 30,
        });
        await session.waitForComposer(10_000);
        await session.sendText(`/skills install ${fixture.url}`);
        await session.waitForText("Installed:", 15_000);
        const pane = await session.capturePane();
        expect({ ok: pane.includes("Installed: e2e-clone-skill"), tracePath }).toEqual({ ok: true, tracePath });
        const installedPath = join(fixture.home, ".fx", "skills", "pack", "SKILL.md");
        expect(existsSync(installedPath)).toBe(true);
        const installed = readFileSync(installedPath, "utf8");
        expect(installed).toContain("name: e2e-clone-skill");
        expect(installed).not.toContain("local-folder-skill");
        expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        fixture.stop();
      }
    },
    TIMEOUT * 2,
  );
});

type LocalGitFixture = {
  root: string;
  home: string;
  stderrPath: string;
  /// A repository with one skill, served over git's smart HTTP.
  url: string;
  /// A repository URL whose server never answers, as a remote that stalls.
  heldUrl: string;
  heldRequests: () => number;
  stop: () => void;
};

/// A local git server on 127.0.0.1 with one skill repository, so no test
/// clones from the network.
function createLocalGitFixture(_prefix: string): LocalGitFixture {
  const root = makeSkillFixtureRoot();
  const home = join(root, "home");
  const work = join(root, "work");
  const repos = join(root, "repos");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(home);
  mkdirSync(work);
  mkdirSync(repos);
  writeFileSync(stderrPath, "");
  writeFileSync(
    join(work, "SKILL.md"),
    "---\nname: e2e-clone-skill\ndescription: Installed from a local git server\n---\n\nbody\n",
  );
  const gitEnv = { PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, GIT_CONFIG_NOSYSTEM: "1" };
  const git = (cwd: string, ...args: string[]) =>
    execFileSync("git", args, { cwd, env: gitEnv, stdio: "ignore", timeout: 10_000 });
  git(work, "init", "-q", "-b", "main");
  git(work, "add", "SKILL.md");
  git(work, "-c", "user.name=Example", "-c", "user.email=example@example.com", "commit", "-q", "-m", "Add skill");
  git(root, "clone", "-q", "--bare", work, join(repos, "pack.git"));

  let held = 0;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    async fetch(request) {
      const url = new URL(request.url);
      if (url.pathname.startsWith("/held/")) {
        held += 1;
        return await new Promise<Response>(() => {});
      }
      return await gitHttpBackend(request, url, repos, gitEnv.PATH);
    },
  });
  const base = `http://127.0.0.1:${server.port}`;
  return {
    root,
    home,
    stderrPath,
    url: `${base}/pack.git`,
    heldUrl: `${base}/held/pack.git`,
    heldRequests: () => held,
    stop: () => {
      server.stop(true);
      rmSync(root, { recursive: true, force: true });
    },
  };
}

/// Answers one request with `git http-backend`, as a CGI script.
async function gitHttpBackend(request: Request, url: URL, projectRoot: string, path: string): Promise<Response> {
  const body = new Uint8Array(await request.arrayBuffer());
  const backend = Bun.spawn(["git", "http-backend"], {
    env: {
      PATH: path,
      GIT_PROJECT_ROOT: projectRoot,
      GIT_HTTP_EXPORT_ALL: "1",
      GIT_CONFIG_NOSYSTEM: "1",
      PATH_INFO: url.pathname,
      QUERY_STRING: url.search.slice(1),
      REQUEST_METHOD: request.method,
      CONTENT_TYPE: request.headers.get("content-type") ?? "",
      CONTENT_LENGTH: String(body.length),
      HTTP_CONTENT_ENCODING: request.headers.get("content-encoding") ?? "",
      GIT_PROTOCOL: request.headers.get("git-protocol") ?? "",
      REMOTE_ADDR: "127.0.0.1",
    },
    stdin: body,
    stdout: "pipe",
    stderr: "ignore",
  });
  const out = Buffer.from(await new Response(backend.stdout).arrayBuffer());
  await backend.exited;
  const crlf = out.indexOf("\r\n\r\n");
  const headerEnd = crlf >= 0 ? crlf : out.indexOf("\n\n");
  const bodyStart = headerEnd + (crlf >= 0 ? 4 : 2);
  const headers = new Headers();
  let status = 200;
  for (const line of out.subarray(0, headerEnd).toString("utf8").split(/\r?\n/)) {
    const colon = line.indexOf(":");
    if (colon < 0) continue;
    const name = line.slice(0, colon).trim();
    const value = line.slice(colon + 1).trim();
    if (name.toLowerCase() === "status") status = Number.parseInt(value, 10);
    else headers.append(name, value);
  }
  return new Response(out.subarray(bodyStart), { status, headers });
}

/// The processes whose command line names `url`: the clone and its remote helper.
function cloneProcesses(url: string): number[] {
  const result = spawnSync("pgrep", ["-f", url], { encoding: "utf8", timeout: 10_000 });
  // pgrep exits 1 when nothing matches.
  if (result.status === 1) return [];
  if (result.status !== 0) throw new Error(`pgrep -f ${url} failed: ${result.stderr}`);
  return result.stdout.split("\n").filter(Boolean).map(Number);
}

function processRuns(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

function startFakeCreditsGateway(options: { delayMs?: number } = {}) {
  const requests: Array<{
    method: string;
    path: string;
    authorizationMatchesExpected: boolean;
  }> = [];
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    async fetch(request) {
      requests.push({
        method: request.method,
        path: new URL(request.url).pathname,
        authorizationMatchesExpected:
          request.headers.get("authorization") ===
          "Bearer credits-fake-key",
      });
      if (options.delayMs) await Bun.sleep(options.delayMs);
      return Response.json(
        { error: { code: "credit_card_required", message: "Buy credits to use AI Gateway." } },
        { status: 403 },
      );
    },
  });
  return {
    url: `http://127.0.0.1:${server.port}/v1/credits`,
    requests,
    stop() {
      server.stop(true);
    },
  };
}

/// Waits until the fake has seen `count` requests.
async function waitForRequestCount(requests: unknown[], count: number) {
  const deadline = Date.now() + 10_000;
  while (requests.length < count && Date.now() < deadline) await Bun.sleep(25);
  expect(requests).toHaveLength(count);
}

describe.skipIf(!tmuxAvailable())("tui: credits slash command", () => {
  test(
    "/credits shows actionable Gateway denial and returns to prompt",
    async () => {
      const gateway = startFakeCreditsGateway();
      const home = createIsolatedTestHome();
      try {
        session = await TmuxSession.create({
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "credits-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_TEST_GATEWAY_CREDITS_URL: gateway.url,
            // A chosen model skips the startup Token Pass check, so the only
            // credits requests are the ones /credits sends.
            FX_MODEL: FAKE_GATEWAY_MODEL,
          },
          width: 120,
          height: 40,
        });
        await session.waitForComposer(10_000);
        // fx asks once at launch whether the team has Token Pass; that
        // denial says nothing about Token Pass, so the screen shows nothing.
        await waitForRequestCount(gateway.requests, 1);

        await session.sendText("/credits");
        await session.waitForText("Buy credits to use AI Gateway.", 10_000);
        await session.waitForComposer(10_000);

        const scrollback = await session.captureFullScrollback();
        const credits = { method: "GET", path: "/v1/credits", authorizationMatchesExpected: true };
        expect(gateway.requests).toEqual([credits, credits]);
        expect(scrollback).toContain("API access denied");
        expect(scrollback).toContain("HTTP 403");
        expect(scrollback).toContain("Buy credits to use AI Gateway.");
        expect(hasEmptyComposer(scrollback)).toBe(true);
      } finally {
        gateway.stop();
        try {
          if (session) {
            await session.kill();
            session = null;
          }
        } finally {
          cleanupIsolatedTestHome(home);
        }
      }
    },
    TIMEOUT,
  );

  test(
    "/credits keeps the composer responsive while the Gateway answers slowly",
    async () => {
      // Before the lookup moved off the input loop, fx froze for this long.
      const gateway = startFakeCreditsGateway({ delayMs: 3_000 });
      const home = createIsolatedTestHome();
      const stderrPath = join(home, "stderr.log");
      try {
        session = await TmuxSession.create({
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "credits-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_TEST_GATEWAY_CREDITS_URL: gateway.url,
            // A chosen model skips the startup Token Pass check, so the only
            // credits requests are the ones /credits sends.
            FX_MODEL: FAKE_GATEWAY_MODEL,
          },
          stderrPath,
          width: 120,
          height: 40,
        });
        await session.waitForComposer(10_000);
        // The launch check for Token Pass is in flight too, and does not
        // hold /credits.
        await waitForRequestCount(gateway.requests, 1);

        await session.sendText("/credits");
        await session.waitForText("Checking credits…", 1_000);
        const draft = "TYPING_WHILE_CREDITS_LOAD";
        await session.sendLiteral(draft);
        await session.waitForPane((pane) => pane.includes(draft), 1_000);
        await session.sendKeys("C-u");
        await session.sendKeys("C-k");
        await session.sendText("/credits");
        await session.waitForText("Credits are still loading.", 1_000);

        await session.waitForText("Buy credits to use AI Gateway.", 10_000);
        await session.waitForComposer(10_000);
        expect(gateway.requests).toHaveLength(2);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        gateway.stop();
        try {
          if (session) {
            await session.kill();
            session = null;
          }
        } finally {
          cleanupIsolatedTestHome(home);
        }
      }
    },
    TIMEOUT,
  );
});

describe.skipIf(!tmuxAvailable())("tui: copy history", () => {
  test(
    "recalling /copy leaves Up available for older history",
    async () => {
      const home = createIsolatedTestHome();
      try {
        session = await TmuxSession.create({ env: { HOME: home } });
        await session.waitForComposer(10_000);
        await session.sendText("/copy older");
        await session.waitForText("No assistant reply to copy.", 5_000);
        await session.sendText("/copy");
        await session.waitForPane((pane) => pane.split("\n").filter(isComposerLine).at(-1)?.includes("/copy") === false, 5_000);
        await session.sendKeys("Up");
        await session.waitForPane((pane) => pane.split("\n").filter(isComposerLine).at(-1)?.includes("/copy") ?? false, 5_000);
        await session.sendKeys("Up");
        await session.sendKeys("Up");
        await session.waitForPane((pane) => pane.split("\n").filter(isComposerLine).at(-1)?.includes("/copy older") ?? false, 5_000);
        expect(session.isAlive()).toBe(true);
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );
});

/** The pane's last row with text: the footer's status line. */
function statusLine(pane: string): string {
  return pane.trimEnd().split("\n").at(-1) ?? "";
}

/** Fails unless `text` shows on the status line and on no row above it, where the transcript is. */
function expectOnlyOnStatusLine(pane: string, text: string): void {
  const rows = pane.trimEnd().split("\n");
  expect(statusLine(pane)).toContain(text);
  expect(rows.slice(0, -1).join("\n")).not.toContain(text);
}

// A short note, such as the answer to /copy or the end of /trace, shows in the footer's status line and goes after
// a few seconds; the transcript never holds it (`src/core/output/status_note.zig`).
describe.skipIf(!tmuxAvailable())("tui: status notes", () => {
  test(
    "a /copy note shows in the status line, never in the transcript, and goes away",
    async () => {
      const home = createIsolatedTestHome();
      try {
        session = await TmuxSession.create({ env: { HOME: home }, width: 100, height: 24 });
        await session.waitForComposer(10_000);
        await session.sendText("/copy");
        const pane = await session.waitForText("No assistant reply to copy.", 5_000);
        expectOnlyOnStatusLine(pane, "No assistant reply to copy.");
        await session.waitForPane((current) => !current.includes("No assistant reply to copy."), 10_000);
        expect(await session.captureFullScrollback()).not.toContain("No assistant reply to copy.");
        expect(session.isAlive()).toBe(true);
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "/trace starts and ends in the status line, and the transcript keeps only a saved trace's path",
    async () => {
      const home = createIsolatedTestHome();
      const tmpDir = join(home, "tmp");
      mkdirSync(tmpDir);
      try {
        session = await TmuxSession.create({ env: { HOME: home, TMPDIR: tmpDir }, width: 200, height: 24 });
        await session.waitForComposer(10_000);
        const report = await runTrace(session, tmpDir, 15_000);
        const pane = await session.capturePane();
        expect(traceEndNoticeCount(statusLine(pane))).toBe(1);
        expect(traceEndNoticeCount(pane.trimEnd().split("\n").slice(0, -1).join("\n"))).toBe(0);
        await session.waitForPane((current) => traceEndNoticeCount(current) === 0, 12_000);
        const scrollback = await session.captureFullScrollback();
        expect(traceEndNoticeCount(scrollback)).toBe(0);
        // Linux copies no trace to the clipboard, so the trace is saved, and the transcript names its whole path.
        if (process.platform === "linux") expect(scrollback.replace(/\s+/g, "")).toContain(`Tracesavedat${report.path}.`);
        expect(session.isAlive()).toBe(true);
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        cleanupIsolatedTestHome(home);
      }
    },
    LONG_TIMEOUT,
  );

  test(
    "/trace shows its result in the status line while an update waits, and the update notice returns after it goes",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-trace-update-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(home); mkdirSync(workspace);
      const installedFx = join(root, "fx");
      copyFileSync(FX_BIN, installedFx); chmodSync(installedFx, 0o755);
      const gateway = startFakeGateway([fakeGatewayFinalText("Local title")]);
      const release = startUpgradeServer(root, join(root, "upgrade-argv.log"));
      try {
        session = await TmuxSession.create({
          cmd: shellQuote(installedFx), cwd: workspace, width: 200, height: 24,
          env: {
            HOME: home, AI_GATEWAY_API_KEY: "fake-tui-trace-update-key", VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_AUTO_UPGRADE: "1", FX_TEST_UPGRADE_BASE_URL: release.baseUrl, FX_TEST_UPGRADE_IDLE_QUIET_MS: "3600000",
            FX_SOUND: "0", NO_COLOR: "1", TMPDIR: root,
          },
        });
        await session.waitForComposer(TIMEOUT);
        await session.waitForText("Update ready: ctrl+g to reload", LONG_TIMEOUT);
        await session.sendText("/trace");
        await session.waitForPane((pane) => traceEndNoticeCount(statusLine(pane)) > 0, 15_000);
        await session.waitForPane((pane) => traceEndNoticeCount(statusLine(pane)) === 0 && statusLine(pane).includes("Update ready: ctrl+g to reload"), 15_000);
      } finally {
        release.stop(); gateway.stop();
        if (session) await session.kill();
        session = null;
        rmSync(root, { recursive: true, force: true });
      }
    },
    LONG_TIMEOUT * 2,
  );

  test(
    "a trace during a streamed reply and /stats after it count the reply's pieces and the footer lines the screen wrote",
    async () => {
      const home = createIsolatedTestHome();
      const tmpDir = join(home, "tmp");
      mkdirSync(tmpDir);
      const held = heldFakeGatewayFinalText();
      const gateway = startDynamicFakeGateway(() => held.response);
      try {
        session = await TmuxSession.create({
          env: {
            HOME: home,
            TMPDIR: tmpDir,
            AI_GATEWAY_API_KEY: "stream-count-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
          },
          width: 100,
          height: 24,
        });
        await session.waitForComposer(10_000);
        await session.sendText("Stream some lines.");
        held.send("first streamed line\n");
        held.send("second streamed line\n");
        await session.waitForText("second streamed line", 10_000);

        const during = await runTrace(session, tmpDir, 15_000);
        const state = during.one("current_state") as {
          stream: { active: boolean; chunks: number };
          metrics: { stream_chunks: number; footer_updates: number };
        };
        expect(state.stream.active).toBe(true);
        expect(state.stream.chunks).toBeGreaterThan(0);
        expect(state.metrics.stream_chunks).toBeGreaterThan(0);
        expect(state.metrics.footer_updates).toBeGreaterThan(0);

        held.release("last streamed line");
        await session.waitForText("last streamed line", 10_000);
        await session.waitForComposer(10_000);
        await session.sendText("/stats");
        const pane = await session.waitForText(/stream_chunks=\d+/, 5_000);
        const stats = /footer_updates=(\d+), stream_chunks=(\d+)/.exec(pane);
        expect(stats).not.toBeNull();
        expect(Number(stats![1])).toBeGreaterThanOrEqual(state.metrics.footer_updates);
        expect(Number(stats![2])).toBeGreaterThan(state.metrics.stream_chunks);
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    LONG_TIMEOUT,
  );
});

describe.skipIf(!tmuxAvailable())("tui: trace stop keys", () => {
  test(
    "a trace names the key that stopped each turn and the turn it stopped, and a trace before any says none did",
    async () => {
      const home = createIsolatedTestHome();
      const tmpDir = join(home, "tmp");
      mkdirSync(tmpDir);
      // Each turn's request stays open with no bytes until fx cancels it.
      let requests = 0;
      let cancelled = 0;
      const gateway = startDynamicFakeGateway((body) => {
        if (body.includes(TITLE_GENERATION_MARKER)) return fakeGatewayTitleDefault();
        requests += 1;
        return new Response(
          new ReadableStream<Uint8Array>({
            cancel() {
              cancelled += 1;
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        );
      });
      try {
        session = await TmuxSession.create({
          env: {
            HOME: home,
            TMPDIR: tmpDir,
            AI_GATEWAY_API_KEY: "stop-key-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
          },
          width: 100,
          height: 24,
        });
        await session.waitForComposer(10_000);
        const before = await runTrace(session, tmpDir, 15_000);
        expect(before.one("key_stops").retained).toBe(0);
        expect(before.all("key_stop")).toHaveLength(0);

        // Esc arms, and a second Esc stops the first turn.
        await session.sendText("First request.");
        expect(await waitForCondition(() => requests >= 1, 10_000)).toBe(true);
        await session.sendKeys("Escape");
        await session.waitForText("esc again to interrupt", 5_000);
        await session.sendKeys("Escape");
        expect(await waitForCondition(() => cancelled >= 1, 10_000)).toBe(true);
        await session.waitForComposer(10_000);

        // One Ctrl+C stops the second.
        await session.sendText("Second request.");
        expect(await waitForCondition(() => requests >= 2, 10_000)).toBe(true);
        await session.sendKeys("C-c");
        expect(await waitForCondition(() => cancelled >= 2, 10_000)).toBe(true);
        await session.waitForComposer(10_000);

        const after = await runTrace(session, tmpDir, 15_000);
        expect(after.one("key_stops").retained).toBe(2);
        const stops = after.all("key_stop");
        expect(stops.map((stop) => [stop.key, stop.stopped, stop.source])).toEqual([
          ["esc_esc", "turn", "parent"],
          ["ctrl_c", "turn", "parent"],
        ]);
        expect(Number(stops[0]!.esc_gap_ms)).toBeGreaterThanOrEqual(0);
        expect(Number(stops[0]!.esc_gap_ms)).toBeLessThanOrEqual(1_000);
        expect(stops[1]!.esc_gap_ms).toBeUndefined();
        // Each names the turn whose request it cancelled.
        const cancelledTurns = after.all("network_call").filter((call) => call.error === "Cancelled").map((call) => call.turn_id);
        expect(cancelledTurns).toHaveLength(2);
        expect(stops.map((stop) => stop.turn_id)).toEqual(cancelledTurns);
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    LONG_TIMEOUT,
  );

  test(
    "Esc Esc on a subagent's screen stops only its turn, and the trace names that subagent",
    async () => {
      const home = createIsolatedTestHome();
      const tmpDir = join(home, "tmp");
      mkdirSync(tmpDir);
      const mainPrompt = "STOP_KEY_MAIN start a helper.";
      const childTask = "STOP_KEY_CHILD_TASK";
      const spawnId = "stop_key_spawn";
      const opened = { main: 0, child: 0 };
      const cancelled = { main: 0, child: 0 };
      const held = (agent: "main" | "child") => {
        opened[agent] += 1;
        return new Response(
          new ReadableStream<Uint8Array>({
            cancel() {
              cancelled[agent] += 1;
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        );
      };
      // A child's own user messages hold its task and never the main prompt.
      const isChild = (body: string) => {
        const users = (JSON.parse(body).prompt ?? [])
          .filter((message: { role?: string }) => message.role === "user")
          .map((message: unknown) => JSON.stringify(message));
        return users.some((text: string) => text.includes(childTask)) && !users.some((text: string) => text.includes("STOP_KEY_MAIN"));
      };
      const gateway = startDynamicFakeGateway((body) => {
        if (body.includes(TITLE_GENERATION_MARKER)) return fakeGatewayTitleDefault();
        if (isChild(body)) return held("child");
        if (!body.includes(spawnId)) {
          return fakeGatewayToolCall(spawnId, "subagent", { request: { action: "message", agent: "helper", message: childTask } });
        }
        return held("main");
      });
      try {
        session = await TmuxSession.create({
          env: {
            HOME: home,
            TMPDIR: tmpDir,
            AI_GATEWAY_API_KEY: "stop-key-child-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
          },
          width: 100,
          height: 30,
        });
        await session.waitForComposer(10_000);
        await session.sendText(mainPrompt);
        expect(await waitForCondition(() => opened.main >= 1 && opened.child >= 1, 15_000)).toBe(true);

        // Ctrl+X, Down, and Enter show the subagent; Esc Esc there stops its turn.
        await session.sendKeys("C-x");
        await session.waitForText("enter switch", 5_000);
        await session.sendKeys("Down");
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => !pane.includes("enter switch"), 5_000);
        await session.sendKeys("Escape");
        await session.waitForText("esc again to interrupt", 5_000);
        await session.sendKeys("Escape");
        expect(await waitForCondition(() => cancelled.child >= 1, 10_000)).toBe(true);

        // Back on the main screen, the main turn still waits on its request.
        await session.sendKeys("C-x");
        await session.waitForText("enter switch", 5_000);
        await session.sendKeys("Up");
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => !pane.includes("enter switch"), 5_000);
        const report = await runTrace(session, tmpDir, 15_000);
        expect(cancelled.main).toBe(0);

        expect(report.one("key_stops").retained).toBe(1);
        const stop = report.one("key_stop");
        expect([stop.key, stop.stopped, stop.source]).toEqual(["esc_esc", "turn", "subagent"]);
        const childCall = report.all("network_call").find((call) => call.error === "Cancelled");
        expect(childCall?.source).toBe("subagent");
        expect(stop.subagent_id).toBe(childCall!.subagent_id);
        expect(stop.turn_id).toBe(childCall!.turn_id);
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    LONG_TIMEOUT,
  );
});

describe.skipIf(!tmuxAvailable())("tui: trace surface events", () => {
  test(
    "a trace's renderer events name each footer surface the person saw and closed, with the screen size, and no typed text",
    async () => {
      const home = createIsolatedTestHome();
      const tmpDir = join(home, "tmp");
      mkdirSync(tmpDir);
      try {
        session = await TmuxSession.create({ env: { HOME: home, TMPDIR: tmpDir }, width: 60, height: 20 });
        await session.waitForComposer(10_000);
        // A menu opens and closes in a small screen, then the screen grows before /trace.
        await session.sendText("/help");
        await session.waitForText("esc close", 5_000);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes("esc close"), 5_000);
        await session.resizeWindow(104, 28);
        await session.waitForComposer(10_000);
        const report = await runTrace(session, tmpDir, 15_000);

        const surfaces = report.all("renderer_event").filter((event) => event.kind === "surface").map((event) => String(event.detail));
        const helpOpened = surfaces.indexOf("surface=help was=slash cols=60 rows=20");
        const helpClosed = surfaces.indexOf("surface=composer was=help cols=60 rows=20");
        const traceMenu = surfaces.indexOf("surface=slash was=composer cols=104 rows=28");
        expect(surfaces[0]).toBe("surface=slash was=composer cols=60 rows=20");
        expect(helpOpened).toBeGreaterThan(0);
        expect(helpClosed).toBeGreaterThan(helpOpened);
        expect(traceMenu).toBeGreaterThan(helpClosed);
        // The events name surfaces, never what the person typed.
        for (const detail of surfaces) expect(detail).not.toMatch(/\/(help|trace)/);
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        cleanupIsolatedTestHome(home);
      }
    },
    LONG_TIMEOUT,
  );

  // The full transcript and the approval screen own the alternate screen, so their frames commit on paths of
  // their own, not the inline footer's.
  const FULL_TRANSCRIPT_FOOTER = "esc close · pgup/pgdn scroll";

  function surfaceEvents(report: Awaited<ReturnType<typeof runTrace>>): string[] {
    return report.all("renderer_event").filter((event) => event.kind === "surface").map((event) => String(event.detail));
  }

  async function startAskingSession(home: string, responses: FakeGatewayResponse[], width: number, height: number) {
    const tmpDir = join(home, "tmp");
    const workspace = join(home, "workspace");
    mkdirSync(tmpDir);
    mkdirSync(workspace);
    mkdirSync(join(home, ".fx"));
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission_mode: "ask", permission: {} }));
    const gateway = startFakeGateway(responses);
    session = await TmuxSession.create({
      cwd: workspace,
      env: {
        HOME: home,
        TMPDIR: tmpDir,
        AI_GATEWAY_API_KEY: "trace-surface-fake-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "ask",
      },
      width,
      height,
    });
    await session.waitForComposer(10_000);
    return { session, gateway, tmpDir, workspace };
  }

  test(
    "a trace names the full transcript the person opened and closed",
    async () => {
      const home = createIsolatedTestHome();
      let gateway: { stop(): void } | null = null;
      try {
        const started = await startAskingSession(home, [fakeGatewayFinalText("full transcript reply")], 90, 24);
        gateway = started.gateway;
        await started.session.sendText("Say something.");
        await started.session.waitForReplyAndTurnEnd("full transcript reply", 10_000);
        await started.session.sendKeys("C-o");
        await started.session.waitForText(FULL_TRANSCRIPT_FOOTER, 5_000);
        await started.session.sendKeys("Escape");
        await started.session.waitForPane((pane) => !pane.includes(FULL_TRANSCRIPT_FOOTER), 5_000);
        await started.session.waitForComposer(10_000);
        const surfaces = surfaceEvents(await runTrace(started.session, started.tmpDir, 15_000));

        const opened = surfaces.indexOf("surface=full_transcript was=composer cols=90 rows=24");
        expect(opened).toBeGreaterThanOrEqual(0);
        expect(surfaces.indexOf("surface=composer was=full_transcript cols=90 rows=24")).toBeGreaterThan(opened);
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway?.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    LONG_TIMEOUT,
  );

  test(
    "a trace names the file approval screen the person answered",
    async () => {
      const home = createIsolatedTestHome();
      let gateway: { stop(): void } | null = null;
      try {
        const started = await startAskingSession(home, [
          fakeGatewayToolCall("trace_file_approval", "write_file", { path: "traced.txt", content: "traced\n" }),
          fakeGatewayFinalText("file approval answered"),
        ], 100, 30);
        gateway = started.gateway;
        await started.session.sendText("Write the traced file.");
        await started.session.waitForText("Apply this change?", 10_000);
        await started.session.sendKeys("3");
        await started.session.waitForReplyAndTurnEnd("file approval answered", 10_000);
        await started.session.waitForComposer(10_000);
        const surfaces = surfaceEvents(await runTrace(started.session, started.tmpDir, 15_000));

        const opened = surfaces.indexOf("surface=file_approval was=composer cols=100 rows=30");
        expect(opened).toBeGreaterThanOrEqual(0);
        expect(surfaces.indexOf("surface=composer was=file_approval cols=100 rows=30")).toBeGreaterThan(opened);
        expect(existsSync(join(started.workspace, "traced.txt"))).toBe(false);
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway?.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    LONG_TIMEOUT,
  );

  test(
    "a trace names a command approval that took the whole small screen",
    async () => {
      const home = createIsolatedTestHome();
      let gateway: { stop(): void } | null = null;
      // Too many lines to fit in the footer of a 38x13 screen, so the approval takes the screen.
      const command = Array.from({ length: 14 }, (_, line) => `echo traced-line-${line}`).join("\n");
      try {
        const started = await startAskingSession(home, [
          fakeGatewayToolCall("trace_command_approval", "shell", { action: "run", command }),
          fakeGatewayFinalText("command approval answered"),
        ], 38, 13);
        gateway = started.gateway;
        await started.session.sendText("Run the traced lines.");
        await started.session.waitForText("3. No", 10_000);
        await started.session.sendKeys("3");
        await started.session.sendKeys("Enter");
        await started.session.waitForReplyAndTurnEnd("command approval answered", 10_000);
        await started.session.waitForComposer(10_000);
        await started.session.resizeWindow(104, 28);
        await started.session.waitForComposer(10_000);
        const surfaces = surfaceEvents(await runTrace(started.session, started.tmpDir, 15_000));

        const opened = surfaces.indexOf("surface=approval was=composer cols=38 rows=13");
        expect(opened).toBeGreaterThanOrEqual(0);
        expect(surfaces.indexOf("surface=composer was=approval cols=38 rows=13")).toBeGreaterThan(opened);
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway?.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    LONG_TIMEOUT,
  );
});

describe.skipIf(!tmuxAvailable() || CLIPBOARD_PROGRAM === null)("tui: clipboard host", () => {
  test(
    "/copy picker lists session targets, filters, completes, and survives resize",
    async () => {
      if (CLIPBOARD_PROGRAM === null) throw new Error("unsupported clipboard platform");
      const home = createIsolatedTestHome();
      const stderrPath = join(home, "stderr.log");
      const binDir = join(home, "bin");
      const capturePath = join(home, "clipboard.txt");
      mkdirSync(binDir);
      const clipboardPath = join(binDir, CLIPBOARD_PROGRAM);
      writeFileSync(clipboardPath, "#!/bin/sh\ncat > \"$FX_TEST_CLIPBOARD_CAPTURE\"\n");
      chmodSync(clipboardPath, 0o755);
      const replies = [
        "Ancient reply\n```\nextinctzzzz\n```",
        "Command reply\n```sh\nfind . -name ...\n```",
        "Table reply\n| A | B | C |\n| - | - | - |\n| 1 | 2 | 3 |\n",
        "Newer reply\n```\nnewer code\n```\n> Once upon a time...\n> the end\n\n" +
          Array.from({ length: 40 }, (_, i) => `\`\`\`\nitem_${i}\n\`\`\`\n`).join("\n"),
      ];
      let request = 0;
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText(replies[request++]));
      try {
        session = await TmuxSession.create({
          stderrPath,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "clipboard-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_TEST_CLIPBOARD_CAPTURE: capturePath,
            PATH: `${binDir}:${process.env.PATH ?? ""}`,
          },
          width: 100,
          height: 28,
        });
        await session.waitForComposer(10_000);
        await session.sendText("/copy");
        await session.waitForText("No assistant reply to copy.", 5_000);
        await session.waitForComposer(10_000);
        for (const [i, marker] of ["Ancient reply", "Command reply", "Table reply", "item_39"].entries()) {
          await session.sendText(`reply ${i}`);
          await session.waitForText(marker, 10_000);
          await session.waitForComposer(10_000);
        }

        await session.sendLiteral("/copy");
        await session.waitForText("all", 5_000);
        await session.resizeWindow(70, 20);
        await session.waitForText("all", 5_000);
        await session.sendLiteral(" code_newer");
        await session.waitForText("code_newer_code", 5_000);
        await session.sendKeys("Tab");
        await session.waitForText("/copy code_newer_code", 5_000);
        await session.sendKeys("Enter");
        await session.waitForText("Copied to clipboard.", 5_000);
        expect(readFileSync(capturePath, "utf8")).toBe("newer code\n");

        // Up wraps to the final target, past all 40 code blocks in the newest reply.
        rmSync(capturePath);
        await session.sendLiteral("/copy ");
        await session.sendKeys("Up");
        await session.waitForText("cmd_find_name", 5_000);
        await session.sendKeys("Tab");
        await session.waitForText("/copy cmd_find_name", 5_000);
        await session.sendKeys("Enter");
        await session.waitForPane(() => existsSync(capturePath) && readFileSync(capturePath, "utf8") === "find . -name ...\n", 5_000);
        expect(readFileSync(capturePath, "utf8")).toBe("find . -name ...\n");

        for (const [query, target, text] of [
          ["table_a", "table_a_b_c", "| A | B | C |\n| - | - | - |\n| 1 | 2 | 3 |\n"],
          ["quote_once", "quote_once_upon_a_time", "> Once upon a time...\n> the end\n"],
          ["code_item_39", "code_item_39", "item_39\n"],
        ]) {
          rmSync(capturePath);
          await session.sendLiteral(`/copy ${query}`);
          await session.waitForText(target, 5_000);
          await session.sendKeys("Tab");
          await session.waitForText(`/copy ${target}`, 5_000);
          await session.sendKeys("Enter");
          await session.waitForPane(() => existsSync(capturePath) && readFileSync(capturePath, "utf8") === text, 5_000);
          expect(readFileSync(capturePath, "utf8")).toBe(text);
        }

        await session.sendLiteral("/copy code_extinctzzzz");
        await session.waitForText("No matching copy targets", 5_000);
        await session.sendKeys("Escape");
        expect(session.isAlive()).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "/copy ends a command whose $ a line continuation carries onto an empty line at its closing quote",
    async () => {
      if (CLIPBOARD_PROGRAM === null) throw new Error("unsupported clipboard platform");
      const home = createIsolatedTestHome();
      const binDir = join(home, "bin");
      const capturePath = join(home, "clipboard.txt");
      const stderrPath = join(home, "stderr.log");
      mkdirSync(binDir);
      const clipboardPath = join(binDir, CLIPBOARD_PROGRAM);
      writeFileSync(clipboardPath, "#!/bin/sh\ncat > \"$FX_TEST_CLIPBOARD_CAPTURE\"\n");
      chmodSync(clipboardPath, 0o755);
      // sh, dash, bash, and zsh read `$\<newline><newline>(` as a plain `$`
      // and a newline, so each command ends at its closing quote, and the
      // `$` and `(hello` lines after it are its output.
      const reply =
        "Two commands\n" +
        "```bash\n$ echo \"$\\\n\n(hello\"\n$\n(hello\n$ echo done\ndone\n```\n" +
        "```bash\n$ printf \"${x:-$\\\n\n(hello}\"\n$\n(hello\n$ echo done\ndone\n```\n";
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText(reply));
      try {
        session = await TmuxSession.create({
          stderrPath,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "clipboard-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_TEST_CLIPBOARD_CAPTURE: capturePath,
            PATH: `${binDir}:${process.env.PATH ?? ""}`,
          },
          width: 100,
          height: 28,
        });
        await session.waitForComposer(10_000);
        await session.sendText("show the commands");
        await session.waitForReplyAndTurnEnd("Two commands", 10_000);
        for (const [target, text] of [
          ["cmd_echo", "echo \"$\\\n\n(hello\"\necho done\n"],
          ["cmd_printf_x", "printf \"${x:-$\\\n\n(hello}\"\necho done\n"],
        ]) {
          if (existsSync(capturePath)) rmSync(capturePath);
          await session.sendText(`/copy ${target}`);
          await session.waitForPane(() => existsSync(capturePath) && readFileSync(capturePath, "utf8") === text, 5_000).catch(() => {});
          expect({ target, copied: existsSync(capturePath) ? readFileSync(capturePath, "utf8") : null }).toEqual({ target, copied: text });
        }
        expect(session.isAlive()).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "/copy reads a # after a subshell's ) as a comment, and after a process substitution's ) as part of the word",
    async () => {
      if (CLIPBOARD_PROGRAM === null) throw new Error("unsupported clipboard platform");
      const home = createIsolatedTestHome();
      const binDir = join(home, "bin");
      const capturePath = join(home, "clipboard.txt");
      const stderrPath = join(home, "stderr.log");
      mkdirSync(binDir);
      const clipboardPath = join(binDir, CLIPBOARD_PROGRAM);
      writeFileSync(clipboardPath, "#!/bin/sh\ncat > \"$FX_TEST_CLIPBOARD_CAPTURE\"\n");
      chmodSync(clipboardPath, 0o755);
      // dash, bash, and zsh read `# don't` after the subshell's `)` as a
      // comment, so the first command ends at the `)` of its `$( )`. bash and
      // zsh read `<(echo 1)#2` as one word, so its `'a` opens a quote that the
      // next line closes. The other lines are output.
      const reply =
        "Two blocks\n" +
        "```bash\n$ echo $( (echo 2)# don't\n)\n2\n$ echo next\nnext\n```\n" +
        "```bash\n$ echo <(echo 1)#2 'a\nb'\n/dev/fd/63#2 a\nb\n$ echo $(printf %s <(echo 1)#2)\n/dev/fd/63#2\n$ echo next\nnext\n```\n";
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText(reply));
      try {
        session = await TmuxSession.create({
          stderrPath,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "clipboard-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_TEST_CLIPBOARD_CAPTURE: capturePath,
            PATH: `${binDir}:${process.env.PATH ?? ""}`,
          },
          width: 100,
          height: 28,
        });
        await session.waitForComposer(10_000);
        await session.sendText("show the commands");
        await session.waitForReplyAndTurnEnd("Two blocks", 10_000);
        for (const [target, text] of [
          ["cmd_echo_echo_2_don", "echo $( (echo 2)# don't\n)\necho next\n"],
          ["cmd_echo_echo_1_2", "echo <(echo 1)#2 'a\nb'\necho $(printf %s <(echo 1)#2)\necho next\n"],
        ]) {
          if (existsSync(capturePath)) rmSync(capturePath);
          await session.sendText(`/copy ${target}`);
          await session.waitForPane(() => existsSync(capturePath) && readFileSync(capturePath, "utf8") === text, 5_000).catch(() => {});
          expect({ target, copied: existsSync(capturePath) ? readFileSync(capturePath, "utf8") : null }).toEqual({ target, copied: text });
        }
        expect(session.isAlive()).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "/copy keeps a process substitution whose < and ( a line continuation splits",
    async () => {
      if (CLIPBOARD_PROGRAM === null) throw new Error("unsupported clipboard platform");
      const home = createIsolatedTestHome();
      const binDir = join(home, "bin");
      const capturePath = join(home, "clipboard.txt");
      const stderrPath = join(home, "stderr.log");
      mkdirSync(binDir);
      const clipboardPath = join(binDir, CLIPBOARD_PROGRAM);
      writeFileSync(clipboardPath, "#!/bin/sh\ncat > \"$FX_TEST_CLIPBOARD_CAPTURE\"\n");
      chmodSync(clipboardPath, 0o755);
      // bash reads `<\<newline>(` as `<(`, so the `#` after its `)` is part
      // of the word: the `'a` opens a quote that the next line closes, and
      // the `)` after `#2` closes the `$( )`. The other lines are output.
      const reply =
        "Two blocks\n" +
        "```bash\n$ echo b1 <\\\n(echo 1)#2 'a\nb'\n/dev/fd/63#2 a\nb\n$ echo next\nnext\n```\n" +
        "```bash\n$ echo b3 $(printf %s <\\\n(echo 1)#2)\n/dev/fd/63#2\n$ echo next\nnext\n```\n";
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText(reply));
      try {
        session = await TmuxSession.create({
          stderrPath,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "clipboard-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_TEST_CLIPBOARD_CAPTURE: capturePath,
            PATH: `${binDir}:${process.env.PATH ?? ""}`,
          },
          width: 100,
          height: 28,
        });
        await session.waitForComposer(10_000);
        await session.sendText("show the commands");
        await session.waitForReplyAndTurnEnd("Two blocks", 10_000);
        for (const [target, text] of [
          ["cmd_echo_b1", "echo b1 <\\\n(echo 1)#2 'a\nb'\necho next\n"],
          ["cmd_echo_b3_printf_s", "echo b3 $(printf %s <\\\n(echo 1)#2)\necho next\n"],
        ]) {
          if (existsSync(capturePath)) rmSync(capturePath);
          await session.sendText(`/copy ${target}`);
          await session.waitForPane(() => existsSync(capturePath) && readFileSync(capturePath, "utf8") === text, 5_000).catch(() => {});
          expect({ target, copied: existsSync(capturePath) ? readFileSync(capturePath, "utf8") : null }).toEqual({ target, copied: text });
        }
        expect(session.isAlive()).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "/copy keeps the words after a pattern's ) in its command",
    async () => {
      if (CLIPBOARD_PROGRAM === null) throw new Error("unsupported clipboard platform");
      const home = createIsolatedTestHome();
      const binDir = join(home, "bin");
      const capturePath = join(home, "clipboard.txt");
      const stderrPath = join(home, "stderr.log");
      mkdirSync(binDir);
      const clipboardPath = join(binDir, CLIPBOARD_PROGRAM);
      writeFileSync(clipboardPath, "#!/bin/sh\ncat > \"$FX_TEST_CLIPBOARD_CAPTURE\"\n");
      chmodSync(clipboardPath, 0o755);
      // bash with extglob and zsh read `@(a|b)#'multi` as one word, so its
      // `'` opens a quote that the next line closes, and the `)` after
      // `#2 | wc -c` closes the `$( )`. A line continuation changes nothing:
      // bash reads `@\<newline>( )` as a pattern, while `a=\<newline>(` opens
      // an array and `f(\<newline>)` is a function's empty `()`, so the `#` in
      // or after each starts a comment. A `\` before a ksh pattern's operator
      // makes it a plain byte, so bash reads `g\@( )` as a function's empty
      // `()` too. The other lines are output.
      const reply =
        "Six blocks\n" +
        "```bash\n$ echo p1 @(a|b)#'multi\nline'\n@(a|b)#multi\nline\n$ echo next\nnext\n```\n" +
        "```bash\n$ echo p2 $(printf %s @(a|b)#2 | wc -c)\np2 8\n$ echo next\nnext\n```\n" +
        "```bash\n$ echo p3 @\\\n( )#'q\nr'\np3 @( )#q\nr\n$ echo next\nnext\n```\n" +
        "```bash\n$ echo p4 $(a=\\\n(1 # 'q\n2); echo \"${#a[@]}\")\np4 2\n$ echo next\nnext\n```\n" +
        "```bash\n$ f(\\\n)# don't\nout\n$ echo next\nnext\n```\n" +
        "```bash\n$ g\\@( )# don't\nout\n$ echo next\nnext\n```\n";
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText(reply));
      try {
        session = await TmuxSession.create({
          stderrPath,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "clipboard-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_TEST_CLIPBOARD_CAPTURE: capturePath,
            PATH: `${binDir}:${process.env.PATH ?? ""}`,
          },
          width: 100,
          height: 60,
        });
        await session.waitForComposer(10_000);
        await session.sendText("show the commands");
        await session.waitForReplyAndTurnEnd("Six blocks", 10_000);
        for (const [target, text] of [
          ["cmd_echo_p1_a_b", "echo p1 @(a|b)#'multi\nline'\necho next\n"],
          ["cmd_echo_p2_printf_s", "echo p2 $(printf %s @(a|b)#2 | wc -c)\necho next\n"],
          ["cmd_echo_p3", "echo p3 @\\\n( )#'q\nr'\necho next\n"],
          ["cmd_echo_p4_a", "echo p4 $(a=\\\n(1 # 'q\n2); echo \"${#a[@]}\")\necho next\n"],
          ["cmd_f", "f(\\\n)# don't\necho next\n"],
          ["cmd_g", "g\\@( )# don't\necho next\n"],
        ]) {
          if (existsSync(capturePath)) rmSync(capturePath);
          await session.sendText(`/copy ${target}`);
          await session.waitForPane(() => existsSync(capturePath) && readFileSync(capturePath, "utf8") === text, 5_000).catch(() => {});
          expect({ target, copied: existsSync(capturePath) ? readFileSync(capturePath, "utf8") : null }).toEqual({ target, copied: text });
        }
        expect(session.isAlive()).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "/copy reads a long run of \\ before a ksh operator as bash does",
    async () => {
      if (CLIPBOARD_PROGRAM === null) throw new Error("unsupported clipboard platform");
      const home = createIsolatedTestHome();
      const binDir = join(home, "bin");
      const capturePath = join(home, "clipboard.txt");
      const stderrPath = join(home, "stderr.log");
      mkdirSync(binDir);
      const clipboardPath = join(binDir, CLIPBOARD_PROGRAM);
      writeFileSync(clipboardPath, "#!/bin/sh\ncat > \"$FX_TEST_CLIPBOARD_CAPTURE\"\n");
      chmodSync(clipboardPath, 0o755);
      // /copy keeps only the end of a long command's text. bash with extglob reads 129 `\` before `@` as escaped `\`
      // and an escaped `@`, so `@()` is a function's `()` and the `#` after it starts a comment, and 130 as escaped
      // `\` only, so `@()` is a pattern whose `#'q` opens a quote that the next line closes.
      const odd = "a".repeat(127) + "\\".repeat(129) + "@()# don't\n";
      const even = "echo " + "a".repeat(122) + "\\".repeat(130) + "@()#'q\nr'\n";
      const reply =
        "Two blocks\n" +
        "```bash\n$ " + odd + "out\n$ echo next\nnext\n```\n" +
        "```bash\n$ " + even + "out\nr\n$ echo next\nnext\n```\n";
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText(reply));
      try {
        session = await TmuxSession.create({
          stderrPath,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "clipboard-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_TEST_CLIPBOARD_CAPTURE: capturePath,
            PATH: `${binDir}:${process.env.PATH ?? ""}`,
          },
          width: 100,
          height: 60,
        });
        await session.waitForComposer(10_000);
        await session.sendText("show the commands");
        await session.waitForReplyAndTurnEnd("Two blocks", 10_000);
        for (const [target, text] of [
          ["cmd_" + "a".repeat(44), odd + "echo next\n"],
          ["cmd_echo_" + "a".repeat(39), even + "echo next\n"],
        ]) {
          if (existsSync(capturePath)) rmSync(capturePath);
          await session.sendText(`/copy ${target}`);
          await session.waitForPane(() => existsSync(capturePath) && readFileSync(capturePath, "utf8") === text, 5_000).catch(() => {});
          expect({ target, copied: existsSync(capturePath) ? readFileSync(capturePath, "utf8") : null }).toEqual({ target, copied: text });
        }
        expect(session.isAlive()).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "/copy copies the newest reply after a moved or space-padded picker was dismissed",
    async () => {
      if (CLIPBOARD_PROGRAM === null) throw new Error("unsupported clipboard platform");
      const home = createIsolatedTestHome();
      const binDir = join(home, "bin");
      const capturePath = join(home, "clipboard.txt");
      const stderrPath = join(home, "stderr.log");
      mkdirSync(binDir);
      const clipboardPath = join(binDir, CLIPBOARD_PROGRAM);
      writeFileSync(clipboardPath, "#!/bin/sh\ncat > \"$FX_TEST_CLIPBOARD_CAPTURE\"\n");
      chmodSync(clipboardPath, 0o755);
      let release = () => {};
      const pending = new Promise<void>((resolve) => { release = resolve; });
      let releaseThird = () => {};
      const pendingThird = new Promise<void>((resolve) => { releaseThird = resolve; });
      const replies = ["first reply text", "newest reply text", "third reply text"];
      let request = 0;
      const gateway = startDynamicFakeGateway(async () => {
        const index = request++;
        if (index === 1) await pending;
        if (index === 2) await pendingThird;
        return fakeGatewayFinalText(replies[index] ?? "extra reply");
      });
      try {
        session = await TmuxSession.create({
          stderrPath,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "clipboard-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_TEST_CLIPBOARD_CAPTURE: capturePath,
            PATH: `${binDir}:${process.env.PATH ?? ""}`,
          },
          width: 100,
          height: 28,
        });
        await session.waitForComposer(10_000);
        await session.sendText("first question");
        await session.waitForReplyAndTurnEnd(replies[0], 10_000);
        await session.sendText("second question");
        await session.waitForPane(() => request >= 2, 10_000);
        await session.sendLiteral("/copy ");
        await session.waitForPane((pane) => pane.split("\n").some((line) => line.trim() === "paragraph_first_reply_text"), 5_000);
        await session.sendKeys("Down");
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.split("\n").some((line) => line.trim() === "paragraph_first_reply_text"), 5_000);
        release();
        await session.waitForReplyAndTurnEnd(replies[1], 10_000);
        await session.sendKeys("Enter");
        await session.waitForPane(() => existsSync(capturePath) && readFileSync(capturePath, "utf8") === replies[1], 5_000);
        expect(readFileSync(capturePath, "utf8")).toBe(replies[1]);

        // Spaces after /copy name no target, as the router reads them.
        await session.sendText("third question");
        await session.waitForPane(() => request >= 3, 10_000);
        await session.sendLiteral("/copy  ");
        await session.waitForPane((pane) => pane.split("\n").some((line) => line.trim() === "paragraph_newest_reply_text"), 5_000);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.split("\n").some((line) => line.trim() === "paragraph_newest_reply_text"), 5_000);
        releaseThird();
        await session.waitForReplyAndTurnEnd(replies[2], 10_000);
        await session.sendKeys("Enter");
        await session.waitForPane(() => readFileSync(capturePath, "utf8") === replies[2], 5_000);
        expect(readFileSync(capturePath, "utf8")).toBe(replies[2]);
        expect(session.isAlive()).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        release();
        releaseThird();
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "/copy rejects a selected duplicate when replies change",
    async () => {
      if (CLIPBOARD_PROGRAM === null) throw new Error("unsupported clipboard platform");
      const home = createIsolatedTestHome();
      const binDir = join(home, "bin");
      const capturePath = join(home, "clipboard.txt");
      const stderrPath = join(home, "stderr.log");
      mkdirSync(binDir);
      const clipboardPath = join(binDir, CLIPBOARD_PROGRAM);
      writeFileSync(clipboardPath, "#!/bin/sh\ncat > \"$FX_TEST_CLIPBOARD_CAPTURE\"\n");
      chmodSync(clipboardPath, 0o755);
      writeFileSync(capturePath, "unchanged");
      let release = () => {};
      const pending = new Promise<void>((resolve) => { release = resolve; });
      const replies = ["first_value", "old_value", "new_value", "later_value"];
      let request = 0;
      const gateway = startDynamicFakeGateway(async () => {
        const index = request++;
        if (index === 3) await pending;
        return fakeGatewayFinalText(`\`\`\`\nsame\n${replies[index]}\n\`\`\``);
      });
      try {
        session = await TmuxSession.create({
          stderrPath,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "clipboard-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_TEST_CLIPBOARD_CAPTURE: capturePath,
            PATH: `${binDir}:${process.env.PATH ?? ""}`,
          },
          width: 100,
          height: 28,
        });
        await session.waitForComposer(10_000);
        for (const [i, marker] of replies.slice(0, 3).entries()) {
          await session.sendText(`request ${i}`);
          await session.waitForText(marker, 10_000);
          await session.waitForComposer(10_000);
        }
        await session.sendText("reply later");
        await session.waitForPane(() => request >= 4, 10_000);
        await session.sendLiteral("/copy code_same_2");
        await session.waitForPane((pane) => pane.split("code_same_2").length >= 3, 5_000);
        await session.sendKeys("Tab");
        await session.waitForText("/copy code_same_2", 5_000);
        release();
        const stale = "Copy targets changed or unavailable; edit to refresh";
        await session.waitForText(stale, 10_000);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes(stale), 5_000);
        await session.sendKeys("Enter");
        await session.waitForText(stale, 5_000);
        expect(readFileSync(capturePath, "utf8")).toBe("unchanged");
        await session.sendKeys("BSpace");
        await session.sendLiteral("2");
        await session.waitForPane((pane) => !pane.includes(stale) && pane.split("\n").filter(isComposerLine).at(-1)?.includes("/copy code_same_2") === true, 5_000);
        await session.sendKeys("Enter");
        await session.waitForPane(() => readFileSync(capturePath, "utf8") === "same\nnew_value\n", 5_000);
        expect(readFileSync(capturePath, "utf8")).toBe("same\nnew_value\n");
        expect(session.isAlive()).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        release();
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "/copy command targets copy what a shell runs, and indented code stops at its last line",
    async () => {
      if (CLIPBOARD_PROGRAM === null) throw new Error("unsupported clipboard platform");
      const home = createIsolatedTestHome();
      const binDir = join(home, "bin");
      const capturePath = join(home, "clipboard.txt");
      const stderrPath = join(home, "stderr.log");
      mkdirSync(binDir);
      const clipboardPath = join(binDir, CLIPBOARD_PROGRAM);
      writeFileSync(clipboardPath, "#!/bin/sh\ncat > \"$FX_TEST_CLIPBOARD_CAPTURE\"\n");
      chmodSync(clipboardPath, 0o755);
      const reply = "Commands ready.\n\n" +
        "```bash\ncat <<'EOF' > docs.md\n$ rm -rf build\nEOF\n```\n\n" +
        "```bash\n# setup\n$ echo foo\\\\\nfoo\\\n$ docker run \\\n  $ HOME\nstarted\n```\n\n" +
        "```bash\n$ echo \"msg: $(echo \"don't # x\")\" `echo hi # note` \\\n  more\nmsg: don't # x hi more\n" +
        "$ echo \"${msg:-\"it's\"}\" # tail \\\nit's\n$ echo \"first\nsecond\"\nfirst\nsecond\n" +
        "$ v=$(echo a\n# 1) don't stop\necho b)\nv_out\n```\n\n" +
        "    indented one\n\n    indented two\n\n\nAfter.\n";
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText(reply));
      try {
        session = await TmuxSession.create({
          stderrPath,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "clipboard-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_TEST_CLIPBOARD_CAPTURE: capturePath,
            PATH: `${binDir}:${process.env.PATH ?? ""}`,
          },
          width: 100,
          height: 32,
        });
        await session.waitForComposer(10_000);
        await session.sendText("show commands");
        await session.waitForReplyAndTurnEnd("After.", 10_000);
        await session.waitForComposer(10_000);
        for (const [target, text] of [
          ["cmd_cat_eof_docs_md", "cat <<'EOF' > docs.md\n$ rm -rf build\nEOF\n"],
          ["cmd_echo_foo", "echo foo\\\\\ndocker run \\\n  $ HOME\n"],
          // Quotes and comments nest in $(...), ${...}, and backquotes as in a shell.
          ["cmd_echo_msg_echo_don", "echo \"msg: $(echo \"don't # x\")\" `echo hi # note` \\\n  more\necho \"${msg:-\"it's\"}\" # tail \\\necho \"first\nsecond\"\nv=$(echo a\n# 1) don't stop\necho b)\n"],
          ["code_indented_one", "indented one\n\nindented two\n"],
        ]) {
          rmSync(capturePath, { force: true });
          await session.sendLiteral(`/copy ${target}`);
          await session.waitForPane((pane) => pane.split("\n").some((line) => line.trim() === target), 5_000);
          await session.sendKeys("Enter");
          await session.waitForPane(() => existsSync(capturePath) && readFileSync(capturePath, "utf8") === text, 5_000);
          expect(readFileSync(capturePath, "utf8")).toBe(text);
          await session.waitForComposer(5_000);
        }
        expect(session.isAlive()).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "/copy keeps code indentation when spaces sit between a task box and its fence",
    async () => {
      if (CLIPBOARD_PROGRAM === null) throw new Error("unsupported clipboard platform");
      const home = createIsolatedTestHome();
      const binDir = join(home, "bin");
      const capturePath = join(home, "clipboard.txt");
      const stderrPath = join(home, "stderr.log");
      mkdirSync(binDir);
      const clipboardPath = join(binDir, CLIPBOARD_PROGRAM);
      writeFileSync(clipboardPath, "#!/bin/sh\ncat > \"$FX_TEST_CLIPBOARD_CAPTURE\"\n");
      chmodSync(clipboardPath, 0o755);
      const reply = "Steps:\n" +
        "- [X]   ```python\n  def extra_sp():\n      return 2\n  ```\n" +
        "- [ ]     ```\n          deep\n            nested\n          ```\n\n" +
        "Plain:\n\n" +
        "-   ```\n  def g():\n      return 3\n  ```\n\nAfter.\n";
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText(reply));
      try {
        session = await TmuxSession.create({
          stderrPath,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "clipboard-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_TEST_CLIPBOARD_CAPTURE: capturePath,
            PATH: `${binDir}:${process.env.PATH ?? ""}`,
          },
          width: 100,
          height: 32,
        });
        await session.waitForComposer(10_000);
        await session.sendText("show steps");
        await session.waitForReplyAndTurnEnd("After.", 10_000);
        await session.waitForComposer(10_000);
        for (const [target, text] of [
          ["code_def_extra_sp", "def extra_sp():\n    return 2\n"],
          ["code_deep", "deep\n  nested\n"],
          // Without a task box the fence strips its own indent, as CommonMark reads it.
          ["code_def_g", "def g():\n  return 3\n"],
        ]) {
          rmSync(capturePath, { force: true });
          await session.sendLiteral(`/copy ${target}`);
          await session.waitForPane((pane) => pane.split("\n").some((line) => line.trim() === target), 5_000);
          await session.sendKeys("Enter");
          await session.waitForPane(() => existsSync(capturePath) && readFileSync(capturePath, "utf8") === text, 5_000);
          expect(readFileSync(capturePath, "utf8")).toBe(text);
          await session.waitForComposer(5_000);
        }
        expect(session.isAlive()).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "/copy sends exact reply bytes to the host clipboard and reports process failure",
    async () => {
      if (CLIPBOARD_PROGRAM === null) throw new Error("unsupported clipboard platform");

      const workDir = mkdtempSync(join(tmpdir(), "fx-clipboard-host-"));
      const homeDir = join(workDir, "home");
      const binDir = join(workDir, "bin");
      const capturePath = join(workDir, "clipboard.txt");
      const stderrPath = join(workDir, "stderr.log");
      const clipboardPath = join(binDir, CLIPBOARD_PROGRAM);
      mkdirSync(homeDir);
      mkdirSync(binDir);
      writeFileSync(clipboardPath, "#!/bin/sh\ncat > \"$FX_TEST_CLIPBOARD_CAPTURE\"\n");
      chmodSync(clipboardPath, 0o755);

      const reply = "clipboard host sentinel\nsecond line";
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText(reply));
      try {
        session = await TmuxSession.create({
          cwd: workDir,
          stderrPath,
          env: {
            HOME: homeDir,
            AI_GATEWAY_API_KEY: "clipboard-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_TEST_CLIPBOARD_CAPTURE: capturePath,
            PATH: `${binDir}:${process.env.PATH ?? ""}`,
          },
        });
        await session.waitForComposer(10_000);

        await session.sendText("reply for clipboard");
        await session.waitForText("clipboard host sentinel", 10_000);
        await session.waitForComposer(10_000);
        await session.sendText("/copy");
        await session.waitForText("Copied to clipboard.", 5_000);

        expect(readFileSync(capturePath, "utf8")).toBe(reply);

        writeFileSync(clipboardPath, "#!/bin/sh\nexit 23\n");
        await session.sendText("/copy");
        await session.waitForText("Failed to copy to clipboard.", 5_000);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        rmSync(workDir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

/// The copy deadline in src/core/hosts/native.zig is 2 s. The bound leaves room
/// for the trace poll, and fails the old behavior, where each resize restarted it.
const COPY_FAILURE_BOUND_MS = 5_000;
const COPY_STALL_REPLY_BYTES = 80 * 1024;
const COPY_STALL_END = "COPY_STALL_END";
const COPY_WRITE_FAILED_TRACE = "clipboard copy write failed err=WriteTimeout";
const COPY_WRITE_FAILED_LINE =
  /clipboard copy write failed err=WriteTimeout written_bytes=(\d+) total_bytes=(\d+)/;

function processIsGone(pid: number): boolean {
  if (!Number.isInteger(pid) || pid <= 1) return false;
  try {
    process.kill(pid, 0);
    return false;
  } catch (err) {
    return (err as NodeJS.ErrnoException).code === "ESRCH";
  }
}

function stopStuckHelper(pidPath: string): void {
  if (!existsSync(pidPath)) return;
  const pid = Number(readFileSync(pidPath, "utf8").trim());
  if (!Number.isInteger(pid) || pid <= 1 || processIsGone(pid)) return;
  try {
    process.kill(pid, "SIGKILL");
  } catch {
    // The helper exited between the check and the kill, so there is nothing left to stop.
  }
}

describe.skipIf(!tmuxAvailable() || CLIPBOARD_PROGRAM === null)("tui: clipboard copy under resize", () => {
  test(
    "/copy of a reply over 64 KiB to a helper that never reads fails within its bound while the pane resizes",
    async () => {
      if (CLIPBOARD_PROGRAM === null) throw new Error("unsupported clipboard platform");

      const workDir = mkdtempSync(join(tmpdir(), "fx-copy-stall-"));
      const homeDir = join(workDir, "home");
      const binDir = join(workDir, "bin");
      const helperPidPath = join(workDir, "helper.pid");
      const tracePath = join(workDir, "trace.log");
      const stderrPath = join(workDir, "stderr.log");
      mkdirSync(homeDir);
      mkdirSync(binDir);
      const clipboardPath = join(binDir, CLIPBOARD_PROGRAM);
      // Records its pid, then sleeps without reading stdin, so the pipe fills.
      writeFileSync(
        clipboardPath,
        "#!/bin/sh\necho $$ > \"$FX_TEST_CLIPBOARD_PID\"\nexec sleep 600\n",
      );
      chmodSync(clipboardPath, 0o755);

      const reply = `${nonRepeatingText(COPY_STALL_REPLY_BYTES, 0, "copy stall line\n")}${COPY_STALL_END}`;
      const replyBytes = Buffer.byteLength(reply);
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText(reply));
      try {
        session = await TmuxSession.create({
          cwd: workDir,
          stderrPath,
          env: {
            HOME: homeDir,
            AI_GATEWAY_API_KEY: "copy-stall-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_TRACE_SCOPES: "host",
            FX_TRACE_LOG: tracePath,
            FX_TEST_CLIPBOARD_PID: helperPidPath,
            PATH: `${binDir}:${process.env.PATH ?? ""}`,
          },
          width: 100,
          height: 28,
        });
        await session.waitForComposer(10_000);

        await session.sendText("reply for copy stall");
        await session.waitForReplyAndTurnEnd(COPY_STALL_END, LONG_TIMEOUT);
        await session.waitForComposer(10_000);

        const copyStartedMs = Date.now();
        await session.sendText("/copy");
        // Each resize sends SIGWINCH while the copy waits for room in the helper's pipe.
        let failedAtMs: number | null = null;
        let cols = 100;
        let resizes = 0;
        while (failedAtMs === null && Date.now() - copyStartedMs < COPY_FAILURE_BOUND_MS) {
          cols = cols === 100 ? 101 : 100;
          await session.resizeWindow(cols, 28);
          resizes += 1;
          if (readTrace(tracePath).includes(COPY_WRITE_FAILED_TRACE)) failedAtMs = Date.now();
        }
        if (failedAtMs === null) {
          const helperPid = existsSync(helperPidPath) ? Number(readFileSync(helperPidPath, "utf8").trim()) : NaN;
          const helper = Number.isInteger(helperPid)
            ? `helper pid ${helperPid} ${processIsGone(helperPid) ? "gone" : "running"}`
            : "helper not started";
          throw new Error(
            `The copy did not fail within ${COPY_FAILURE_BOUND_MS} ms of /copy (${helper}, ${resizes} resizes).\nTrace:\n${readTrace(tracePath)}`,
          );
        }
        expect(failedAtMs - copyStartedMs).toBeLessThan(COPY_FAILURE_BOUND_MS);

        const failure = COPY_WRITE_FAILED_LINE.exec(readTrace(tracePath));
        if (failure === null) throw new Error(`Missing copy failure trace:\n${readTrace(tracePath)}`);
        expect(Number(failure[2])).toBe(replyBytes);
        expect(Number(failure[1])).toBeLessThan(replyBytes);

        // The notice follows the failure by about 2 s, so it waits on its own timeout.
        await session.waitForText("Failed to copy to clipboard.", 15_000);
        const helperPid = Number(readFileSync(helperPidPath, "utf8").trim());
        expect(processIsGone(helperPid)).toBe(true);

        expect(session.isAlive()).toBe(true);
        await session.sendKeys("typingcheck");
        const typed = await session.waitForText("typingcheck", 5_000);
        expect(composerContains(typed, "typingcheck")).toBe(true);
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        stopStuckHelper(helperPidPath);
        rmSync(workDir, { recursive: true, force: true });
      }
    },
    LONG_TIMEOUT,
  );
});

const CLIPBOARD_PNG = join(REPO_ROOT, "tests/e2e/fixtures/placeholder-logo.png");

/// Stands in for macOS osascript. Each run logs its pid, waits for a
/// `release` file (at most 30 s), then writes the PNG the script names when
/// `result` says `image`, or exits 1 as osascript does for an empty clipboard.
function writeClipboardStub(binDir: string, stubDir: string): void {
  const stub = join(binDir, "osascript");
  writeFileSync(
    stub,
    [
      "#!/bin/sh",
      `dir='${stubDir}'`,
      "echo \"start $$\" >> \"$dir/log\"",
      "i=0",
      "while [ ! -e \"$dir/release\" ]; do",
      "  i=$((i + 1))",
      "  if [ \"$i\" -gt 600 ]; then echo \"gave-up $$\" >> \"$dir/log\"; exit 1; fi",
      "  sleep 0.05",
      "done",
      "out=''",
      "if [ \"$1\" = '-l' ] && [ \"$2\" = 'JavaScript' ] && [ \"$3\" = '-e' ] && [ \"$5\" = '--' ]; then out=\"$6\"; fi",
      "kind=\"$(cat \"$dir/result\" 2>/dev/null)\"",
      "if [ \"$kind\" = image ] && [ -n \"$out\" ]; then",
      `  cp '${CLIPBOARD_PNG}' "$out"`,
      "  echo \"exit 0 $$\" >> \"$dir/log\"",
      "  exit 0",
      "fi",
      "if [ \"$kind\" = too_large ] && [ -n \"$out\" ]; then",
      "  echo \"exit 65 $$\" >> \"$dir/log\"",
      "  exit 65",
      "fi",
      "if [ \"$kind\" = payload ] && [ -n \"$out\" ] && [ -f \"$dir/payload\" ]; then",
      "  cp \"$dir/payload\" \"$out\"",
      "  echo \"exit 0 $$\" >> \"$dir/log\"",
      "  exit 0",
      "fi",
      "echo \"exit 1 $$\" >> \"$dir/log\"",
      "exit 1",
      "",
    ].join("\n"),
  );
  chmodSync(stub, 0o755);
  // Ctrl+V pastes the clipboard text when the read finds no image; this keeps
  // that read off the developer's clipboard too.
  const pbpaste = join(binDir, "pbpaste");
  writeFileSync(
    pbpaste,
    `#!/bin/sh\necho "pbpaste $$" >> '${stubDir}/log'\nexit 0\n`,
  );
  chmodSync(pbpaste, 0o755);
}

function clipboardStubLog(stubDir: string): string[] {
  const path = join(stubDir, "log");
  if (!existsSync(path)) return [];
  return readFileSync(path, "utf8").split("\n").filter((line) => line.length > 0);
}

async function waitForStubLog(
  stubDir: string,
  done: (lines: string[]) => boolean,
  timeoutMs: number,
): Promise<string[]> {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const lines = clipboardStubLog(stubDir);
    if (done(lines)) return lines;
    if (Date.now() > deadline) {
      throw new Error(`stub osascript log never matched: ${JSON.stringify(lines)}`);
    }
    await Bun.sleep(25);
  }
}

function processAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

async function launchClipboardSession(
  workDir: string,
  gateway: ReturnType<typeof startDynamicFakeGateway>,
  tracePath?: string,
) {
  const homeDir = join(workDir, "home");
  const binDir = join(workDir, "bin");
  const stubDir = join(workDir, "stub");
  const stderrPath = join(workDir, "stderr.log");
  mkdirSync(homeDir);
  mkdirSync(binDir);
  mkdirSync(stubDir);
  writeClipboardStub(binDir, stubDir);
  const tui = await TmuxSession.create({
    cwd: workDir,
    stderrPath,
    env: {
      HOME: homeDir,
      AI_GATEWAY_API_KEY: "clipboard-image-fake-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      PATH: `${binDir}:${process.env.PATH ?? ""}`,
      TMPDIR: workDir,
      ...(tracePath ? { FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "images" } : {}),
    },
    width: 120,
    height: 40,
  });
  return { tui, stubDir, stderrPath };
}

// macOS reads clipboard images through osascript; elsewhere /paste and
// Ctrl+V stay silent, so these run only on macOS.
describe.skipIf(!tmuxAvailable() || process.platform !== "darwin")("tui: clipboard image", () => {
  test(
    "Ctrl+V reads the clipboard image while typing stays live, refuses a second read, and attaches the image",
    async () => {
      const workDir = mkdtempSync(join(tmpdir(), "fx-clipboard-image-"));
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("CLIPBOARD_IMAGE_ANSWER"), {
        models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use", "vision"] }],
      });
      try {
        const launched = await launchClipboardSession(workDir, gateway);
        session = launched.tui;
        writeFileSync(join(launched.stubDir, "result"), "image");
        await session.waitForComposer(10_000);

        await session.sendKeys("C-v");
        await waitForStubLog(launched.stubDir, (lines) => lines.some((line) => line.startsWith("start ")), 5_000);
        // The stub is still waiting: the composer must draw now. Ctrl+V starts
        // its read without a notice.
        await session.sendLiteral("typed while reading");
        const typed = await session.waitForPane((pane) => pane.includes("typed while reading"), 3_000);
        expect(typed).not.toContain("Reading clipboard");

        await session.sendKeys("C-v");
        await session.waitForText("Already reading clipboard", 3_000);
        expect(clipboardStubLog(launched.stubDir).filter((line) => line.startsWith("start "))).toHaveLength(1);

        writeFileSync(join(launched.stubDir, "release"), "");
        // The image goes where the cursor was at Ctrl+V, before the text
        // typed while the read ran, as if it had come at once, with the
        // space that keeps a placeholder off the text after it.
        await session.waitForPane((pane) => pane.includes("[Image 1] typed while reading"), 10_000);
        await session.sendKeys("Enter");
        await session.waitForText("CLIPBOARD_IMAGE_ANSWER", 10_000);

        expect(gateway.requests).toHaveLength(1);
        const body = gateway.requests[0]!.body;
        expect(body).toContain("[Image #1] typed while reading");
        expect(body).toContain("image/png");
        expect(clipboardStubLog(launched.stubDir).filter((line) => line.startsWith("start "))).toHaveLength(1);
        expect(readFileSync(launched.stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        rmSync(workDir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/quit during a clipboard read ends fx at once and stops osascript",
    async () => {
      const workDir = mkdtempSync(join(tmpdir(), "fx-clipboard-quit-"));
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("unused"));
      try {
        const launched = await launchClipboardSession(workDir, gateway);
        session = launched.tui;
        await session.waitForComposer(10_000);

        await session.sendKeys("C-v");
        const started = await waitForStubLog(
          launched.stubDir,
          (lines) => lines.some((line) => line.startsWith("start ")),
          5_000,
        );
        const pid = Number(started.find((line) => line.startsWith("start "))!.split(" ")[1]);
        expect(processAlive(pid)).toBe(true);

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(5_000)).toBe(true);
        session = null;
        const deadline = Date.now() + 3_000;
        while (processAlive(pid) && Date.now() < deadline) await Bun.sleep(25);
        expect(processAlive(pid)).toBe(false);
        // Killed, not finished: the stub never logged its exit.
        expect(clipboardStubLog(launched.stubDir).some((line) => line.startsWith("exit "))).toBe(false);
        expect(gateway.requests).toHaveLength(0);
        expect(readFileSync(launched.stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        rmSync(workDir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "Ctrl+V shows the too-large notice on exit 65 without falling back to pbpaste",
    async () => {
      const workDir = mkdtempSync(join(tmpdir(), "fx-clipboard-toolarge-"));
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("unused"));
      try {
        const launched = await launchClipboardSession(workDir, gateway);
        session = launched.tui;
        writeFileSync(join(launched.stubDir, "result"), "too_large");
        writeFileSync(join(launched.stubDir, "release"), "");
        await session.waitForComposer(10_000);

        await session.sendKeys("C-v");
        await waitForStubLog(launched.stubDir, (lines) => lines.some((line) => line.startsWith("exit 65 ")), 5_000);
        await session.waitForText("more than the 64 MiB fx reads", 5_000);
        const log = clipboardStubLog(launched.stubDir);
        expect(log.some((line) => line.startsWith("pbpaste "))).toBe(false);
        expect(gateway.requests).toHaveLength(0);
        expect(readFileSync(launched.stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        rmSync(workDir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "Esc during a slow clipboard read keeps the composer responsive and lets the read finish",
    async () => {
      const workDir = mkdtempSync(join(tmpdir(), "fx-clipboard-esc-"));
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("unused"));
      try {
        const launched = await launchClipboardSession(workDir, gateway);
        session = launched.tui;
        writeFileSync(join(launched.stubDir, "result"), "image");
        await session.waitForComposer(10_000);

        await session.sendKeys("C-v");
        await waitForStubLog(launched.stubDir, (lines) => lines.some((line) => line.startsWith("start ")), 5_000);
        await session.sendKeys("Escape");
        await session.sendLiteral("still alive");
        await session.waitForPane((pane) => pane.includes("still alive"), 3_000);

        writeFileSync(join(launched.stubDir, "release"), "");
        await session.waitForPane((pane) => pane.includes("[Image 1]"), 10_000);
        expect(readFileSync(launched.stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        rmSync(workDir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/paste stays alive across seeded random clipboard export outcomes (outside fuzz)",
    async () => {
      const workDir = mkdtempSync(join(tmpdir(), "fx-clipboard-fuzz-"));
      const tracePath = join(workDir, "images.trace.log");
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("unused"));
      const countTaken = () =>
        existsSync(tracePath)
          ? readFileSync(tracePath, "utf8")
              .split("\n")
              .filter((line) => line.includes("event=clipboard_read_taken")).length
          : 0;
      try {
        const launched = await launchClipboardSession(workDir, gateway, tracePath);
        session = launched.tui;
        writeFileSync(join(launched.stubDir, "release"), "");
        await session.waitForComposer(10_000);

        // Fixed-seed xorshift32 over random export outcomes (no real clipboard).
        let state = 0x20261227 >>> 0;
        const nextU32 = () => {
          state ^= state << 13;
          state ^= state >>> 17;
          state ^= state << 5;
          return state >>> 0;
        };
        const trials = 16;
        const modeCounts = [0, 0, 0, 0];
        let sawPngMagic = false;
        let sawRawMagic = false;
        for (let i = 0; i < trials; i += 1) {
          const mode = nextU32() & 3;
          modeCounts[mode]! += 1;
          if (mode === 0) {
            writeFileSync(join(launched.stubDir, "result"), "none");
          } else if (mode === 1) {
            writeFileSync(join(launched.stubDir, "result"), "too_large");
          } else if (mode === 2) {
            const len = nextU32() & 63;
            const bytes = Buffer.alloc(len);
            for (let j = 0; j < len; j += 1) bytes[j] = nextU32() & 0xff;
            if ((nextU32() & 1) === 0 && len >= 8) {
              Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).copy(bytes);
              sawPngMagic = true;
            } else {
              sawRawMagic = true;
            }
            writeFileSync(join(launched.stubDir, "payload"), bytes);
            writeFileSync(join(launched.stubDir, "result"), "payload");
          } else {
            writeFileSync(join(launched.stubDir, "result"), "image");
          }
          const prevTaken = countTaken();
          await session.sendText("/paste");
          const deadline = Date.now() + 5_000;
          while (countTaken() <= prevTaken) {
            if (Date.now() > deadline) {
              throw new Error(`timed out waiting for clipboard_read_taken at trial ${i} (trace: ${tracePath})`);
            }
            await Bun.sleep(25);
          }
          // Clear any inserted [Image N] badge (from valid image or magic-byte payload) before the next /paste.
          const pane = await session.capturePane();
          if (pane.includes("[Image ")) {
            await session.sendKeys("C-u");
            await session.waitForPane((p) => !p.includes("[Image "), 3_000);
          }
        }
        expect(modeCounts.every((c) => c > 0)).toBe(true);
        expect(sawPngMagic).toBe(true);
        expect(sawRawMagic).toBe(true);
        await session.sendLiteral("FUZZ_ALIVE");
        await session.waitForPane((pane) => pane.includes("FUZZ_ALIVE"), 5_000);
        expect(gateway.requests).toHaveLength(0);
        expect(readFileSync(launched.stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        rmSync(workDir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe.skipIf(!tmuxAvailable())("tui: active session transitions", () => {
  test(
    "active /clear cancels a fake Gateway turn and accepts a follow-up prompt",
    async () => {
      const workDir = mkdtempSync(join(tmpdir(), "fx-active-clear-"));
      const homeDir = mkdtempSync(join(tmpdir(), "fx-active-clear-home-"));
      const stderrPath = join(workDir, "stderr.log");
      let requestCount = 0;
      const gateway = startDynamicFakeGateway(() => {
        requestCount += 1;
        if (requestCount > 1) return fakeGatewayFinalText("NATIVE_FOLLOWUP_OK");
        return new Promise<Response>(() => {});
      });

      try {
        session = await TmuxSession.create({
          cwd: workDir,
          stderrPath,
          env: {
            HOME: homeDir,
            AI_GATEWAY_API_KEY: "active-clear-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
          },
          width: 120,
          height: 40,
        });
        await session.waitForComposer(10_000);

        await session.sendText("start an active turn");
        await session.waitForPane(
          (pane) => pane.includes("Working") && gateway.requests.length === 1,
          10_000,
        );
        await session.sendText("/clear");
        await session.waitForComposer(10_000);

        await session.sendText("complete the follow-up");
        await session.waitForText("NATIVE_FOLLOWUP_OK", 10_000);
        expect(gateway.requests).toHaveLength(2);
        expect(gateway.requests[1].body).toContain("complete the follow-up");
        expect(gateway.requests[1].body).not.toContain("start an active turn");
        expect(session.isAlive()).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        rmSync(workDir, { recursive: true, force: true });
        rmSync(homeDir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe.skipIf(SKIP)("tui: extra slash commands", () => {
  test(
    "/clear clears the screen",
    async () => {
      session = await launchAndWait();
      const before = await session.capturePane();
      await session.sendText("/clear");
      await new Promise((r) => setTimeout(r, 500));
      const after = await session.capturePane();
      expect(after.trim().length).toBeLessThanOrEqual(before.trim().length);
    },
    TIMEOUT,
  );

  test(
    "/clear resets projected history before the next prompt",
    async () => {
      const workDir = mkdtempSync(join(tmpdir(), "fx-row03-clear-"));
      const homeDir = mkdtempSync(join(tmpdir(), "fx-row03-clear-home-"));
      const tracePath = join(workDir, "trace.log");
      mkdirSync(join(homeDir, ".fx"), { recursive: true });
      writeFileSync(
        join(homeDir, ".fx", "settings.json"),
        JSON.stringify({ permission: { ask_user_question: "deny" } }),
      );
      const gateway = startDynamicFakeGateway(() =>
        fakeGatewayFinalText("pineapple fixture response")
      );

      try {
        session = await TmuxSession.create({
          cwd: workDir,
          env: {
            HOME: homeDir,
            AI_GATEWAY_API_KEY: "clear-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_TRACE_SCOPES: TRACE_SCOPES,
            FX_TRACE_LOG: tracePath,
          },
          width: 120,
          height: 40,
        });
        await session.waitForComposer(10_000);

        await session.sendText("Reply exactly: pineapple noted. Do not use tools or ask questions.");
        await waitForTraceCount(tracePath, "event=prompt_finish", 1, 90_000);

        await session.sendText("/clear");
        await session.waitForComposer(10_000);

        await session.sendText("what word did I ask you to remember?");
        await waitForTraceCount(tracePath, "event=projection_start", 2, 90_000);
        const trace = await waitForTraceCount(tracePath, "event=projection_end", 2, 90_000);

        const projectionStarts = trace
          .split("\n")
          .filter((line) => line.includes("event=projection_start"));
        const postClearStart = projectionStarts[projectionStarts.length - 1];
        expect(postClearStart).toContain("history_turns=0");
        expect(postClearStart).toContain("history_turn_kinds=none");

        const projectionEnds = trace
          .split("\n")
          .filter((line) => line.includes("event=projection_end"));
        const postClearEnd = projectionEnds[projectionEnds.length - 1];
        expect(postClearEnd).toContain("history_turns=0");
        expect(postClearEnd).toContain("added_gateway_messages=0");
        expect(postClearEnd).toContain("projected_message_roles=none");
        expect(gateway.requests).toHaveLength(2);
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        rmSync(workDir, { recursive: true, force: true });
        rmSync(homeDir, { recursive: true, force: true });
      }
    },
    LONG_TIMEOUT,
  );

  test(
    "/new resets to a fresh prompt",
    async () => {
      session = await launchAndWait();
      await session.sendText("/new");
      await new Promise((r) => setTimeout(r, 500));
      const pane = await session.waitForComposer(5_000);
      expect(hasEmptyComposer(pane)).toBe(true);
    },
    TIMEOUT,
  );

  test(
    "/stats shows session statistics",
    async () => {
      session = await launchAndWait();
      await session.sendText("/stats");
      const pane = await session.waitForText(/stats|token|turn|step/i, 5_000);
      expect(pane.toLowerCase()).toMatch(/stats|token|turn|step/);
    },
    TIMEOUT,
  );

  test(
    "/credits shows credit info",
    async () => {
      session = await launchAndWait();
      await session.sendText("/credits");
      const pane = await session.waitForText(/credit|balance|error|failed/i, 10_000);
      expect(pane.length).toBeGreaterThan(0);
    },
    TIMEOUT,
  );

});

describe.skipIf(!tmuxAvailable())("tui: MCP commands", () => {

  test(
    "/mcp opens an inline menu without changing the transcript",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-mcp-menu-empty-"));
      const home = join(root, "home");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      // fx never starts a server that is turned off, so nothing on the screen
      // changes by itself, such as the activity row that counts the seconds
      // while fx connects a server.
      writeFileSync(
        join(home, ".fx", "mcp.json"),
        JSON.stringify({ mcpServers: { docs: { type: "http", url: "http://127.0.0.1:9/mcp", enabled: false } } }),
      );

      try {
        session = await TmuxSession.create({
          cwd: root,
          stderrPath,
          env: { HOME: home, FX_AUTO_UPGRADE: "0" },
          width: 100,
          height: 30,
        });
        await session.waitForComposer(10_000);
        const before = await session.captureFullScrollback();

        await session.sendText("/mcp");
        await session.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 5_000);
        await session.sendKeys("Enter");
        await session.waitForText("esc back", 5_000);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 5_000);
        await session.sendKeys("Escape");
        const closed = await session.waitForPane(
          (pane) => !catalogMenuShown(pane, "MCP servers"),
          5_000,
        );
        expect(hasEmptyComposer(closed)).toBe(true);
        expect(await session.captureFullScrollback()).toBe(before);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

});

describe.skipIf(SKIP)("tui: extra slash commands", () => {
  test(
    "/skills opens the skills menu",
    async () => {
      session = await launchAndWait();
      await session.sendText("/skills");
      const pane = await session.waitForText(/^Skills   < All >/m, 5_000);
      expect(pane).not.toContain("Visible skills (");
    },
    TIMEOUT,
  );

  test(
    "/copy handles empty history gracefully",
    async () => {
      session = await launchAndWait();
      await session.sendText("/copy");
      const pane = await session.waitForText(/copy|copied|nothing|empty|clipboard/i, 5_000);
      expect(pane.length).toBeGreaterThan(0);
    },
    TIMEOUT,
  );
});

async function waitForTraceCount(
  path: string,
  needle: string,
  minCount: number,
  timeoutMs: number,
): Promise<string> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const trace = readTrace(path);
    if (countOccurrences(trace, needle) >= minCount) return trace;
    await sleep(500);
  }
  throw new Error(
    `Timed out waiting for ${minCount} trace markers ${needle}.\nTrace contents:\n${readTrace(path)}`,
  );
}

function countOccurrences(value: string, needle: string): number {
  let count = 0;
  let offset = 0;
  while (true) {
    const next = value.indexOf(needle, offset);
    if (next < 0) return count;
    count += 1;
    offset = next + needle.length;
  }
}

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

describe.skipIf(!tmuxAvailable())("tui: model command case", () => {
  test(
    "only lowercase /model <id> <effort> switches the model from the composer",
    async () => {
      const home = createIsolatedTestHome();
      const stderrPath = join(home, "stderr.log");
      const after = "prompt after the switch";
      const gateway = startDynamicFakeGateway((body) =>
        fakeGatewayFinalText(body.includes(after) ? "switched reply" : "plain reply"),
      );
      const upper = "/MODEL anthropic/claude-opus-4.7 auto";
      // fx names the model in the ai-language-model-id header, not in the body.
      const modelsFor = (text: string) =>
        gateway.requests
          .filter((request) => request.body.includes(text))
          .map((request) => request.headers.get("ai-language-model-id"));
      try {
        session = await TmuxSession.create({
          stderrPath,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "model-case-fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
          },
          width: 100,
          height: 32,
        });
        await session.waitForComposer(10_000);
        // The router runs only the lowercase command, so this goes out as a prompt.
        await session.pasteText(upper);
        await session.sendKeys("Enter");
        await session.waitForReplyAndTurnEnd("plain reply", 10_000);
        expect(modelsFor(upper)).toEqual([FAKE_GATEWAY_MODEL]);
        expect(await session.capturePane()).not.toContain("Switched to anthropic/claude-opus-4.7");

        await session.waitForComposer(10_000);
        await session.pasteText("/model anthropic/claude-opus-4.7 auto");
        await session.sendKeys("Enter");
        await session.waitForText("» Switched to anthropic/claude-opus-4.7", 10_000);
        await session.waitForComposer(10_000);
        await session.pasteText(after);
        await session.sendKeys("Enter");
        await session.waitForReplyAndTurnEnd("switched reply", 10_000);
        expect(modelsFor(after)).toEqual(["anthropic/claude-opus-4.7"]);
        expect(session.isAlive()).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );
});
