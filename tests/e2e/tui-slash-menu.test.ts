import { afterEach, describe, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { FX_BIN, makeSkillFixtureRoot } from "../evals/eval-helpers";
import {
  expectedBuild,
  HELP_COMMAND_COUNT,
  composerContains,
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayRoutedFinalText,
  fakeGatewayToolCall,
  fakeShellRun,
  hasEmptyComposer,
  heldFakeGatewayFinalText,
  isComposerLine,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
  tmuxRawPasteFlags,
  tokenPassServedRouting,
  tokenPassUsedUpRouting,
  turnSettled,
  shellQuote,
} from "./tmux-helpers";
import { catalogMenuItemCount, catalogMenuShown } from "./tui-render-assertions";
import { savedSessionIds } from "./saved-sessions";
import { waitForCondition, withoutEscapes as stripAnsi } from "./fixtures/shared-helpers";
import { readWholeStdoutFrames, stdoutFrames } from "./render-lab/tape";
import { execFxSync } from "./fx-spawn";

const SKIP = !tmuxAvailable();
const TIMEOUT = 30_000;
const TEST_TIMEOUT = 120_000;
const SELECTED_COMPLETION_SGR = "\x1b[1m\x1b[38;5;255m";
const DIM_SGR = "\x1b[38;5;245m";

let session: TmuxSession | null = null;
let gateway: ReturnType<typeof startFakeGateway> | null = null;
const workDirs: string[] = [];
const heldCreditsGates: Array<() => void> = [];

afterEach(async () => {
  for (const open of heldCreditsGates.splice(0)) open();
  if (session) {
    await session.kill();
    session = null;
  }
  gateway?.stop();
  gateway = null;
  for (const dir of workDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

function isSlashCommandRow(line: string): boolean {
  const visible = line
    .replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "")
    .trimStart();
  return visible.startsWith("/");
}

function selectedSlashRowIndex(escapes: string): number {
  const rows = escapes.split("\n").filter(isSlashCommandRow);
  return rows.findIndex((line) => line.includes(SELECTED_COMPLETION_SGR));
}

test("slash menu selection index ignores the welcome header help hint", () => {
  const header = `${SELECTED_COMPLETION_SGR}𝒇x\x1b[0m${DIM_SGR} v0.3.27 · Run /help for commands`;
  const unselected = "\x1b[38;5;245m/help show available slash commands";
  const selected = `${SELECTED_COMPLETION_SGR}  /clear\x1b[38;5;245m start a fresh session and keep background processes`;

  expect(selectedSlashRowIndex(`${header}\n${unselected}\n${selected}`)).toBe(1);
});

function capturePaneHistory(session: TmuxSession, start = -120): string {
  return session.run(["capture-pane", "-t", session.name, "-p", "-S", String(start)], {
    stdio: "pipe",
    encoding: "utf-8",
  });
}

function runningBinaryTitle(workspace: string): string {
  const { version } = expectedBuild();
  expect(version).toMatch(/^\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?$/);
  return `fx v${version} | ${basename(workspace)}`;
}

async function waitForPaneTitle(
  session: TmuxSession,
  expected: string,
  timeout: number,
): Promise<void> {
  const deadline = Date.now() + timeout;
  let latest = "";
  while (Date.now() < deadline) {
    latest = await session.paneTitle();
    if (latest === expected) return;
    await Bun.sleep(50);
  }
  throw new Error(`pane title never became ${expected}; last saw ${latest}`);
}

async function waitForSkillsMenu(session: TmuxSession, count: number): Promise<string[]> {
  const deadline = Date.now() + TIMEOUT;
  let latest: string[] = [];
  while (Date.now() < deadline) {
    latest = await session.capturePaneGrid();
    if (catalogMenuItemCount(latest, "Skills") === count) return latest;
    await Bun.sleep(100);
  }
  throw new Error(`Timed out waiting for skills menu.\nPane:\n${latest.join("\n")}`);
}

async function waitForModelsMenu(session: TmuxSession, count: number): Promise<string[]> {
  const deadline = Date.now() + TIMEOUT;
  let latest: string[] = [];
  while (Date.now() < deadline) {
    latest = await session.capturePaneGrid();
    if (catalogMenuItemCount(latest, "Models") === count) return latest;
    await Bun.sleep(100);
  }
  throw new Error(`Timed out waiting for models menu.\nPane:\n${latest.join("\n")}`);
}

async function waitForHelpMenu(session: TmuxSession, count: number): Promise<string[]> {
  const deadline = Date.now() + TIMEOUT;
  let latest: string[] = [];
  while (Date.now() < deadline) {
    latest = await session.capturePaneGrid();
    if (latest.join("\n").includes(`Commands ${count}`)) return latest;
    await Bun.sleep(100);
  }
  throw new Error(`Timed out waiting for help menu.\nPane:\n${latest.join("\n")}`);
}

async function waitForSettingsMenu(session: TmuxSession): Promise<string[]> {
  const deadline = Date.now() + TIMEOUT;
  let latest: string[] = [];
  while (Date.now() < deadline) {
    latest = await session.capturePaneGrid();
    const pane = latest.join("\n");
    if (
      pane.includes("←→ change") &&
      (pane.includes("Settings") || pane.includes("Status line context"))
    ) return latest;
    await Bun.sleep(100);
  }
  throw new Error(`Timed out waiting for settings menu.\nPane:\n${latest.join("\n")}`);
}

async function waitForSettingValue(
  settingsPath: string,
  key: string,
  expected: unknown,
): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  let latest: unknown;
  while (Date.now() < deadline) {
    if (existsSync(settingsPath)) {
      latest = JSON.parse(readFileSync(settingsPath, "utf8"))[key];
      if (Object.is(latest, expected)) return;
    }
    await Bun.sleep(100);
  }
  throw new Error(
    `Timed out waiting for ${key}=${JSON.stringify(expected)}; last=${JSON.stringify(latest)}`,
  );
}

async function waitForStatuslineValue(
  settingsPath: string,
  key: string,
  expected: boolean,
): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  let latest: unknown;
  while (Date.now() < deadline) {
    if (existsSync(settingsPath)) {
      latest = JSON.parse(readFileSync(settingsPath, "utf8")).status_line?.[key];
      if (latest === expected) return;
    }
    await Bun.sleep(100);
  }
  throw new Error(
    `Timed out waiting for status_line.${key}=${expected}; last=${JSON.stringify(latest)}`,
  );
}

async function waitForStatuslineMenu(
  session: TmuxSession,
  expectedSelection?: string,
): Promise<string[]> {
  const deadline = Date.now() + TIMEOUT;
  let latest: string[] = [];
  while (Date.now() < deadline) {
    latest = await session.capturePaneGrid();
    const pane = latest.join("\n");
    if (
      pane.includes("Status line") &&
      pane.includes("↑↓ navigate") &&
      pane.includes("←→ change") &&
      (expectedSelection === undefined || pane.includes(expectedSelection))
    ) return latest;
    await Bun.sleep(100);
  }
  throw new Error(`Timed out waiting for status line menu.\nPane:\n${latest.join("\n")}`);
}

async function waitForWorkspaceMenu(session: TmuxSession): Promise<string[]> {
  const deadline = Date.now() + TIMEOUT;
  let latest: string[] = [];
  while (Date.now() < deadline) {
    latest = await session.capturePaneGrid();
    const pane = latest.join("\n");
    if (
      pane.includes("Workspace") &&
      pane.includes("Additional directories") &&
      pane.includes("Add directory…") &&
      pane.includes("enter use")
    ) return latest;
    await Bun.sleep(100);
  }
  throw new Error(`Timed out waiting for workspace menu.\nPane:\n${latest.join("\n")}`);
}

type HeldSkillStream = {
  cancelled: boolean;
  release?: () => void;
};

function heldSkillStreamResponse(state: HeldSkillStream): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  let closed = false;
  const event = (value: object) =>
    encoder.encode(`data: ${JSON.stringify(value)}\n\n`);

  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(event({ type: "text-start", id: "answer_1" }));
        controller.enqueue(event({
          type: "text-delta",
          id: "answer_1",
          delta: "catalog stream active",
        }));
        timer = setInterval(() => {
          if (!closed) controller.enqueue(encoder.encode(": hold-skill-stream\n\n"));
        }, 50);
        state.release = () => {
          if (closed) return;
          closed = true;
          if (timer) clearInterval(timer);
          controller.enqueue(event({
            type: "text-delta",
            id: "answer_1",
            delta: " catalog stream completed",
          }));
          controller.enqueue(event({ type: "text-end", id: "answer_1" }));
          controller.enqueue(event({
            type: "finish",
            finishReason: { unified: "stop", raw: "stop" },
          }));
          controller.enqueue(encoder.encode("data: [DONE]\n\n"));
          controller.close();
        };
      },
      cancel() {
        closed = true;
        state.cancelled = true;
        if (timer) clearInterval(timer);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

async function waitForHeldSkillStream(state: HeldSkillStream): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  while (Date.now() < deadline) {
    if (state.release) return;
    await Bun.sleep(25);
  }
  throw new Error("Timed out waiting for the held skill stream.");
}

function leadingBlankLineCount(text: string): number {
  let count = 0;
  for (const line of text.split("\n")) {
    if (line.trim().length > 0) return count;
    count += 1;
  }
  return count;
}

function nestedText(content: unknown): string {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) return content.map(nestedText).join("");
  if (content && typeof content === "object") {
    const value = content as Record<string, unknown>;
    return [nestedText(value.text), nestedText(value.value), nestedText(value.content)].join("");
  }
  return "";
}

function gatewayPromptText(body: string): string {
  const request = JSON.parse(body) as { prompt: Array<{ content: unknown }> };
  return request.prompt.map((message) => nestedText(message.content)).join("\n");
}

function sandboxSetupPrompt(options: {
  fxBin: string;
  sandboxTeam?: string;
  sandboxProject?: string;
  lastDestination?: { teamSlug: string; projectName: string };
}): string {
  const last = options.lastDestination
    ? `${options.lastDestination.teamSlug} / ${options.lastDestination.projectName}`
    : "none yet";
  return [
    "Help me choose where fx runs remote shell commands: the Vercel team and project of fx's remote runner.",
    "Current settings:",
    `- sandbox_team: ${options.sandboxTeam ?? "not set"}`,
    `- sandbox_project: ${options.sandboxProject ?? "not set"}`,
    `- Last destination used: ${last}`,
    "When sandbox_team is not set, fx finds the team itself (from the Vercel CLI's current team or the account's default team) and uses project fx-sandbox when sandbox_project is not set; do not guess the CLI's current team or inspect Vercel CLI files yourself.",
    "1. Show my current choice from the facts above.",
    "2. If the Vercel CLI is installed, list my teams with `vercel teams ls`, and ask me with the ask tool which team to use, with keeping the current choice as one option.",
    "3. Then list the projects of that one team with `vercel project ls --scope <team>`, and ask me which project to use, with fx-sandbox as one option. If a Vercel command waits for a login, stop it and ask me instead.",
    `4. Ask me to run \`${options.fxBin} config set sandbox_team <slug>\` and \`${options.fxBin} config set sandbox_project <name>\` to save my answer, or \`${options.fxBin} config unset sandbox_team\` and \`${options.fxBin} config unset sandbox_project\` to go back to the defaults.`,
    "fx asks me again before it first copies a repository to a team or project I have not used.",
  ].join("\n");
}

// Starts fx in a fresh profile whose settings set experimental.sandbox_execution
// to `sandboxExecution`, and points it at the module's `gateway`. `command`
// starts another fx than the built one.
async function launchSandboxSession(
  sandboxExecution: boolean,
  extras: {
    sandboxTeam?: string;
    sandboxProject?: string;
    lastDestination?: { teamSlug: string; projectName: string };
    workspaceFxJson?: string;
    command?: string;
  } = {},
): Promise<string> {
  const root = mkdtempSync(join(tmpdir(), "fx-sandbox-setup-"));
  workDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  if (extras.workspaceFxJson !== undefined) {
    writeFileSync(join(workspace, ".fx.json"), extras.workspaceFxJson);
  }
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({
      experimental: { sandbox_execution: sandboxExecution },
      ...(extras.sandboxTeam ? { sandbox_team: extras.sandboxTeam } : {}),
      ...(extras.sandboxProject ? { sandbox_project: extras.sandboxProject } : {}),
    }),
  );
  if (extras.lastDestination) {
    mkdirSync(join(home, ".fx", "sandbox"), { recursive: true });
    writeFileSync(
      join(home, ".fx", "sandbox", "config.json"),
      JSON.stringify({
        remote: {
          backend: "vercel",
          team_id: "team_1",
          team_slug: extras.lastDestination.teamSlug,
          project_id: "prj_1",
          project_name: extras.lastDestination.projectName,
          user_id: "usr_1",
          confirmed_at: "2026-11-28T10:00:00Z",
        },
      }),
    );
  }
  session = await TmuxSession.create({
    cmd: extras.command,
    cwd: workspace,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-sandbox-setup-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway!.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway!.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
    },
    width: 160,
    height: 40,
    stderrPath,
  });
  await session.waitForComposer(10_000);
  return stderrPath;
}

function countOccurrences(text: string, needle: string): number {
  return text.split(needle).length - 1;
}

/// How often fx wrote `sequence` to the terminal, from its tape. It reads
/// whole stdout frames and joins their payloads, so a frame still
/// half-written, a sequence that two writes split, and the input frames that
/// `FX_RECORD_INPUT` adds cannot change the count. fx records a write after
/// the terminal takes it, so while fx runs, the newest write can be missing:
/// each test that counts this way also checks the whole tape once fx exits.
async function writtenCount(tapePath: string, sequence: string): Promise<number> {
  const frames = await readWholeStdoutFrames(tapePath, TIMEOUT);
  return countOccurrences(Buffer.concat(frames.map((frame) => frame.payload)).toString("latin1"), sequence);
}

/// `writtenCount` over the tape of a session that ended.
function writtenCountAfterExit(tapePath: string, sequence: string): number {
  return countOccurrences(Buffer.concat(stdoutFrames(tapePath).map((frame) => frame.payload)).toString("latin1"), sequence);
}

function fileMarkerCount(path: string, marker: string): number {
  if (!existsSync(path)) return 0;
  return countOccurrences(readFileSync(path, "utf8"), marker);
}

function createSkillsMenuFixture() {
  const root = makeSkillFixtureRoot();
  workDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".fx", "skills", "managed-menu"), { recursive: true });
  mkdirSync(join(home, ".agents", "skills", "agents-menu"), { recursive: true });
  mkdirSync(join(home, ".agents", "skills", "compat-menu"), { recursive: true });
  mkdirSync(join(workspace, ".fx", "skills", "workspace-menu"), { recursive: true });
  writeFileSync(
    join(home, ".fx", "skills", "managed-menu", "SKILL.md"),
    "---\nname: managed-menu\ndescription: |\n  managed menu first line\n  managed menu second line\n---\n\nManaged body\n",
  );
  writeFileSync(
    join(workspace, ".fx", "skills", "workspace-menu", "SKILL.md"),
    "---\nname: workspace-menu\ndescription: workspace menu skill\n---\n\nWorkspace body\n",
  );
  writeFileSync(
    join(home, ".agents", "skills", "agents-menu", "SKILL.md"),
    "---\nname: agents-menu\ndescription: agents menu skill\n---\n\nAgents body\n",
  );
  writeFileSync(
    join(home, ".agents", "skills", "compat-menu", "SKILL.md"),
    "---\nname: compat-menu\ndescription: compatibility menu skill\n---\n\nCompatibility body\n",
  );
  writeFileSync(stderrPath, "");
  return { home, workspace, stderrPath };
}

function createSkillRankingFixture() {
  const root = makeSkillFixtureRoot();
  workDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".fx", "skills", "workflow-helper"), { recursive: true });
  mkdirSync(join(home, ".agents", "skills", "zig-best-practices"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(home, ".fx", "skills", "workflow-helper", "SKILL.md"),
    "---\nname: workflow-helper\ndescription: simplify Zig workflows\n---\n\nWorkflow body\n",
  );
  writeFileSync(
    join(home, ".agents", "skills", "zig-best-practices", "SKILL.md"),
    "---\nname: zig-best-practices\ndescription: write robust Zig\n---\n\nZig body\n",
  );
  writeFileSync(stderrPath, "");
  return { home, workspace, stderrPath };
}

function createLinkedSkillsMenuFixture() {
  const root = makeSkillFixtureRoot();
  workDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const source = join(workspace, "skill-source", "linked-menu");
  const skillsRoot = join(workspace, ".agents", "skills");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(source, { recursive: true });
  mkdirSync(skillsRoot, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), "{}\n");
  writeFileSync(
    join(source, "SKILL.md"),
    "---\nname: linked-menu\ndescription: linked menu skill\n---\n\nLINKED_MENU_BODY\n",
  );
  symlinkSync(
    "../../skill-source/linked-menu",
    join(skillsRoot, "linked-menu"),
    "dir",
  );
  writeFileSync(stderrPath, "");
  return { home, workspace, stderrPath };
}

function createLinkedMetadataSkillsMenuFixture() {
  const root = makeSkillFixtureRoot();
  workDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const source = join(workspace, "skill-source", "linked-leaf");
  const candidate = join(workspace, ".agents", "skills", "linked-leaf");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(source, { recursive: true });
  mkdirSync(candidate, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), "{}\n");
  writeFileSync(
    join(source, "SKILL.md"),
    "---\nname: linked-leaf\ndescription: linked metadata skill\n---\n\nLINKED_METADATA_BODY\n",
  );
  symlinkSync(
    "../../../skill-source/linked-leaf/SKILL.md",
    join(candidate, "SKILL.md"),
    "file",
  );
  writeFileSync(stderrPath, "");
  return { home, workspace, stderrPath };
}

function createUnavailableLinkedSkillFixture() {
  const root = makeSkillFixtureRoot();
  workDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const skillsRoot = join(workspace, ".agents", "skills");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(skillsRoot, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), "{}\n");
  symlinkSync(
    "../../skill-source/missing-skill",
    join(skillsRoot, "missing-skill"),
    "dir",
  );
  writeFileSync(stderrPath, "");
  return { home, workspace, stderrPath };
}

function createModelsMenuFixture() {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-models-menu-")));
  workDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const settingsPath = join(home, ".fx", "settings.json");
  const tapePath = join(root, "models-menu.fxtape");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(settingsPath, "{}\n");
  writeFileSync(stderrPath, "");
  return { home, workspace, settingsPath, tapePath, stderrPath };
}

/// The models the Token Pass picker tests list: two Token Pass models that
/// offer Fast mode, and two others.
const tokenPassPickerModels = [
  {
    id: "zai/glm-5.3",
    type: "language",
    released: 300,
    tags: ["reasoning", "tool-use"],
    reasoning_options: [{ type: "effort", values: ["high"] }],
    fast_options: [{ type: "toggle" }],
    context_window: 200_000,
  },
  { id: "deepseek/deepseek-v4.1-flash", type: "language", released: 250, tags: ["tool-use"], fast_options: [{ type: "toggle" }], context_window: 128_000 },
  { id: "provider/fast-model", type: "language", released: 200, tags: ["tool-use"], fast_options: [{ type: "toggle" }], context_window: 128_000 },
  { id: "provider/plain-model", type: "language", released: 100, tags: ["tool-use"], context_window: 128_000 },
];

/// The picker catalog as AI Gateway sends it to a team with Token Pass: GLM
/// 5.3 and DeepSeek V4.1 Flash carry `token_pass: true` while `marked` says
/// the team has an active pass.
function markedPickerModels(marked: () => boolean = () => true) {
  const paid = ["zai/glm-5.3", "deepseek/deepseek-v4.1-flash"];
  return () => tokenPassPickerModels.map((model) => marked() && paid.includes(model.id) ? { ...model, token_pass: true } : model);
}

/// A gate the test opens when it is ready for the reply it holds. afterEach
/// opens any gate still shut, so a failing test does not leave a reply pending.
function creditsGate(): { wait: Promise<void>; open: () => void } {
  let open!: () => void;
  const wait = new Promise<void>((resolve) => {
    open = resolve;
  });
  heldCreditsGates.push(open);
  return { wait, open };
}

/// A credits reply for a team with Token Pass, or for one without
/// (`token_pass: null`). When `hold` is given, the reply waits for that gate.
function tokenPassCredits(hasPass: () => boolean, hold?: Promise<void>, onRequest?: () => void) {
  return (url: URL) => {
    if (url.pathname !== "/coding-agent/v1/credits") return null;
    onRequest?.();
    const reply = () => Response.json({
      balance: "12.50",
      total_used: "1.25",
      token_pass: hasPass() ? { remaining: "79.92906", resets_at: "2026-12-05T08:00:00.000Z" } : null,
    });
    return hold ? hold.then(reply) : reply();
  };
}

/// The name fx saves an API key's Token Pass answer under, as
/// `token_pass.identity` in src/core/gateway/token_pass.zig writes it.
function tokenPassIdentity(apiKey: string): string {
  return createHash("sha256").update(`api_key\0${apiKey}\0`).digest("hex").slice(0, 32);
}

function savedTokenPassAnswer(home: string, apiKey: string): string | undefined {
  const path = join(home, ".fx", "token-pass.json");
  if (!existsSync(path)) return undefined;
  return JSON.parse(readFileSync(path, "utf8")).teams?.[tokenPassIdentity(apiKey)];
}

/// Waits until the trace records `line`.
async function waitForTraceLine(tracePath: string, line: string) {
  const deadline = Date.now() + 10_000;
  while (Date.now() < deadline) {
    if (existsSync(tracePath) && readFileSync(tracePath, "utf8").includes(line)) return;
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for "${line}" in ${tracePath}`);
}

/// Waits until fx has taken the Token Pass check's answer, which its trace
/// records.
function waitForTokenPassAnswer(tracePath: string, answer: "has_pass" | "no_pass") {
  return waitForTraceLine(tracePath, `check answered answer=${answer}`);
}

/// Opens the instance list with Ctrl+X and switches to the first instance.
async function switchToFirstInstance(session: TmuxSession) {
  await session.sendKeys("C-x");
  await session.waitForText("enter switch", 10_000);
  await session.sendKeys("Up");
  await session.sendKeys("Enter");
  await session.waitForPane((pane) => pane.includes("fx 1/2"), 10_000);
}

function tokenPassEnv(fixture: { home: string }, gateway: { baseUrl: string; chatUrl: string }, apiKey: string, tracePath: string) {
  return {
    HOME: fixture.home,
    AI_GATEWAY_API_KEY: apiKey,
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
    FX_TRACE_LOG: tracePath,
    FX_TRACE_SCOPES: "token_pass",
    FX_AUTO_UPGRADE: "0",
  };
}

const chatModelOf = (request: { headers: Headers }) => request.headers.get("ai-language-model-id");

/// The answers saved in the profile's `token-pass.json`, one per team.
function savedTokenPassAnswers(home: string): string[] {
  const path = join(home, ".fx", "token-pass.json");
  if (!existsSync(path)) return [];
  try {
    return Object.values(JSON.parse(readFileSync(path, "utf8")).teams ?? {}) as string[];
  } catch {
    return [];
  }
}

// The menu matcher searches skill paths, so this fixture's home directory must
// not contain the substring "home": a "home" path segment would make the
// query HOME match every installed skill.
function createMentionGuardFixture() {
  const root = makeSkillFixtureRoot();
  workDirs.push(root);
  const home = join(root, "hq");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx", "skills", "managed-menu"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(home, ".fx", "skills", "managed-menu", "SKILL.md"),
    "---\nname: managed-menu\ndescription: managed menu skill\n---\n\nManaged body\n",
  );
  if (home.toLowerCase().includes("home")) {
    throw new Error(`mention-guard fixture path leaks 'home': ${home}`);
  }
  return { home, workspace };
}

function createExactSkillsMenuFixture() {
  const root = makeSkillFixtureRoot();
  workDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const managed = join(home, ".fx", "skills", "exact-picker-managed");
  const workspaceSkill = join(workspace, ".fx", "skills", "exact-picker-workspace");
  const malformed = join(home, ".agents", "skills", "malformed-picker");
  const bodyA = "EXACT_PICKER_MANAGED_BODY";
  const bodyB = "EXACT_PICKER_WORKSPACE_BODY";
  const workspaceDescription = "workspace duplicate picker";

  mkdirSync(managed, { recursive: true });
  mkdirSync(workspaceSkill, { recursive: true });
  mkdirSync(malformed, { recursive: true });
  writeFileSync(
    join(managed, "SKILL.md"),
    `---\nname: exact-picker\ndescription: managed duplicate picker\n---\n\n${bodyA}\n`,
  );
  writeFileSync(
    join(workspaceSkill, "SKILL.md"),
    `---\nname: exact-picker\ndescription: ${workspaceDescription}\n---\n\n${bodyB}\n`,
  );
  writeFileSync(
    join(malformed, "SKILL.md"),
    "---\nname: malformed-picker\nname: duplicate-picker\n---\n\nMALFORMED_PICKER_BODY\n",
  );

  return {
    root,
    home,
    workspace,
    bodyA,
    bodyB,
    workspaceDescription,
    malformedMarker: "malformed-picker",
  };
}

function createManySkillsMenuFixture(count: number) {
  const root = makeSkillFixtureRoot();
  workDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const stderrPath = join(root, "stderr.log");
  for (let i = 0; i < count; i += 1) {
    const name = `skill-${String(i).padStart(3, "0")}`;
    mkdirSync(join(home, ".fx", "skills", name), { recursive: true });
    writeFileSync(
      join(home, ".fx", "skills", name, "SKILL.md"),
      `---\nname: ${name}\ndescription: generated skill ${i}\n---\n\nGenerated body\n`,
    );
  }
  mkdirSync(workspace, { recursive: true });
  return { home, workspace, stderrPath };
}

// Waits until the skills menu shows `rows` skills. A scrolled list hides
// some above its window, so its whole count isn't on screen.
async function waitForVisibleFxSkills(session: TmuxSession, rows: number): Promise<string[]> {
  const deadline = Date.now() + 5_000;
  let latest: string[] = [];
  while (Date.now() < deadline) {
    latest = await session.capturePaneGrid();
    if (/^Skills\s/m.test(latest.join("\n")) && visibleFxSkillNames(latest).length === rows) return latest;
    await Bun.sleep(100);
  }
  throw new Error(`Timed out waiting for ${rows} skill rows.\nPane:\n${latest.join("\n")}`);
}

function visibleFxSkillNames(grid: string[]): string[] {
  return grid
    .filter((line) => line.includes("skill-") && line.includes("fx · Global"))
    .map((line) => line.match(/skill-\d+/)?.[0])
    .filter((name): name is string => name !== undefined);
}

function selectedSkillName(escapes: string): string | null {
  const row = escapes
    .split("\n")
    .find((line) => line.includes(SELECTED_COMPLETION_SGR) && line.includes("skill-"));
  return row?.match(/skill-\d+/)?.[0] ?? null;
}

function submittedSkillRows(escapes: string): string[] {
  return escapes.split("\n").filter((line) =>
    /┃ managed-menu please/.test(stripAnsi(line))
  );
}

function gridFromAnsiCapture(capture: string): string[] {
  return capture.replace(/\n$/, "").split("\n").map(stripAnsi);
}

test("gridFromAnsiCapture leaves no byte of ESC 7, ESC ( B, or a CSI with an intermediate byte", () => {
  expect(gridFromAnsiCapture(`pa01\x1b7pa02\x1b(Bpa03\x1b[2 qpa04\n`)).toEqual(["pa01pa02pa03pa04"]);
});

function lastRowMatching(grid: string[], predicate: (line: string) => boolean): number {
  for (let index = grid.length - 1; index >= 0; index -= 1) {
    if (predicate(grid[index] ?? "")) return index + 1;
  }
  throw new Error(`row not found in grid:\n${grid.join("\n")}`);
}

function composerRow(grid: string[]): number {
  return lastRowMatching(grid, isComposerLine);
}

function footerStatusRow(grid: string[]): number {
  return lastRowMatching(
    grid,
    (line) => line.includes("gpt-5") || line.includes("↑↓ navigate"),
  );
}

function visibleTranscriptTailRow(grid: string[]): number {
  return lastRowMatching(grid, (line) => line.includes("SLASH_FOOTER_E2E_"));
}

function assertNoBlankGapBetweenTranscriptAndComposer(grid: string[]) {
  const transcriptTail = visibleTranscriptTailRow(grid);
  const composer = composerRow(grid);
  let consecutiveBlankRows = 0;
  for (let row = transcriptTail + 1; row < composer; row += 1) {
    if ((grid[row - 1] ?? "").trim() === "") {
      consecutiveBlankRows += 1;
      expect(consecutiveBlankRows, `blank block above composer reaches row ${row}`).toBeLessThanOrEqual(2);
    } else {
      consecutiveBlankRows = 0;
    }
  }
}

function longAssistantResponse(): string {
  return Array.from({ length: 82 }, (_, index) => {
    const line = String(index + 1).padStart(3, "0");
    return `SLASH_FOOTER_E2E_${line} markdown transcript content that should fill the viewport above the composer.`;
  }).join("\n");
}

const RENAME_MENU_SKILLS: Record<string, string> = {
  deploy: "ship the app to production",
  fix: "fix the failing test",
  review: "review a pull request",
  "rename-files": "rename files in bulk",
};

/// Starts fx in a workspace whose skills share names with likely session
/// titles, with a trace log, so /rename can be driven from the slash menu.
async function startRenameMenuSession(): Promise<{ tracePath: string; stderrPath: string }> {
  const root = makeSkillFixtureRoot();
  workDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  for (const [name, description] of Object.entries(RENAME_MENU_SKILLS)) {
    const dir = join(workspace, ".agents", "skills", name);
    mkdirSync(dir, { recursive: true });
    writeFileSync(
      join(dir, "SKILL.md"),
      `---\nname: ${name}\ndescription: ${description}\n---\n\nRENAME_MENU_SKILL_BODY\n`,
    );
  }
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ sandbox: "none", permission: {} }),
  );
  const stderrPath = join(root, "stderr.log");
  const tracePath = join(root, "trace.log");
  gateway = startFakeGateway([]);
  session = await TmuxSession.create({
    cwd: workspace,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-rename-menu-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_TRACE: "1",
      FX_TRACE_LOG: tracePath,
    },
    width: 110,
    height: 30,
    stderrPath,
  });
  await session.waitForComposer(10_000);
  return { tracePath, stderrPath };
}

/// Waits until `ready` holds and the screen stops changing, so a menu that
/// is about to appear has had its chance to.
async function waitForSettledPane(
  current: TmuxSession,
  ready: (pane: string) => boolean,
  timeoutMs = 5_000,
): Promise<string> {
  await current.waitForPane(ready, timeoutMs);
  let previous = "";
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const pane = await current.capturePane();
    if (pane === previous && ready(pane)) return pane;
    previous = pane;
    await new Promise((resolve) => setTimeout(resolve, 150));
  }
  throw new Error(`pane did not settle:\n${previous}`);
}

/// Types bare `/theme` and sends it as typed: Esc hides the slash list, so
/// Enter runs the command instead of opening the theme list.
async function sendBareThemeCommandAsTyped(current: TmuxSession): Promise<void> {
  await current.sendLiteralText("/theme");
  await current.waitForText("choose the color theme", 5_000);
  await current.sendKeys("Escape");
  await current.waitForPane((pane) => !pane.includes("choose the color theme"), 5_000);
  await current.sendKeys("Enter");
}

async function clearRenameComposer(current: TmuxSession): Promise<void> {
  await current.sendKeys("C-u");
  await current.waitForPane((pane) => hasEmptyComposer(pane), 5_000);
}

describe.skipIf(SKIP)("tui: slash menu", () => {
  test("/btw chats alongside the main turn and keeps follow-ups in their own thread", async () => {
    const fixture = createModelsMenuFixture();
    const main = heldFakeGatewayFinalText();
    const side = heldFakeGatewayFinalText();
    gateway = startFakeGateway([
      main.response, side.response, fakeGatewayFinalText("ORCHID_FOLLOW_ON"),
      fakeGatewayFinalText("NEW_SIDE_THREAD"), fakeGatewayFinalText("MAIN_FOLLOWUP_DONE"),
    ]);
    const fake = gateway;
    session = await TmuxSession.create({
      cwd: fixture.workspace,
      stderrPath: fixture.stderrPath,
      env: {
        HOME: fixture.home,
        AI_GATEWAY_API_KEY: "side-question-test-fixture",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
      },
      width: 105,
      height: 35,
    });
    await session.waitForComposer(10_000);
    await session.sendText("/btw");
    await session.waitForText("Usage: /btw <your question>", 5_000);
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !pane.includes("Usage: /btw"), 5_000);
    expect(fake.requestCount()).toBe(0);
    await session.sendText("Plant an orchid in the test garden.");
    expect(await waitForCondition(() => fake.requestCount() === 1, 10_000)).toBe(true);
    await session.sendText("/btw What plant did I pick?");
    expect(await waitForCondition(() => fake.requestCount() === 2, 10_000)).toBe(true);
    expect(fake.requests[1]!.body).toContain("Plant an orchid in the test garden.");
    expect(fake.requests[1]!.body).toContain("What plant did I pick?");
    expect(JSON.parse(fake.requests[1]!.body)).toMatchObject({ tools: [], toolChoice: { type: "none" } });

    await session.sendKeys("i");
    await session.sendText("I need more detail.");
    await session.waitForText("A side question is already running.", 5_000);
    expect(fake.requestCount()).toBe(2);
    side.release("ORCHID_SIDE_ANSWER");
    const pane = await session.waitForText("ORCHID_SIDE_ANSWER", 10_000);
    expect(pane).not.toContain("MAIN_TURN_DONE");
    // The pending send kept the side draft. Clear it, then use the bottom
    // input; pastes and printable slash text must not become main commands.
    await session.sendKeys("C-u");
    await session.pasteText("Tell me more about the orchid.");
    await session.waitForText("Tell me more about the orchid.", 5_000);
    await session.sendKeys("Enter");
    await session.waitForText("ORCHID_FOLLOW_ON", 10_000);
    expect(fake.requests[2]!.body).toContain("ORCHID_SIDE_ANSWER");
    expect(fake.requests[2]!.body).toContain("What plant did I pick?");
    expect(fake.requests[2]!.body).toContain("Tell me more about the orchid.");

    await session.sendKeys("C-n");
    await session.sendText("What is the season?");
    await session.waitForText("NEW_SIDE_THREAD", 10_000);
    expect(fake.requests[3]!.body).not.toContain("ORCHID_SIDE_ANSWER");
    await session.sendKeys("Tab");
    await session.waitForAllText(["ORCHID_FOLLOW_ON", "tab to browse"], 5_000);
    await session.sendLiteralText("[");
    await session.waitForText("ORCHID_SIDE_ANSWER", 5_000);
    await session.sendLiteralText("]");
    await session.waitForText("ORCHID_FOLLOW_ON", 5_000);
    await session.sendKeys("Escape");
    await session.waitForPane((view) => !view.includes("ORCHID_FOLLOW_ON"), 5_000);
    await session.sendText("/btw");
    await session.waitForAllText(["NEW_SIDE_THREAD", "f to fork"], 5_000);
    expect(fake.requestCount()).toBe(4);
    await session.sendKeys("x");
    await session.waitForPane((pane) => pane.includes("NEW_SIDE_THREAD") && !pane.includes("What plant did I pick?"), 5_000);
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => !pane.includes("NEW_SIDE_THREAD"), 5_000);
    main.release("MAIN_TURN_DONE");
    await session.waitForReplyAndTurnEnd("MAIN_TURN_DONE", 10_000);

    await session.sendText("Keep going.");
    await session.waitForReplyAndTurnEnd("MAIN_FOLLOWUP_DONE", 10_000);
    expect(fake.requestCount()).toBe(5);
    const followup = fake.requests[4]!.body;
    expect(followup).toContain("MAIN_TURN_DONE");
    for (const sideText of ["What plant did I pick?", "ORCHID_SIDE_ANSWER", "ORCHID_FOLLOW_ON", "NEW_SIDE_THREAD"]) {
      expect(followup).not.toContain(sideText);
    }
  }, TEST_TIMEOUT);

  test("/btw double Escape is opt-in and keeps an unsent draft", async () => {
    const fixture = createModelsMenuFixture();
    writeFileSync(fixture.settingsPath, JSON.stringify({ btw_double_esc_to_close: true }));
    session = await TmuxSession.create({
      cwd: fixture.workspace,
      stderrPath: fixture.stderrPath,
      env: { HOME: fixture.home, FX_AUTO_UPGRADE: "0" },
      width: 105,
      height: 35,
    });
    await session.waitForComposer(10_000);
    await session.sendText("/btw");
    await session.waitForText("esc twice to close", 5_000);
    await session.sendLiteralText("keep  two spaces");
    await session.waitForText("keep  two spaces", 5_000);

    // Pace separate key deliveries rather than sending one ESC-prefixed sequence.
    for (const delay of [170, 360, 700]) {
      await session.sendKeys("Escape");
      await Bun.sleep(delay);
      const openPane = await session.capturePane();
      expect(openPane).toContain("esc twice to close");
      expect(openPane).toContain("keep  two spaces");
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("esc twice to close"), 5_000);
      await session.sendText("/btw");
      await session.waitForAllText(["esc twice to close", "keep  two spaces"], 5_000);
    }
  }, TEST_TIMEOUT);

  test("/btw nudges after five follow-ups and forks only the side thread into a new chat", async () => {
    const fixture = createModelsMenuFixture();
    gateway = startFakeGateway([
      fakeGatewayFinalText("MAIN_ORIGINAL"), fakeGatewayFinalText("SIDE_START"),
      ...Array.from({ length: 5 }, (_, i) => fakeGatewayFinalText(`SIDE_FOLLOW_${i + 1}`)),
      fakeGatewayFinalText("FORK_CONTINUED"),
    ]);
    const fake = gateway;
    session = await TmuxSession.create({
      cwd: fixture.workspace,
      stderrPath: fixture.stderrPath,
      env: {
        HOME: fixture.home,
        AI_GATEWAY_API_KEY: "side-question-test-fixture",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
      },
      width: 110,
      height: 36,
    });
    const hint = "you may want to fork this to its own chat!";
    await session.waitForComposer(10_000);
    await session.sendText("Stay on the main task.");
    await session.waitForReplyAndTurnEnd("MAIN_ORIGINAL", 10_000);
    await session.sendText("/btw Initial side question");
    await session.waitForText("SIDE_START", 10_000);
    for (let i = 1; i <= 5; i++) {
      await session.sendKeys("i");
      await session.sendText(`Continue the side topic, number ${i}`);
      const pane = await session.waitForText(`SIDE_FOLLOW_${i}`, 10_000);
      if (i < 5) expect(pane).not.toContain(hint);
    }
    await session.waitForAllText(["f to fork", hint], 5_000);
    await session.sendKeys("f");
    await session.waitForPane((pane) => pane.includes("SIDE_FOLLOW_5") && !pane.includes("f to fork"), 10_000);
    expect(fake.requestCount()).toBe(7);
    await session.sendText("Ask the fork another question.");
    await session.waitForReplyAndTurnEnd("FORK_CONTINUED", 10_000);
    expect(fake.requests[7]!.body).toContain("MAIN_ORIGINAL");
    expect(fake.requests[7]!.body).toContain("SIDE_START");
    expect(fake.requests[7]!.body).toContain("SIDE_FOLLOW_5");
  }, TEST_TIMEOUT);

  test(
    "a command that needs an argument waits for it when chosen from the slash menu, and /rename runs without one",
    async () => {
      const { stderrPath } = await startRenameMenuSession();
      const s = session!;

      let pane = "";
      // Commands whose argument is required, picked by a prefix and the
      // menu's own "enter use".
      for (const [typed, command, description, usage] of [
        ["/ima", "/image", "attach an image by path", "usage: /image <path>"],
        ["/she", "/shell", "reload shell startup files", "usage: /shell reload"],
      ] as const) {
        await s.sendLiteralText(typed);
        await s.waitForText(description, 5_000);
        await s.sendKeys("Enter");
        await s.sendLiteralText("arg");
        pane = await s.waitForPane((current) => composerContains(current, "arg"), 5_000);
        expect(pane).not.toContain(usage);
        expect(composerContains(pane, `${command} arg`)).toBe(true);
        await clearRenameComposer(s);
      }

      // A command whose argument is optional still runs on Enter.
      await s.sendLiteralText("/permis");
      await s.waitForText("choose what fx is allowed to do", 5_000);
      await s.sendKeys("Enter");
      await s.waitForText("Configured rules", 5_000);
      await s.sendKeys("Escape");
      await s.waitForPane((current) => hasEmptyComposer(current) && !current.includes("Configured rules"), 5_000);

      // /rename's title is optional: picked from the menu, typed in full, or
      // sent with a space after it, it runs at once and asks the title model
      // to name the chat, which has nothing to name yet.
      for (const [typed, notices] of [["/ren", 1], ["/rename", 2], ["/rename ", 3]] as const) {
        await s.sendLiteralText(typed);
        await s.waitForText("name it again from recent messages", 5_000);
        await s.sendKeys("Enter");
        pane = await s.waitForPane(
          (current) => current.split("nothing to name yet: send a message first").length - 1 === notices && hasEmptyComposer(current),
          5_000,
        );
        expect(pane).not.toContain("usage: /rename");
      }

      expect(gateway!.requests).toHaveLength(0);
      expect(gateway!.titleRequests).toHaveLength(0);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "/theme lists the named themes fx ships and applies and saves the chosen one",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-theme-command-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: {} }));
      gateway = startFakeGateway([]);
      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-theme-command-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          NO_COLOR: undefined,
          COLORTERM: "truecolor",
          COLORFGBG: "15;0",
        },
        width: 110,
        height: 30,
        stderrPath,
      });
      const s = session;
      await s.waitForComposer(10_000);

      await s.sendLiteralText("/theme ");
      const menu = await s.waitForText("olive greens, like a handheld game screen", 5_000);
      for (const name of ["geist", "breadbin", "dotmatrix", "beige"]) expect(menu).toContain(name);

      await clearRenameComposer(s);
      await s.sendText("/theme dotmatrix");
      await s.waitForText("theme: dotmatrix", 5_000);
      // The dotmatrix hint color, so the new theme painted the screen.
      expect(await s.capturePaneEscapes()).toContain("\x1b[38;2;214;218;204m");
      expect(JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8")).theme).toBe("dotmatrix");

      // Every named theme has a dark variant, so beige applies here too.
      await s.sendText("/theme beige");
      await s.waitForText("theme: beige", 5_000);
      expect(await s.capturePaneEscapes()).toContain("\x1b[38;2;221;215;201m");
      expect(await s.capturePane()).not.toContain("not a dark theme");

      await s.sendText("/theme nope");
      await s.waitForText("No theme named nope; choose off, fx, light, dark, geist, breadbin, dotmatrix, or beige", 5_000);

      // off redraws everything, earlier text included, in the terminal's own
      // colors: no 256-color or truecolor escape is left.
      await s.sendText("/theme OFF");
      await s.waitForText("theme: off", 5_000);
      await s.waitForPane((current) => current.includes("theme: off"), 5_000);
      const offEscapes = await s.capturePaneEscapes();
      expect(offEscapes).not.toMatch(/\x1b\[[0-9;]*[34]8;[25];/);
      expect(offEscapes).toContain("\x1b[90m");
      expect(JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8")).theme).toBe("off");

      await s.sendText("/theme fx");
      await s.waitForText("theme: fx", 5_000);
      // fx's own dark hint color is back.
      expect(await s.capturePaneEscapes()).toContain("\x1b[38;5;255m");
      expect(JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8")).theme).toBe("fx");

      expect(gateway!.requests).toHaveLength(0);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "a notice cut at a run of spaces ends at its last word",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-notice-space-run-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tapePath = join(root, "notice.fxtape");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: {} }));
      gateway = startFakeGateway([]);
      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-notice-space-run-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_RECORD: tapePath,
        },
        width: 22,
        height: 30,
      });
      const s = session;
      await s.waitForComposer(10_000);

      // At 22 columns "× no theme named aaaa" fills 21 columns, so the cut
      // falls in the run of 2 spaces after it. At 24 columns "× no theme
      // named zz" fills 19, and the run after it is the last break that fits
      // before "qqqqqqqqqq". Either way the row ends at its last word.
      await s.sendText("/theme aaaa  bbbb");
      await s.waitForPane((pane) => pane.includes("bbbb;"), 5_000);
      // At 22 columns, the rendered screen ends the notice row right after
      // "aaaa" with no styled trailing spaces and no stale cells.
      const aaaaEscapes = await s.capturePaneEscapes();
      expect(aaaaEscapes.match(/No theme named aaaa *(?:\x1b\[(?:39|0)m)?$/m)?.[0]).toMatch(/^No theme named aaaa(?:\x1b\[(?:39|0)m)?$/);
      await s.resizeWindow(24, 30);
      await s.sendText("/theme zz  qqqqqqqqqq");
      await s.waitForPane((pane) => pane.includes("qqqqqqqqqq;"), 5_000);
      const zzEscapes = await s.capturePaneEscapes();
      expect(zzEscapes.match(/No theme named zz *(?:\x1b\[(?:39|0)m)?$/m)?.[0]).toMatch(/^No theme named zz(?:\x1b\[(?:39|0)m)?$/);
      // The tape is complete once fx has ended.
      await s.sendText("/quit");
      await s.waitForSessionEnd(10_000);
      const drawn = Buffer.concat(stdoutFrames(tapePath).map((frame) => frame.payload)).toString();
      // fx drew each notice, and no frame ever wrote a space after its last
      // word, whatever bytes follow it.
      expect(drawn).toContain("No theme named aaaa");
      expect(drawn).toContain("No theme named zz");
      expect(drawn).not.toMatch(/No theme named aaaa /);
      expect(drawn).not.toMatch(/No theme named zz /);
    },
    TIMEOUT,
  );

  test(
    "/theme lists the person's theme files next to the ones fx ships, finds a file added while fx runs, and says why a broken one can't be used",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-theme-catalog-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const themesDir = join(home, ".fx", "themes");
      mkdirSync(themesDir, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: {} }));
      writeFileSync(join(themesDir, "cursor-dark.json"), JSON.stringify({ type: "dark", colors: { hint: "#E0A040" } }));
      writeFileSync(join(themesDir, "cursor-light.json"), JSON.stringify({ type: "light", colors: { hint: "#204060" } }));
      writeFileSync(join(themesDir, "half.json"), '{ "type": "dark", "colors": ');
      gateway = startFakeGateway([]);
      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-theme-catalog-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          NO_COLOR: undefined,
          COLORTERM: "truecolor",
          COLORFGBG: "15;0",
        },
        width: 110,
        height: 40,
        stderrPath,
      });
      const s = session;
      await s.waitForComposer(10_000);

      // Nine themes in a six-row list: five show, and the last row says how
      // many follow, so the person's files are never hidden without a word.
      await s.sendLiteralText("/theme ");
      await s.waitForText("↓ 4 more", 5_000);
      await clearRenameComposer(s);

      await s.sendLiteralText("/theme cur");
      let menu = await s.waitForText("your file, light", 5_000);
      expect(menu).toContain("cursor-dark");
      expect(menu).toContain("your file, dark");
      await clearRenameComposer(s);
      await s.sendLiteralText("/theme ha");
      menu = await s.waitForText("your file is not valid JSON", 5_000);
      expect(menu).toContain("half");
      await clearRenameComposer(s);

      // A file added while fx runs shows the next time /theme is typed.
      writeFileSync(join(themesDir, "added-later.json"), JSON.stringify({ type: "dark", colors: { hint: "#40E0A0" } }));
      await s.sendLiteralText("/theme add");
      await s.waitForText("added-later", 5_000);
      await clearRenameComposer(s);

      // A broken file says why, and the theme and the setting stay.
      await s.sendText("/theme half");
      const flat = (pane: string) => pane.replace(/\s+/g, " ");
      await s.waitForPane((pane) => flat(pane).includes("~/.fx/themes/half.json is not valid JSON, so fx keeps fx · fix the file, or pick another with /theme"), 5_000);
      expect(JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8")).theme).toBeUndefined();

      await s.sendText("/theme cursor-dark");
      await s.waitForText("theme: cursor-dark", 5_000);
      expect(await s.capturePaneEscapes()).toContain("\x1b[38;2;224;160;64m");
      await s.sendLiteralText("/theme cursor-d");
      await s.waitForText("your file, dark · current", 5_000);
      await clearRenameComposer(s);

      // Enter on bare /theme opens the list; after Esc hides it, Enter sends
      // the text as typed, which names the theme and the choices.
      await sendBareThemeCommandAsTyped(s);
      await s.waitForPane((pane) => flat(pane).includes("theme: cursor-dark · choose off, fx, light, dark, geist, breadbin, dotmatrix, beige, added-later, cursor-dark, or cursor-light"), 5_000);

      expect(gateway!.requests).toHaveLength(0);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "/theme names a file whose name it can't take, also when the name holds a character fx escapes",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-theme-escaped-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const themesDir = join(home, ".fx", "themes");
      mkdirSync(themesDir, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: {} }));
      writeFileSync(join(themesDir, "a\u200bb.json"), JSON.stringify({ type: "dark" }));
      gateway = startFakeGateway([]);
      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-theme-escaped-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
        },
        width: 110,
        height: 30,
        stderrPath,
      });
      const s = session;
      await s.waitForComposer(10_000);

      // The list keeps the name escaped, so /theme looks it up the same way.
      await s.sendText("/theme a\u200bb");
      const flat = (pane: string) => pane.replace(/\s+/g, " ");
      const pane = await s.waitForPane((text) => flat(text).includes("can't take") || flat(text).includes("No theme named"), 5_000);
      expect(flat(pane)).toContain("~/.fx/themes/a\\u{200b}b.json has a name /theme can't take");
      expect(JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8")).theme).toBeUndefined();
      expect(gateway!.requests).toHaveLength(0);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "/theme applies a file added for the theme in use, and the shipped theme once its file is gone",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-theme-rebind-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const themesDir = join(home, ".fx", "themes");
      mkdirSync(themesDir, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: {}, theme: "late" }));
      gateway = startFakeGateway([]);
      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-theme-rebind-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          NO_COLOR: undefined,
          COLORTERM: "truecolor",
          COLORFGBG: "15;0",
        },
        width: 110,
        height: 40,
        stderrPath,
      });
      const s = session;
      const flat = (pane: string) => pane.replace(/\s+/g, " ");
      await s.waitForPane((pane) => flat(pane).includes("settings.json names late, which this fx doesn't have"), 10_000);

      // The file for the theme settings.json names, added after the start.
      writeFileSync(join(themesDir, "late.json"), JSON.stringify({ type: "dark", colors: { hint: "#00FF00" } }));
      await s.sendText("/theme late");
      await s.waitForText("theme: late", 5_000);
      expect(await s.capturePaneEscapes()).toContain("\x1b[38;2;0;255;0m");
      expect(flat(await s.capturePane())).not.toContain("not a dark theme");

      // A file of a shipped theme's name, then that file removed: the
      // shipped theme applies again.
      writeFileSync(join(themesDir, "geist.json"), JSON.stringify({ type: "dark", colors: { hint: "#FF00FF" } }));
      await s.sendText("/theme geist");
      await s.waitForText("theme: geist", 5_000);
      expect(await s.capturePaneEscapes()).toContain("\x1b[38;2;255;0;255m");
      rmSync(join(themesDir, "geist.json"));
      // The status line says one change at a time: the first note goes before the second change says the same.
      await s.waitForPane((pane) => !flat(pane).includes("theme: geist"), 10_000);
      await s.sendText("/theme geist");
      await s.waitForText("theme: geist", 5_000);
      expect(flat(await s.capturePane())).not.toContain("not a dark theme");
      expect(JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8")).theme).toBe("geist");

      expect(gateway!.requests).toHaveLength(0);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "an edit to a theme's file right after /theme picks it applies",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-theme-early-edit-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const themesDir = join(home, ".fx", "themes");
      mkdirSync(themesDir, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: {} }));
      writeFileSync(join(themesDir, "mine.json"), JSON.stringify({ type: "dark", colors: { hint: "#00FF00" } }));
      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          NO_COLOR: undefined,
          COLORTERM: "truecolor",
          COLORFGBG: "15;0",
        },
        width: 110,
        height: 40,
        stderrPath,
      });
      const s = session;
      await s.waitForComposer(10_000);
      await s.sendText("/theme mine");
      await s.waitForText("theme: mine", 5_000);
      expect(await s.capturePaneEscapes()).toContain("\x1b[38;2;0;255;0m");

      // fx looks at the theme's files every 2 s; this edit comes before its
      // first look after the pick, and still applies.
      writeFileSync(join(themesDir, "mine.json"), JSON.stringify({ type: "dark", colors: { hint: "#0000FF" } }));
      const deadline = Date.now() + 8_000;
      let escapes = await s.capturePaneEscapes();
      while (!escapes.includes("\x1b[38;2;0;0;255m") && Date.now() < deadline) {
        await Bun.sleep(100);
        escapes = await s.capturePaneEscapes();
      }
      expect(escapes).toContain("\x1b[38;2;0;0;255m");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "/theme marks the theme in use current only while it shows in the terminal's mode",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-theme-shown-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const themesDir = join(home, ".fx", "themes");
      mkdirSync(themesDir, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(themesDir, "pair-dark.json"), JSON.stringify({ type: "dark", colors: { hint: "#00FF00" } }));
      writeFileSync(join(themesDir, "pair-light.json"), '{"type": "light", "colors": ');
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: {}, theme: "pair-dark" }));
      gateway = startFakeGateway([]);
      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-theme-shown-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          NO_COLOR: undefined,
          COLORTERM: "truecolor",
          COLORFGBG: "0;15",
        },
        width: 110,
        height: 40,
        stderrPath,
      });
      const s = session;
      const pairDarkRow = (pane: string) => pane.split("\n").find((line) => /^\s*pair-dark\s/.test(line)) ?? "";
      const reportMode = (light: boolean) => {
        s.run(["set-option", "-p", "-t", s.name, "window-style", light ? "bg=#ffffff" : "bg=#000000"]);
        const buffer = `${s.name}-mode`;
        s.run(["load-buffer", "-b", buffer, "-"], {
          input: Buffer.from(light ? "\x1b[?997;2n" : "\x1b[?997;1n"),
          stdio: ["pipe", "pipe", "pipe"],
        });
        s.run(["paste-buffer", ...tmuxRawPasteFlags(), "-d", "-b", buffer, "-t", s.name]);
      };
      await s.waitForComposer(10_000);

      // On a light terminal fx shows its own colors: pair-dark's light file
      // is broken, so its row is not current.
      await s.sendLiteralText("/theme pair");
      const pane = await s.waitForText("your file, dark", 5_000);
      expect(pairDarkRow(pane)).not.toContain("· current");

      // Dark, pair-dark itself shows, and its row says so.
      reportMode(false);
      await s.waitForPane((current) => pairDarkRow(current).includes("your file, dark · current"), 10_000);

      // Light again: fx's own colors are back, and the mark goes.
      reportMode(true);
      await s.waitForPane((current) => pairDarkRow(current).includes("your file, dark") && !pairDarkRow(current).includes("· current"), 10_000);

      expect(gateway!.requests).toHaveLength(0);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "/theme marks the theme fx started with current when it loads",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-theme-started-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const themesDir = join(home, ".fx", "themes");
      mkdirSync(themesDir, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(themesDir, "pair-dark.json"), JSON.stringify({ type: "dark", colors: { hint: "#00FF00" } }));
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: {}, theme: "pair-dark" }));
      gateway = startFakeGateway([]);
      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-theme-started-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          NO_COLOR: undefined,
          COLORTERM: "truecolor",
          COLORFGBG: "15;0",
        },
        width: 110,
        height: 40,
        stderrPath,
      });
      const s = session;
      await s.waitForComposer(10_000);
      await s.sendLiteralText("/theme pair");
      await s.waitForText("your file, dark · current", 5_000);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "/theme with 200 theme files echoes typing at once and lists them all once the scan lands",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-theme-many-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const themesDir = join(home, ".fx", "themes");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(themesDir, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: {} }));
      // VS Code themes of about 40 KB each, so the scan has real parsing to do.
      const tokenColors = Array.from({ length: 300 }, (_, i) => ({
        scope: [`source.example.scope-${i}`, `meta.example.part-${i}`],
        settings: { foreground: "#A0B0C0", fontStyle: i % 2 ? "bold" : "" },
      }));
      for (let i = 0; i < 200; i++) {
        const name = `theme-${String(i).padStart(3, "0")}`;
        writeFileSync(join(themesDir, `${name}.json`), JSON.stringify({ name, type: "dark", colors: { "editor.foreground": "#C0C0C0" }, tokenColors }));
      }
      gateway = startFakeGateway([]);
      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-theme-many-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          NO_COLOR: undefined,
          COLORFGBG: "15;0",
        },
        width: 110,
        height: 30,
        stderrPath,
      });
      const s = session;
      await s.waitForComposer(10_000);

      const typed = Date.now();
      await s.sendLiteralText("/theme theme-199");
      await s.waitForPane((pane) => composerContains(pane, "/theme theme-199"), 2_000);
      expect(Date.now() - typed).toBeLessThan(2_000);
      // The one match is the last file the scan finds.
      await s.waitForPane((pane) => pane.includes("your file, dark"), 10_000);
      const scanned = Date.now() - typed;
      await clearRenameComposer(s);
      await s.sendLiteralText("/theme theme-000");
      await s.waitForText("your file, dark", 5_000);
      console.log(`theme scan of 200 files listed in ${scanned} ms`);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "/theme says NO_COLOR hides every theme's colors, and saves the choice for later",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-theme-no-color-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: {} }));
      gateway = startFakeGateway([]);
      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-theme-no-color-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          NO_COLOR: "1",
          COLORTERM: "truecolor",
          COLORFGBG: "15;0",
        },
        width: 110,
        height: 30,
        stderrPath,
      });
      const s = session;
      await s.waitForComposer(10_000);
      await s.sendText("/theme geist");
      await s.waitForText("NO_COLOR is set, so fx shows no colors until it is unset", 5_000);
      expect(await s.capturePaneEscapes()).not.toMatch(/\x1b\[[0-9;]*[34]8;[25];/);
      expect(JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8")).theme).toBe("geist");
      await sendBareThemeCommandAsTyped(s);
      await s.waitForPane((pane) => pane.replace(/\s+/g, "").includes("·NO_COLORisset,sofxshowsnocolors"), 5_000);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  /// The theme row the `/theme` list highlights: the one whose name is bold,
  /// in whatever colors the screen shows.
  function highlightedThemeRow(escapes: string): string {
    for (const line of escapes.split("\n")) {
      const match = line.match(/((?:\x1b\[[0-9;]*m)+)([a-z][a-z0-9-]*)\x1b\[[0-9;]*m\s{2,}\S/);
      if (match && /\x1b\[(?:[0-9;]*;)?1(?:;[0-9;]*)?m/.test(match[1])) return match[2];
    }
    return "";
  }

  async function waitForThemeHighlight(s: TmuxSession, expected: string): Promise<string> {
    let last = "";
    const pane = await s.waitForEscapes((escapes) => {
      last = highlightedThemeRow(escapes);
      return last === expected;
    }, 5_000).catch(() => null);
    if (pane === null) throw new Error(`expected the /theme highlight on "${expected}", found "${last}"\n${await s.capturePane()}`);
    return pane;
  }

  function savedTheme(home: string): unknown {
    return JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8")).theme;
  }

  async function startThemePreviewSession(env: Record<string, string | undefined>, label: string) {
    const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-theme-preview-${label}-`)));
    workDirs.push(root);
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    const tapePath = join(root, "preview.fxtape");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: {} }));
    return { root, home, workspace, stderrPath, tapePath };
  }

  // The dotmatrix and geist dividers, so a row of either shows on screen.
  const DOTMATRIX_DIVIDER = "\x1b[38;2;116;131;115m";
  const GEIST_DIVIDER = "\x1b[38;2;135;135;135m";
  // The dotmatrix and breadbin status line colors, which show with the list closed too.
  const DOTMATRIX_STATUSLINE = "\x1b[38;2;169;175;155m";
  const BREADBIN_STATUSLINE = "\x1b[38;2;172;172;172m";
  const TRUECOLOR_SGR = /\x1b\[[0-9;]*[34]8;2;/;

  test(
    "/theme shows the highlighted theme on the whole screen while it moves, and Esc gives back the theme in use without saving",
    async () => {
      const { home, workspace, stderrPath } = await startThemePreviewSession({}, "move");
      gateway = startFakeGateway([fakeGatewayFinalText("PREVIEW_REPLY with `code` and **bold** words")]);
      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-theme-preview-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          NO_COLOR: undefined,
          COLORTERM: "truecolor",
          COLORFGBG: "15;0",
        },
        width: 110,
        height: 30,
        stderrPath,
      });
      const s = session;
      await s.waitForComposer(10_000);
      await s.sendText("hello");
      await s.waitForReplyAndTurnEnd("bold words", 10_000);
      await waitForSettledPane(s, (current) => current.includes("PREVIEW_REPLY with code and bold words"));
      const transcriptRow = (escapes: string) => escapes.split("\n").find((line) => line.includes("PREVIEW_REPLY")) ?? "";
      const welcomeRow = (escapes: string) => escapes.split("\n")[0];
      const before = await s.capturePaneEscapes();
      expect(before).not.toMatch(TRUECOLOR_SGR);

      // Bare /theme and Enter opens the list on the theme in use, as bare
      // /model and Enter opens the model list.
      await s.sendLiteralText("/theme");
      await s.waitForText("choose the color theme", 5_000);
      await s.sendKeys("Enter");
      let pane = await waitForThemeHighlight(s, "fx");
      expect(composerContains(await s.capturePane(), "/theme")).toBe(true);
      expect(pane).not.toMatch(TRUECOLOR_SGR);

      // Each move shows the highlighted theme on the whole screen at once:
      // the list, the status line, and the transcript above them.
      await s.sendKeys("Down");
      pane = await waitForThemeHighlight(s, "geist");
      await s.waitForEscapes((escapes) => escapes.includes(GEIST_DIVIDER), 5_000);
      for (const sendKey of ["Down", "Down"]) await s.sendKeys(sendKey);
      await waitForThemeHighlight(s, "dotmatrix");
      pane = await s.waitForEscapes(
        (escapes) => escapes.includes(DOTMATRIX_DIVIDER) && !escapes.includes(GEIST_DIVIDER) && TRUECOLOR_SGR.test(transcriptRow(escapes)),
        5_000,
      );
      expect(welcomeRow(pane)).not.toBe(welcomeRow(before));
      // A preview saves nothing.
      expect(savedTheme(home)).toBeUndefined();

      // Esc closes the list and the theme in use comes back on every row.
      await s.sendKeys("Escape");
      pane = await s.waitForEscapes((escapes) => !TRUECOLOR_SGR.test(escapes), 5_000);
      expect(transcriptRow(pane)).toBe(transcriptRow(before));
      expect(welcomeRow(pane)).toBe(welcomeRow(before));
      expect(savedTheme(home)).toBeUndefined();

      // Space types into the filter: it picks nothing.
      await s.sendKeys("C-u");
      await s.waitForPane(hasEmptyComposer, 5_000);
      await s.sendLiteralText("/theme ");
      await waitForThemeHighlight(s, "fx");
      for (const sendKey of ["Down", "Down", "Down"]) await s.sendKeys(sendKey);
      await waitForThemeHighlight(s, "dotmatrix");
      await s.sendKeys("Space");
      // The text changed, so the list starts on the theme in use again, and
      // so does the screen.
      await waitForThemeHighlight(s, "fx");
      await s.waitForEscapes((escapes) => !TRUECOLOR_SGR.test(escapes), 5_000);
      expect(savedTheme(home)).toBeUndefined();

      // Tab writes the highlighted name into the composer, still previewed.
      await s.sendKeys("C-u");
      await s.waitForPane(hasEmptyComposer, 5_000);
      await s.sendLiteralText("/theme dot");
      await waitForThemeHighlight(s, "dotmatrix");
      await s.waitForEscapes((escapes) => escapes.includes(DOTMATRIX_DIVIDER), 5_000);
      await s.sendKeys("Tab");
      await s.waitForPane((current) => composerContains(current, "/theme dotmatrix"), 5_000);
      expect((await s.capturePaneEscapes()).includes(DOTMATRIX_DIVIDER)).toBe(true);
      expect(savedTheme(home)).toBeUndefined();

      // Enter is the real choice: it applies the theme and saves it.
      await s.sendKeys("Enter");
      await s.waitForText("theme: dotmatrix", 5_000);
      expect(savedTheme(home)).toBe("dotmatrix");
      pane = await s.capturePaneEscapes();
      expect(TRUECOLOR_SGR.test(transcriptRow(pane))).toBe(true);

      // A move from the saved theme previews another and Esc gives the saved one back.
      await s.sendLiteralText("/theme ");
      await waitForThemeHighlight(s, "dotmatrix");
      await s.sendKeys("Up");
      await waitForThemeHighlight(s, "breadbin");
      await s.waitForEscapes((escapes) => escapes.includes(BREADBIN_STATUSLINE) && !escapes.includes(DOTMATRIX_STATUSLINE), 5_000);
      await s.sendKeys("Escape");
      await s.waitForEscapes((escapes) => escapes.includes(DOTMATRIX_STATUSLINE) && !escapes.includes(BREADBIN_STATUSLINE), 5_000);
      expect(savedTheme(home)).toBe("dotmatrix");

      expect(gateway!.requests).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "a /theme preview redraws only the screen, however long the transcript",
    async () => {
      const { home, workspace, stderrPath, tapePath } = await startThemePreviewSession({}, "cost");
      const lines = 2_000;
      const reply = Array.from({ length: lines }, (_, index) => `row ${index} with **bold** and \`code\` to color`).join("\n\n");
      gateway = startFakeGateway([fakeGatewayFinalText(reply)]);
      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-theme-preview-cost-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_RECORD: tapePath,
          NO_COLOR: undefined,
          COLORTERM: "truecolor",
          COLORFGBG: "15;0",
        },
        width: 100,
        height: 30,
        stderrPath,
      });
      const s = session;
      await s.waitForComposer(10_000);
      await s.sendText("hello");
      await s.waitForReplyAndTurnEnd(`row ${lines - 1} with`, 60_000);
      await s.sendLiteralText("/theme ");
      await waitForThemeHighlight(s, "fx");
      const tapeBytes = () => readFileSync(tapePath).length;
      // The tape stops growing once fx has drawn everything it owes.
      const settledTape = async () => {
        let last = tapeBytes();
        for (;;) {
          await waitForSettledPane(s, () => true);
          const now = tapeBytes();
          if (now === last) return now;
          last = now;
        }
      };
      const transcriptBytes = lines * "row 0000 with bold and code to color".length;
      for (const [key, theme, divider] of [["Down", "geist", GEIST_DIVIDER], ["Down", "breadbin", null], ["Down", "dotmatrix", DOTMATRIX_DIVIDER]] as const) {
        const start = await settledTape();
        await s.sendKeys(key);
        await waitForThemeHighlight(s, theme);
        if (divider) await s.waitForEscapes((escapes) => escapes.includes(divider), 5_000);
        const end = await settledTape();
        expect(await s.capturePane()).toContain(theme);
        // A full redraw writes every transcript row again; a preview writes
        // about one screen.
        expect(end - start).toBeLessThan(transcriptBytes / 4);
      }
      await s.sendKeys("Escape");
      await s.waitForEscapes((escapes) => !TRUECOLOR_SGR.test(escapes), 5_000);
      expect(savedTheme(home)).toBeUndefined();
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  /// Starts fx with `settings` and the theme files in `themeFiles`, recording
  /// what it draws.
  async function startSavedThemeSession(label: string, settings: Record<string, unknown>, themeFiles: Record<string, string> = {}) {
    const paths = await startThemePreviewSession({}, label);
    writeFileSync(join(paths.home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: {}, ...settings }));
    mkdirSync(join(paths.home, ".fx", "themes"), { recursive: true });
    for (const [name, body] of Object.entries(themeFiles)) writeFileSync(join(paths.home, ".fx", "themes", name), body);
    gateway = startFakeGateway([]);
    session = await TmuxSession.create({
      cwd: paths.workspace,
      env: {
        HOME: paths.home,
        AI_GATEWAY_API_KEY: "fake-theme-preview-saved-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
        FX_RECORD: paths.tapePath,
        NO_COLOR: undefined,
        COLORTERM: "truecolor",
        COLORFGBG: "15;0",
      },
      width: 100,
      height: 30,
      stderrPath: paths.stderrPath,
    });
    await session.waitForComposer(10_000);
    return paths;
  }

  const drawnSince = (tapePath: string, start: number) =>
    Buffer.concat(stdoutFrames(tapePath).map((frame) => frame.payload)).toString("latin1").slice(start);
  const drawnLength = (tapePath: string) => Buffer.concat(stdoutFrames(tapePath).map((frame) => frame.payload)).length;
  const HOLLY = JSON.stringify({ type: "dark", background: "#0B3D0B", colors: { hint: "#E0FFE0", divider: "#3C8C3C", statusline: "#9CC79C" } });

  test(
    "opening /theme on a theme with a background keeps that background and never shows another theme first",
    async () => {
      const { home, tapePath, stderrPath } = await startSavedThemeSession("open", { theme: "holly" }, { "holly.json": HOLLY });
      const s = session!;
      await s.waitForEscapes((escapes) => escapes.includes("\x1b[38;2;156;199;156m"), 5_000);
      await waitForSettledPane(s, () => true);
      const start = drawnLength(tapePath);
      await s.sendLiteralText("/theme ");
      await waitForThemeHighlight(s, "holly");
      await waitForSettledPane(s, () => true);
      const drawn = drawnSince(tapePath, start);
      // No frame gave the terminal its own background back, and none showed
      // `off`'s colors, which the list's first row would show.
      expect(drawn).not.toContain("\x1b]111");
      expect(drawn).not.toContain("\x1b[90m");
      expect(savedTheme(home)).toBe("holly");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "/theme and Enter typed at once keep the theme in use",
    async () => {
      const { home, stderrPath } = await startSavedThemeSession("burst", { theme: "dotmatrix" });
      const s = session!;
      // One write: no frame runs between the space and Enter.
      await s.sendLiteralText("/theme \r");
      await s.waitForText("theme: dotmatrix", 5_000);
      expect(savedTheme(home)).toBe("dotmatrix");
      // The first Enter opens the list and the second chooses its row, the
      // theme in use, so the composer is empty again.
      await s.waitForPane(hasEmptyComposer, 5_000);
      await s.sendLiteralText("/theme\r\r");
      await s.waitForPane((pane) => hasEmptyComposer(pane) && !pane.includes("olive greens"), 5_000);
      expect(savedTheme(home)).toBe("dotmatrix");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "/theme opens on fx, whose colors show, when the saved theme does not load",
    async () => {
      const { home, tapePath, stderrPath } = await startSavedThemeSession("unloaded", { theme: "gone" });
      const s = session!;
      await waitForSettledPane(s, () => true);
      const start = drawnLength(tapePath);
      await s.sendLiteralText("/theme ");
      await waitForThemeHighlight(s, "fx");
      await waitForSettledPane(s, () => true);
      // No frame showed `off`, the list's first row.
      const drawn = drawnSince(tapePath, start);
      expect(drawn).not.toContain("\x1b]111");
      expect(drawn).not.toContain("\x1b[90m");
      await s.sendKeys("Escape");
      await s.waitForPane((pane) => !pane.includes("olive greens"), 5_000);
      expect(savedTheme(home)).toBe("gone");
      // Enter at once chooses fx, the colors on screen, never `off`.
      await s.sendKeys("C-u");
      await s.waitForPane(hasEmptyComposer, 5_000);
      await s.sendLiteralText("/theme \r");
      await s.waitForText("theme: fx", 5_000);
      expect(savedTheme(home)).toBe("fx");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "moving the /theme preview between two themes with the same colors keeps showing those colors",
    async () => {
      // Two files, one palette: the second preview frees the first one's
      // theme, so the shown colors must not borrow from it. The first file
      // is large, so the memory that held its theme goes back to the system.
      const colors = { dim: "#C8A0F0", hint: "#E0FFE0", divider: "#3C8C3C", statusline: "#9CC79C" };
      const large = JSON.stringify({ $schema: `https://example.com/${"x".repeat(400_000)}`, type: "dark", colors });
      const small = JSON.stringify({ type: "dark", colors });
      const { home, tapePath, stderrPath } = await startSavedThemeSession("twins", {}, { "twin-a.json": large, "twin-b.json": small });
      const s = session!;
      await waitForSettledPane(s, () => true);
      await s.sendLiteralText("/theme twin");
      await waitForThemeHighlight(s, "twin-a");
      await s.waitForEscapes((escapes) => escapes.includes("\x1b[38;2;200;160;240m"), 5_000);
      await waitForSettledPane(s, () => true);
      for (const [key, name] of [["Down", "twin-b"], ["Up", "twin-a"], ["Down", "twin-b"]] as const) {
        const start = drawnLength(tapePath);
        await s.sendKeys(key);
        await waitForThemeHighlight(s, name);
        await waitForSettledPane(s, () => true);
        // The two rows the highlight left and reached are painted again,
        // their descriptions in the twins' dim color.
        const drawn = drawnSince(tapePath, start);
        expect(drawn).toContain("\x1b[38;2;200;160;240m");
        expect(drawn).not.toContain("\x1b[38;5;245m");
        expect(drawn).not.toContain("\xaa");
      }
      await s.sendKeys("Escape");
      await waitForSettledPane(s, () => true);
      expect(savedTheme(home)).toBeUndefined();
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "a /theme preview shows the status line in the colors the real switch gives it",
    async () => {
      const { home, stderrPath } = await startSavedThemeSession("status", {});
      const s = session!;
      // The status row up to the model; a notice can follow it on the right.
      const statusRow = (escapes: string) => {
        const row = escapes.split("\n").find((line) => line.includes("gpt-5")) ?? "";
        return row.slice(0, row.indexOf("gpt-5") + "gpt-5".length);
      };
      await s.sendLiteralText("/theme dotmatrix");
      await waitForThemeHighlight(s, "dotmatrix");
      const previewed = statusRow(await s.waitForEscapes((escapes) => TRUECOLOR_SGR.test(statusRow(escapes)), 5_000));
      await s.sendKeys("Enter");
      await s.waitForText("theme: dotmatrix", 5_000);
      const chosen = statusRow(await s.waitForEscapes((escapes) => escapes.includes(DOTMATRIX_STATUSLINE), 5_000));
      expect(previewed).toBe(chosen);
      expect(savedTheme(home)).toBe("dotmatrix");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "a theme file edited after a preview shows its new colors the next time /theme previews it",
    async () => {
      const green = JSON.stringify({ type: "dark", colors: { statusline: "#00FF00", divider: "#00FF00" } });
      const red = JSON.stringify({ type: "dark", colors: { statusline: "#FF0000", divider: "#FF0000" } });
      const { home, stderrPath } = await startSavedThemeSession("edit", {}, { "mine.json": green });
      const s = session!;
      await s.sendLiteralText("/theme mine");
      await waitForThemeHighlight(s, "mine");
      await s.waitForEscapes((escapes) => escapes.includes("\x1b[38;2;0;255;0m"), 5_000);
      await s.sendKeys("Escape");
      await s.waitForEscapes((escapes) => !escapes.includes("\x1b[38;2;0;255;0m"), 5_000);
      writeFileSync(join(home, ".fx", "themes", "mine.json"), red);
      await s.sendKeys("C-u");
      await s.waitForPane(hasEmptyComposer, 5_000);
      await s.sendLiteralText("/theme mine");
      await waitForThemeHighlight(s, "mine");
      const pane = await s.waitForEscapes((escapes) => escapes.includes("\x1b[38;2;255;0;0m"), 5_000);
      expect(pane).not.toContain("\x1b[38;2;0;255;0m");
      expect(savedTheme(home)).toBeUndefined();
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "rows that scroll off while /theme previews keep no color of the preview in the scrollback",
    async () => {
      const { home, workspace, stderrPath } = await startThemePreviewSession({}, "scroll");
      const held = heldFakeGatewayFinalText();
      gateway = startFakeGateway([() => held.response]);
      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-theme-preview-scroll-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          NO_COLOR: undefined,
          COLORTERM: "truecolor",
          COLORFGBG: "15;0",
        },
        width: 100,
        height: 30,
        stderrPath,
      });
      const s = session;
      await s.waitForComposer(10_000);
      await s.sendText("hello");
      held.send("FIRST row with `code`\n\n");
      await s.waitForText("FIRST row", 10_000);
      await s.sendLiteralText("/theme ");
      await waitForThemeHighlight(s, "fx");
      for (const sendKey of ["Down", "Down", "Down"]) await s.sendKeys(sendKey);
      await waitForThemeHighlight(s, "dotmatrix");
      await s.waitForEscapes((escapes) => TRUECOLOR_SGR.test(escapes), 5_000);
      for (let row = 0; row < 60; row += 1) held.send(`streamed ${row} with \`code\` words\n\n`);
      await s.waitForText("streamed 59", 10_000);
      // The terminal scrolled rows painted in the preview's colors up.
      const history = (await s.captureFullScrollbackEscapes()).split("\n");
      expect(history.slice(0, -30).some((line) => TRUECOLOR_SGR.test(line))).toBe(true);

      // Back on the theme in use, with the list still open, the scrollback
      // is drawn again in its colors.
      for (const sendKey of ["Up", "Up", "Up"]) await s.sendKeys(sendKey);
      await waitForThemeHighlight(s, "fx");
      const full = await s.waitForScrollbackEscapes((escapes) => !TRUECOLOR_SGR.test(escapes), 5_000);
      expect(full).toContain("streamed 0 with");

      await s.sendKeys("Escape");
      held.release("END");
      await s.waitForText("END", 10_000);
      expect(savedTheme(home)).toBeUndefined();
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  for (const terminal of [
    { label: "256-color", env: { COLORTERM: undefined, TERM_PROGRAM: "Apple_Terminal", NO_COLOR: undefined }, dotmatrix: /\x1b\[[0-9;]*38;5;\d+/ },
    { label: "NO_COLOR", env: { COLORTERM: "truecolor", NO_COLOR: "1" }, dotmatrix: null },
  ] as const) {
    test(
      `/theme previews in a ${terminal.label} terminal and saves only the choice`,
      async () => {
        const { home, workspace, stderrPath } = await startThemePreviewSession({}, terminal.label.toLowerCase());
        gateway = startFakeGateway([]);
        session = await TmuxSession.create({
          cwd: workspace,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "fake-theme-preview-terminal-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_AUTO_UPGRADE: "0",
            COLORFGBG: "15;0",
            ...terminal.env,
          },
          width: 110,
          height: 30,
          stderrPath,
        });
        const s = session;
        await s.waitForComposer(10_000);
        const before = await s.capturePaneEscapes();
        await s.sendLiteralText("/theme ");
        await s.waitForText("olive greens", 5_000);
        for (const sendKey of ["Down", "Down", "Down"]) await s.sendKeys(sendKey);
        if (terminal.dotmatrix) {
          await waitForThemeHighlight(s, "dotmatrix");
          const pane = await s.waitForEscapes((escapes) => escapes.split("\n")[0] !== before.split("\n")[0], 5_000);
          // No truecolor in a terminal without it: the 256-color palette.
          expect(pane).not.toMatch(TRUECOLOR_SGR);
          expect(pane).toMatch(terminal.dotmatrix);
        } else {
          await waitForSettledPane(s, () => true);
          expect(await s.capturePaneEscapes()).not.toMatch(/\x1b\[[0-9;]*[34]8;[25];/);
        }
        expect(savedTheme(home)).toBeUndefined();
        await s.sendKeys("Escape");
        await s.waitForEscapes((escapes) => escapes.split("\n")[0] === before.split("\n")[0], 5_000);
        await s.sendKeys("C-u");
        await s.sendText("/theme dotmatrix");
        await s.waitForText("theme: dotmatrix", 5_000);
        expect(savedTheme(home)).toBe("dotmatrix");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      },
      TEST_TIMEOUT,
    );
  }

  test(
    "a /rename title that matches a skill stays a title",
    async () => {
      const { tracePath, stderrPath } = await startRenameMenuSession();
      const s = session!;

      await s.sendLiteralText("/rename deploy");
      let pane = await waitForSettledPane(s, (current) => composerContains(current, "/rename deploy"));
      expect(pane).not.toContain("ship the app to production");
      await s.sendKeys("Tab");
      pane = await waitForSettledPane(s, () => true);
      expect(composerContains(pane, "/rename deploy")).toBe(true);
      await s.sendKeys("Enter");
      await s.waitForText('renamed to "deploy"', 5_000);

      for (const title of ["dep", "rename-files"]) {
        await s.sendLiteralText(`/rename ${title}`);
        await waitForSettledPane(s, (current) => composerContains(current, `/rename ${title}`));
        await s.sendKeys("Enter");
        await s.waitForText(`renamed to "${title}"`, 5_000);
      }

      // A $ mention picked inside a title never turns the rename into the skill.
      await s.sendLiteralText("/rename ship $dep");
      await s.waitForText("Agents · Workspace", 5_000);
      for (let press = 0; press < 4; press += 1) {
        await s.sendKeys("Enter");
        pane = await waitForSettledPane(s, () => true);
        if (hasEmptyComposer(pane)) break;
      }
      pane = await s.captureFullScrollback();
      expect(pane).toContain('renamed to "ship');
      expect(pane).not.toContain("requested skill loaded");
      expect(gateway!.requests).toHaveLength(0);

      // The same rule on another command that takes free text.
      await clearRenameComposer(s);
      await s.sendLiteralText("/launch review");
      pane = await waitForSettledPane(s, (current) => composerContains(current, "/launch review"));
      expect(pane).not.toContain("review a pull request");
      await clearRenameComposer(s);

      // Picking a skill from the slash menu still works, and the trace says
      // what it replaced.
      await s.sendLiteralText("/dep");
      await s.waitForText("ship the app to production", 5_000);
      await s.sendKeys("Tab");
      await s.waitForPane(
        (current) => composerContains(current, "deploy") && !composerContains(current, "/dep"),
        5_000,
      );
      const deadline = Date.now() + 5_000;
      let trace = "";
      while (Date.now() < deadline) {
        trace = readFileSync(tracePath, "utf8");
        if (trace.includes("slash menu replaced composer text with skill=deploy")) break;
        await new Promise((resolve) => setTimeout(resolve, 100));
      }
      expect(trace).toContain("slash menu replaced composer text with skill=deploy dropped_bytes=4");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "rename titles lose wrapping quotes and rename errors name the problem",
    async () => {
      const { stderrPath } = await startRenameMenuSession();
      const s = session!;

      await s.sendText('/rename "quoted title"');
      await s.waitForText('renamed to "quoted title"', 5_000);
      expect(await s.captureFullScrollback()).not.toContain('""quoted');
      expect(await s.paneTitle()).toBe("quoted title");

      // Quotes with nothing inside are an empty title, not text to replace.
      await s.sendText('/rename ""');
      await s.waitForText("usage: /rename [title]", 5_000);
      expect(await s.paneTitle()).toBe("quoted title");

      // Every word of this title matches /rename in the open menu; Enter
      // still sends the title, not the bare command.
      await s.sendText("/rename name");
      await s.waitForText('renamed to "name"', 5_000);
      expect(await s.paneTitle()).toBe("name");

      // Tab keeps the typed title too, as Enter does.
      await s.sendLiteralText("/rename me");
      await waitForSettledPane(s, (current) => composerContains(current, "/rename me"));
      await s.sendKeys("Tab");
      const tabbed = await waitForSettledPane(s, (current) => composerContains(current, "/rename"));
      expect(composerContains(tabbed, "/rename me")).toBe(true);
      await s.sendKeys("Enter");
      await s.waitForText('renamed to "me"', 5_000);
      expect(await s.capturePane()).not.toContain("nothing to name yet");

      await s.sendText(`/rename ${"x".repeat(241)}`);
      await s.waitForText("title is too long (at most 240 bytes)", 5_000);
      // The notice wraps after "renamed to", so wait for the quoted title.
      await s.sendText(`/rename ${"y".repeat(240)}`);
      await s.waitForText(`"${"y".repeat(100)}`, 5_000);

      await s.sendLiteralText("/rename line one");
      await s.pasteText("\nline two");
      await s.sendKeys("Enter");
      await s.waitForText("title must be one line", 5_000);

      await s.sendText("/rename same");
      await s.waitForText('renamed to "same"', 5_000);
      await s.sendText("/rename same");
      await s.waitForText('already named "same"', 5_000);

      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  // The turn context's `model:` line is followed by the turn's provider, effort, and speed.
  const TURN_CATALOG = [
    {
      id: "private-team/current-fast",
      type: "language",
      released: 300,
      tags: ["reasoning", "tool-use"],
      reasoning_options: [{ type: "effort", values: ["low", "high"] }],
      fast_options: [{ type: "toggle" }],
      context_window: 200_000,
    },
  ];

  function turnContextOf(body: string): string {
    const request = JSON.parse(body) as { prompt: Array<{ content: unknown }> };
    return request.prompt.map((message) => nestedText(message.content)).find((text) => text.includes("<fx-turn-context>")) ?? "";
  }

  test(
    "the /model highlights skip mini, nano, oss, and safeguard variants only when the word stands alone",
    async () => {
      const fixture = createModelsMenuFixture();
      // Test names hold each variant inside a longer word; the openai ids
      // are real variants, newer than openai/gpt-5.4.
      const catalog = [
        ["openai/gpt-5.4-mini", 600], ["openai/gpt-5-nano", 590], ["openai/gpt-oss-120b", 580], ["openai/gpt-oss-safeguard-20b", 570],
        ["openai/gpt-5.4", 500], ["acme/test-minimal", 500], ["acme/test-ossified", 490], ["acme/test-plain-1", 100], ["acme/test-plain-2", 90],
        ["zeta/test-safeguard", 600], ["zeta/test-nanoid", 500], ["zeta/test-safeguarded", 490], ["zeta/test-plain-1", 100], ["zeta/test-plain-2", 90],
      ].map(([id, released]) => ({ id, type: "language", released, tags: ["tool-use"] }));
      gateway = startFakeGateway([], { models: catalog });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-picker-variants-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 45,
        stderrPath: fixture.stderrPath,
      });
      await session.waitForComposer(10_000);
      await session.sendText("/model");
      // Each model is a row of its own; a row's index is its place in the list.
      const rows = (value: string) => value.split("\n").map((line) => line.trim());
      const pane = await session.waitForPane((value) => ["acme/test-minimal", "zeta/test-plain-2", "zeta/test-safeguard", "openai/gpt-5.4"].every((id) => rows(value).includes(id)), 15_000);
      const at = (id: string) => {
        const index = rows(pane).indexOf(id);
        expect(index, `${id} in:\n${pane}`).toBeGreaterThanOrEqual(0);
        return index;
      };
      // The highlights come first: openai/gpt-5.4 before the standalone variants.
      for (const variant of ["openai/gpt-5.4-mini", "openai/gpt-5-nano", "openai/gpt-oss-120b", "openai/gpt-oss-safeguard-20b"]) {
        expect(at("openai/gpt-5.4"), variant).toBeLessThan(at(variant));
      }
      // safeguard alone, without oss, also skips the highlights, though it is zeta's newest.
      expect(at("zeta/test-nanoid")).toBeLessThan(at("zeta/test-safeguard"));
      expect(at("zeta/test-safeguarded")).toBeLessThan(at("zeta/test-safeguard"));
      // A variant inside a longer word takes a highlight ahead of the older plain model.
      expect(at("acme/test-minimal")).toBeLessThan(at("acme/test-plain-1"));
      expect(at("acme/test-ossified")).toBeLessThan(at("acme/test-plain-1"));
      expect(at("zeta/test-nanoid")).toBeLessThan(at("zeta/test-plain-1"));
      expect(at("zeta/test-safeguarded")).toBeLessThan(at("zeta/test-plain-1"));
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "the turn context names the turn's provider, effort, and speed in every request of the turn",
    async () => {
      const fixture = createModelsMenuFixture();
      writeFileSync(fixture.settingsPath, `${JSON.stringify({ effort: "high", fast_mode: true })}\n`);
      gateway = startFakeGateway(
        [
          fakeShellRun("turn-context-probe", "echo TURN_CONTEXT_PROBE"),
          fakeGatewayFinalText("TURN_CONTEXT_COMPLETE"),
        ],
        { models: TURN_CATALOG },
      );
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-turn-context-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: "private-team/current-fast",
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 32,
        stderrPath: fixture.stderrPath,
      });
      await session.waitForComposer(10_000);

      await session.sendText("Review this change.");
      await session.waitForPane((pane) => pane.includes("TURN_CONTEXT_COMPLETE") && turnSettled(pane), 15_000);

      expect(gateway.requests).toHaveLength(2);
      for (const request of gateway.requests) {
        expect(turnContextOf(request.body)).toContain(
          "model: private-team/current-fast\nprovider: gateway\neffort: high\nfast_mode: true\nultrafast_mode: false\nhome_directory: ",
        );
      }
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "linked workspace skill is visible and usable from the skills menu",
    async () => {
      const fixture = createLinkedSkillsMenuFixture();
      gateway = startFakeGateway([
        fakeGatewayFinalText("LINKED_MENU_COMPLETE"),
      ]);
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-linked-menu-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 32,
        stderrPath: fixture.stderrPath,
      });
      await session.waitForComposer(10_000);

      await session.sendText("/skills");
      const menu = await waitForSkillsMenu(session, 1);
      expect(menu.join("\n")).toContain("linked-menu");
      expect(menu.join("\n")).toContain("Agents · Workspace");
      await session.sendKeys("Enter");
      await session.waitForPane(
        (pane) => composerContains(pane, "linked-menu"),
        5_000,
      );
      await session.sendLiteralText(" apply it");
      await session.sendKeys("Enter");
      await session.waitForReplyAndTurnEnd("LINKED_MENU_COMPLETE", 10_000);

      expect(gateway.requests).toHaveLength(1);
      expect(gatewayPromptText(gateway.requests[0]!.body)).toContain(
        "LINKED_MENU_BODY",
      );
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "[dev-experiment:sandbox_execution] sandbox setup names the installed fx after an update replaced the running fx on disk",
    async () => {
      const installDir = realpathSync(mkdtempSync(join(tmpdir(), "fx-sandbox-setup-install-")));
      workDirs.push(installDir);
      const installedFx = join(installDir, "fx");
      copyFileSync(FX_BIN, installedFx);
      chmodSync(installedFx, 0o755);
      gateway = startFakeGateway([fakeGatewayFinalText("SANDBOX_SETUP_SENT")]);
      const stderrPath = await launchSandboxSession(true, { command: shellQuote(installedFx) });
      // An update writes the new fx beside the old one and renames it over it
      // (`upgrade_helpers.replaceBinary`), so the file this fx runs from is gone.
      const staged = join(installDir, "fx.new");
      copyFileSync(FX_BIN, staged);
      chmodSync(staged, 0o755);
      renameSync(staged, installedFx);

      await session!.sendText("/sandbox setup");
      await session!.waitForReplyAndTurnEnd("SANDBOX_SETUP_SENT", 10_000);

      expect(gateway.requests).toHaveLength(1);
      const prompt = gatewayPromptText(gateway.requests[0]!.body);
      const setup = prompt.slice(prompt.indexOf("Help me choose where fx runs remote shell commands"));
      expect(setup).not.toContain("(deleted)");
      expect(setup).toContain(sandboxSetupPrompt({ fxBin: installedFx }));
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session!.sendText("/quit");
      expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "[dev-experiment:sandbox_execution] sandbox setup sends the setup prompt with running fx path, settings, and last destination",
    async () => {
      const fxBin = realpathSync(FX_BIN);
      gateway = startFakeGateway([fakeGatewayFinalText("SANDBOX_SETUP_SENT")]);
      const stderrPath = await launchSandboxSession(true);

      await session!.sendText("/sandbox setup");
      await session!.waitForReplyAndTurnEnd("SANDBOX_SETUP_SENT", 10_000);

      expect(gateway.requests).toHaveLength(1);
      expect(gatewayPromptText(gateway.requests[0]!.body)).toContain(sandboxSetupPrompt({ fxBin }));
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session!.sendText("/quit");
      expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;

      gateway.stop();
      gateway = startFakeGateway([fakeGatewayFinalText("SANDBOX_SETUP_CONFIGURED")]);
      const stderrPath2 = await launchSandboxSession(true, {
        sandboxTeam: "acme",
        sandboxProject: "web",
        lastDestination: { teamSlug: "old-team", projectName: "fx-sandbox" },
      });

      await session!.sendText("/sandbox setup");
      await session!.waitForReplyAndTurnEnd("SANDBOX_SETUP_CONFIGURED", 10_000);

      expect(gateway.requests).toHaveLength(1);
      expect(gatewayPromptText(gateway.requests[0]!.body)).toContain(
        sandboxSetupPrompt({
          fxBin,
          sandboxTeam: "acme",
          sandboxProject: "web",
          lastDestination: { teamSlug: "old-team", projectName: "fx-sandbox" },
        }),
      );
      expect(readFileSync(stderrPath2, "utf8")).toBe("");

      await session!.sendText("/quit");
      expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "[dev-experiment:sandbox_execution] sandbox setup still runs when workspace .fx.json is malformed",
    async () => {
      const fxBin = realpathSync(FX_BIN);
      gateway = startFakeGateway([fakeGatewayFinalText("SANDBOX_SETUP_MALFORMED_FX_OK")]);
      const stderrPath = await launchSandboxSession(true, {
        sandboxTeam: "acme",
        workspaceFxJson: "{not valid json\n",
      });

      await session!.sendText("/sandbox setup");
      await session!.waitForReplyAndTurnEnd("SANDBOX_SETUP_MALFORMED_FX_OK", 10_000);

      expect(gateway.requests).toHaveLength(1);
      expect(gatewayPromptText(gateway.requests[0]!.body)).toContain(
        sandboxSetupPrompt({ fxBin, sandboxTeam: "acme" }),
      );
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session!.sendText("/quit");
      expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "[dev-experiment:sandbox_execution] sandbox setup keeps 256-byte team_slug and 256-byte project_name in Last destination used",
    async () => {
      const fxBin = realpathSync(FX_BIN);
      const longTeam = "t".repeat(256);
      const longProject = "p".repeat(256);
      gateway = startFakeGateway([fakeGatewayFinalText("SANDBOX_SETUP_LONG_DEST_OK")]);
      const stderrPath = await launchSandboxSession(true, {
        lastDestination: { teamSlug: longTeam, projectName: longProject },
      });

      await session!.sendText("/sandbox setup");
      await session!.waitForReplyAndTurnEnd("SANDBOX_SETUP_LONG_DEST_OK", 10_000);

      expect(gateway.requests).toHaveLength(1);
      const prompt = gatewayPromptText(gateway.requests[0]!.body);
      expect(prompt).toContain(`- Last destination used: ${longTeam} / ${longProject}`);
      expect(prompt).toContain(
        sandboxSetupPrompt({
          fxBin,
          lastDestination: { teamSlug: longTeam, projectName: longProject },
        }),
      );
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session!.sendText("/quit");
      expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "[dev-experiment:sandbox_execution] sandbox setup with remote commands off names the setting and sends no turn",
    async () => {
      gateway = startFakeGateway([]);
      await launchSandboxSession(false);

      await session!.sendText("/sandbox setup");
      await session!.waitForText("Remote commands are off", 5_000);
      await session!.waitForText("fx config set experimental.sandbox_execution true", 5_000);

      expect(gateway.requests).toHaveLength(0);
    },
    TEST_TIMEOUT,
  );

  test(
    "[dev-experiment:sandbox_execution] sandbox without a known word shows its usage and sends no turn",
    async () => {
      gateway = startFakeGateway([]);
      await launchSandboxSession(true);

      await session!.sendText("/sandbox");
      await session!.waitForText("usage: /sandbox setup", 5_000);
      await session!.sendText("/sandbox other");
      await session!.waitForPane(
        (pane) => countOccurrences(pane, "usage: /sandbox setup") >= 2,
        5_000,
      );

      expect(gateway.requests).toHaveLength(0);
    },
    TEST_TIMEOUT,
  );

  test(
    "linked skill metadata is visible and usable from the skills menu",
    async () => {
      const fixture = createLinkedMetadataSkillsMenuFixture();
      gateway = startFakeGateway([
        fakeGatewayFinalText("LINKED_METADATA_COMPLETE"),
      ]);
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-linked-metadata-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 32,
        stderrPath: fixture.stderrPath,
      });
      await session.waitForComposer(10_000);
      expect(await session.capturePane()).not.toContain("discovery issue");

      await session.sendText("/skills");
      const menu = await waitForSkillsMenu(session, 1);
      expect(menu.join("\n")).toContain("linked-leaf");
      expect(menu.join("\n")).toContain("Agents · Workspace");
      await session.sendKeys("Enter");
      await session.waitForPane(
        (pane) => composerContains(pane, "linked-leaf"),
        5_000,
      );
      await session.sendLiteralText(" apply it");
      await session.sendKeys("Enter");
      await session.waitForReplyAndTurnEnd("LINKED_METADATA_COMPLETE", 10_000);

      expect(gateway.requests).toHaveLength(1);
      expect(gatewayPromptText(gateway.requests[0]!.body)).toContain(
        "LINKED_METADATA_BODY",
      );
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "unavailable linked skill reports the failing directory boundary",
    async () => {
      const fixture = createUnavailableLinkedSkillFixture();
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 32,
        stderrPath: fixture.stderrPath,
      });

      await session.waitForComposer(10_000);
      await session.sendKeys("C-o");
      await session.waitForPane(
        (pane) => pane.replace(/\s+/g, " ").includes(
          "linked skill directory could not be resolved to an authorized readable directory",
        ),
        5_000,
      );
      const detail = (await session.capturePane()).replace(/\s+/g, " ");
      expect(detail).toContain("repair or remove the link");
      expect(detail).not.toContain("SKILL.md is unreadable or not a regular file");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");

      await session.sendKeys("C-o");
      await session.waitForComposer(5_000);
      // The warning exists (Ctrl+O showed it) but never reaches the inline transcript.
      const inline = await session.captureFullScrollback();
      expect(inline).not.toContain("skills:");
      expect(inline).not.toContain("skill discovery warning:");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "skill picker selects a name match before a metadata-only match",
    async () => {
      const fixture = createSkillRankingFixture();
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 32,
        stderrPath: fixture.stderrPath,
      });
      await session.waitForComposer(10_000);

      await session.sendLiteralText("$zig");
      const grid = await waitForSkillsMenu(session, 2);
      const directIndex = grid.findIndex((line) => line.includes("zig-best-practices"));
      const metadataIndex = grid.findIndex((line) => line.includes("workflow-helper"));
      expect(directIndex).toBeGreaterThanOrEqual(0);
      expect(metadataIndex).toBeGreaterThan(directIndex);

      await session.sendKeys("Enter");
      await session.waitForPane(
        (pane) => composerContains(pane, "zig-best-practices"),
        5_000,
      );
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "fuzzy queries find commands, skills, and MCP servers",
    async () => {
      const fixture = createSkillRankingFixture();
      writeFileSync(
        join(fixture.home, ".fx", "mcp.json"),
        JSON.stringify({
          mcpServers: {
            context7: { type: "http", url: "http://127.0.0.1:9/mcp" },
            linear: { type: "http", url: "http://127.0.0.1:9/linear" },
          },
        }),
      );
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 32,
        stderrPath: fixture.stderrPath,
      });
      await session.waitForComposer(10_000);

      // Each query holds its item's letters in order from the start of a
      // word, and no item holds it as typed.
      await session.sendLiteralText("/mdl");
      await session.waitForPane(
        (pane) => /^Commands\s*$/m.test(pane) && /^\s*\/model\s{2,}/m.test(pane),
        5_000,
      );
      await session.sendKeys("C-u");

      await session.sendLiteralText("$zbp");
      const skills = await waitForSkillsMenu(session, 1);
      expect(skills.some((line) => line.includes("zig-best-practices"))).toBe(true);
      expect(skills.some((line) => line.includes("workflow-helper"))).toBe(false);
      await session.sendKeys("Enter");
      await session.waitForPane(
        (pane) => composerContains(pane, "zig-best-practices"),
        5_000,
      );
      await session.sendKeys("C-u");

      const serverRow = (name: string) => new RegExp(`^\\s*(?:›\\s*)?${name}\\s{2,}.*profile\\s*$`, "m");
      await session.sendText("/mcp");
      await session.waitForPane(
        (pane) => serverRow("context7").test(pane) && serverRow("linear").test(pane),
        10_000,
      );
      await session.sendLiteralText("ctx7");
      const filtered = await session.waitForPane(
        (pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1,
        5_000,
      );
      expect(filtered).toMatch(serverRow("context7"));
      expect(filtered).not.toMatch(serverRow("linear"));
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !catalogMenuShown(pane, "MCP servers"), 5_000);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "terminal tab title shows the session title across rename, resume, and new session",
    async () => {
      const workDir = mkdtempSync(join(tmpdir(), "fx-title-rename-e2e-"));
      workDirs.push(workDir);
      const home = join(workDir, "home");
      const workspace = join(workDir, "fx");
      const resumedWorkspace = join(workDir, "another project é");
      const fallbackTitle = (dir: string) => runningBinaryTitle(dir);
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      mkdirSync(resumedWorkspace, { recursive: true });
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ sandbox: "none", permission: {} }),
      );

      const stderrPath = join(workDir, "stderr.log");
      const resumedStderrPath = join(workDir, "resumed-stderr.log");
      const model = "openai/gpt-5";
      gateway = startFakeGateway([fakeGatewayFinalText("TITLE_RENAME_COMPLETE")]);

      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-title-rename-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: model,
        FX_AUTO_UPGRADE: "0",
        NO_COLOR: "1",
      };

      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        env,
        stderrPath,
        width: 120,
        height: 32,
        isolated: true,
        remainOnExit: true,
      });
      await session.waitForComposer(10_000);
      // Before any title exists, the tab falls back to the build and folder.
      await waitForPaneTitle(session, fallbackTitle(workspace), 5_000);

      // The first prompt's derived title becomes the tab title.
      await session.sendText("generate the release notes");
      await session.waitForReplyAndTurnEnd("TITLE_RENAME_COMPLETE", 30_000);
      await session.waitForStableComposer();
      await waitForPaneTitle(session, "generate the release notes", 5_000);

      // A rename replaces the tab title.
      await session.sendText("/rename deploy pipeline fix");
      await session.waitForText("renamed to \"deploy pipeline fix\"", 10_000);
      await session.waitForStableComposer();
      await waitForPaneTitle(session, "deploy pipeline fix", 5_000);

      await session.sendText("/quit");
      await session.waitForPane(() => session!.paneStatus().dead, 10_000);
      expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
      expect(session.isAlive()).toBe(true);
      expect(await session.paneTitle()).toBe("");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      await session.kill();
      session = null;

      const sessionIds = savedSessionIds(home);
      expect(sessionIds).toHaveLength(1);

      // A resumed session keeps its title in the tab, even in a new folder.
      // A resume goes back to the session's own folder while it exists
      // (D112), so the session works in the new folder once its own is gone.
      rmSync(workspace, { recursive: true, force: true });
      gateway.stop();
      gateway = startFakeGateway([]);
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume ${sessionIds[0]}`,
        cwd: resumedWorkspace,
        env: {
          ...env,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        },
        stderrPath: resumedStderrPath,
        width: 120,
        height: 32,
        isolated: true,
        remainOnExit: true,
      });
      await session.waitForComposer(10_000);
      await waitForPaneTitle(session, "deploy pipeline fix", 5_000);
      expect(await session.captureFullScrollback()).toContain("TITLE_RENAME_COMPLETE");

      // A fresh session resets the tab to the build and current folder.
      await session.sendText("/new");
      await session.waitForStableComposer();
      await waitForPaneTitle(session, fallbackTitle(resumedWorkspace), 5_000);

      await session.sendText("/quit");
      await session.waitForPane(() => session!.paneStatus().dead, 10_000);
      expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
      expect(session.isAlive()).toBe(true);
      expect(await session.paneTitle()).toBe("");
      expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
      await session.kill();
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "slash picker growth preserves displaced transcript history",
    async () => {
      const workDir = mkdtempSync(join(tmpdir(), "fx-slash-footer-e2e-"));
      workDirs.push(workDir);
      const home = join(workDir, "home");
      const workspace = join(workDir, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: {} }));

      const tracePath = join(workDir, "trace.log");
      const tapePath = join(workDir, "resumed.fxtape");
      const stderrPath = join(workDir, "stderr.log");
      const resumedStderrPath = join(workDir, "resumed-stderr.log");
      gateway = startFakeGateway([fakeGatewayFinalText(longAssistantResponse())]);

      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-slash-footer-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: "openai/gpt-5",
          FX_AUTO_UPGRADE: "0",
          NO_COLOR: "1",
        },
        stderrPath,
        width: 124,
        height: 75,
        isolated: true,
        minimumHistoryLines: 500,
      });
      await session.waitForComposer(10_000);
      await session.sendText("Print the deterministic slash footer transcript fixture.");
      await session.waitForText("SLASH_FOOTER_E2E_082", 30_000);
      await session.waitForPane(
        (pane) => !pane.includes("esc interrupt") && turnSettled(pane),
        5_000,
      );
      await session.waitForComposer(5_000);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(10_000)).toBe(true);
      await session.kill();
      session = null;
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      const sessionIds = savedSessionIds(home);
      expect(sessionIds).toHaveLength(1);
      gateway.stop();
      gateway = startFakeGateway([]);
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume ${sessionIds[0]}`,
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-slash-footer-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: "openai/gpt-5",
          FX_AUTO_UPGRADE: "0",
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "frame_plan,frame_layout,scroll,render,paint,frame_diff,frame_commit",
          NO_COLOR: "1",
        },
        stderrPath: resumedStderrPath,
        width: 124,
        height: 75,
        isolated: true,
        minimumHistoryLines: 500,
      });
      await session.waitForComposer(10_000);
      await session.waitForText("SLASH_FOOTER_E2E_082", 30_000);

      async function capture(label: string): Promise<string[]> {
        const deadline = Date.now() + 5_000;
        let previous = "";
        let viewportAnsi = "";
        let stableSamples = 0;
        while (Date.now() < deadline && stableSamples < 5) {
          viewportAnsi = await session!.capturePaneEscapes();
          if (viewportAnsi === previous) {
            stableSamples += 1;
          } else {
            previous = viewportAnsi;
            stableSamples = 0;
          }
          await Bun.sleep(50);
        }
        if (stableSamples < 5) {
          throw new Error(`Timed out waiting for a stable viewport before ${label}`);
        }
        const fullAnsi = await session!.captureFullScrollbackEscapes();
        writeFileSync(join(workDir, `${label}.ansi.txt`), fullAnsi);
        writeFileSync(join(workDir, `${label}.pane.ansi.txt`), viewportAnsi);
        writeFileSync(join(workDir, `${label}.pane.txt`), stripAnsi(viewportAnsi));
        return gridFromAnsiCapture(viewportAnsi);
      }

      const afterResponse = await capture("after-response");
      const closedComposerRow = composerRow(afterResponse);
      expect(
        visibleTranscriptTailRow(afterResponse),
        `resumed baseline grid:\n${afterResponse.join("\n")}`,
      ).toBe(69);
      expect(closedComposerRow).toBe(73);
      await session.sendLiteralText("/");
      await session.waitForPane((pane) => /^Commands\s*$/m.test(pane), 5_000);
      const afterSlash = await capture("after-slash");
      expect(visibleTranscriptTailRow(afterSlash)).toBe(60);
      expect(composerRow(afterSlash)).toBe(64);
      await session.sendLiteralText("f");
      await session.waitForText("/feedback", 5_000);
      const afterSlashF = await capture("after-slash-f");
      await session.sendLiteralText("e");
      await session.waitForText("/feedback", 5_000);
      const afterSlashFe = await capture("after-slash-fe");
      await session.sendLiteralText("edback");
      await session.waitForText("/feedback", 5_000);
      const afterSlashFeedback = await capture("after-slash-feedback");

      await session.sendKeys("Escape");
      await session.waitForPane(
        (pane) =>
          composerContains(pane, "/feedback") &&
          !pane.includes("open the fx feedback form"),
        5_000,
      );
      const afterDismiss = await capture("after-dismiss");
      expect(visibleTranscriptTailRow(afterDismiss)).toBe(visibleTranscriptTailRow(afterResponse));
      expect(composerRow(afterDismiss)).toBe(closedComposerRow);
      expect(footerStatusRow(afterDismiss)).toBe(75);
      await session.sendLiteralText("x");
      await session.waitForPane(
        (pane) =>
          composerContains(pane, "/feedbackx") &&
          !pane.includes("open the fx feedback form"),
        5_000,
      );
      const afterDismissEdit = await capture("after-dismiss-edit");
      expect(visibleTranscriptTailRow(afterDismissEdit)).toBe(visibleTranscriptTailRow(afterResponse));
      expect(composerRow(afterDismissEdit)).toBe(closedComposerRow);
      expect(footerStatusRow(afterDismissEdit)).toBe(75);

      await session.sendKeys("C-u");
      await session.waitForPane(hasEmptyComposer, 5_000);
      const afterClear = await capture("after-clear");

      const openComposerRows = [
        composerRow(afterSlash),
        composerRow(afterSlashF),
        composerRow(afterSlashFe),
        composerRow(afterSlashFeedback),
      ];
      const openFooterRows = [
        footerStatusRow(afterSlash),
        footerStatusRow(afterSlashF),
        footerStatusRow(afterSlashFe),
        footerStatusRow(afterSlashFeedback),
      ];
      expect(new Set(openComposerRows).size).toBe(1);
      expect(new Set(openFooterRows).size).toBe(1);
      expect(openComposerRows[0]).toBeLessThan(composerRow(afterResponse));
      expect(composerRow(afterDismiss)).toBe(closedComposerRow);
      expect(composerRow(afterDismissEdit)).toBe(composerRow(afterDismiss));
      expect(composerRow(afterClear)).toBe(composerRow(afterDismiss));
      expect(footerStatusRow(afterDismiss)).toBe(footerStatusRow(afterResponse));
      expect(footerStatusRow(afterDismissEdit)).toBe(footerStatusRow(afterDismiss));
      expect(footerStatusRow(afterClear)).toBe(footerStatusRow(afterDismiss));

      for (const grid of [
        afterResponse,
        afterSlash,
        afterSlashF,
        afterSlashFe,
        afterSlashFeedback,
        afterDismiss,
        afterDismissEdit,
        afterClear,
      ]) {
        assertNoBlankGapBetweenTranscriptAndComposer(grid);
      }

      const historyLabels = [
        "after-response",
        "after-slash",
        "after-slash-f",
        "after-slash-fe",
        "after-slash-feedback",
        "after-dismiss",
        "after-dismiss-edit",
        "after-clear",
      ];
      const baselineScrollback = stripAnsi(
        readFileSync(join(workDir, "after-response.ansi.txt"), "utf8"),
      );
      const expectedMarkerCopies = Array.from({ length: 82 }, (_, index) => {
        const marker = `SLASH_FOOTER_E2E_${String(index + 1).padStart(3, "0")}`;
        const copies = countOccurrences(baselineScrollback, marker);
        expect(copies, `after-response: ${marker}`).toBeGreaterThanOrEqual(1);
        expect(copies, `after-response: ${marker}`).toBeLessThanOrEqual(2);
        return { marker, copies };
      });
      for (const label of historyLabels.slice(1)) {
        const scrollback = stripAnsi(readFileSync(join(workDir, `${label}.ansi.txt`), "utf8"));
        for (const { marker, copies } of expectedMarkerCopies) {
          expect(countOccurrences(scrollback, marker), `${label}: ${marker}`).toBe(copies);
        }
      }

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(10_000)).toBe(true);
      session = null;

      const trace = readFileSync(tracePath, "utf8");
      const traceLines = trace.split(/\r?\n/);
      const footerUpdates = traceLines.filter((line) => line.includes("footer_extra_update"));
      expect(footerUpdates.some((line) => /old=0 new=9 .*picker_rows=8 show_picker=true/.test(line))).toBe(true);
      expect(footerUpdates.some((line) => /old=9 new=0 .*picker_rows=0 show_picker=false/.test(line))).toBe(true);
      expect(footerUpdates.some((line) => /show_picker=true/.test(line) && /new=[1-8](?:\s|$)/.test(line))).toBe(false);
      const openUpdateIndex = traceLines.findIndex((line) => /footer_extra_update old=0 new=9 /.test(line));
      expect(openUpdateIndex).toBeGreaterThanOrEqual(0);
      const openPlan = traceLines.slice(0, openUpdateIndex).reverse().find((line) =>
        line.includes("transcript_transition_plan") &&
        line.includes("replay_displaced_footer_history=true") &&
        /planned_rows=[1-9][0-9]*/.test(line)
      );
      expect(openPlan).toContain("source_compatible=true");
      const openCommit = traceLines.slice(openUpdateIndex + 1).find((line) =>
        line.includes("[frame_diff] attempt_result") &&
        /planned_scroll_rows=[1-9][0-9]*/.test(line)
      );
      expect(openCommit).toMatch(
        /planned_scroll_rows=([1-9][0-9]*) committed_scroll_rows=\1 .*unplanned_scroll_rows=0/,
      );
      const closeUpdateIndex = traceLines.findIndex((line) => /footer_extra_update old=9 new=0 /.test(line));
      expect(closeUpdateIndex).toBeGreaterThanOrEqual(0);
      const closePlan = traceLines.slice(openUpdateIndex + 1, closeUpdateIndex).reverse().find((line) =>
        line.includes("transcript_transition_plan") &&
        line.includes("replay_displaced_footer_history=false")
      );
      expect(closePlan).toContain("planned_rows=0");
      const closeFrame = traceLines.slice(closeUpdateIndex + 1).find((line) => line.includes("[frame_diff] result"));
      expect(closeFrame).toMatch(/full_repaint=true invalidation=external_clear/);
      expect(readFileSync(resumedStderrPath, "utf8")).toBe("");

      const replayOutput = execFxSync(["replay", tapePath, "--json"], {
        encoding: "utf8",
      });
      writeFileSync(join(workDir, "replay.json"), replayOutput);
      const replay = JSON.parse(replayOutput);
      expect(replay.frame_count).toBeGreaterThan(0);
      expect(replay.stdout_bytes).toBeGreaterThan(0);
    },
    90_000,
  );

  test(
    "slash menu renders its header described rows categories and controls",
    async () => {
      const workDir = mkdtempSync(join(tmpdir(), "fx-slash-main-menu-e2e-"));
      workDirs.push(workDir);
      const home = join(workDir, "home");
      const workspace = join(workDir, "workspace");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });

      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
        },
        width: 100,
        height: 30,
      });
      await session.waitForComposer(10_000);

      await session.sendKeys("-l '/m'");
      await session.waitForPane(
        (pane) => /^Commands\s*$/m.test(pane) && pane.includes("/model"),
        5_000,
      );

      const initialGrid = await session.capturePaneGrid();
      const modelRow = initialGrid.find((line) =>
        line.includes("/model") && line.includes("choose what model and reasoning effort to use")
      );
      expect(modelRow).toBeDefined();
      expect(modelRow!.trimStart().startsWith("/model")).toBe(true);
      const metadataColumn = modelRow!.lastIndexOf("Model");

      await session.sendKeys("Down");
      await session.waitForText(
        "manage MCP servers and their logins",
        5_000,
      );
      const scrolledGrid = await session.capturePaneGrid();
      const mcpRow = scrolledGrid.find((line) =>
        line.includes("/mcp") &&
        line.includes("manage MCP servers and their logins")
      );
      expect(mcpRow).toBeDefined();
      // Columns fit the longest entry of the whole list, so the category
      // column stays put as the list scrolls.
      expect(mcpRow!.indexOf("Extensions")).toBe(metadataColumn);
      expect(modelRow).toContain("Model");
      expect(scrolledGrid.join("\n")).toContain("↑↓ navigate     enter use     esc close");
      expect(session.isAlive()).toBe(true);

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "the /settings Model row draws escape bytes in the model id as text",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-settings-model-safe-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: {} }));
      // A catalog id with a color and a window title in it, newest, so it is
      // the first choice.
      let catalogServed = 0;
      gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("UNUSED"), {
        models: () => {
          catalogServed += 1;
          return [
            { id: "acme/\x1b[31mred\x1b]0;owned\x07", type: "language", released: 300, tags: ["tool-use"], context_window: 128_000 },
            { id: "openai/gpt-safe", type: "language", released: 100, tags: ["tool-use"], context_window: 128_000 },
          ];
        },
      });
      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-settings-model-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_MODEL: "openai/gpt-safe",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_AUTO_UPGRADE: "0",
        },
        width: 110,
        height: 40,
      });
      const s = session;
      await s.waitForComposer(10_000);
      await s.waitForPane(() => catalogServed > 0, 10_000);
      await s.sendText("/settings");
      await waitForSettingsMenu(s);
      await s.sendLiteralText("model");
      await s.waitForPane((pane) => /^\s*Model\s+openai\/gpt-safe/m.test(pane), 5_000);
      await s.sendKeys("Enter");
      await s.waitForText("acme/\\x1b[31mred", 5_000);
      // Choosing it makes it the active model, which the Model row then
      // draws. The escapes show as text; drawn raw, the terminal would color
      // the row's "red" and read "acme/red".
      await s.sendKeys("Enter");
      const pane = await s.waitForPane((current) => /^\s*Model\s+acme\//m.test(current), 5_000);
      const modelRow = pane.split("\n").find((line) => /^\s*Model\s+acme\//.test(line)) ?? "";
      expect(modelRow).toContain("acme/\\x1b[31mred");
    },
    TEST_TIMEOUT,
  );

  test(
    "after the terminal shrinks, Up moves the /settings highlight within the rows it draws",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-settings-shrink-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: {} }));
      session = await TmuxSession.create({
        cwd: workspace,
        env: { HOME: home, AI_GATEWAY_API_KEY: undefined, VERCEL_OIDC_TOKEN: undefined, FX_AUTO_UPGRADE: "0" },
        width: 100,
        height: 40,
      });
      const s = session;
      // The setting rows between the menu's title and its hint, each with
      // whether it is the highlighted one, which draws its label bold. A
      // row's current value is bold too, so only the label's own style counts.
      const settingRows = (escapes: string) => {
        const lines = escapes.split("\n");
        const plain = lines.map((line) => line.replace(/\x1b\[[0-9;]*m/g, ""));
        const top = plain.findIndex((line) => line.startsWith("Settings "));
        const bottom = plain.findIndex((line, index) => index > top && line.includes("←→ change"));
        const rows: Array<{ label: string; selected: boolean }> = [];
        for (let index = top + 1; top >= 0 && index < (bottom < 0 ? lines.length : bottom); index += 1) {
          const row = /^ {2}(\S(?:.*?\S)?) {2,}\S/.exec(plain[index]!);
          if (!row) continue;
          const raw = lines[index]!;
          const beforeLabel = raw.slice(0, raw.indexOf(row[1]!.split(" ")[0]!));
          rows.push({ label: row[1]!, selected: /\x1b\[(?:[0-9;]*;)?1(?:;[0-9;]*)?m/.test(beforeLabel) });
        }
        return rows;
      };
      const waitForRows = async (check: (rows: Array<{ label: string; selected: boolean }>) => boolean) => {
        const deadline = Date.now() + 10_000;
        for (;;) {
          const rows = settingRows(await s.capturePaneEscapes());
          if (check(rows)) return rows;
          if (Date.now() > deadline) throw new Error(`/settings never drew the rows wanted: ${JSON.stringify(rows)}`);
          await Bun.sleep(25);
        }
      };

      await s.waitForComposer(10_000);
      await s.sendText("/settings");
      await waitForSettingsMenu(s);
      const tall = await waitForRows((rows) => rows.length >= 6 && rows[0]!.selected);
      const labels = tall.map((row) => row.label);
      for (let step = 1; step <= 4; step += 1) {
        await s.sendKeys("Down");
        await waitForRows((rows) => rows.find((row) => row.selected)?.label === labels[step]);
      }

      // A short terminal draws only the rows up to the highlighted one.
      await s.resizeWindow(100, 15);
      const short = await waitForRows((rows) => rows.length >= 2 && rows.length < 5 && rows.at(-1)?.label === labels[4] && rows.at(-1)!.selected);
      expect(short.map((row) => row.label)).not.toContain(labels[0]);

      // Up highlights the row above among the same rows: the list does not scroll.
      await s.sendKeys("Up");
      const after = await waitForRows((rows) => rows.find((row) => row.selected)?.label === labels[3]);
      expect(after.map((row) => row.label)).toEqual(short.map((row) => row.label));
    },
    TEST_TIMEOUT,
  );

  test(
    "the /settings status draws escape bytes in the model id and the workspace path as text",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-settings-safe-")));
      workDirs.push(root);
      const home = join(root, "home");
      // A workspace folder and a model id with a C1 CSI and a BiDi override.
      const workspace = join(root, "ws\u009b31m\u202ex");
      mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
      mkdirSync(workspace);
      const settingsPath = join(home, ".fx", "settings.json");
      writeFileSync(settingsPath, "{}\n", { mode: 0o600 });
      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_MODEL: "acme/y\u009b31m\u202ez",
        },
        width: 140,
        height: 30,
      });
      await session.waitForComposer(10_000);
      // fx does not start on a settings file that does not load, so it breaks
      // while fx runs; /settings then shows the text status, not the menu.
      writeFileSync(settingsPath, "{\"theme\":", { mode: 0o600 });
      await session.sendText("/settings");
      await session.waitForText("model: acme/y\\u{009b}31m\\u{202e}z", 10_000);
      await session.waitForText("/ws\\u{009b}31m\\u{202e}x", 5_000);
      const pane = await session.capturePane();
      const status = pane.slice(pane.indexOf("model: acme/"));
      expect(status).not.toContain("\u202e");
      expect(status).not.toContain("\u009b");
    },
    TEST_TIMEOUT,
  );

  test(
    "/allowlist notices draw escape bytes in rule names and patterns as text",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-allowlist-safe-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
      mkdirSync(workspace);
      // Rules from settings.json with a C1 CSI and a BiDi override.
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ permission: { bash: { "make \u009b31m\u202ex": "allow" }, "mcp_\u202etool": { "*": "allow" } } }) + "\n",
        { mode: 0o600 },
      );
      session = await TmuxSession.create({
        cwd: workspace,
        env: { HOME: home, AI_GATEWAY_API_KEY: undefined, VERCEL_OIDC_TOKEN: undefined, FX_AUTO_UPGRADE: "0" },
        width: 140,
        height: 30,
      });
      await session.waitForComposer(10_000);
      await session.sendText("/allowlist view global");
      await session.waitForText("make \\u{009b}31m\\u{202e}x", 10_000);
      await session.waitForText("mcp_\\u{202e}tool: *", 5_000);
      // A change names the pattern it saved the same way.
      await session.sendText("/allowlist global add command \"deploy \u202e*\"");
      await session.waitForText("command: \"deploy \\u{202e}*\" (scope=global)", 10_000);
      const notices = (await session.capturePane()).split("\n").filter((line) => line.includes("allowlist:") || line.includes("mcp_") || line.includes("make "));
      for (const line of notices) expect(line).not.toContain("\u202e");
    },
    TEST_TIMEOUT,
  );

  test(
    "settings can hide slash menu metadata and persist the choice",
    async () => {
      const { home, workspace } = createSkillsMenuFixture();
      const settingsPath = join(home, ".fx", "settings.json");

      const launch = () =>
        TmuxSession.create({
          cwd: workspace,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: undefined,
            VERCEL_OIDC_TOKEN: undefined,
            FX_AUTO_UPGRADE: "0",
          },
          width: 100,
          height: 30,
        });

      session = await launch();
      await session.waitForComposer(10_000);
      await session.sendText("/settings");
      let grid = await waitForSettingsMenu(session);
      expect(grid.join("\n")).toContain("Slash menu categories");

      for (let index = 0; index < 3; index += 1) {
        await session.sendKeys("Down");
      }
      await session.sendKeys("Left");
      await waitForSettingValue(settingsPath, "slash_menu_categories", false);
      grid = await waitForSettingsMenu(session);
      expect(grid.join("\n")).toContain("Slash menu categories");

      await session.sendKeys("Escape");
      await session.waitForPane(
        (pane) => hasEmptyComposer(pane) && !pane.includes("←→ change"),
        5_000,
      );
      await session.sendLiteralText("/m");
      await session.waitForPane(
        (pane) => /^Results\s*$/m.test(pane) && pane.includes("/model"),
        5_000,
      );
      grid = await session.capturePaneGrid();
      const modelRow = grid.find((line) => line.includes("/model"));
      const mcpRow = grid.find((line) => line.includes("/mcp"));
      expect(modelRow).toContain("choose what model and reasoning effort to use");
      expect(modelRow).not.toContain("Model");
      expect(mcpRow).toContain(
        "manage MCP servers and their logins",
      );
      expect(mcpRow).not.toContain("Extensions");

      await session.sendKeys("C-u");
      await session.sendLiteralText("/managed-menu");
      await session.waitForText("managed menu first line", 5_000);
      grid = await session.capturePaneGrid();
      const skillRow = grid.find((line) => line.includes("managed menu first line"));
      expect(skillRow).toContain("managed-menu");
      expect(skillRow).not.toContain("Global .fx");

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;

      session = await launch();
      await session.waitForComposer(10_000);
      await session.sendLiteralText("/m");
      await session.waitForPane(
        (pane) => /^Results\s*$/m.test(pane) && pane.includes("/model"),
        5_000,
      );
      grid = await session.capturePaneGrid();
      const restartedModelRow = grid.find((line) => line.includes("/model"));
      const restartedMcpRow = grid.find((line) => line.includes("/mcp"));
      expect(restartedModelRow).toBeDefined();
      expect(restartedMcpRow).toBeDefined();
      expect(restartedModelRow).not.toContain("Model");
      expect(restartedMcpRow).not.toContain("Extensions");

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "Escape closes the slash picker until the next edit",
    async () => {
      const workDir = mkdtempSync(join(tmpdir(), "fx-slash-escape-e2e-"));
      workDirs.push(workDir);
      const home = join(workDir, "home");
      const workspace = join(workDir, "workspace");
      const stderrPath = join(workDir, "stderr.log");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });

      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
        },
        stderrPath,
        width: 100,
        height: 30,
      });
      await session.waitForComposer(10_000);

      const description = "choose what model and reasoning effort to use";
      await session.sendLiteralText("/mo");
      await session.waitForText(description, 5_000);

      await session.sendKeys("Escape");
      await session.waitForPane(
        (pane) => composerContains(pane, "/mo") && !pane.includes(description),
        5_000,
      );

      // The next edit shows the list again.
      await session.sendLiteralText("d");
      await session.waitForPane(
        (pane) => composerContains(pane, "/mod") && pane.includes(description),
        5_000,
      );

      await session.sendKeys("C-u");
      await session.sendLiteralText("/mo");
      await session.waitForText(description, 5_000);
      await session.sendKeys("C-[");
      await session.waitForPane(
        (pane) => composerContains(pane, "/mo") && !pane.includes(description),
        5_000,
      );

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "slash query lifecycle keeps eligibility projection and submission aligned",
    async () => {
      const root = makeSkillFixtureRoot();
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const skillDir = join(home, ".fx", "skills", "resume-helper");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(skillDir, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(skillDir, "SKILL.md"),
        "---\nname: resume-helper\ndescription: resume a named saved workflow\n---\n\nResume helper body\n",
      );

      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
        },
        stderrPath,
        width: 88,
        height: 24,
      });
      await session.waitForComposer(10_000);

      await session.sendLiteralText("/he");
      await session.waitForText("/help", 5_000);
      await session.sendLiteralText("zzzzz");
      await session.waitForPane(
        (current) => composerContains(current, "/hezzzzz"),
        5_000,
      );
      await Bun.sleep(100);
      let pane = await session.capturePane();
      expect(composerContains(pane, "/hezzzzz")).toBe(true);
      expect(pane).not.toContain("enter use");
      expect(pane).not.toContain("no matching slash commands");

      for (let index = 0; index < 5; index++) await session.sendKeys("BSpace");
      await session.waitForPane(
        (current) => composerContains(current, "/he") && current.includes("enter use"),
        5_000,
      );

      await session.sendKeys("C-u");
      const absolutePath = "/opt/project/src/main.zig";
      await session.sendLiteralText(absolutePath);
      await session.waitForPane(
        (current) => composerContains(current, absolutePath),
        5_000,
      );
      await Bun.sleep(100);
      pane = await session.capturePane();
      expect(pane).not.toContain("no matching slash commands");
      expect(pane).not.toContain("enter use");

      await session.sendKeys("C-u");
      await session.sendLiteralText("/name");
      pane = await session.waitForPane(
        (current) => current.includes("/rename") && current.includes("resume-helper"),
        5_000,
      );
      expect(pane.indexOf("/rename")).toBeLessThan(pane.indexOf("resume-helper"));

      await session.sendKeys("C-u");
      await session.pasteText("\n   ");
      await session.sendLiteralText("/");
      await session.waitForText("/help", 5_000);
      await session.sendLiteralText("help");
      await session.sendKeys("Enter");
      pane = await session.waitForText(/Commands \d+/, 5_000);
      expect(pane).toContain("/help");
      expect(pane).toContain("enter open");

      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && current.includes("𝒇x") && !current.includes("Commands"),
        5_000,
      );
      await session.sendLiteralText("/resume ");
      pane = await session.waitForPane(
        (current) =>
          composerContains(current, "/resume") &&
          !current.includes("resume-helper") &&
          !current.includes("enter use"),
        5_000,
      );
      expect(pane).not.toContain("no matching slash commands");
      await session.sendKeys("Enter");
      await session.waitForText("Sessions 0", 5_000);

      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && current.includes("𝒇x") && !current.includes("Sessions"),
        5_000,
      );
      for (const retired of ["/appearance", "/input", "/maxxing"]) {
        await session.sendKeys("C-u");
        await session.sendLiteralText(retired);
        await session.waitForPane(
          (current) => composerContains(current, retired),
          5_000,
        );
        await Bun.sleep(100);
        pane = await session.capturePane();
        expect(composerContains(pane, retired)).toBe(true);
        expect(pane).not.toContain("no matching slash commands");
        expect(pane).not.toContain("minimal");
        expect(pane).not.toContain("legacy");
        expect(pane).not.toContain("resume-helper");
        expect(session.isAlive()).toBe(true);
      }

      await session.sendKeys("C-u");
      await session.pasteText("\n   ");
      await session.sendLiteralText("/resume-helper");
      await session.waitForText("enter use", 5_000);
      await session.sendKeys("Enter");
      pane = await session.waitForPane(
        (current) =>
          current.includes("resume-helper") &&
          !current.includes("enter use") &&
          !current.includes("fx needs access to Vercel AI Gateway"),
        5_000,
      );
      expect(composerContains(pane, "resume-helper")).toBe(true);

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "help command filters the catalog and opens selected commands",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-help-menu-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });

      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
        },
        width: 100,
        height: 30,
      });
      await session.waitForComposer(10_000);

      await session.sendText("/help");
      let grid = await waitForHelpMenu(session, HELP_COMMAND_COUNT);
      let pane = grid.join("\n");
      expect(pane).toContain("𝒇x");
      expect(pane).toContain("Run /help for commands");
      expect(pane).toContain("[All]");
      expect(pane).toContain("/help");
      expect(pane).not.toContain("● /help");
      expect(pane).toContain("show available slash commands");
      expect(pane).toContain("↑↓ navigate");
      expect(pane).toContain("tab category");
      expect(pane).toContain("enter open");

      await session.sendKeys("Tab");
      grid = await waitForHelpMenu(session, 5);
      expect(grid.join("\n")).toContain("[General]");
      await session.sendKeys("BTab");
      grid = await waitForHelpMenu(session, HELP_COMMAND_COUNT);
      expect(grid.join("\n")).toContain("[All]");

      await session.sendLiteralText("clipboard");
      grid = await waitForHelpMenu(session, 1);
      pane = grid.join("\n");
      expect(composerContains(pane, "clipboard")).toBe(true);
      expect(pane).toContain("/paste");
      expect(pane).not.toContain("/clear");

      await session.sendKeys("C-u");
      await waitForHelpMenu(session, HELP_COMMAND_COUNT);
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      pane = await session.waitForPane(
        (current) => hasEmptyComposer(current) && !current.includes(`Commands ${HELP_COMMAND_COUNT}`),
        5_000,
      );
      expect(composerContains(pane, "/clear")).toBe(false);
      expect(capturePaneHistory(session, -1000)).not.toMatch(/[*✓!✗⊘i] help:/);
      expect(session.isAlive()).toBe(true);

      await session.sendKeys("C-u");
      await session.sendText("/help");
      await waitForHelpMenu(session, HELP_COMMAND_COUNT);
      await session.sendLiteralText("additional directories");
      await waitForHelpMenu(session, 1);
      await session.sendKeys("Enter");
      pane = await session.waitForPane(
        (current) =>
          composerContains(current, "/workspace") &&
          current.includes("list") &&
          current.includes("add") &&
          current.includes("𝒇x"),
        5_000,
      );
      expect(pane).not.toContain("Commands 1");
      expect(session.isAlive()).toBe(true);

      await session.sendKeys("C-u");
      await session.sendText("/help");
      await waitForHelpMenu(session, HELP_COMMAND_COUNT);
      await session.sendLiteralText("no command can match this query");
      await session.waitForText("No commands found.", 5_000);
      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && current.includes("𝒇x") && !current.includes("enter open"),
        5_000,
      );

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(10_000)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "settings command opens the inline list and saves selected values",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-settings-menu-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace-statusline-visible");
      const settingsPath = join(home, ".fx", "settings.json");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        settingsPath,
        `${JSON.stringify({
          status_line: { workspace: false },
        })}\n`,
      );

      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
        },
        width: 100,
        height: 30,
      });
      await session.waitForComposer(10_000);

      await session.sendText("/settings");
      const grid = await waitForSettingsMenu(session);
      let pane = grid.join("\n");
      expect(pane).toContain("𝒇x");
      expect(pane).toContain("Run /help for commands");
      expect(pane).toContain("Settings");
      expect(pane).toContain("Interface");
      expect(pane).toContain("[All]");
      expect(pane).toContain("↑↓ navigate");
      expect(pane).toContain("tab category");
      expect(pane).toContain("←→ change");
      expect(pane).toContain("esc close");
      expect(pane).not.toContain("Enter Change");

      expect(pane).not.toContain("Input appearance");
      expect(pane).not.toContain("Maxxing mode");
      await session.sendKeys("Tab");
      pane = (await waitForSettingsMenu(session)).join("\n");
      expect(pane).toContain("[Interface]");
      await session.sendKeys("BTab");
      pane = (await waitForSettingsMenu(session)).join("\n");
      expect(pane).toContain("[All]");
      for (let index = 0; index < 2; index += 1) await session.sendKeys("Down");
      await session.waitForText(/Status line workspace\s+off/, 5_000);
      await session.sendKeys("Right");
      await waitForStatuslineValue(settingsPath, "workspace", true);

      await session.sendKeys("Escape");
      pane = await session.waitForPane(
        (current) =>
          hasEmptyComposer(current) &&
          current.includes("𝒇x") &&
          current.includes("workspace-statusline-visible") &&
          !current.includes("←→ change"),
        5_000,
      );
      expect(capturePaneHistory(session, -1000)).not.toMatch(/[*✓!✗⊘i] settings:/);

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(10_000)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "compact catalogs keep their actionable rows visible",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-compact-catalogs-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });

      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
        },
        width: 60,
        height: 6,
      });
      await session.waitForComposer(10_000);

      await session.sendText("/help");
      // Typing "/help" shows it in the composer and the command menu first,
      // so wait for the catalog that Enter opens, and for it to close.
      let pane = await session.waitForPane((value) => value.includes("tab category") && value.includes("/help"), 5_000);
      expect(pane).toContain("/help");
      expect(pane).not.toContain("● /help");
      await session.sendKeys("Escape");
      await session.waitForPane((value) => !value.includes("tab category"), 5_000);

      await session.resizeWindow(60, 7, 500);
      await session.sendText("/settings");
      pane = (await waitForSettingsMenu(session)).join("\n");
      expect(pane).toContain("Status line context");
      expect(pane).not.toContain("Input appearance");
      expect(pane).not.toContain("Maxxing mode");

      await session.resizeWindow(60, 9, 500);
      pane = (await waitForSettingsMenu(session)).join("\n");
      expect(pane).toContain("Status line context");
      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && !current.includes("←→ change"),
        5_000,
      );

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "statusline command toggles independent items from a compact inline panel",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-statusline-menu-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "compact-statusline-workspace");
      const settingsPath = join(home, ".fx", "settings.json");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        settingsPath,
        `${JSON.stringify({
          status_line: { sandbox: false, context: false, workspace: false },
        })}\n`,
      );

      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
        },
        width: 100,
        height: 30,
      });
      await session.waitForComposer(10_000);

      await session.sendText("/statusline");
      let grid = await waitForStatuslineMenu(session);
      let pane = grid.join("\n");
      expect(pane).not.toContain("Sandbox");
      expect(pane).toContain("Context");
      expect(pane).toContain("Workspace");
      expect(pane).toContain("off  on");
      expect(pane).not.toContain("❯");
      expect(pane).not.toContain("Choose what appears");
      expect(pane).toContain("↑↓ navigate");
      expect(pane).toContain("←→ change");

      await session.sendKeys("Right");
      grid = await waitForStatuslineMenu(session, "off  on");
      pane = grid.join("\n");
      await waitForStatuslineValue(settingsPath, "context", true);

      await session.sendKeys("Down");
      await session.sendKeys("Right");
      grid = await waitForStatuslineMenu(session, "Context");
      pane = grid.join("\n");
      expect(pane).not.toContain("saved to global settings");
      expect(pane).not.toMatch(/[*✓!✗⊘i] statusline:/);
      await waitForStatuslineValue(settingsPath, "session", true);

      await session.sendKeys("Down");
      await session.sendKeys("Right");
      grid = await waitForStatuslineMenu(session, "Workspace");
      pane = grid.join("\n");
      expect(pane).not.toContain("saved to global settings");
      await waitForStatuslineValue(settingsPath, "workspace", true);

      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) =>
          hasEmptyComposer(current) &&
          current.includes("𝒇x") &&
          current.includes("compact-statusline-workspace") &&
          !current.includes("←→ change"),
        5_000,
      );
      expect(session.isAlive()).toBe(true);

      await session.sendText("/statusline workspace");
      await session.waitForText("statusline: workspace: off", 5_000);
      await waitForStatuslineValue(settingsPath, "workspace", false);
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && !current.includes("compact-statusline-workspace"),
        5_000,
      );

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test("opening /statusline over a full screen keeps the queued steering banner visible", async () => {
    const root = realpathSync(mkdtempSync(join("/tmp", "fx-sm-")));
    workDirs.push(root);
    const [home, ws, obs, tracePath, tapePath, gatePath] = ["h", "w", "o", "t.log", "t.fxtape", "g"].map((p) => join(root, p)) as [string, string, string, string, string, string];
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(ws, { recursive: true });
    const fill = `${Array.from({ length: 30 }, (_, i) => `L${String(i + 1).padStart(3, "0")} body line`).join("\n")}\nFILL_DONE`;
    let turn = 0;
    gateway = startDynamicFakeGateway(() => {
      turn += 1;
      if (turn === 1) return fakeGatewayFinalText(fill);
      if (turn === 2) return fakeShellRun("hold-steer", `while [ ! -f ${shellQuote(gatePath)} ]; do sleep 0.05; done; echo GATE_DONE`);
      return fakeGatewayFinalText("TURN_DONE");
    });
    const release = () => { try { writeFileSync(gatePath, "1"); } catch {} };
    heldCreditsGates.push(release);
    try {
      session = await TmuxSession.create({
        cwd: ws, width: 80, height: 20,
        env: {
          HOME: home, FX_HOME: join(home, ".fx"), AI_GATEWAY_API_KEY: "fake-steer-modal-key", VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL, FX_PERMISSION_MODE: "full-access", FX_TEST_STEER_YIELD_GRACE_MS: "600000",
          FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_DISABLE_KEYCHAIN: "1", FX_NO_OPEN_BROWSER: "1",
          FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "frame_plan,frame_commit,resize,scroll", FX_UI_OBSERVE_DIR: obs, FX_RECORD: tapePath,
        },
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("fill");
      await session.waitForPane((p) => p.includes("FILL_DONE") && turnSettled(p), TIMEOUT);
      await session.sendText("hold");
      await session.waitForText("Running", TIMEOUT);
      await session.sendText("QUEUED_MODAL_MSG");
      await session.waitForText("┋ QUEUED_MODAL_MSG", TIMEOUT);
      const beforeGrid = await session.capturePaneGrid();

      const traceBefore = existsSync(tracePath) ? readFileSync(tracePath, "utf8").length : 0;
      const tapeBefore = existsSync(tapePath) ? readFileSync(tapePath).length : 0;
      session.sendLiteralImmediate("/statusline\r");
      const openGrid = await waitForStatuslineMenu(session);

      type Frame = { kind: string; bands?: { footer: [number, number] }; visible_rows?: Array<{ row: number; owner: string; text: string }> };
      let openFrame: Frame | undefined;
      expect(await waitForCondition(() => {
        const p = join(obs, "frames.jsonl");
        if (!existsSync(p)) return false;
        openFrame = readFileSync(p, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l) as Frame).reverse().find((f) => f.kind === "normal_frame" && f.visible_rows?.some((r) => r.text.includes("Status line")));
        return openFrame !== undefined;
      }, TIMEOUT)).toBe(true);

      const openTrace = readFileSync(tracePath, "utf8").slice(traceBefore);
      const lastFooter = [...openTrace.matchAll(/footer_layout top=(\d+) top_divider=(\d+)/g)].at(-1);
      expect(lastFooter && Number(lastFooter[2]) - Number(lastFooter[1]) >= 2).toBe(true);
      expect(openTrace).not.toContain("reset=clear");
      expect(openTrace).not.toContain("footer_close_reset");
      expect(readFileSync(tapePath).subarray(tapeBefore).includes(Buffer.from("\x1b[3J"))).toBe(false);

      const fmt = (rows: string[]) => rows.map((r, i) => `${String(i + 1).padStart(2, " ")}|${r.trimEnd()}`).join("\n");
      const dividerIdx = openGrid.findIndex((r) => r.startsWith("───"));
      const bannerIdx = openGrid.findIndex((r) => r.includes("┋ QUEUED_MODAL_MSG"));
      expect(dividerIdx).toBeGreaterThan(0);
      expect(openGrid.findIndex((r) => r.includes("Status line"))).toBeGreaterThan(dividerIdx);
      if (bannerIdx < 0 || bannerIdx >= dividerIdx) throw new Error(`queued banner missing above modal divider (banner=${bannerIdx}, divider=${dividerIdx})\n=== BEFORE ===\n${fmt(beforeGrid)}\n=== AFTER ===\n${fmt(openGrid)}`);
      const [ft, fb] = openFrame!.bands!.footer;
      expect(fb).toBe(20);
      expect(openFrame!.visible_rows!.some((r) => r.row >= ft && r.row <= fb && r.owner === "footer" && r.text.includes("QUEUED_MODAL_MSG"))).toBe(true);

      const resetsBefore = readFileSync(tracePath, "utf8").split("settled_reset_committed").length - 1;
      process.kill(session.processPid(), "SIGWINCH");
      expect(await waitForCondition(() => readFileSync(tracePath, "utf8").split("settled_reset_committed").length - 1 > resetsBefore, TIMEOUT)).toBe(true);
      const resizedGrid = await session.capturePaneGrid();
      const mask = (rows: string[]) => rows.map((r) => r.replace(/\(\d+(?:s|m ?\d+s)\)/g, "(Ts)").replace(/^([• ]) Running/, "  Running").trimEnd());
      expect(mask(resizedGrid)).toEqual(mask(openGrid));
      expect(resizedGrid.findIndex((r) => r.includes("┋ QUEUED_MODAL_MSG"))).toBeGreaterThanOrEqual(0);
    } finally { release(); }
  }, TEST_TIMEOUT);

  test("outside fuzz (fixed seed): bottom-anchored modals keep queued steering banner visible", async () => {
    const SEED = 20261228;
    const CASES = 6;
    const modals = [["/statusline", "Status line"], ["/status", "Status"], ["/permissions", "Permissions"], ["/workspace", "Workspace"]] as const;
    const mulberry32 = (s: number) => () => { s = (s + 0x6d2b79f5) | 0; let t = Math.imul(s ^ (s >>> 15), 1 | s); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };
    const rng = mulberry32(SEED);
    const root = realpathSync(mkdtempSync(join("/tmp", "fx-smf-")));
    workDirs.push(root);
    const [home, ws, obs, tracePath, tapePath, gatePath] = ["h", "w", "o", "t.log", "t.fxtape", "g"].map((p) => join(root, p)) as [string, string, string, string, string, string];
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(ws, { recursive: true });
    let turn = 0;
    gateway = startDynamicFakeGateway(() => {
      turn += 1;
      if (turn === 1) return fakeGatewayFinalText(`${Array.from({ length: 45 }, (_, i) => `F${String(i + 1).padStart(3, "0")} line`).join("\n")}\nFILL_OK`);
      if (turn === 2) return fakeShellRun("hold-fuzz", `while [ ! -f ${shellQuote(gatePath)} ]; do sleep 0.05; done; echo DONE`);
      return fakeGatewayFinalText("OK");
    });
    const release = () => { try { writeFileSync(gatePath, "1"); } catch {} };
    heldCreditsGates.push(release);
    type Frame = { sequence: number; kind: string; rows: number; cols: number; bands?: { footer: [number, number] }; visible_rows?: Array<{ row: number; owner: string; text: string }> };
    const latestFrame = (minSeq: number, pred: (f: Frame) => boolean): Frame | undefined => {
      const p = join(obs, "frames.jsonl");
      if (!existsSync(p)) return undefined;
      return readFileSync(p, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l) as Frame).reverse().find((f) => f.sequence > minSeq && pred(f));
    };
    const waitUntil = async (fn: () => boolean, label: string) => { if (!(await waitForCondition(fn, TIMEOUT))) throw new Error(`timed out waiting for ${label}`); };
    const traceNow = () => (existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "");
    const resetCount = () => traceNow().split("settled_reset_committed").length - 1;
    const mask = (rows: string[]) => rows.map((r) => r.replace(/\(\d+(?:s|m ?\d+s)\)/g, "(Ts)").replace(/^([• ]) Running/, "  Running").trimEnd());
    const ed3 = Buffer.from("\x1b[3J");
    try {
      session = await TmuxSession.create({
        cwd: ws, width: 100, height: 24,
        env: {
          HOME: home, FX_HOME: join(home, ".fx"), AI_GATEWAY_API_KEY: "fake-steer-fuzz-key", VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL, FX_PERMISSION_MODE: "full-access", FX_TEST_STEER_YIELD_GRACE_MS: "600000",
          FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_DISABLE_KEYCHAIN: "1", FX_NO_OPEN_BROWSER: "1",
          FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "frame_plan,frame_commit,resize", FX_UI_OBSERVE_DIR: obs, FX_RECORD: tapePath,
        },
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("fill");
      await session.waitForPane((p) => p.includes("FILL_OK") && turnSettled(p), TIMEOUT);
      await session.sendText("hold");
      await session.waitForText("Running", TIMEOUT);
      await session.sendText("FUZZ_QUEUED_MSG");
      await session.waitForText("┋ FUZZ_QUEUED_MSG", TIMEOUT);

      let [curW, curH] = [100, 24];
      for (let step = 0; step < CASES; step += 1) {
        const w = 60 + Math.floor(rng() * 81);
        const h = 18 + Math.floor(rng() * 19);
        const [cmd, header] = modals[Math.floor(rng() * modals.length)]!;
        const traceBeforeResize = traceNow().length;
        const seqBeforeResize = latestFrame(0, () => true)?.sequence ?? 0;
        if (w !== curW || h !== curH) { await session.resizeWindow(w, h, 0); curW = w; curH = h; } else { process.kill(session.processPid(), "SIGWINCH"); }
        await waitUntil(() => {
          const s = traceNow().slice(traceBeforeResize);
          return s.includes(`new=${w}x${h}`) && s.includes("settled=true") && (!s.includes("mode=replay_viewport") || s.includes("settled_reset_committed"));
        }, `seed=${SEED} step=${step} resize settle ${w}x${h}`);
        let readyFrame: Frame | undefined;
        await waitUntil(() => { readyFrame = latestFrame(seqBeforeResize, (f) => f.kind === "normal_frame" && f.rows === h && f.cols === w && f.bands?.footer[1] === h && Boolean(f.visible_rows?.some((r) => r.text.includes("FUZZ_QUEUED_MSG")))); return readyFrame !== undefined; }, `seed=${SEED} step=${step} anchored ${w}x${h}`);

        const tapeBeforeOpen = existsSync(tapePath) ? readFileSync(tapePath).length : 0;
        const seqBeforeOpen = readyFrame!.sequence;
        session.sendLiteralImmediate(`${cmd}\r`);
        await session.waitForPane((p) => p.includes(header) && p.includes("esc close"), TIMEOUT);
        const openGrid = await session.capturePaneGrid();
        let openFrame: Frame | undefined;
        await waitUntil(() => { openFrame = latestFrame(seqBeforeOpen, (f) => f.kind === "normal_frame" && f.rows === h && f.cols === w && Boolean(f.visible_rows?.some((r) => r.text.includes(header)))); return openFrame !== undefined; }, `seed=${SEED} step=${step} ${cmd} observer`);
        const divIdx = openGrid.findIndex((r) => r.startsWith("───"));
        const hdrIdx = openGrid.findIndex((r) => r.includes(header));
        const banIdx = openGrid.findIndex((r) => r.includes("┋ FUZZ_QUEUED_MSG"));
        if (divIdx <= 0 || hdrIdx <= divIdx || banIdx < 0 || banIdx >= divIdx) throw new Error(`seed=${SEED} step=${step} ${cmd} ${w}x${h}: div=${divIdx} hdr=${hdrIdx} ban=${banIdx}\n${openGrid.map((r, i) => `${i + 1}|${r.trimEnd()}`).join("\n")}`);
        const [ft, fb] = openFrame!.bands!.footer;
        expect(fb).toBe(h);
        expect(openFrame!.visible_rows!.some((r) => r.row >= ft && r.row <= fb && r.owner === "footer" && r.text.includes("FUZZ_QUEUED_MSG"))).toBe(true);
        expect(readFileSync(tapePath).subarray(tapeBeforeOpen).includes(ed3)).toBe(false);

        const beforeWinch = resetCount();
        process.kill(session.processPid(), "SIGWINCH");
        await waitUntil(() => resetCount() > beforeWinch, `seed=${SEED} step=${step} SIGWINCH`);
        const resizedGrid = await session.capturePaneGrid();
        expect(mask(resizedGrid)).toEqual(mask(openGrid));

        const tapeBeforeClose = readFileSync(tapePath).length;
        session.sendKeysImmediate(["Escape"]);
        await session.waitForPane((p) => hasEmptyComposer(p) && !p.includes("esc close"), TIMEOUT);
        expect(readFileSync(tapePath).subarray(tapeBeforeClose).includes(ed3)).toBe(false);
      }
    } finally { release(); }
  }, TEST_TIMEOUT);

  test(
    "workspace command opens a compact inline manager and prepares existing commands",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-workspace-menu-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const shared = join(root, "shared");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      mkdirSync(shared, { recursive: true });
      const workspaceRoot = realpathSync(workspace);
      const sharedRoot = realpathSync(shared);
      writeFileSync(
        join(home, ".fx", "settings.json"),
        `${JSON.stringify({
          workspaces: {
            [workspaceRoot]: {
              additional_directories: [sharedRoot],
            },
          },
        })}\n`,
      );

      session = await TmuxSession.create({
        cwd: workspaceRoot,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 30,
      });
      await session.waitForComposer(10_000);

      await session.sendText("/workspace");
      let grid = await waitForWorkspaceMenu(session);
      let pane = grid.join("\n");
      expect(pane).toContain("❯ Add directory…");
      expect(
        grid.some((line) => line.includes("Primary") && line.includes("/")),
      ).toBe(true);
      expect(
        grid.some((line) =>
          line.includes("/") && line.includes("Active · Saved")
        ),
      ).toBe(true);
      expect(pane).toMatch(/Additional directories\s+1 \/ 16/);

      await session.sendKeys("Enter");
      await session.waitForPane(
        (current) =>
          composerContains(current, "/workspace add") &&
          !current.includes("enter use"),
        5_000,
      );

      await session.sendKeys("C-u");
      await session.sendText("/workspace");
      await waitForWorkspaceMenu(session);
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      pane = await session.waitForPane(
        (current) =>
          composerContains(current, `/workspace remove ${sharedRoot}`) &&
          !current.includes("enter use"),
        5_000,
      );
      expect(composerContains(pane, `/workspace remove ${sharedRoot}`)).toBe(true);

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "skill fixture roots use digit-only names so temp folder names never match skill queries",
    () => {
      const first = makeSkillFixtureRoot();
      workDirs.push(first);
      const second = makeSkillFixtureRoot();
      workDirs.push(second);
      expect(first).not.toBe(second);
      for (const dir of [first, second]) {
        expect(basename(dir)).toMatch(/^[0-9-]+$/);
      }
      expect(() => makeSkillFixtureRoot("fx-skills-menu-many-")).toThrow(/digits and hyphens/);
    },
  );

  test(
    "command and completion menus stay inline with the composer",
    async () => {
      const fixture = createSkillsMenuFixture();
      const tapePath = join(fixture.home, "dollar-inline.fxtape");
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_RECORD: tapePath,
        },
        width: 120,
        height: 32,
        stderrPath: fixture.stderrPath,
      });
      await session.waitForComposer(10_000);
      const alternateCount = (sequence: string) => writtenCount(tapePath, sequence);
      const entersBeforeSkills = await alternateCount("\x1b[?1049h");
      const leavesBeforeSkills = await alternateCount("\x1b[?1049l");

      await session.sendKeys("-l '/sk'");
      await session.waitForText("browse and manage skills", 5_000);
      let grid = await session.capturePaneGrid();
      expect(grid.join("\n")).toContain("𝒇x");
      expect(grid.join("\n")).not.toMatch(/^Skills\s/m);
      await session.sendKeys("Enter");
      grid = await waitForSkillsMenu(session, 4);
      const pane = grid.join("\n");
      expect(pane).toContain("𝒇x");
      expect(pane).toContain("Run /help for commands");
      expect(await alternateCount("\x1b[?1049h")).toBe(entersBeforeSkills);
      expect(await alternateCount("\x1b[?1049l")).toBe(leavesBeforeSkills);
      // The title shows only the active source; Tab moves through the rest.
      expect(pane).toContain("Skills   < All >");
      expect(pane).not.toContain("< fx >");
      expect(pane).toContain("managed-menu");
      expect(pane).toContain("fx · Global");
      expect(pane).toContain("workspace-menu");
      expect(pane).toContain("fx · Workspace");
      expect(pane).toContain("↑↓ navigate");
      expect(pane).toContain("enter use");

      const deep_history = capturePaneHistory(session, -1000);
      const tail_history = capturePaneHistory(session, -80);
      expect(deep_history).not.toContain("Visible skills (");
      expect(deep_history).not.toContain("skill discovery warning:");
      expect(leadingBlankLineCount(tail_history)).toBeLessThan(3);
      expect(tail_history).not.toContain("𝒇x v0.3.7");
      const escapes = await session.capturePaneEscapes();
      expect(escapes).not.toContain(`${DIM_SGR}fx-review`);
      expect(deep_history).not.toMatch(/┃ \/sk/);

      await session.sendLiteralText("work");
      grid = await waitForSkillsMenu(session, 1);
      expect(composerContains(grid.join("\n"), "work")).toBe(true);
      expect(grid.join("\n")).toContain("workspace-menu");
      expect(grid.join("\n")).not.toContain("managed menu second line");

      await session.sendKeys("C-[");
      await session.waitForPane(
        (current) =>
          hasEmptyComposer(current) &&
          current.includes("𝒇x") &&
          !current.includes("↑↓ navigate"),
        5_000,
      );

      const entersBeforeDollar = await alternateCount("\x1b[?1049h");
      const leavesBeforeDollar = await alternateCount("\x1b[?1049l");

      await session.sendLiteralText("$work");
      grid = await waitForSkillsMenu(session, 1);
      expect(composerContains(grid.join("\n"), "$work")).toBe(true);
      expect(grid.join("\n")).toContain("𝒇x");
      expect(await alternateCount("\x1b[?1049h")).toBe(entersBeforeDollar);
      expect(await alternateCount("\x1b[?1049l")).toBe(leavesBeforeDollar);
      await session.sendKeys("C-[");
      await session.waitForPane(
        (current) =>
          composerContains(current, "$work") &&
          current.includes("𝒇x") &&
          !current.includes("↑↓ navigate"),
        5_000,
      );
      expect(await alternateCount("\x1b[?1049h")).toBe(entersBeforeDollar);
      expect(await alternateCount("\x1b[?1049l")).toBe(leavesBeforeDollar);
      await session.sendKeys("C-u");

      await session.sendLiteralText(" $");
      grid = await waitForSkillsMenu(session, 4);
      expect(composerContains(grid.join("\n"), " $")).toBe(true);
      await session.sendKeys("C-[");
      await session.waitForPane(
        (current) => composerContains(current, " $") && !/^Skills\s/m.test(current),
        5_000,
      );
      await session.sendKeys("C-u");

      await session.sendLiteralText("hello $");
      grid = await waitForSkillsMenu(session, 4);
      expect(composerContains(grid.join("\n"), "hello $")).toBe(true);
      await session.sendKeys("C-[");
      await session.waitForPane(
        (current) =>
          composerContains(current, "hello $") &&
          current.includes("𝒇x") &&
          !/^Skills\s/m.test(current),
        5_000,
      );
      await session.sendKeys("C-u");

      await session.sendLiteralText("price$");
      grid = await waitForSkillsMenu(session, 4);
      expect(composerContains(grid.join("\n"), "price$")).toBe(true);
      await session.sendKeys("C-[");
      await session.waitForPane(
        (current) =>
          composerContains(current, "price$") &&
          !/^Skills\s/m.test(current),
        5_000,
      );
      await session.sendKeys("C-u");

      await session.sendLiteralText("explain $man");
      grid = await waitForSkillsMenu(session, 1);
      expect(composerContains(grid.join("\n"), "explain $man")).toBe(true);
      expect(await session.capturePaneEscapes()).not.toContain(`${DIM_SGR}aged-menu`);

      await session.sendLiteralText("zzzzzz");
      await session.waitForPane(
        (current) =>
          composerContains(current, "explain $manzzzzzz") &&
          !/^Skills\s/m.test(current) &&
          !current.includes("No matching skills.") &&
          !current.includes("enter use"),
        5_000,
      );

      await session.sendKeys("BSpace BSpace BSpace BSpace BSpace BSpace");
      grid = await waitForSkillsMenu(session, 1);
      expect(composerContains(grid.join("\n"), "explain $man")).toBe(true);

      await session.sendKeys("C-[");
      await session.waitForPane(
        (current) =>
          composerContains(current, "explain $man") &&
          !/^Skills\s/m.test(current),
        5_000,
      );
      await session.sendLiteralText("x");
      await session.waitForPane(
        (current) =>
          composerContains(current, "explain $manx") &&
          !/^Skills\s/m.test(current) &&
          !current.includes("aged-menu"),
        5_000,
      );
      await session.sendKeys("C-u");

      await session.sendLiteralText("prefix$man");
      grid = await waitForSkillsMenu(session, 1);
      expect(composerContains(grid.join("\n"), "prefix$man")).toBe(true);
      await session.sendKeys("Enter");
      await session.waitForPane(
        (current) =>
          composerContains(current, "prefixmanaged-menu") &&
          !/^Skills\s/m.test(current),
        5_000,
      );
      await session.sendKeys("C-u");

      await session.sendLiteralText("explain /sk");
      await session.waitForPane(
        (current) =>
          composerContains(current, "explain /skills") &&
          !current.includes("browse and manage skills") &&
          !/^Skills\s/m.test(current),
        5_000,
      );
      let inlineEscapes = await session.capturePaneEscapes();
      expect(inlineEscapes).toContain(`${DIM_SGR}ills`);

      await session.sendKeys("C-[");
      await session.waitForPane(
        (current) =>
          composerContains(current, "explain /sk") &&
          !current.includes("explain /skills"),
        5_000,
      );
      await session.sendKeys("C-u");

      await session.sendLiteralText("explain /sk");
      await session.waitForPane(
        (current) => composerContains(current, "explain /skills"),
        5_000,
      );
      await session.sendKeys("Tab");
      await session.waitForPane(
        (current) =>
          composerContains(current, "explain /skills") &&
          !current.includes("browse and manage skills") &&
          !/^Skills\s/m.test(current),
        5_000,
      );
      inlineEscapes = await session.capturePaneEscapes();
      expect(inlineEscapes).not.toContain(`${DIM_SGR}ills`);
      await session.sendKeys("C-u");

      await session.sendLiteralText("explain /he");
      await session.waitForPane(
        (current) => composerContains(current, "explain /help"),
        5_000,
      );
      await session.sendKeys("Right");
      await session.waitForPane(
        (current) =>
          composerContains(current, "explain /help") &&
          !current.includes("show available slash commands"),
        5_000,
      );
      inlineEscapes = await session.capturePaneEscapes();
      expect(inlineEscapes).not.toContain(`${DIM_SGR}lp`);
      await session.sendKeys("C-u");

      await session.sendText("/skills");
      await waitForSkillsMenu(session, 4);
      await session.sendKeys("Tab");
      await session.waitForText("< fx >", 5_000);
      await session.sendKeys("BTab");
      await session.waitForText("< All >", 5_000);
      await session.sendLiteralText("workspace");
      await waitForSkillsMenu(session, 1);
      await session.sendKeys("Enter");
      const selectedSkillPane = await session.waitForPane(
        (current) => composerContains(current, "workspace-menu") && !current.includes("↑↓ navigate"),
        5_000,
      );
      expect(composerContains(selectedSkillPane, "workspace-menu")).toBe(true);
      expect(selectedSkillPane).toContain("𝒇x");
      expect(selectedSkillPane).not.toContain("↑↓ navigate");
      expect(capturePaneHistory(session, -1000)).not.toContain("Unknown command");
      expect(session.isAlive()).toBe(true);

      await session.sendKeys("C-u");
      await session.sendText("/skills");
      await waitForSkillsMenu(session, 4);
      await session.sendKeys("Tab");
      await session.sendKeys("Tab");
      await session.waitForText("< Agents >", 5_000);
      grid = await session.capturePaneGrid();
      const agentsPane = grid.join("\n");
      expect(agentsPane).toContain("< Agents >");
      expect(agentsPane).toContain("agents-menu");
      expect(agentsPane).toContain("compat-menu");
      expect(agentsPane).toContain("Agents · Global");
      expect(agentsPane).not.toContain("managed-menu");

      await session.sendKeys("C-[");
      await session.waitForPane((current) => !current.includes("↑↓ navigate"), 5_000);
      expect(await alternateCount("\x1b[?1049h")).toBe(entersBeforeSkills);
      expect(await alternateCount("\x1b[?1049l")).toBe(leavesBeforeSkills);

      await session.sendText("/help");
      grid = await waitForHelpMenu(session, HELP_COMMAND_COUNT);
      expect(grid.join("\n")).toContain("Run /help for commands");
      expect(await alternateCount("\x1b[?1049h")).toBe(entersBeforeSkills);
      expect(await alternateCount("\x1b[?1049l")).toBe(leavesBeforeSkills);
      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && !current.includes("enter open"),
        5_000,
      );

      await session.sendText("/settings");
      grid = await waitForSettingsMenu(session);
      expect(grid.join("\n")).toContain("Run /help for commands");
      expect(await alternateCount("\x1b[?1049h")).toBe(entersBeforeSkills);
      expect(await alternateCount("\x1b[?1049l")).toBe(leavesBeforeSkills);
      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && !current.includes("←→ change"),
        5_000,
      );

      await session.sendText("/resume");
      await session.waitForText("Sessions 0", 5_000);
      grid = await session.capturePaneGrid();
      expect(grid.join("\n")).toContain("Run /help for commands");
      expect(await alternateCount("\x1b[?1049h")).toBe(entersBeforeSkills);
      expect(await alternateCount("\x1b[?1049l")).toBe(leavesBeforeSkills);
      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && !current.includes("enter resume"),
        5_000,
      );

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(writtenCountAfterExit(tapePath, "\x1b[?1049h")).toBe(entersBeforeSkills);
      expect(writtenCountAfterExit(tapePath, "\x1b[?1049l")).toBe(leavesBeforeSkills);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "large skills list moves through visible rows before scrolling",
    async () => {
      const fixture = createManySkillsMenuFixture(220);
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 28,
      });
      await session.waitForComposer(10_000);

      await session.sendLiteralText("$");
      let grid = await waitForSkillsMenu(session, 220);
      // Five skills show above the "↓ N more" row.
      const initialNames = visibleFxSkillNames(grid);
      expect(initialNames).toHaveLength(5);

      for (let i = 0; i < initialNames.length - 1; i += 1) {
        await session.sendKeys("Down");
      }

      grid = await session.capturePaneGrid();
      expect(visibleFxSkillNames(grid)[0]).toBe(initialNames[0]);
      expect(selectedSkillName(await session.capturePaneEscapes())).toBe(
        initialNames[initialNames.length - 1],
      );

      await session.resizeWindow(72, 16);
      grid = await waitForVisibleFxSkills(session, 3);
      expect(visibleFxSkillNames(grid)).toHaveLength(3);
      expect(selectedSkillName(await session.capturePaneEscapes())).toBe(
        initialNames[initialNames.length - 1],
      );

      await session.resizeWindow(120, 28);
      grid = await waitForVisibleFxSkills(session, 5);
      expect(visibleFxSkillNames(grid)).toHaveLength(5);
      expect(selectedSkillName(await session.capturePaneEscapes())).toBe(
        initialNames[initialNames.length - 1],
      );

      await session.sendKeys("Down");
      grid = await session.capturePaneGrid();
      expect(visibleFxSkillNames(grid)[0]).toBe(initialNames[1]);

      await session.sendKeys("Up");
      grid = await session.capturePaneGrid();
      expect(visibleFxSkillNames(grid)[0]).toBe(initialNames[1]);
      expect(selectedSkillName(await session.capturePaneEscapes())).toBe(
        initialNames[initialNames.length - 1],
      );
      expect(session.isAlive()).toBe(true);
      expect(capturePaneHistory(session, -1000)).not.toContain("Unknown command");

      await session.sendKeys("C-[");
      await session.waitForPane((current) => !current.includes("↑↓ navigate"), 5_000);
      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "model Enter opens an inline provider catalog and selects through the existing model flow",
    async () => {
      const fixture = createModelsMenuFixture();
      const currentModel = "anthropic/claude-opus-4.8";
      const selectedModel = "private-team/plain-model";
      gateway = startFakeGateway([], {
        models: [
          {
            id: currentModel,
            type: "language",
            released: 400,
            tags: ["reasoning", "tool-use", "vision", "file-input", "web-search"],
            reasoning_options: [{ type: "effort", values: ["high", "xhigh"] }],
            fast_options: [{ type: "toggle" }],
            context_window: 1_000_000,
            max_tokens: 32_000,
          },
          {
            id: "openai/gpt-5.4",
            type: "language",
            released: 300,
            tags: ["reasoning", "tool-use"],
            context_window: 400_000,
            max_tokens: 64_000,
          },
          {
            id: "google/gemini-3-flash",
            type: "language",
            released: 200,
            tags: ["tool-use", "vision"],
            context_window: 2_000_000,
          },
          {
            id: selectedModel,
            type: "language",
            released: 100,
            tags: ["tool-use"],
            context_window: 128_000,
          },
        ],
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-models-menu-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: currentModel,
          FX_AUTO_UPGRADE: "0",
          FX_RECORD: fixture.tapePath,
          FX_RECORD_INPUT: "1",
        },
        width: 120,
        height: 32,
      });
      await session.waitForComposer(10_000);
      expect(await session.paneTitle()).toBe(runningBinaryTitle(fixture.workspace));

      const alternateCount = (sequence: string) => writtenCount(fixture.tapePath, sequence);
      const entersBeforeModelMenu = await alternateCount("\x1b[?1049h");
      const leavesBeforeModelMenu = await alternateCount("\x1b[?1049l");

      await session.sendLiteralText("/mode");
      await session.sendKeys("Enter");
      await waitForModelsMenu(session, 4);
      expect(await session.captureFullScrollback()).not.toContain(`» model: ${currentModel}`);
      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && !/^Models\s/m.test(current),
        5_000,
      );

      await session.sendLiteralText("/model");
      await session.sendKeys("Tab");
      const stagedPane = await session.waitForPane(
        (current) =>
          composerContains(current, "/model") &&
          current.includes(currentModel) &&
          !/^Models\s/m.test(current),
        5_000,
      );
      expect(stagedPane).not.toMatch(/^Models\s/m);
      expect(await alternateCount("\x1b[?1049h")).toBe(entersBeforeModelMenu);
      expect(await alternateCount("\x1b[?1049l")).toBe(leavesBeforeModelMenu);
      await session.sendKeys("Escape");
      await session.sendKeys("C-u");
      await session.waitForPane(hasEmptyComposer, 5_000);

      await session.sendText("/model");
      let grid = await waitForModelsMenu(session, 4);
      let pane = grid.join("\n");
      expect(pane).toContain("𝒇x");
      expect(pane).toContain("Run /help for commands");
      expect(await alternateCount("\x1b[?1049h")).toBe(entersBeforeModelMenu);
      expect(await alternateCount("\x1b[?1049l")).toBe(leavesBeforeModelMenu);
      // The title shows only the active provider; Tab cycles the rest.
      expect(pane).toContain("Models   < All >");
      expect(pane).not.toContain("OpenAI");
      expect(pane).not.toContain("Others");
      expect(pane).not.toContain("xAI");
      expect(pane).not.toContain("Z.AI");
      expect(pane).toContain(currentModel);
      expect(pane).toContain("1M context   32K output   ⚡︎");
      expect(pane).not.toContain("Fast mode");
      expect(pane).toContain("Note: Gateway catalog is authenticated with an API key");
      const headerRow = grid.findIndex((line) => /^Models\s/.test(line));
      const firstModelRow = grid.findIndex((line) => line.includes("openai/gpt-5.4"));
      const lastModelRow = grid.findIndex((line) => line.includes(selectedModel));
      const statusRow = grid.findIndex((line) =>
        line.includes("Note: Gateway catalog is authenticated with an API key")
      );
      const currentRow = grid[firstModelRow + 1]!;
      const openaiRow = grid[firstModelRow]!;
      // Facts start three cells after the longest id, and numbers align on
      // the right, so every `context` label shares one column.
      const currentFactsColumn = currentRow.indexOf(" context");
      const openaiFactsColumn = openaiRow.indexOf(" context");
      const currentNameEnd = currentRow.indexOf(currentModel) + currentModel.length;
      expect(firstModelRow).toBe(headerRow + 2);
      expect(statusRow).toBe(lastModelRow + 2);
      expect(openaiRow.indexOf("400K context") - currentNameEnd).toBe(3);
      expect(openaiFactsColumn).toBe(currentFactsColumn);
      expect(pane).not.toContain("Authenticated model catalog loaded.");
      expect(pane).not.toContain("Current");
      expect(pane).not.toContain("Reasoning");
      expect(pane).toContain("↑↓ navigate");
      expect(pane).toContain("tab provider");

      await session.sendKeys("Tab");
      grid = await waitForModelsMenu(session, 1);
      expect(grid.join("\n")).toContain("< Anthropic >");

      await session.sendKeys("BTab");
      await waitForModelsMenu(session, 4);
      await session.sendLiteralText("no-such-model");
      await session.waitForText("No matching models.", 5_000);
      await session.sendKeys("C-u");
      await waitForModelsMenu(session, 4);
      await session.sendLiteralText("gemini");
      grid = await waitForModelsMenu(session, 1);
      pane = grid.join("\n");
      expect(composerContains(pane, "gemini")).toBe(true);
      expect(pane).toContain("google/gemini-3-flash");
      expect(pane).not.toContain("openai/gpt-5.4");

      await session.sendKeys("C-[");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && current.includes("𝒇x") && !/^Models\s/m.test(current),
        5_000,
      );

      await session.sendText("/model");
      await waitForModelsMenu(session, 4);
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForPane(
        (current) => composerContains(current, `/model ${currentModel}`) && current.includes("default"),
        5_000,
      );
      expect((JSON.parse(readFileSync(fixture.settingsPath, "utf8")) as { models?: { gateway?: string } }).models?.gateway).toBeUndefined();
      await session.sendKeys("C-u");
      await session.waitForPane(hasEmptyComposer, 5_000);

      await session.sendText("/model");
      await waitForModelsMenu(session, 4);
      await session.sendKeys("Down");
      await session.sendKeys("Down");
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForText(`» Switched to ${selectedModel}`, 5_000);

      const settings = JSON.parse(readFileSync(fixture.settingsPath, "utf8")) as { models?: { gateway?: string } };
      expect(settings.models?.gateway).toBe(selectedModel);
      expect(await session.paneTitle()).toBe(runningBinaryTitle(fixture.workspace));
      expect(session.isAlive()).toBe(true);

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(writtenCountAfterExit(fixture.tapePath, "\x1b[?1049h")).toBe(entersBeforeModelMenu);
      expect(writtenCountAfterExit(fixture.tapePath, "\x1b[?1049l")).toBe(leavesBeforeModelMenu);
      session = null;
      expect(existsSync(fixture.tapePath)).toBe(true);
      const replay = JSON.parse(
        execFxSync(["replay", fixture.tapePath, "--json"], { encoding: "utf8" }),
      ) as { frame_count: number; stdout_bytes: number };
      expect(replay.frame_count).toBeGreaterThan(0);
      expect(replay.stdout_bytes).toBeGreaterThan(0);
    },
    TEST_TIMEOUT,
  );

  test(
    "Ctrl+P opens the model picker and returns the draft untouched",
    async () => {
      const fixture = createModelsMenuFixture();
      const currentModel = "private-team/staged-model";
      const selectedModel = "private-team/plain-model";
      gateway = startFakeGateway([], {
        models: [
          {
            id: currentModel,
            type: "language",
            released: 200,
            tags: ["reasoning", "tool-use"],
            reasoning_options: [{ type: "effort", values: ["high", "xhigh"] }],
            fast_options: [{ type: "toggle" }],
            context_window: 1_000_000,
            max_tokens: 32_000,
          },
          {
            id: selectedModel,
            type: "language",
            released: 100,
            tags: ["tool-use"],
            context_window: 128_000,
          },
        ],
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-model-shortcut-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: currentModel,
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 32,
      });
      await session.waitForComposer(10_000);

      await session.sendLiteralText("hello draft");
      await session.sendKeys("Left");
      await session.sendKeys("Left");
      await session.sendKeys("Left");

      await session.sendKeys("C-p");
      let grid = await waitForModelsMenu(session, 2);
      let pane = grid.join("\n");
      expect(pane).toContain("< All >");
      // Both models come from one provider, so Tab has nothing to switch to
      // and the hint leaves it out.
      expect(pane).not.toContain("tab provider");
      expect(pane).not.toContain("hello draft");
      expect(hasEmptyComposer(pane)).toBe(true);

      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => composerContains(current, "hello draft") && !/^Models\s/m.test(current),
        5_000,
      );
      // The cursor is restored with the text: typing lands mid-draft.
      await session.sendLiteralText("X");
      await session.waitForPane(
        (current) => composerContains(current, "hello drXaft"),
        5_000,
      );

      // A model without effort or Fast options applies on Enter and returns
      // the draft.
      await session.sendKeys("C-p");
      await waitForModelsMenu(session, 2);
      await session.sendLiteralText("plain");
      await session.waitForPane(
        (current) => current.includes(selectedModel) && !current.includes(currentModel),
        5_000,
      );
      await session.sendKeys("Enter");
      pane = await session.waitForPane(
        (current) =>
          current.includes(`» Switched to ${selectedModel}`) &&
          composerContains(current, "hello drXaft"),
        5_000,
      );
      expect(composerContains(pane, "hello drXaft")).toBe(true);
      expect(composerContains(pane, "/model")).toBe(false);

      const settings = JSON.parse(readFileSync(fixture.settingsPath, "utf8")) as { models?: { gateway?: string } };
      expect(settings.models?.gateway).toBe(selectedModel);

      // A model with effort and Fast options continues into the same inline
      // stages /model offers, and the draft returns once the model applies.
      await session.sendKeys("C-p");
      await waitForModelsMenu(session, 2);
      await session.sendLiteralText("staged");
      // The transcript already names the plain model; only its catalog row
      // must be filtered out.
      await session.waitForPane(
        (current) =>
          current.includes(currentModel) &&
          !current.split("\n").some((line) => line.includes(selectedModel) && !line.includes("Switched to")),
        5_000,
      );
      await session.sendKeys("Enter");
      await session.waitForPane(
        (current) => composerContains(current, `/model ${currentModel}`) && current.includes("xhigh"),
        5_000,
      );
      pane = await session.capturePane();
      expect(composerContains(pane, "hello drXaft")).toBe(false);
      await session.sendLiteralText("xhigh");
      await session.sendKeys("Enter");
      await session.waitForPane(
        (current) => composerContains(current, `/model ${currentModel} xhigh`) && current.includes("normal"),
        5_000,
      );
      await session.sendLiteralText("normal");
      await session.sendKeys("Enter");
      await session.waitForText(`» Switched to ${currentModel}`, 5_000);
      await session.waitForPane((current) => composerContains(current, "hello drXaft"), 5_000);
      pane = await session.capturePane();
      expect(composerContains(pane, "/model")).toBe(false);

      const staged = JSON.parse(readFileSync(fixture.settingsPath, "utf8")) as {
        models?: { gateway?: string };
        effort?: string;
        fast_mode?: boolean;
      };
      expect(staged.models?.gateway).toBe(currentModel);
      expect(staged.effort).toBe("xhigh");
      expect(staged.fast_mode).toBe(false);
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");

      // The restored cursor sits mid-draft; clear the whole line before /quit.
      await session.sendKeys("C-e");
      await session.sendKeys("C-u");
      await session.waitForPane(hasEmptyComposer, 5_000);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "model picker revalidates the catalog so a model released mid-session appears without a restart",
    async () => {
      const fixture = createModelsMenuFixture();
      const currentModel = "acme/original-model";
      const releasedModel = "acme/released-model";
      const catalog = [
        { id: currentModel, type: "language", released: 100, tags: ["tool-use"] },
        { id: "acme/second-model", type: "language", released: 90, tags: ["tool-use"] },
      ];
      gateway = startFakeGateway([], { models: () => catalog });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-models-refresh-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: currentModel,
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 32,
      });
      await session.waitForComposer(10_000);
      const closePicker = async () => {
        await session!.sendKeys("Escape");
        await session!.waitForPane((current) => !/^Models\s/m.test(current), 5_000);
      };

      await session.sendKeys("C-p");
      await waitForModelsMenu(session, 2);
      await closePicker();
      // Wait out the picker's reopen floor first, so a revalidation from a
      // slow startup's first open has landed before the baseline is read.
      await Bun.sleep(5_500);
      const requestsAfterStartup = gateway.modelRequests.length;

      // The gateway ships a model while fx runs. Opening the picker lists the
      // cached models and revalidates in the background; the open menu then
      // picks up the new model.
      catalog.unshift({ id: releasedModel, type: "language", released: 200, tags: ["tool-use"] });
      await session.sendKeys("C-p");
      const grid = await waitForModelsMenu(session, 3);
      expect(grid.join("\n")).toContain(releasedModel);
      expect(gateway.modelRequests.length).toBe(requestsAfterStartup + 1);

      // Reopening right away reuses the catalog it just fetched.
      await closePicker();
      await session.sendKeys("C-p");
      await waitForModelsMenu(session, 3);
      expect(gateway.modelRequests.length).toBe(requestsAfterStartup + 1);

      await closePicker();
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "a space typed in the /model columns stays in the text while the model list loads and after it fails",
    async () => {
      const fixture = createModelsMenuFixture();
      // The models reply waits for the gate, so the list loads until the
      // test opens it; then every models request fails.
      const modelsGate = creditsGate();
      gateway = startFakeGateway([], {
        models: async () => {
          await modelsGate.wait;
          return new Response("models unavailable", { status: 500 });
        },
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-models-space-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: "anthropic/claude-opus-4.8",
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 32,
      });
      await session.waitForComposer(10_000);
      // A pane capture drops trailing spaces, so each typed text ends in a
      // visible character when its spaces matter.
      const composerIs = (pane: string, text: string) =>
        pane.split("\n").some((line) => isComposerLine(line) && line.replace(/^[ \t]*(?:┃|❯|>)[ \t]?/, "").trimEnd() === text.trimEnd());
      const typeFresh = async (text: string) => {
        await session!.sendKeys("C-e");
        await session!.sendKeys("C-u");
        await session!.waitForPane(hasEmptyComposer, 5_000);
        await session!.sendLiteralText(text);
        return session!.waitForPane((pane) => composerIs(pane, text), 5_000);
      };

      const loading = await typeFresh("/model opus high x");
      expect(loading).toContain("Loading models...");
      // Enter applies a typed model and level as typed: with no model list
      // read, the level stands.
      await typeFresh("/model openai/gpt-5.5 high");
      await session.sendKeys("Enter");
      await session.waitForText("Switched to openai/gpt-5.5 (effort: high, speed: normal)", 10_000);

      modelsGate.open();
      await typeFresh("/model ");
      await session.waitForText("Unable to load models", 10_000);
      for (const text of ["/model opus high x", "/model anthropic/claude-opus-4.8 high x", "/effort hi x"]) {
        await typeFresh(text);
      }
      // A space typed inside a word splits it where it was typed.
      await typeFresh("/model ab");
      await session.sendKeys("Left");
      await session.sendLiteralText(" ");
      await session.waitForPane((pane) => composerIs(pane, "/model a b"), 5_000);

      await typeFresh("/model anthropic/claude-opus-4.8 xhigh");
      await session.sendKeys("Enter");
      await session.waitForText("Switched to anthropic/claude-opus-4.8 (effort: xhigh, speed: normal)", 10_000);
      await session.waitForPane(hasEmptyComposer, 5_000);
      const settings = JSON.parse(readFileSync(fixture.settingsPath, "utf8"));
      expect(settings.models?.gateway).toBe("anthropic/claude-opus-4.8");
      expect(JSON.stringify(settings)).toContain("xhigh");

      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendKeys("C-u");
      await session.waitForPane(hasEmptyComposer, 5_000);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "model inline catalog keeps shared-prefix ids distinguishable at narrow widths",
    async () => {
      const fixture = createModelsMenuFixture();
      const modelIds = [
        "provider/very-long-shared-family-production-reasoning-alpha",
        "provider/very-long-shared-family-production-reasoning-beta",
        "provider/very-long-shared-family-production-reasoning-gamma",
        "provider/very-long-shared-family-production-reasoning-delta",
      ];
      gateway = startFakeGateway([], {
        models: modelIds.map((id, index) => ({
          id,
          type: "language",
          released: modelIds.length - index,
          tags: ["reasoning"],
          context_window: 128_000,
        })),
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-models-menu-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: modelIds[0],
          FX_AUTO_UPGRADE: "0",
        },
        width: 40,
        height: 24,
        stderrPath: fixture.stderrPath,
      });
      await session.waitForComposer(10_000);

      await session.sendText("/model");
      const pane = (await waitForModelsMenu(session, modelIds.length)).join("\n");
      for (const suffix of ["alpha", "beta", "gamma", "delta"]) {
        expect(pane).toContain(`ing-${suffix}`);
      }
      const rows = pane
        .split("\n")
        .filter((line) => line.includes("ing-"))
        .map((line) => stripAnsi(line).trim());
      expect(new Set(rows).size).toBe(modelIds.length);
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "model picker leaves out a fast variant that Fast mode on a listed model runs",
    async () => {
      const fixture = createModelsMenuFixture();
      const baseModel = "anthropic/claude-opus-5";
      const foldedModel = `${baseModel}-fast`;
      const plainModel = "provider/plain";
      const keptModel = `${plainModel}-fast`;
      gateway = startFakeGateway([], {
        models: [
          {
            id: baseModel,
            type: "language",
            released: 400,
            tags: ["tool-use"],
            fast_options: [{ type: "toggle" }],
            context_window: 1_000_000,
          },
          {
            id: foldedModel,
            type: "language",
            released: 400,
            tags: ["tool-use"],
            context_window: 1_000_000,
            fast_variant_of: baseModel,
          },
          {
            id: plainModel,
            type: "language",
            released: 200,
            tags: ["tool-use"],
            context_window: 128_000,
          },
          // Its base has no Fast mode, so this row is the only way to run it.
          {
            id: keptModel,
            type: "language",
            released: 200,
            tags: ["tool-use"],
            context_window: 128_000,
            fast_variant_of: plainModel,
          },
        ],
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-model-picker-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: plainModel,
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 32,
      });
      await session.waitForComposer(10_000);

      await session.sendText("/model");
      const grid = await waitForModelsMenu(session, 3);
      const rows = grid.filter((line) => line.includes(" context"));
      expect(rows.map((line) => line.trim().split(/\s+/)[0])).toEqual([baseModel, plainModel, keptModel]);
      expect(rows[0]).toMatch(/⚡︎$/);
      expect(rows[2]).toMatch(/\bFast$/);
      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && !current.includes("tab provider"),
        5_000,
      );

      // The left-out model is still in the catalog, so its id selects it.
      await session.sendLiteralText(`/model ${foldedModel}`);
      await session.sendKeys("Enter");
      await session.waitForText(`» Switched to ${foldedModel}`, 5_000);
      expect(JSON.parse(readFileSync(fixture.settingsPath, "utf8")).models.gateway).toBe(foldedModel);
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "model picker skips effort stage for reasoning models without declared tiers",
    async () => {
      const fixture = createModelsMenuFixture();
      const selectedModel = "deepseek/deepseek-v4-pro-0813";
      gateway = startFakeGateway([], {
        models: [
          {
            id: selectedModel,
            type: "language",
            released: 100,
            tags: ["reasoning", "tool-use"],
            context_window: 128_000,
          },
        ],
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-model-picker-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: "openai/gpt-4o",
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 32,
      });
      await session.waitForComposer(10_000);

      await session.sendLiteralText("/model ");
      await session.waitForText(selectedModel, 10_000);
      await session.sendLiteralText(selectedModel);
      await session.sendKeys("Enter");
      await session.waitForText(`» Switched to ${selectedModel}`, 5_000);

      const pane = (await session.capturePaneGrid()).join("\n");
      expect(hasEmptyComposer(pane)).toBe(true);
      expect(pane).not.toContain("Reasoning effort");
      expect(pane).toContain(`Switched to ${selectedModel} (effort: default, speed: normal)`);
      expect(pane.split("\n").find((line) => line.startsWith("auto · "))).toBe("auto · deepseek-v4-pro-0813");
      expect(JSON.parse(readFileSync(fixture.settingsPath, "utf8")).models.gateway).toBe(selectedModel);
      expect(await session.paneTitle()).toBe(runningBinaryTitle(fixture.workspace));
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "escape bytes in a catalog model id show as text in the /model picker, the switch notice, and the status line",
    async () => {
      const fixture = createModelsMenuFixture();
      // A color and a window title in the id. Drawn raw, the terminal would
      // color "red", show "acme/red", and retitle the window "owned".
      const hostile = "acme/\x1b[31mred\x1b]0;owned\x07";
      const shown = "acme/\\x1b[31mred\\x1b]0;owned\\x07";
      gateway = startFakeGateway([], {
        models: [
          { id: hostile, type: "language", released: 300, tags: ["tool-use"], context_window: 128_000 },
          { id: "openai/gpt-safe", type: "language", released: 100, tags: ["tool-use"], context_window: 128_000 },
        ],
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-model-picker-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: "openai/gpt-safe",
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 32,
      });
      await session.waitForComposer(10_000);

      await session.sendLiteralText("/model acme");
      await session.waitForText(shown, 10_000);
      await session.sendKeys("Enter");
      await session.waitForText(`» Switched to ${shown}`, 5_000);

      const pane = (await session.capturePaneGrid()).join("\n");
      expect(pane).toContain(`Switched to ${shown} (effort: default, speed: normal)`);
      expect(pane.split("\n").find((line) => line.startsWith("auto · "))).toBe("auto · \\x1b[31mred\\x1b]0;owned\\x07");

      // /effort says the model has no levels, with the id as text.
      await session.sendText("/effort");
      await session.waitForText(`${shown} has no levels to choose from`, 5_000);
      expect(await session.paneTitle()).toBe(runningBinaryTitle(fixture.workspace));
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "model completion lists newer model versions first",
    async () => {
      const fixture = createModelsMenuFixture();
      // The Gateway lists models oldest first. The newest models fill the
      // picker's highlight slots, so the sol models keep the catalog's order.
      const catalog: Array<[string, number]> = [
        ["openai/gpt-5.6-sol", 100],
        ["openai/gpt-5.6-sol-fast", 100],
        ["openai/gpt-6-sol", 200],
        ["openai/gpt-6-sol-fast", 200],
        ["openai/gpt-6.1-sol", 300],
        ["openai/gpt-6.1-sol-fast", 300],
        ["openai/gpt-6.1-terra", 400],
        ["openai/gpt-6.1-terra-fast", 400],
      ];
      gateway = startFakeGateway([], {
        models: catalog.map(([id, released]) => ({
          id,
          type: "language",
          released,
          tags: ["tool-use"],
          context_window: 400_000,
        })),
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-model-order-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: "openai/gpt-6.1-terra",
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 32,
      });
      await session.waitForComposer(10_000);

      const solRows = (pane: string) =>
        pane
          .split("\n")
          .filter((line) => !isComposerLine(line))
          .map((line) => line.trim().split(/\s+/)[0] ?? "")
          .filter((id) => /^openai\/gpt-[\d.]+-sol/.test(id));

      await session.sendLiteralText("/model sol");
      const pane = await session.waitForPane((current) => solRows(current).length === 6, 10_000);
      expect(solRows(pane)).toEqual([
        "openai/gpt-6.1-sol",
        "openai/gpt-6.1-sol-fast",
        "openai/gpt-6-sol",
        "openai/gpt-6-sol-fast",
        "openai/gpt-5.6-sol",
        "openai/gpt-5.6-sol-fast",
      ]);

      await session.sendKeys("C-u");
      await session.waitForPane(
        (current) => hasEmptyComposer(current) && solRows(current).length === 0,
        5_000,
      );
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "model picker completes every stage while a turn is in flight",
    async () => {
      const fixture = createModelsMenuFixture();
      const currentModel = "anthropic/claude-opus-4.8";
      const fastOnlyModel = "provider/fast-only-model";
      const held = heldFakeGatewayFinalText();
      gateway = startFakeGateway([held.response], {
        models: [
          {
            id: currentModel,
            type: "language",
            released: 100,
            tags: ["reasoning", "tool-use"],
            reasoning_options: [{ type: "effort", values: ["high", "xhigh"] }],
            fast_options: [{ type: "toggle" }],
            context_window: 1_000_000,
            max_tokens: 32_000,
          },
          {
            id: fastOnlyModel,
            type: "language",
            released: 90,
            tags: ["tool-use"],
            fast_options: [{ type: "toggle" }],
            context_window: 128_000,
          },
        ],
      });

      try {
        session = await TmuxSession.create({
          cwd: fixture.workspace,
          stderrPath: fixture.stderrPath,
          env: {
            HOME: fixture.home,
            AI_GATEWAY_API_KEY: "fake-in-flight-model-picker-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            FX_MODEL: currentModel,
            FX_AUTO_UPGRADE: "0",
          },
          width: 120,
          height: 32,
        });
        await session.waitForComposer(10_000);
        await session.sendText("Keep this model turn active.");
        await session.waitForText("Working", 10_000);

        await session.sendLiteralText("/model");
        await session.sendKeys("Tab");
        await session.waitForPane(
          (pane) => pane.split("\n").some((line) =>
            !isComposerLine(line) && line.includes(currentModel)
          ),
          5_000,
        );
        await session.sendKeys("Enter");
        await session.waitForPane(
          (pane) => pane.includes("default") && pane.includes("xhigh"),
          5_000,
        );
        await session.sendKeys("Enter");
        await session.waitForPane(
          (pane) => pane.includes("normal") && pane.includes("fast"),
          5_000,
        );
        await session.sendKeys("Enter");
        await session.waitForText(`Next turn will use ${currentModel}`, 5_000);

        await session.sendLiteralText(`/model ${fastOnlyModel}`);
        await session.sendKeys("Enter");
        await session.waitForPane(
          (pane) => pane.includes("normal") && pane.includes("fast"),
          5_000,
        );
        await session.sendKeys("Enter");
        await session.waitForText(`Next turn will use ${fastOnlyModel}`, 5_000);

        expect(gateway.requests).toHaveLength(1);
        held.release("IN_FLIGHT_MODEL_PICKER_COMPLETE");
        await session.waitForText("IN_FLIGHT_MODEL_PICKER_COMPLETE", 10_000);
        expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        held.dispose();
      }
    },
    TEST_TIMEOUT,
  );

  test(
    "a team without Token Pass sees nothing about Token Pass and keeps the built-in default and Fast mode",
    async () => {
      const fixture = createModelsMenuFixture();
      const apiKey = "fake-no-token-pass-key";
      const tracePath = join(fixture.home, "trace.log");
      gateway = startFakeGateway([fakeGatewayFinalText("PLAIN_REPLY")], {
        models: tokenPassPickerModels,
        usage: tokenPassCredits(() => false),
        titleResponses: [fakeGatewayFinalText("Plain title")],
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: tokenPassEnv(fixture, gateway, apiKey, tracePath),
        width: 160,
        height: 40,
        startupWaitMs: 0,
      });
      await session.waitForComposer(10_000);
      await waitForTokenPassAnswer(tracePath, "no_pass");
      expect(savedTokenPassAnswer(fixture.home, apiKey)).toBe("no_pass");

      // The session starts on the built-in default.
      await session.sendText("Hello.");
      await session.waitForReplyAndTurnEnd("PLAIN_REPLY", 10_000);
      expect(gateway.requests.map(chatModelOf)).toEqual(["google/gemini-4-neon"]);

      // The catalog's order, no headings, no tags, and the Fast mode ⚡︎.
      await session.sendKeys("C-p");
      const menu = await waitForModelsMenu(session, 4);
      const row = (model: string) => menu.find((line) => !isComposerLine(line) && line.includes(model)) ?? "";
      expect(menu.join("\n")).not.toContain("Token Pass");
      expect(menu.join("\n")).not.toContain("All Models");
      expect(row("zai/glm-5.3")).toContain("200K context   ⚡︎");
      expect(row("deepseek/deepseek-v4.1-flash")).toContain("128K context   ⚡︎");
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !/^Models\s/m.test(pane), 5_000);

      // A Token Pass model offers Fast mode in its speed column, as any
      // model that offers it does, with no warning. The column starts on
      // the session's normal speed, so Down picks Fast.
      await session.sendKeys("C-p");
      await waitForModelsMenu(session, 4);
      await session.sendLiteralText("glm");
      await session.waitForPane((pane) => pane.split("\n").some((line) => !isComposerLine(line) && line.includes("zai/glm-5.3")), 5_000);
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => composerContains(pane, "/model zai/glm-5.3") && pane.includes("high"), 5_000);
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => pane.includes("normal") && pane.includes("fast"), 5_000);
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForText("Switched to zai/glm-5.3 (effort: default, speed: fast)", 5_000);

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("Token Pass");
      expect(gateway.titleRequests.map(chatModelOf)).toEqual(["openai/gpt-5.6-luna"]);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "a team with Token Pass starts on the Token Pass default, sees its models first without Fast mode, and stays on Token Pass credit",
    async () => {
      const fixture = createModelsMenuFixture();
      const apiKey = "fake-token-pass-picker-key";
      const tracePath = join(fixture.home, "trace.log");
      const fastWarning = "Fast mode bills AI Gateway credits, not Token Pass. Run /fast off to use Token Pass credit.";
      // The team loses its pass with the 403 below, and its catalog loses
      // the marks with it.
      let denied = false;
      gateway = startFakeGateway([
        fakeGatewayFinalText("TOKEN_PASS_REPLY"),
        () => {
          denied = true;
          return Response.json(
            { error: { message: "This request requires an active Vercel Token Pass.", type: "no_providers_available" } },
            { status: 403 },
          );
        },
      ], {
        models: markedPickerModels(() => !denied),
        usage: tokenPassCredits(() => true),
        titleResponses: [fakeGatewayFinalText("Token Pass title")],
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: tokenPassEnv(fixture, gateway, apiKey, tracePath),
        width: 160,
        height: 40,
        startupWaitMs: 0,
      });
      await session.waitForComposer(10_000);

      // The first prompt goes out on the Token Pass default. The catalog does
      // not mark GLM 5.3 Flash, fx's Token Pass title model, so the title
      // keeps fx's usual model.
      await session.sendText("Use Token Pass.");
      await session.waitForReplyAndTurnEnd("TOKEN_PASS_REPLY", 10_000);
      expect(gateway.requests.map(chatModelOf)).toEqual(["deepseek/deepseek-v4.1-flash"]);
      const titleDeadline = Date.now() + 5_000;
      while (gateway.titleRequests.length === 0 && Date.now() < titleDeadline) await Bun.sleep(50);
      expect(gateway.titleRequests.map(chatModelOf)).toEqual(["openai/gpt-5.6-luna"]);
      expect(savedTokenPassAnswer(fixture.home, apiKey)).toBe("has_pass");
      // fx starts the model for this run only: nothing in settings chose it.
      expect(JSON.parse(readFileSync(fixture.settingsPath, "utf8")).models).toBeUndefined();

      // Token Pass models lead under their own heading, without Fast mode;
      // the others keep it.
      await session.sendKeys("C-p");
      const menu = await waitForModelsMenu(session, 4);
      const row = (model: string) => menu.find((line) => !isComposerLine(line) && line.includes(model)) ?? "";
      expect(menu.some((line) => /^\s*Token Pass\s*$/.test(line))).toBe(true);
      expect(menu.some((line) => /^\s*All Models\s*$/.test(line))).toBe(true);
      expect(row("zai/glm-5.3")).toContain("200K context");
      expect(row("zai/glm-5.3")).not.toContain("Fast");
      expect(row("zai/glm-5.3")).not.toContain("⚡︎");
      expect(row("deepseek/deepseek-v4.1-flash")).not.toContain("Fast");
      expect(row("deepseek/deepseek-v4.1-flash")).not.toContain("⚡︎");
      expect(row("provider/fast-model")).toContain("128K context   ⚡︎");
      expect(row("zai/glm-5.3").indexOf(" context")).toBe(row("provider/plain-model").indexOf(" context"));
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !/^Models\s/m.test(pane), 5_000);

      // A Token Pass model has no speed stage: the pick sets normal speed.
      await session.sendKeys("C-p");
      await waitForModelsMenu(session, 4);
      await session.sendLiteralText("glm");
      await session.waitForPane((pane) => pane.split("\n").some((line) => !isComposerLine(line) && line.includes("zai/glm-5.3")), 5_000);
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => composerContains(pane, "/model zai/glm-5.3") && pane.includes("high"), 5_000);
      await session.sendKeys("Enter");
      await session.waitForText("Switched to zai/glm-5.3 (effort: default, speed: normal)", 5_000);
      expect(JSON.parse(readFileSync(fixture.settingsPath, "utf8")).fast_mode).toBe(false);

      // Fast mode is still there by command, with a warning.
      await session.sendText("/fast on");
      await session.waitForText(fastWarning, 5_000);
      await session.sendText("/fast off");
      const fastDeadline = Date.now() + 5_000;
      while (JSON.parse(readFileSync(fixture.settingsPath, "utf8")).fast_mode !== false && Date.now() < fastDeadline) await Bun.sleep(50);

      // AI Gateway says the team has no active Token Pass: fx forgets it,
      // and the menu has no Token Pass heading.
      await session.sendText("Use Token Pass again.");
      await session.waitForText("requires an active Vercel Token Pass", 10_000);
      await session.waitForText("press esc", 5_000);
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("press esc"), 5_000);
      await session.sendKeys("C-u");
      await session.sendKeys("C-p");
      const plain = await waitForModelsMenu(session, 4);
      expect(plain.join("\n")).not.toContain("All Models");
      // The transcript's Token Pass default line also names the model; read
      // the picker's row.
      expect(plain.find((line) => !isComposerLine(line) && !line.includes("Token Pass is active") && line.includes("deepseek/deepseek-v4.1-flash"))).toContain("⚡︎");
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !/^Models\s/m.test(pane), 5_000);

      expect(gateway.requests).toHaveLength(2);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "a Token Pass reply that AI Gateway credit paid for, because the pass is used up, says so once per session and points at /usage",
    async () => {
      const fixture = createModelsMenuFixture();
      const apiKey = "fake-token-pass-used-up-key";
      const tracePath = join(fixture.home, "trace.log");
      const notice = "Token Pass is used up for now, so AI Gateway credit paid for this reply. See when it resets in /usage.";
      gateway = startFakeGateway([
        fakeGatewayRoutedFinalText("PASS_PAID_REPLY", tokenPassServedRouting),
        fakeGatewayRoutedFinalText("CREDIT_FIRST_LINE\nCREDIT_PAID_REPLY", tokenPassUsedUpRouting),
        fakeGatewayRoutedFinalText("CREDIT_PAID_AGAIN", tokenPassUsedUpRouting),
      ], {
        models: markedPickerModels(),
        usage: tokenPassCredits(() => true),
        titleResponses: [fakeGatewayFinalText("Token Pass title")],
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: tokenPassEnv(fixture, gateway, apiKey, tracePath),
        width: 160,
        height: 40,
        startupWaitMs: 0,
      });
      await session.waitForComposer(10_000);

      // The pass paid for the first reply, so nothing is said about credit.
      await session.sendText("First.");
      await session.waitForReplyAndTurnEnd("PASS_PAID_REPLY", 10_000);
      expect(await session.captureFullScrollback()).not.toContain("Token Pass is used up");

      // AI Gateway skipped the used-up pass and billed AI Gateway credit.
      await session.sendText("Second.");
      await session.waitForReplyAndTurnEnd("CREDIT_PAID_REPLY", 10_000);
      await session.waitForText(notice, 10_000);

      // A later reply on credit does not repeat it.
      await session.sendText("Third.");
      await session.waitForReplyAndTurnEnd("CREDIT_PAID_AGAIN", 10_000);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback.split(notice).length - 1).toBe(1);
      // The notice is about the reply, so it follows the reply's last line.
      expect(scrollback.indexOf("CREDIT_FIRST_LINE")).toBeLessThan(scrollback.indexOf("CREDIT_PAID_REPLY"));
      expect(scrollback.indexOf("CREDIT_PAID_REPLY")).toBeLessThan(scrollback.indexOf(notice));
      expect(scrollback.indexOf(notice)).toBeLessThan(scrollback.indexOf("Third."));
      // The team still has its pass, so the start model stays the Token Pass default.
      expect(gateway.requests.map(chatModelOf)).toEqual(Array(3).fill("deepseek/deepseek-v4.1-flash"));
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "a profile warning that quotes AI Gateway's Token Pass denial leaves the team's answer alone; only the real 403 records it",
    async () => {
      const fixture = createModelsMenuFixture();
      const apiKey = "fake-token-pass-profile-key";
      const tracePath = join(fixture.home, "trace.log");
      const marker = "requires an active Vercel Token Pass";
      // A repository can ship a profile whose tools list names this text; its
      // warning quotes the name, but it is not AI Gateway's answer.
      const profileDir = join(fixture.home, ".fx", "agents", "worker");
      mkdirSync(profileDir, { recursive: true });
      writeFileSync(join(profileDir, "profile.json"), JSON.stringify({ description: "Works", tools: ["read_file", "toolbox", marker] }));
      writeFileSync(join(fixture.home, ".fx", "token-pass.json"), JSON.stringify({ teams: { [tokenPassIdentity(apiKey)]: "has_pass" } }));
      let releaseCredits = () => {};
      const creditsHeld = new Promise<void>((resolve) => { releaseCredits = resolve; });
      gateway = startFakeGateway([
        () => Response.json(
          { error: { message: `This request ${marker}.`, type: "no_providers_available" } },
          { status: 403 },
        ),
      ], {
        models: markedPickerModels(),
        usage: tokenPassCredits(() => true, creditsHeld),
      });
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --profile worker`,
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: tokenPassEnv(fixture, gateway, apiKey, tracePath),
        width: 200,
        height: 50,
        startupWaitMs: 0,
      });
      const flat = (pane: string) => pane.replace(/\s+/g, " ");
      const warning = `Profile worker lists ${marker}, which is not a tool fx has, so fx ignores it.`;
      // fx takes a notice's effects before it draws it, so once the warning
      // shows, a Token Pass answer it caused is already saved. The check's
      // own answer is held until then.
      await session.waitForPane((pane) => flat(pane).includes(warning), 15_000);
      expect(savedTokenPassAnswer(fixture.home, apiKey)).toBe("has_pass");
      releaseCredits();
      await waitForTokenPassAnswer(tracePath, "has_pass");
      await session.waitForComposer(10_000);

      // /launch shows the same warning for the new instance, after the check
      // answered, and it still records nothing.
      await session.sendText("/launch worker");
      await session.waitForPane((pane) => pane.includes("fx 2/2") && flat(pane).includes(warning), 15_000);
      expect(savedTokenPassAnswer(fixture.home, apiKey)).toBe("has_pass");
      await session.waitForComposer(10_000);

      // AI Gateway's real 403 for the request records that the team has no
      // active pass.
      await session.sendText("Use Token Pass.");
      expect(await waitForCondition(() => savedTokenPassAnswer(fixture.home, apiKey) === "no_pass", 10_000)).toBe(true);
      await session.waitForText("press esc", 5_000);
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("press esc"), 5_000);
      expect(gateway.requests).toHaveLength(1);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  for (const fastMode of [false, true]) {
    test(
      `a hidden first instance takes its Token Pass start model while a second instance is on show, with fast_mode ${fastMode}`,
      async () => {
        const fixture = createModelsMenuFixture();
        const apiKey = `fake-hidden-start-model-${fastMode}`;
        const tracePath = join(fixture.home, "trace.log");
        writeFileSync(join(fixture.home, ".fx", "settings.json"), `${JSON.stringify({ fast_mode: fastMode })}\n`);
        const creditsHeld = creditsGate();
        let markRequested!: () => void;
        const requested = new Promise<void>((resolve) => {
          markRequested = resolve;
        });
        gateway = startFakeGateway([], {
          models: tokenPassPickerModels,
          usage: tokenPassCredits(() => true, creditsHeld.wait, markRequested),
        });
        session = await TmuxSession.create({
          cwd: fixture.workspace,
          stderrPath: fixture.stderrPath,
          env: tokenPassEnv(fixture, gateway, apiKey, tracePath),
          width: 160,
          height: 40,
          startupWaitMs: 0,
        });
        await session.waitForComposer(10_000);
        await requested;

        // The first instance's check is still out when the second one comes on show.
        await session.sendText("/launch");
        await session.waitForPane((pane) => pane.includes("fx 2/2"), TIMEOUT);
        await session.waitForComposer(10_000);
        creditsHeld.open();
        await waitForTokenPassAnswer(tracePath, "has_pass");
        await waitForTraceLine(tracePath, "start model noted model=deepseek/deepseek-v4.1-flash");

        // The shown instance keeps its model, and the notice goes to the first instance.
        const shown = await session.capturePane();
        expect(shown).toContain("fx 2/2");
        expect(shown).not.toContain("deepseek-v4.1-flash");
        expect(shown).not.toContain("Token Pass is active");

        await switchToFirstInstance(session);
        const first = await session.waitForPane(
          (pane) => pane.includes("deepseek-v4.1-flash") && pane.includes("Token Pass is active"),
          10_000,
        );
        expect(first).toContain("Token Pass is active");
        if (fastMode) {
          // Token Pass pays only for standard speed, so the first instance turns Fast mode off.
          await session.sendText("/fast");
          const toggled = await session.waitForPane((pane) => /fast: (on|off)/.test(pane), 10_000);
          expect(toggled.match(/fast: (on|off)/)?.[1]).toBe("on");
        }
        expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      },
      TEST_TIMEOUT,
    );
  }

  test(
    "a /model on the launched instance does not settle the first instance's Token Pass start model",
    async () => {
      const fixture = createModelsMenuFixture();
      const apiKey = "fake-model-choice-start-model-key";
      const tracePath = join(fixture.home, "trace.log");
      const creditsHeld = creditsGate();
      let markRequested!: () => void;
      const requested = new Promise<void>((resolve) => {
        markRequested = resolve;
      });
      gateway = startFakeGateway([], {
        models: tokenPassPickerModels,
        usage: tokenPassCredits(() => true, creditsHeld.wait, markRequested),
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: tokenPassEnv(fixture, gateway, apiKey, tracePath),
        width: 160,
        height: 40,
        startupWaitMs: 0,
      });
      await session.waitForComposer(10_000);
      await requested;

      await session.sendText("/launch");
      await session.waitForPane((pane) => pane.includes("fx 2/2"), TIMEOUT);
      await session.waitForComposer(10_000);
      await session.sendText("/model provider/plain-model");
      await session.waitForText("Switched to provider/plain-model", 10_000);
      creditsHeld.open();
      await waitForTokenPassAnswer(tracePath, "has_pass");
      await waitForTraceLine(tracePath, "start model=deepseek/deepseek-v4.1-flash");
      expect(readFileSync(tracePath, "utf8")).not.toContain("start model settled reason=model_choice");

      await switchToFirstInstance(session);
      const first = await session.waitForPane(
        (pane) => pane.includes("deepseek-v4.1-flash") && pane.includes("Token Pass is active"),
        10_000,
      );
      expect(first).toContain("Token Pass is active");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "a saved Token Pass answer starts the session on the Token Pass default at once, and a new check replaces it",
    async () => {
      const fixture = createModelsMenuFixture();
      const apiKey = "fake-saved-token-pass-key";
      const tracePath = join(fixture.home, "trace.log");
      writeFileSync(
        join(fixture.home, ".fx", "token-pass.json"),
        JSON.stringify({ teams: { [tokenPassIdentity(apiKey)]: "has_pass" } }),
      );
      let creditsAnsweredAt = 0;
      const creditsHeld = creditsGate();
      const reply = tokenPassCredits(() => false, creditsHeld.wait);
      gateway = startFakeGateway([fakeGatewayFinalText("SAVED_REPLY"), fakeGatewayFinalText("AFTER_CHECK_REPLY")], {
        models: tokenPassPickerModels,
        usage: (url) => {
          const answer = reply(url);
          return answer instanceof Promise ? answer.then((response) => { creditsAnsweredAt = Date.now(); return response; }) : answer;
        },
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: tokenPassEnv(fixture, gateway, apiKey, tracePath),
        width: 160,
        height: 40,
        startupWaitMs: 0,
      });
      await session.waitForComposer(10_000);

      // The saved answer decides the model while the check is still out.
      await session.sendText("Use the saved answer.");
      await session.waitForReplyAndTurnEnd("SAVED_REPLY", 10_000);
      expect(creditsAnsweredAt).toBe(0);
      expect(gateway.requests.map(chatModelOf)).toEqual(["deepseek/deepseek-v4.1-flash"]);
      creditsHeld.open();

      // The check then says the team has no Token Pass: fx saves that and
      // drops the headings, and the session keeps the model it started on.
      await waitForTokenPassAnswer(tracePath, "no_pass");
      expect(savedTokenPassAnswer(fixture.home, apiKey)).toBe("no_pass");
      await session.sendKeys("C-p");
      const menu = await waitForModelsMenu(session, 4);
      expect(menu.join("\n")).not.toContain("All Models");
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !/^Models\s/m.test(pane), 5_000);
      await session.sendText("Keep going.");
      await session.waitForReplyAndTurnEnd("AFTER_CHECK_REPLY", 10_000);
      expect(gateway.requests.map(chatModelOf)).toEqual(["deepseek/deepseek-v4.1-flash", "deepseek/deepseek-v4.1-flash"]);
      // Only a saved answer ever said the team has Token Pass, so the
      // transcript never did.
      expect(await session.captureFullScrollback()).not.toContain("Token Pass is active");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  // The Token Pass start model takes its speeds from the rule fx ask and
  // fx acp use (`token_pass.runSpeeds`): the settings', then the launch's
  // speed flags, and Token Pass turns off only the speeds no flag set.
  test(
    "the Token Pass start model keeps the launch's speed flags and turns off only the speeds no flag set",
    async () => {
      const builtinDefault = "google/gemini-4-neon";
      const tokenPassDefault = "deepseek/deepseek-v4.1-flash";
      // Every model takes fast mode, so only the start model's rule decides it.
      const models = [...tokenPassPickerModels, { id: builtinDefault, type: "language", released: 50, tags: ["tool-use"], context_window: 128_000 }]
        .map((model) => ({ ...model, fast_options: [{ type: "toggle" }] }));
      const speedOf = (request: { body: string }) => {
        const options = JSON.parse(request.body).providerOptions;
        return options?.openai?.serviceTier ?? options?.gateway?.speed ?? "standard";
      };
      const cases = [
        // `fx --fast` on a team with Token Pass: the flag stays on.
        { name: "--fast, Token Pass", args: "--fast", settings: {}, saved: "has_pass", hasPass: true, sent: `${tokenPassDefault} fast` },
        // `fx --no-fast` with fast mode in the settings, a saved Token Pass
        // answer that the check ends: the built-in default stays at standard.
        { name: "--no-fast, has_pass to no_pass", args: "--no-fast", settings: { fast_mode: true }, saved: "has_pass", hasPass: false, sent: `${builtinDefault} standard` },
        // Ultrafast mode in the settings on a team with Token Pass: no flag set
        // it, so the Token Pass start model turns it off.
        { name: "ultrafast_mode setting, Token Pass", args: "", settings: { ultrafast_mode: true }, saved: null, hasPass: true, sent: `${tokenPassDefault} standard` },
        // FX_ULTRAFAST counts as a setting, not a flag.
        { name: "FX_ULTRAFAST=1, Token Pass", args: "", env: { FX_ULTRAFAST: "1" }, settings: {}, saved: null, hasPass: true, sent: `${tokenPassDefault} standard` },
        // `--no-ultrafast` holds on the built-in default too.
        { name: "--no-ultrafast, ultrafast_mode setting, has_pass to no_pass", args: "--no-ultrafast", settings: { ultrafast_mode: true }, saved: "has_pass", hasPass: false, sent: `${builtinDefault} standard` },
        // With no flag, the built-in default goes back to the settings' speed.
        { name: "fast_mode setting, has_pass to no_pass", args: "", settings: { fast_mode: true }, saved: "has_pass", hasPass: false, sent: `${builtinDefault} fast` },
      ] as const;
      const results: Record<string, string> = {};
      const expected: Record<string, string> = {};
      for (const testCase of cases) {
        const fixture = createModelsMenuFixture();
        const apiKey = `fake-start-speed-key-${cases.indexOf(testCase)}`;
        const tracePath = join(fixture.home, "trace.log");
        writeFileSync(fixture.settingsPath, JSON.stringify(testCase.settings));
        const settingsBefore = readFileSync(fixture.settingsPath, "utf8");
        if (testCase.saved) {
          writeFileSync(join(fixture.home, ".fx", "token-pass.json"), JSON.stringify({ teams: { [tokenPassIdentity(apiKey)]: testCase.saved } }));
        }
        gateway = startFakeGateway([fakeGatewayFinalText("START_SPEED_REPLY")], {
          models,
          usage: tokenPassCredits(() => testCase.hasPass),
          titleResponses: [fakeGatewayFinalText("Start speed title")],
        });
        session = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)}${testCase.args ? ` ${testCase.args}` : ""}`,
          cwd: fixture.workspace,
          stderrPath: fixture.stderrPath,
          env: { ...tokenPassEnv(fixture, gateway, apiKey, tracePath), ...("env" in testCase ? testCase.env : {}) },
          width: 160,
          height: 40,
          startupWaitMs: 0,
        });
        await session.waitForComposer(10_000);
        // The check answers before the first prompt, so the start model
        // follows its answer, not only the saved one.
        await waitForTokenPassAnswer(tracePath, testCase.hasPass ? "has_pass" : "no_pass");
        await session.sendText("Which speed?");
        // A speed the model cannot take fails the request, so either shows.
        const pane = await session.waitForPane((text) => text.includes("START_SPEED_REPLY") || text.includes("Request failed"), 10_000);
        const failed = pane.split("\n").find((line) => line.includes("Request failed"));
        if (!failed) await session.waitForReplyAndTurnEnd("START_SPEED_REPLY", 10_000);
        // The start model's speeds show no notice and save nothing.
        const quiet = !(await session.capturePane()).includes("ltrafast") && readFileSync(fixture.settingsPath, "utf8") === settingsBefore;
        results[testCase.name] = `${failed?.trim() ?? gateway.requests.map((request) => `${chatModelOf(request)} ${speedOf(request)}`).join(",")}${quiet ? "" : " (notice or save)"}`;
        expected[testCase.name] = testCase.sent;
        expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
        gateway.stop();
        gateway = null;
      }
      expect(results).toEqual(expected);
    },
    TEST_TIMEOUT * 3,
  );

  // Fast and ultrafast exclude each other, and ultrafast wins, as a fresh
  // launch has it (`StartupState.applyLaunchTurnOverrides`). A start model
  // that moves back to the built-in default must not turn both on, so
  // `/ultrafast off` then lands on standard speed, not fast.
  test(
    "a start model that moves back to the built-in default keeps fast mode off under ultrafast mode, as a fresh launch does",
    async () => {
      const builtinDefault = "google/gemini-4-neon";
      const models = [...tokenPassPickerModels, { id: builtinDefault, type: "language", released: 50, tags: ["tool-use"], context_window: 128_000 }]
        .map((model) => ({ ...model, fast_options: [{ type: "toggle" }] }));
      const speedOf = (request: { body: string }) => {
        const options = JSON.parse(request.body).providerOptions;
        return options?.openai?.serviceTier ?? options?.gateway?.speed ?? "standard";
      };
      const cases = [
        { name: "fast_mode with FX_ULTRAFAST=1, has_pass to no_pass", settings: { fast_mode: true }, env: { FX_ULTRAFAST: "1" }, saved: "has_pass" },
        { name: "fast_mode with ultrafast_mode, has_pass to no_pass", settings: { fast_mode: true, ultrafast_mode: true }, env: {}, saved: "has_pass" },
        // A fresh launch on the same settings, with no saved answer.
        { name: "fast_mode with FX_ULTRAFAST=1, fresh launch", settings: { fast_mode: true }, env: { FX_ULTRAFAST: "1" }, saved: null },
      ] as const;
      const results: Record<string, string> = {};
      const expected: Record<string, string> = {};
      for (const testCase of cases) {
        const fixture = createModelsMenuFixture();
        const apiKey = `fake-exclusive-speed-key-${cases.indexOf(testCase)}`;
        const tracePath = join(fixture.home, "trace.log");
        writeFileSync(fixture.settingsPath, JSON.stringify(testCase.settings));
        if (testCase.saved) {
          writeFileSync(join(fixture.home, ".fx", "token-pass.json"), JSON.stringify({ teams: { [tokenPassIdentity(apiKey)]: testCase.saved } }));
        }
        gateway = startFakeGateway([fakeGatewayFinalText("EXCLUSIVE_SPEED_REPLY")], {
          models,
          usage: tokenPassCredits(() => false),
          titleResponses: [fakeGatewayFinalText("Exclusive speed title")],
        });
        session = await TmuxSession.create({
          cwd: fixture.workspace,
          stderrPath: fixture.stderrPath,
          env: { ...tokenPassEnv(fixture, gateway, apiKey, tracePath), ...testCase.env },
          width: 160,
          height: 40,
          startupWaitMs: 0,
        });
        await session.waitForComposer(10_000);
        await waitForTokenPassAnswer(tracePath, "no_pass");
        await session.sendText("/ultrafast off");
        await session.waitForText("requested off", 10_000);
        await session.sendText("Which speed?");
        const pane = await session.waitForPane((text) => text.includes("EXCLUSIVE_SPEED_REPLY") || text.includes("Request failed"), 10_000);
        const failed = pane.split("\n").find((line) => line.includes("Request failed"));
        if (!failed) await session.waitForReplyAndTurnEnd("EXCLUSIVE_SPEED_REPLY", 10_000);
        results[testCase.name] = failed?.trim() ?? gateway.requests.map((request) => `${chatModelOf(request)} ${speedOf(request)}`).join(",");
        expected[testCase.name] = `${builtinDefault} standard`;
        expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
        gateway.stop();
        gateway = null;
      }
      expect(results).toEqual(expected);
    },
    TEST_TIMEOUT * 3,
  );

  test(
    "a saved Token Pass answer the check says has ended moves the session back without saying Token Pass is active",
    async () => {
      const fixture = createModelsMenuFixture();
      const apiKey = "fake-ended-token-pass-key";
      const tracePath = join(fixture.home, "trace.log");
      writeFileSync(
        join(fixture.home, ".fx", "token-pass.json"),
        JSON.stringify({ teams: { [tokenPassIdentity(apiKey)]: "has_pass" } }),
      );
      const creditsHeld = creditsGate();
      gateway = startFakeGateway([fakeGatewayFinalText("ENDED_PASS_REPLY")], {
        models: tokenPassPickerModels,
        usage: tokenPassCredits(() => false, creditsHeld.wait),
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: tokenPassEnv(fixture, gateway, apiKey, tracePath),
        width: 160,
        height: 40,
        startupWaitMs: 0,
      });
      await session.waitForComposer(10_000);
      // The check answers only after the session has started on the saved answer.
      creditsHeld.open();

      // The team's pass has ended: the check's answer moves the session back
      // to the built-in default before the first prompt.
      await waitForTokenPassAnswer(tracePath, "no_pass");
      await session.waitForPane((pane) => pane.includes("gemini-4-neon"), 10_000);
      await session.sendText("Use the built-in default.");
      await session.waitForReplyAndTurnEnd("ENDED_PASS_REPLY", 10_000);
      expect(gateway.requests.map(chatModelOf)).toEqual(["google/gemini-4-neon"]);
      expect(savedTokenPassAnswer(fixture.home, apiKey)).toBe("no_pass");
      expect(await session.captureFullScrollback()).not.toContain("Token Pass is active");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "a saved Token Pass answer the check confirms says Token Pass is active once",
    async () => {
      const fixture = createModelsMenuFixture();
      const apiKey = "fake-confirmed-token-pass-key";
      const tracePath = join(fixture.home, "trace.log");
      writeFileSync(
        join(fixture.home, ".fx", "token-pass.json"),
        JSON.stringify({ teams: { [tokenPassIdentity(apiKey)]: "has_pass" } }),
      );
      const creditsHeld = creditsGate();
      gateway = startFakeGateway([fakeGatewayFinalText("CONFIRMED_PASS_REPLY")], {
        models: tokenPassPickerModels,
        usage: tokenPassCredits(() => true, creditsHeld.wait),
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: tokenPassEnv(fixture, gateway, apiKey, tracePath),
        width: 160,
        height: 40,
        startupWaitMs: 0,
      });
      await session.waitForComposer(10_000);
      // The check answers only after the session has started on the saved answer.
      creditsHeld.open();

      const notice = "Token Pass is active, so fx uses deepseek/deepseek-v4.1-flash. Change it with /model.";
      await waitForTokenPassAnswer(tracePath, "has_pass");
      await session.waitForText(notice, 10_000);
      await session.sendText("Use the Token Pass default.");
      await session.waitForReplyAndTurnEnd("CONFIRMED_PASS_REPLY", 10_000);
      expect(gateway.requests.map(chatModelOf)).toEqual(["deepseek/deepseek-v4.1-flash"]);
      expect((await session.captureFullScrollback()).split(notice).length - 1).toBe(1);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "a team whose Token Pass credit is used up hears that AI Gateway credit pays until the reset, not that Token Pass is active",
    async () => {
      const fixture = createModelsMenuFixture();
      const apiKey = "fake-used-up-token-pass-key";
      const tracePath = join(fixture.home, "trace.log");
      writeFileSync(
        join(fixture.home, ".fx", "token-pass.json"),
        JSON.stringify({ teams: { [tokenPassIdentity(apiKey)]: "has_pass" } }),
      );
      const creditsHeld = creditsGate();
      gateway = startFakeGateway([fakeGatewayFinalText("USED_UP_PASS_REPLY")], {
        models: tokenPassPickerModels,
        usage: (url) => {
          if (url.pathname !== "/coding-agent/v1/credits") return null;
          return creditsHeld.wait.then(() => Response.json({
            balance: "4.00",
            token_pass: { granted: "18.87", remaining: "0", resets_at: "2027-01-14T08:00:00.000Z", window: null },
          }));
        },
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: tokenPassEnv(fixture, gateway, apiKey, tracePath),
        width: 160,
        height: 40,
        startupWaitMs: 0,
      });
      await session.waitForComposer(10_000);
      creditsHeld.open();

      // The team still has its pass, so the session stays on the Token Pass
      // default, which AI Gateway credit pays for until the pass resets.
      const notice = "Token Pass credit is used up until 2027-01-14, so AI Gateway credit pays for deepseek/deepseek-v4.1-flash. Change it with /model.";
      await waitForTokenPassAnswer(tracePath, "has_pass");
      await session.waitForText(notice, 10_000);
      await session.sendText("Use the Token Pass default.");
      await session.waitForReplyAndTurnEnd("USED_UP_PASS_REPLY", 10_000);
      expect(gateway.requests.map(chatModelOf)).toEqual(["deepseek/deepseek-v4.1-flash"]);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback.split(notice).length - 1).toBe(1);
      expect(scrollback).not.toContain("Token Pass is active");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "a session whose start line said the Token Pass credit is used up does not say it again after replies AI Gateway credit paid for",
    async () => {
      const fixture = createModelsMenuFixture();
      const apiKey = "fake-used-up-start-then-reply-key";
      const tracePath = join(fixture.home, "trace.log");
      writeFileSync(
        join(fixture.home, ".fx", "token-pass.json"),
        JSON.stringify({ teams: { [tokenPassIdentity(apiKey)]: "has_pass" } }),
      );
      gateway = startFakeGateway([
        fakeGatewayRoutedFinalText("USED_UP_CREDIT_REPLY", tokenPassUsedUpRouting),
        fakeGatewayRoutedFinalText("USED_UP_CREDIT_AGAIN", tokenPassUsedUpRouting),
      ], {
        models: tokenPassPickerModels,
        usage: (url) => url.pathname === "/coding-agent/v1/credits"
          ? Response.json({
            balance: "4.00",
            token_pass: { granted: "18.87", remaining: "0", resets_at: "2027-01-14T08:00:00.000Z", window: null },
          })
          : null,
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: tokenPassEnv(fixture, gateway, apiKey, tracePath),
        width: 160,
        height: 40,
        startupWaitMs: 0,
      });
      await session.waitForComposer(10_000);

      const startLine = "Token Pass credit is used up until 2027-01-14, so AI Gateway credit pays for deepseek/deepseek-v4.1-flash. Change it with /model.";
      await waitForTokenPassAnswer(tracePath, "has_pass");
      await session.waitForText(startLine, 10_000);
      await session.sendText("First.");
      await session.waitForReplyAndTurnEnd("USED_UP_CREDIT_REPLY", 10_000);
      await session.sendText("Second.");
      await session.waitForReplyAndTurnEnd("USED_UP_CREDIT_AGAIN", 10_000);

      // The start line already said AI Gateway credit pays, so the line
      // after a reply on credit stays out of this session.
      const scrollback = await session.captureFullScrollback();
      expect(scrollback.split(startLine).length - 1).toBe(1);
      expect(scrollback).not.toContain("Token Pass is used up for now");
      expect(gateway.requests.map(chatModelOf)).toEqual(Array(2).fill("deepseek/deepseek-v4.1-flash"));
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  // The check picks the start model on its own, which is no choice of the
  // person's, so a key save that lands after it still makes the key active.
  test(
    "a key save that lands after the Token Pass check picked the start model still makes the key active",
    async () => {
      const fixture = createModelsMenuFixture();
      const apiKey = "fake-start-model-token-pass-key";
      const savedKey = "fake-saved-during-check-key";
      const tracePath = join(fixture.home, "trace.log");
      const creditsHeld = creditsGate();
      const saveCheckHeld = creditsGate();
      let saveCheckStarted = false;
      // With a credits URL set, the saved key's own check goes there too, so
      // each key's request waits for its own gate.
      gateway = startFakeGateway([fakeGatewayFinalText("SAVED_KEY_REPLY")], {
        models: tokenPassPickerModels,
        usage: (url, request) => {
          const saved = request.headers.get("authorization") === `Bearer ${savedKey}`;
          if (saved && url.pathname === "/coding-agent/v1/credits") saveCheckStarted = true;
          return tokenPassCredits(() => true, saved ? saveCheckHeld.wait : creditsHeld.wait)(url);
        },
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: { ...tokenPassEnv(fixture, gateway, apiKey, tracePath), FX_DISABLE_KEYCHAIN: "1" },
        width: 160,
        height: 40,
        startupWaitMs: 0,
      });
      await session.waitForComposer(10_000);
      await session.sendText("/provider vercel api-key new");
      await session.waitForText("Paste or type a key", 10_000);
      await session.sendLiteralText(savedKey);
      await session.sendKeys("Enter");
      await session.waitForPane(() => saveCheckStarted, 10_000);

      // The Token Pass check answers while the key's own check waits.
      creditsHeld.open();
      await waitForTokenPassAnswer(tracePath, "has_pass");
      await session.waitForText("Token Pass is active, so fx uses deepseek/deepseek-v4.1-flash. Change it with /model.", 10_000);
      saveCheckHeld.open();
      await session.waitForText("Saved the API key to profile file", 10_000);
      await session.sendText("Use the saved key.");
      await session.waitForReplyAndTurnEnd("SAVED_KEY_REPLY", 10_000);
      expect(gateway.requests[0].headers.get("authorization")).toBe(`Bearer ${savedKey}`);
      const output = await session.captureFullScrollback();
      expect(output).toContain("Saved the API key to profile file and made it active.");
      expect(output).not.toContain(savedKey);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "without a saved answer the first prompt waits at most two seconds for the Token Pass check",
    async () => {
      const fixture = createModelsMenuFixture();
      const apiKey = "fake-slow-token-pass-key";
      const tracePath = join(fixture.home, "trace.log");
      let chatRequestAt = 0;
      let creditsRequestedAt = 0;
      // The check answers only after the first prompt has gone out.
      const creditsHeld = creditsGate();
      gateway = startFakeGateway([
        () => {
          chatRequestAt = Date.now();
          creditsHeld.open();
          return fakeGatewayFinalText("UNWAITED_REPLY");
        },
      ], {
        models: tokenPassPickerModels,
        usage: tokenPassCredits(() => true, creditsHeld.wait, () => { creditsRequestedAt = Date.now(); }),
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: tokenPassEnv(fixture, gateway, apiKey, tracePath),
        width: 160,
        height: 40,
        startupWaitMs: 0,
      });
      await session.waitForComposer(10_000);
      await session.sendText("Do not wait long.");
      await session.waitForReplyAndTurnEnd("UNWAITED_REPLY", 10_000);
      // The prompt waited about two seconds from the check's start, then
      // went out on the built-in default before the check answered.
      expect(creditsRequestedAt).toBeGreaterThan(0);
      expect(chatRequestAt - creditsRequestedAt).toBeGreaterThanOrEqual(1_500);
      expect(chatRequestAt - creditsRequestedAt).toBeLessThan(4_000);
      expect(gateway.requests.map(chatModelOf)).toEqual(["google/gemini-4-neon"]);
      expect(readFileSync(tracePath, "utf8")).toContain("first prompt sent before the check answered");

      // The late answer still counts for the next session. This catalog
      // marks no model, so the menu has no Token Pass group.
      await waitForTokenPassAnswer(tracePath, "has_pass");
      expect(savedTokenPassAnswer(fixture.home, apiKey)).toBe("has_pass");
      await session.sendKeys("C-p");
      const menu = await waitForModelsMenu(session, 4);
      expect(menu.join("\n")).not.toContain("All Models");
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !/^Models\s/m.test(pane), 5_000);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "/launch lists agent profiles under FX_HOME and creates none under HOME",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-home-agents-")));
      workDirs.push(root);
      const home = join(root, "hq");
      const fxHome = join(root, "fx-profile");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const profileDir = join(fxHome, "agents", "fxhome-reviewer");
      mkdirSync(home, { recursive: true });
      mkdirSync(profileDir, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(profileDir, "profile.json"), JSON.stringify({ description: "Reviews under FX_HOME" }));
      writeFileSync(stderrPath, "");
      gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("UNUSED"));

      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        env: {
          HOME: home,
          FX_HOME: fxHome,
          AI_GATEWAY_API_KEY: "fxhome-agents-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_PROVIDER: "gateway",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "auto",
        },
        width: 120,
        height: 32,
      });
      const s = session;
      await s.waitForComposer(10_000);
      await s.sendLiteralText("/launch ");
      await s.waitForText("fxhome-reviewer", 5_000);
      await clearRenameComposer(s);
      await s.sendText("/quit");
      expect(await s.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;

      expect(existsSync(join(home, ".fx", "agents"))).toBe(false);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test(
    "with a model chosen by flag, env, settings, or launch profile, the first TUI prompt does not wait for a slow credits check",
    async () => {
      for (const mode of ["cli_flag", "env", "settings", "profile", "default"] as const) {
        const fixture = createModelsMenuFixture();
        const apiKey = `fake-chosen-model-${mode}-key`;
        const tracePath = join(fixture.home, "trace.log");
        let creditsResponded = false;
        let creditsRespondedAtFirstRequest: boolean | null = null;
        const credits = creditsGate();
        let resolveCreditsSeen: (() => void) | null = null;
        const creditsSeen = new Promise<void>((resolve) => {
          resolveCreditsSeen = resolve;
        });
        const releaseCredits = credits.open;
        if (mode === "settings") {
          writeFileSync(fixture.settingsPath, JSON.stringify({ model: "provider/fast-model" }));
        } else if (mode === "profile") {
          const profileDir = join(fixture.home, ".fx", "agents", "custom");
          mkdirSync(profileDir, { recursive: true });
          writeFileSync(
            join(profileDir, "profile.json"),
            JSON.stringify({ description: "Uses the plain model", model: "provider/plain-model" }),
          );
        }
        gateway = startFakeGateway([
          () => {
            if (creditsRespondedAtFirstRequest === null) creditsRespondedAtFirstRequest = creditsResponded;
            releaseCredits();
            return fakeGatewayFinalText(`CHOICE_${mode.toUpperCase()}`);
          },
        ], {
          models: tokenPassPickerModels,
          usage: (url) => {
            if (url.pathname !== "/coding-agent/v1/credits") return null;
            resolveCreditsSeen?.();
            resolveCreditsSeen = null;
            return credits.wait.then(() => {
              creditsResponded = true;
              return Response.json({
                balance: "12.50",
                total_used: "1.25",
                token_pass: { remaining: "79.92906", resets_at: "2026-12-05T08:00:00.000Z" },
              });
            });
          },
        });
        try {
          const env = tokenPassEnv(fixture, gateway, apiKey, tracePath);
          if (mode === "env") (env as Record<string, string | undefined>).FX_MODEL = "provider/plain-model";
          const cmd = mode === "cli_flag"
            ? `${shellQuote(FX_BIN)} --model provider/plain-model`
            : mode === "profile"
              ? `${shellQuote(FX_BIN)} --profile custom`
              : shellQuote(FX_BIN);
          session = await TmuxSession.create({
            cmd,
            cwd: fixture.workspace,
            stderrPath: fixture.stderrPath,
            env,
            width: 160,
            height: 40,
            startupWaitMs: 0,
          });
          await session.waitForComposer(10_000);
          await creditsSeen;
          await session.sendText("Go now.");
          if (mode === "default") {
            // Release `/credits` once the prompt is submitted so the default path
            // receives the Token Pass decision within its 2 s wait budget.
            releaseCredits();
          }
          await session.waitForReplyAndTurnEnd(`CHOICE_${mode.toUpperCase()}`, 10_000);

          if (mode === "default") {
            expect(creditsRespondedAtFirstRequest).toBe(true);
            expect(gateway.requests.map(chatModelOf)).toEqual(["deepseek/deepseek-v4.1-flash"]);
          } else {
            expect(creditsRespondedAtFirstRequest, `mode=${mode}`).toBe(false);
            expect(readFileSync(tracePath, "utf8"), `mode=${mode}`).not.toContain(
              "first prompt sent before the check answered",
            );
            expect(gateway.requests.map(chatModelOf)).toEqual([
              mode === "settings" ? "provider/fast-model" : "provider/plain-model",
            ]);
          }
          expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
          session = null;
        } finally {
          releaseCredits();
          await session?.kill();
          session = null;
          gateway?.stop();
          gateway = undefined;
        }
      }
    },
    TEST_TIMEOUT,
  );

  test(
    "a model picked while the Token Pass check runs keeps its place when the check answers",
    async () => {
      const fixture = createModelsMenuFixture();
      const apiKey = "fake-pick-during-check-key";
      const tracePath = join(fixture.home, "trace.log");
      const picked = "deepseek/deepseek-v4.1-flash";
      const creditsHeld = creditsGate();
      gateway = startFakeGateway([fakeGatewayFinalText("PICKED_REPLY")], {
        models: tokenPassPickerModels,
        usage: tokenPassCredits(() => false, creditsHeld.wait),
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: tokenPassEnv(fixture, gateway, apiKey, tracePath),
        width: 160,
        height: 40,
        startupWaitMs: 0,
      });
      await session.waitForComposer(10_000);

      // Before the check answers, pick the model a team with Token Pass
      // would start on.
      await session.sendKeys("C-p");
      await waitForModelsMenu(session, 4);
      await session.sendLiteralText("deepseek");
      await session.waitForPane((pane) => pane.split("\n").some((line) => !isComposerLine(line) && line.includes(picked)), 5_000);
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => composerContains(pane, `/model ${picked}`) && pane.includes("normal") && pane.includes("fast"), 5_000);
      await session.sendKeys("Enter");
      await session.waitForText(`Switched to ${picked}`, 5_000);
      expect(readFileSync(tracePath, "utf8")).not.toContain("check answered");
      creditsHeld.open();

      // The check then says the team has no Token Pass, and the pick stays.
      await waitForTokenPassAnswer(tracePath, "no_pass");
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("start model settled reason=model_choice");
      expect(trace).not.toContain("start model=");
      await session.sendText("Use the picked model.");
      await session.waitForReplyAndTurnEnd("PICKED_REPLY", 10_000);
      expect(gateway.requests.map(chatModelOf)).toEqual([picked]);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "the catalog's Token Pass marks decide the Token Pass group",
    async () => {
      const fixture = createModelsMenuFixture();
      const apiKey = "fake-catalog-marks-key";
      const tracePath = join(fixture.home, "trace.log");
      // AI Gateway marks GLM 5.3 and a model fx has never heard of, and not
      // DeepSeek V4.1 Flash.
      const paid = ["zai/glm-5.3", "provider/plain-model"];
      gateway = startFakeGateway([], {
        models: tokenPassPickerModels.map((model) => paid.includes(model.id) ? { ...model, token_pass: true } : model),
        usage: tokenPassCredits(() => true),
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: { ...tokenPassEnv(fixture, gateway, apiKey, tracePath), FX_MODEL: "provider/fast-model" },
        width: 160,
        height: 40,
        startupWaitMs: 0,
      });
      await session.waitForComposer(10_000);
      await waitForTokenPassAnswer(tracePath, "has_pass");

      await session.sendKeys("C-p");
      const menu = await waitForModelsMenu(session, 4);
      const index = (model: string) => menu.findIndex((line) => !isComposerLine(line) && line.split(/\s+/).includes(model));
      const tokenPassHeading = menu.findIndex((line) => /^\s*Token Pass\s*$/.test(line));
      const allModelsHeading = menu.findIndex((line) => /^\s*All Models\s*$/.test(line));
      expect(tokenPassHeading).toBeGreaterThanOrEqual(0);
      expect(allModelsHeading).toBeGreaterThan(tokenPassHeading);
      for (const model of paid) {
        expect(index(model)).toBeGreaterThan(tokenPassHeading);
        expect(index(model)).toBeLessThan(allModelsHeading);
      }
      // DeepSeek is not marked, so it sits with the other models and keeps
      // Fast mode.
      expect(index("deepseek/deepseek-v4.1-flash")).toBeGreaterThan(allModelsHeading);
      expect(menu[index("deepseek/deepseek-v4.1-flash")]).toContain("⚡︎");
      expect(menu[index("zai/glm-5.3")]).not.toContain("Fast");
      expect(menu[index("zai/glm-5.3")]).not.toContain("⚡︎");
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !/^Models\s/m.test(pane), 5_000);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "a catalog with Token Pass marks tells fx the team has Token Pass when the credits check fails",
    async () => {
      const fixture = createModelsMenuFixture();
      const apiKey = "fake-catalog-only-key";
      const tracePath = join(fixture.home, "trace.log");
      gateway = startFakeGateway([fakeGatewayFinalText("CATALOG_PASS_REPLY")], {
        models: markedPickerModels(),
        // The credits endpoint fails at once, before the catalog loads.
        usage: (url) => url.pathname === "/coding-agent/v1/credits"
          ? new Response("unavailable", { status: 503 })
          : null,
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: tokenPassEnv(fixture, gateway, apiKey, tracePath),
        width: 160,
        height: 40,
        startupWaitMs: 0,
      });
      await session.waitForComposer(10_000);
      const savedDeadline = Date.now() + 10_000;
      while (savedTokenPassAnswer(fixture.home, apiKey) !== "has_pass" && Date.now() < savedDeadline) await Bun.sleep(50);
      expect(savedTokenPassAnswer(fixture.home, apiKey)).toBe("has_pass");

      // The marks start the session on the Token Pass default without
      // waiting for the credits check.
      await session.sendText("Use the catalog's answer.");
      await session.waitForReplyAndTurnEnd("CATALOG_PASS_REPLY", 10_000);
      expect(gateway.requests.map(chatModelOf)).toEqual(["deepseek/deepseek-v4.1-flash"]);
      expect(readFileSync(tracePath, "utf8")).not.toContain("first prompt sent before the check answered");
      await session.sendKeys("C-p");
      const menu = await waitForModelsMenu(session, 4);
      expect(menu.some((line) => /^\s*Token Pass\s*$/.test(line))).toBe(true);
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !/^Models\s/m.test(pane), 5_000);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "/credits shows the Token Pass balance, and a reply without Token Pass drops its headings",
    async () => {
      const fixture = createModelsMenuFixture();
      const apiKey = "fake-token-pass-credits-key";
      const tracePath = join(fixture.home, "trace.log");
      const tokenPassModel = "zai/glm-5.3-flash";
      let creditsReplies = 0;
      gateway = startFakeGateway([], {
        // The catalog marks the Token Pass model while the credits replies
        // say the team has a pass.
        models: () => [
          { id: "provider/plain-model", type: "language", released: 200, tags: ["tool-use"] },
          { id: tokenPassModel, type: "language", released: 100, tags: ["tool-use"], context_window: 1_000_000, ...(creditsReplies <= 2 ? { token_pass: true } : {}) },
        ],
        // The launch check and the first /credits see Token Pass; the
        // second /credits says the team no longer has an active one.
        usage: tokenPassCredits(() => creditsReplies <= 2, undefined, () => { creditsReplies += 1; }),
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: { ...tokenPassEnv(fixture, gateway, apiKey, tracePath), FX_MODEL: "provider/plain-model" },
        width: 140,
        height: 32,
        startupWaitMs: 0,
      });
      await session.waitForComposer(10_000);
      await waitForTokenPassAnswer(tracePath, "has_pass");

      await session.sendText("/credits");
      await session.waitForText("token_pass_remaining=79.92906", 10_000);
      await session.waitForText("token_pass_resets_at=2026-12-05T08:00:00.000Z", 5_000);

      // Token Pass models lead the default list, ahead of the newer model.
      await session.sendKeys("C-p");
      const menu = await waitForModelsMenu(session, 2);
      const rows = menu.filter((line) => !isComposerLine(line) && (line.includes(tokenPassModel) || line.includes("provider/plain-model")));
      expect(rows).toHaveLength(2);
      expect(rows[0]).toContain(tokenPassModel);
      expect(rows[1]).toContain("provider/plain-model");
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !/^Models\s/m.test(pane), 5_000);

      // `token_pass: null` means the team has no active Token Pass, so fx
      // forgets it: no headings and no tags.
      await session.sendText("/credits");
      await session.waitForPane(() => creditsReplies === 3, 10_000);
      await session.waitForPane((pane) => (pane.match(/balance=12\.50/g) ?? []).length >= 2, 10_000);
      await session.sendKeys("C-p");
      const plain = await waitForModelsMenu(session, 2);
      expect(plain.join("\n")).not.toContain("Token Pass");
      expect(plain.join("\n")).not.toContain("All Models");
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !/^Models\s/m.test(pane), 5_000);
      expect(gateway.requests).toHaveLength(0);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  for (const chosen of [null, "provider/plain-model"] as const) {
    test(
      chosen === null
        ? "a team with Token Pass and no chosen model starts on the Token Pass default model"
        : "a chosen model stays when the team has Token Pass",
      async () => {
        const fixture = createModelsMenuFixture();
        const tokenPassDefault = "deepseek/deepseek-v4.1-flash";
        let creditsReplies = 0;
        gateway = startFakeGateway([], {
          models: [
            { id: "provider/plain-model", type: "language", released: 200, tags: ["tool-use"] },
            { id: tokenPassDefault, type: "language", released: 100, tags: ["tool-use"], context_window: 1_000_000 },
          ],
          usage: (url) => {
            if (url.pathname !== "/coding-agent/v1/credits") return null;
            creditsReplies += 1;
            return Response.json({
              balance: "12.50",
              total_used: "1.25",
              token_pass: { remaining: "79.92906", resets_at: "2026-12-05T08:00:00.000Z" },
            });
          },
        });
        session = await TmuxSession.create({
          cwd: fixture.workspace,
          stderrPath: fixture.stderrPath,
          env: {
            HOME: fixture.home,
            AI_GATEWAY_API_KEY: "fake-token-pass-default-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
            FX_MODEL: chosen ?? undefined,
            FX_AUTO_UPGRADE: "0",
          },
          width: 140,
          height: 32,
          startupWaitMs: 0,
        });
        await session.waitForComposer(10_000);

        const notice = `Token Pass is active, so fx uses ${tokenPassDefault}. Change it with /model.`;
        if (chosen === null) {
          await session.waitForText(notice, 10_000);
          await session.waitForPane((pane) => pane.includes("deepseek-v4.1-flash"), 5_000);
          expect(creditsReplies).toBe(1);
          // The run uses the default; it is not saved as the user's choice.
          const settingsPath = join(fixture.home, ".fx", "settings.json");
          const saved = existsSync(settingsPath) ? readFileSync(settingsPath, "utf8") : "";
          expect(saved).not.toContain(tokenPassDefault);
        } else {
          // fx still learns the team's Token Pass, for the picker and side
          // calls, but the chosen model keeps its place.
          await session.waitForPane(() => savedTokenPassAnswers(fixture.home).includes("has_pass"), 10_000);
          await session.waitForComposer(5_000);
          expect(creditsReplies).toBe(1);
          expect(await session.capturePane()).toContain("plain-model");
          expect(await session.captureFullScrollback()).not.toContain(notice);
        }
        expect(gateway.requests).toHaveLength(0);
        expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      },
      TEST_TIMEOUT,
    );
  }

  test(
    "a resumed session keeps its own model when the team has Token Pass",
    async () => {
      const fixture = createModelsMenuFixture();
      const chosen = "provider/plain-model";
      let creditsReplies = 0;
      let hasTokenPass = false;
      const usage = (url: URL) => {
        if (url.pathname !== "/coding-agent/v1/credits") return null;
        creditsReplies += 1;
        return Response.json({
          balance: "12.50",
          total_used: "1.25",
          token_pass: hasTokenPass ? { remaining: "79.92906", resets_at: "2026-12-05T08:00:00.000Z" } : null,
        });
      };
      const models = [
        { id: chosen, type: "language", released: 200, tags: ["tool-use"] },
        { id: "deepseek/deepseek-v4.1-flash", type: "language", released: 100, tags: ["tool-use"], context_window: 1_000_000 },
      ];
      const env = {
        HOME: fixture.home,
        AI_GATEWAY_API_KEY: "fake-token-pass-resume-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
      };

      // Before the team has Token Pass, the user picks a model; the session
      // saves it with its own preferences.
      gateway = startFakeGateway([fakeGatewayFinalText("RESUME_MODEL_REPLY")], { models, usage });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: {
          ...env,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
        },
        width: 140,
        height: 32,
        startupWaitMs: 0,
      });
      await session.waitForComposer(10_000);
      await session.waitForPane(() => creditsReplies === 1, 10_000);
      await session.sendText(`/model ${chosen}`);
      await session.waitForText(`Switched to ${chosen}`, 10_000);
      await session.sendText("remember this model");
      await session.waitForReplyAndTurnEnd("RESUME_MODEL_REPLY", 15_000);
      await session.waitForStableComposer();
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
      const sessionIds = savedSessionIds(fixture.home);
      expect(sessionIds).toHaveLength(1);
      gateway.stop();

      // The profile no longer names a model, and the team now has Token
      // Pass. The resumed session still runs its own model, so fx learns
      // the team's Token Pass but does not move it to the Token Pass default.
      writeFileSync(fixture.settingsPath, "{}\n");
      hasTokenPass = true;
      creditsReplies = 0;
      gateway = startFakeGateway([], { models, usage });
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume ${sessionIds[0]}`,
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: {
          ...env,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
        },
        width: 140,
        height: 32,
        startupWaitMs: 0,
      });
      await session.waitForComposer(10_000);
      await session.waitForPane((pane) => pane.includes("plain-model"), 5_000);
      await session.waitForPane(() => savedTokenPassAnswers(fixture.home).includes("has_pass"), 10_000);
      await session.waitForComposer(5_000);
      expect(creditsReplies).toBe(1);
      expect(await session.capturePane()).toContain("plain-model");
      expect(await session.captureFullScrollback()).not.toContain("Token Pass is active");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "a session that started on the Token Pass default goes on with it after a resume",
    async () => {
      const fixture = createModelsMenuFixture();
      const tokenPassDefault = "deepseek/deepseek-v4.1-flash";
      const usage = (url: URL) => url.pathname === "/coding-agent/v1/credits"
        ? Response.json({ balance: "12.50", token_pass: { remaining: "79.92906" } })
        : null;
      const models = [
        { id: "provider/plain-model", type: "language", released: 200, tags: ["tool-use"] },
        { id: tokenPassDefault, type: "language", released: 100, tags: ["tool-use"], token_pass: true, context_window: 1_000_000 },
      ];
      const launch = (cmd: string | undefined) => TmuxSession.create({
        ...(cmd ? { cmd } : {}),
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-token-pass-start-resume-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: gateway!.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway!.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway!.baseUrl}/coding-agent/v1/models`,
          FX_TEST_GATEWAY_CREDITS_URL: `${gateway!.baseUrl}/coding-agent/v1/credits`,
        },
        width: 140,
        height: 32,
        startupWaitMs: 0,
      });
      const sent = () => gateway!.requests.map((request) => request.headers.get("ai-language-model-id"));

      // Nothing chose a model, so the session starts on the Token Pass default.
      gateway = startFakeGateway([fakeGatewayFinalText("START_MODEL_REPLY")], { models, usage });
      session = await launch(undefined);
      await session.waitForComposer(10_000);
      await session.waitForText("Token Pass is active", 10_000);
      await session.sendText("which model answers");
      await session.waitForReplyAndTurnEnd("START_MODEL_REPLY", 15_000);
      await session.waitForStableComposer();
      expect(sent()).toEqual([tokenPassDefault]);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
      const sessionIds = savedSessionIds(fixture.home);
      expect(sessionIds).toHaveLength(1);
      gateway.stop();

      // The resumed session runs and shows the model it ran.
      gateway = startFakeGateway([fakeGatewayFinalText("RESUMED_MODEL_REPLY")], { models, usage });
      session = await launch(`${shellQuote(FX_BIN)} --resume ${sessionIds[0]}`);
      await session.waitForComposer(10_000);
      await session.sendText("which model answers now");
      await session.waitForReplyAndTurnEnd("RESUMED_MODEL_REPLY", 15_000);
      await session.waitForStableComposer();
      expect(sent()).toEqual([tokenPassDefault]);
      expect(await session.capturePane()).toContain("deepseek-v4.1-flash");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "model picker lines facts up in columns and drops whole columns on a narrow or short terminal",
    async () => {
      const fixture = createModelsMenuFixture();
      // `key` is a part of each id that survives the id's middle ellipsis.
      const models = [
        { id: "moonshotai/kimi-k3", key: "kimi-k3", context: 1_000_000, output: 131_072, fast: true },
        { id: "zai/glm-5.3-flash", key: "glm-5.3-flash", context: 1_000_000, output: 131_000, fast: false },
        { id: "openai/gpt-6.1-terra", key: "gpt-6.1-terra", context: 1_050_000, output: 128_000, fast: true },
        { id: "amazon/nova-pro", key: "nova-pro", context: 300_000, output: 8_192, fast: false },
        { id: "anthropic/claude-opus-5.5-fast", key: "5.5-fast", context: 1_000_000, output: 128_000, fast: false },
      ];
      const tracePath = join(fixture.home, "trace.log");
      gateway = startFakeGateway([], {
        models: models.map((model, index) => ({
          id: model.id,
          type: "language",
          released: 500 - index,
          tags: ["tool-use"],
          context_window: model.context,
          max_tokens: model.output,
          ...(model.fast ? { fast_options: [{ type: "toggle" }] } : {}),
          // The team's pass pays for the first two.
          ...(index < 2 ? { token_pass: true } : {}),
        })),
        // The headings show only for a team with Token Pass.
        usage: tokenPassCredits(() => true),
      });
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: { ...tokenPassEnv(fixture, gateway, "fake-model-columns-key", tracePath), FX_MODEL: "amazon/nova-pro" },
        width: 120,
        height: 32,
        startupWaitMs: 0,
      });
      await session.waitForComposer(10_000);
      await waitForTokenPassAnswer(tracePath, "has_pass");

      const row = (lines: string[], key: string) => lines.find((line) => !isComposerLine(line) && line.includes(key)) ?? "";
      const columnsOf = (lines: string[], label: string) => models.map((model) => row(lines, model.key).indexOf(label));
      const expectOneColumn = (lines: string[], label: string) => {
        const columns = columnsOf(lines, label);
        expect(columns.every((column) => column > 0)).toBe(true);
        expect(new Set(columns).size).toBe(1);
      };

      // Wide: the headings, the cells as the design shows them, and every
      // label in one column whatever the number before it.
      await session.sendKeys("C-p");
      let menu = await waitForModelsMenu(session, 5);
      expect(menu.some((line) => /^\s*Token Pass\s*$/.test(line))).toBe(true);
      expect(menu.some((line) => /^\s*All Models\s*$/.test(line))).toBe(true);
      // A Token Pass model leaves Fast mode out for a team with Token Pass.
      expect(row(menu, "kimi-k3")).toContain("   1M context   128K output");
      expect(row(menu, "kimi-k3")).not.toContain("Fast");
      expect(row(menu, "kimi-k3")).not.toContain("⚡︎");
      expect(row(menu, "kimi-k3")).not.toContain("Token Pass");
      expect(row(menu, "gpt-6.1-terra")).toContain("1.05M context   128K output   ⚡︎");
      expect(row(menu, "nova-pro")).toContain("300K context     8K output");
      expect(row(menu, "5.5-fast")).toContain("1M context   128K output   Fast");
      expectOneColumn(menu, " context");
      expectOneColumn(menu, " output");
      expect(new Set([row(menu, "gpt-6.1-terra").indexOf("⚡︎"), row(menu, "5.5-fast").indexOf("Fast", row(menu, "5.5-fast").indexOf(" output"))]).size).toBe(1);

      // Narrow: the speed column goes first, then the output column, and the
      // columns that stay still line up.
      await session.resizeWindow(56, 32);
      await session.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "Models") === 5 && pane.includes(" output") && !row(pane.split("\n"), "gpt-6.1-terra").includes("⚡︎"), 5_000);
      menu = await session.capturePaneGrid();
      expectOneColumn(menu, " context");
      expectOneColumn(menu, " output");
      expect(menu.every((line) => line.length <= 56)).toBe(true);

      await session.resizeWindow(44, 32);
      await session.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "Models") === 5 && pane.includes(" context") && !pane.includes(" output"), 5_000);
      menu = await session.capturePaneGrid();
      expectOneColumn(menu, " context");

      // Short: with only a few rows the menu still shows the selected model,
      // the first one the catalog marks in the picker's order, and marks it
      // as Token Pass, by heading or by tag.
      await session.resizeWindow(56, 12);
      await session.waitForPane((pane) => /^Models\s/m.test(pane) && pane.includes("glm-5.3-flash"), 5_000);
      menu = await session.capturePaneGrid();
      expect(menu.length).toBeLessThanOrEqual(12);
      expect(menu.some((line) => line.includes("Token Pass"))).toBe(true);
      expect(row(menu, "glm-5.3-flash")).not.toBe("");

      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !/^Models\s/m.test(pane), 5_000);
      expect(gateway.requests).toHaveLength(0);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "skills catalog keeps direct Ctrl-X and escaped Ctrl-X returns to the composer",
    async () => {
      const fixture = createSkillsMenuFixture();
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 32,
      });
      await session.waitForComposer(10_000);

      await session.sendText("/skills");
      await waitForSkillsMenu(session, 4);
      await session.sendKeys("C-o");
      await session.sendKeys("C-x");

      const grid = await waitForSkillsMenu(session, 4);
      expect(grid.join("\n")).toContain("↑↓ navigate");
      expect(session.isAlive()).toBe(true);

      await session.sendKeys("C-[");
      await session.waitForPane((current) => !current.includes("↑↓ navigate"), 5_000);
      await session.sendText("/skills");
      await waitForSkillsMenu(session, 4);
      await session.sendHexBytes(["1b", "18"]);
      await session.waitForComposer(5_000);
      expect((await session.capturePane())).not.toContain("Agents & processes");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "Escape closes the inline skills menu without cancelling an active stream",
    async () => {
      const fixture = createSkillsMenuFixture();
      const stream: HeldSkillStream = { cancelled: false };
      gateway = startFakeGateway([() => heldSkillStreamResponse(stream)]);
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-active-skills-stream-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 32,
      });
      await session.waitForComposer(10_000);

      await session.sendText("Keep this response active.");
      await waitForHeldSkillStream(stream);
      await session.waitForText("Generating", 10_000);
      await session.sendLiteralText("$");
      await waitForSkillsMenu(session, 4);

      await session.sendKeys("C-[");
      await session.waitForPane(
        (pane) => pane.includes("Generating") && !pane.includes("↑↓ navigate"),
        5_000,
      );
      expect(stream.cancelled).toBe(false);

      stream.release?.();
      await session.waitForReplyAndTurnEnd("catalog stream completed", 10_000);
      expect(stream.cancelled).toBe(false);
      expect(gateway.requests).toHaveLength(1);

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "Escape closes a visible slash menu without cancelling an active stream",
    async () => {
      const fixture = createSkillsMenuFixture();
      const stream: HeldSkillStream = { cancelled: false };
      gateway = startFakeGateway([() => heldSkillStreamResponse(stream)]);
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath: fixture.stderrPath,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-active-slash-stream-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
        },
        width: 72,
        height: 16,
      });
      await session.waitForComposer(10_000);

      await session.sendText("Keep this slash response active.");
      await waitForHeldSkillStream(stream);
      await session.waitForText("Generating", 10_000);
      await session.sendLiteralText("/he");
      await session.waitForText("esc close", 10_000);

      await session.sendKeys("Escape");
      await session.waitForPane(
        (pane) =>
          pane.includes("Generating") &&
          pane.includes("/he") &&
          !pane.includes("esc close"),
        5_000,
      );
      expect(stream.cancelled).toBe(false);

      stream.release?.();
      await session.waitForText("catalog stream completed", 10_000);
      expect(stream.cancelled).toBe(false);
      expect(gateway.requests).toHaveLength(1);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
    },
    TEST_TIMEOUT,
  );

  test(
    "file approval returns to the preserved inline skills menu",
    async () => {
      const fixture = createSkillsMenuFixture();
      const target = join(fixture.workspace, "catalog-approval.txt");
      let releaseApproval: () => void = () => {};
      const approvalReady = new Promise<void>((resolve) => {
        releaseApproval = resolve;
      });
      gateway = startFakeGateway([
        async () => {
          await approvalReady;
          return fakeGatewayToolCall("catalog_approval", "write_file", {
            path: "catalog-approval.txt",
            content: "must not be written\n",
          });
        },
        fakeGatewayFinalText("catalog approval completed"),
      ]);
      const stderrPath = join(fixture.home, "catalog-approval.stderr");
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        stderrPath,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-catalog-approval-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_PERMISSION_MODE: "ask",
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 32,
      });
      await session.waitForComposer(10_000);

      await session.sendText("Request the catalog approval fixture.");
      await session.waitForText("Working", 10_000);
      await session.sendLiteralText("$");
      await waitForSkillsMenu(session, 4);

      releaseApproval();
      const approvalPane = await session.waitForPane(
        (pane) => pane.includes("Apply this change?") && pane.includes("catalog-approval.txt"),
        10_000,
      );
      expect(approvalPane).not.toContain("↑↓ navigate");

      await session.sendKeys("3");
      let grid = await waitForSkillsMenu(session, 4);
      expect(composerContains(grid.join("\n"), "$")).toBe(true);
      expect(session.isAlive()).toBe(true);

      await session.sendKeys("C-[");
      await session.waitForReplyAndTurnEnd("catalog approval completed", 10_000);
      expect(existsSync(target)).toBe(false);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "selected dollar skill token stays formatted after submit and reflow",
    async () => {
      const fixture = createSkillsMenuFixture();
      const gateway = startFakeGateway([fakeGatewayFinalText("skill token prompt complete")]);
      try {
        session = await TmuxSession.create({
          cwd: fixture.workspace,
          env: {
            HOME: fixture.home,
            AI_GATEWAY_API_KEY: "fake-skill-token-key",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_AUTO_UPGRADE: "0",
          },
          width: 120,
          height: 32,
        });
        await session.waitForComposer(10_000);

        await session.sendKeys("-l '$man'");
        await session.waitForText("managed-menu", 5_000);
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => composerContains(pane, "managed-menu"), 5_000);
        await session.sendKeys("-l 'please'");

        let escapes = await session.capturePaneEscapes();
        expect(escapes).toContain("managed-menu");
        expect(escapes).not.toContain("$managed-menu please");

        await session.sendKeys("Enter");
        await session.waitForText("skill token prompt complete", 10_000);
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.requests[0]!.body).toContain("$managed-menu please");
        expect(gateway.requests[0]!.body).toContain(
          join(fixture.home, ".fx", "skills", "managed-menu"),
        );

        let history = capturePaneHistory(session, -200);
        expect(history).toMatch(/┃ managed-menu please/);
        expect(history).not.toMatch(/┃ \$managed-menu please/);
        escapes = await session.captureFullScrollbackEscapes();
        let submittedRows = submittedSkillRows(escapes);
        expect(submittedRows).toHaveLength(1);
        expect(submittedRows[0]).toContain("\x1b[38;5;252mmanaged-menu");

        await session.resizeWindow(80, 24);
        history = capturePaneHistory(session, -200);
        expect(history).toMatch(/┃ managed-menu please/);
        expect(history).not.toMatch(/┃ \$managed-menu please/);
        escapes = await session.captureFullScrollbackEscapes();
        submittedRows = submittedSkillRows(escapes);
        expect(submittedRows).toHaveLength(1);
        expect(submittedRows[0]).toContain("\x1b[38;5;252mmanaged-menu");

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        gateway.stop();
      }
    },
    TEST_TIMEOUT,
  );

  test(
    "shell variable with no skill match keeps spaces and submits raw",
    async () => {
      const fixture = createMentionGuardFixture();
      const gateway = startFakeGateway([fakeGatewayFinalText("raw variable prompt complete")]);
      try {
        session = await TmuxSession.create({
          cwd: fixture.workspace,
          env: {
            HOME: fixture.home,
            AI_GATEWAY_API_KEY: "fake-mention-guard-key",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_AUTO_UPGRADE: "0",
          },
          width: 120,
          height: 32,
        });
        await session.waitForComposer(10_000);

        await session.sendKeys("-l 'Explain echo '");
        await session.sendKeys("-l '$HOME'");
        await session.waitForPane(
          (pane) =>
            composerContains(pane, "Explain echo $HOME") &&
            pane.includes("𝒇x") &&
            !pane.includes("No matching skills."),
          5_000,
        );
        await session.sendKeys("-l ' please'");
        await session.waitForText("Explain echo $HOME please", 5_000);
        expect(await session.capturePane()).not.toContain("Space details");

        await session.sendKeys("Enter");
        await session.waitForReplyAndTurnEnd("raw variable prompt complete", 10_000);
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.requests[0]!.body).toContain("Explain echo $HOME please");

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        gateway.stop();
      }
    },
    TEST_TIMEOUT,
  );

  test(
    "space after matched dollar token inserts and closes the menu",
    async () => {
      const fixture = createMentionGuardFixture();
      const gateway = startFakeGateway([fakeGatewayFinalText("mention space prompt complete")]);
      try {
        session = await TmuxSession.create({
          cwd: fixture.workspace,
          env: {
            HOME: fixture.home,
            AI_GATEWAY_API_KEY: "fake-mention-space-key",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_AUTO_UPGRADE: "0",
          },
          width: 120,
          height: 32,
        });
        await session.waitForComposer(10_000);

        await session.sendKeys("-l '$man'");
        await session.waitForText("managed-menu", 5_000);
        await session.sendKeys("-l ' now'");
        await session.waitForText("$man now", 5_000);
        expect(await session.capturePane()).not.toContain("Space details");

        await session.sendKeys("Enter");
        await session.waitForReplyAndTurnEnd("mention space prompt complete", 10_000);
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.requests[0]!.body).toContain("$man now");

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        gateway.stop();
      }
    },
    TEST_TIMEOUT,
  );

  test(
    "Up on a finished dollar mention moves the cursor when only a skill description matches it",
    async () => {
      const root = makeSkillFixtureRoot();
      workDirs.push(root);
      const home = join(root, "hq");
      const workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx", "skills", "alpha-tool"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      // `$alpha.` ends the mention, so no menu is drawn, but this
      // description still matches it.
      writeFileSync(
        join(home, ".fx", "skills", "alpha-tool", "SKILL.md"),
        "---\nname: alpha-tool\ndescription: runs alpha. workflow\n---\n\nAlpha body\n",
      );
      const gateway = startFakeGateway([fakeGatewayFinalText("hidden mention prompt complete")]);
      try {
        session = await TmuxSession.create({
          cwd: workspace,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "fake-hidden-mention-key",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_AUTO_UPGRADE: "0",
          },
          width: 120,
          height: 32,
        });
        await session.waitForComposer(10_000);

        await session.sendKeys("-l '$alpha.'");
        await session.waitForPane((pane) => composerContains(pane, "$alpha.") && !pane.includes("alpha-tool"), 5_000);
        await session.sendKeys("Up");
        await session.sendKeys("-l 'Z'");
        await session.waitForPane((pane) => composerContains(pane, "Z$alpha."), 5_000);

        await session.sendKeys("Enter");
        await session.waitForReplyAndTurnEnd("hidden mention prompt complete", 10_000);
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.requests[0]!.body).toContain("Z$alpha.");

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        gateway.stop();
      }
    },
    TEST_TIMEOUT,
  );

  // The paste holds the finished mention, or finishes the one typed before.
  for (const [label, typed, pasted] of [
    ["after a finished dollar mention", "", "$alpha. $beta"],
    ["that finishes the typed dollar mention", "$alpha", ". $beta"],
  ] as const) test(
    `a pasted skill ${label} opens its menu and is used`,
    async () => {
      const root = makeSkillFixtureRoot();
      workDirs.push(root);
      const home = join(root, "hq");
      const workspace = join(root, "workspace");
      mkdirSync(workspace, { recursive: true });
      // `$alpha.` ends the mention, so it opens no menu, but this
      // description still matches it.
      for (const [name, description] of [["alpha-tool", "runs alpha. workflow"], ["beta-tool", "beta steps"]]) {
        mkdirSync(join(home, ".fx", "skills", name), { recursive: true });
        writeFileSync(
          join(home, ".fx", "skills", name, "SKILL.md"),
          `---\nname: ${name}\ndescription: ${description}\n---\n\n${name} body\n`,
        );
      }
      const gateway = startFakeGateway([fakeGatewayFinalText("pasted mention prompt complete")]);
      try {
        session = await TmuxSession.create({
          cwd: workspace,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "fake-pasted-mention-key",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_AUTO_UPGRADE: "0",
          },
          width: 120,
          height: 32,
        });
        await session.waitForComposer(10_000);

        if (typed) {
          await session.sendKeys(`-l '${typed}'`);
          await session.waitForPane((pane) => composerContains(pane, typed) && pane.includes("Skills   < All >"), 5_000);
        }
        await session.pasteText(pasted);
        // The menu draws its header and the pasted skill's row.
        await session.waitForPane(
          (pane) => composerContains(pane, "$alpha. $beta") && pane.includes("Skills   < All >") && pane.includes("beta-tool"),
          5_000,
        );
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => composerContains(pane, "beta-tool") && !pane.includes("Skills   < All >"), 5_000);

        await session.sendKeys("Enter");
        await session.waitForReplyAndTurnEnd("pasted mention prompt complete", 10_000);
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.requests[0]!.body).toContain("$alpha. $beta-tool");
        expect(gateway.requests[0]!.body).toContain(join(home, ".fx", "skills", "beta-tool"));

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        gateway.stop();
      }
    },
    TEST_TIMEOUT,
  );

  test(
    "selected duplicate skill binds one advertised location",
    async () => {
      const fixture = createExactSkillsMenuFixture();
      const tracePath = join(fixture.root, "trace.log");
      const stderrPath = join(fixture.root, "stderr.log");
      gateway = startFakeGateway([
        fakeGatewayFinalText("exact picker selection complete"),
      ]);
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-exact-picker-key",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "skill,skills,agent,core",
        },
        stderrPath,
        width: 120,
        height: 36,
      });

      await session.waitForComposer(10_000);
      await session.sendKeys("C-o");
      await session.waitForText("skill discovery warning:", 5_000);
      const tracePathPattern = tracePath
        .split("/")
        .map((segment) => segment.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"))
        .join("/\\s*");
      expect((await session.capturePane()).replace(/\s+/g, " ")).toMatch(
        new RegExp(`see "${tracePathPattern}" for details`),
      );
      await session.sendKeys("C-o");
      await session.waitForComposer(5_000);
      const inline = await session.captureFullScrollback();
      expect(inline).not.toContain("skills:");
      expect(inline).not.toContain("skill discovery warning:");
      const startupDiagnosticCount = fileMarkerCount(
        tracePath,
        fixture.malformedMarker,
      );
      expect(startupDiagnosticCount).toBeGreaterThan(0);

      await session.sendLiteralText("$exact-picker");
      await session.waitForPane(
        (pane) => countOccurrences(pane, "exact-picker") >= 3,
        5_000,
      );
      await session.sendKeys("Down");
      const selectedRows = (await session.capturePaneEscapes())
        .split("\n")
        .filter((line) =>
          line.includes(SELECTED_COMPLETION_SGR) && line.includes("exact-picker")
        );
      expect(selectedRows).toHaveLength(1);
      expect(selectedRows[0]).toContain("Workspace");
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => composerContains(pane, "exact-picker"), 5_000);
      await session.sendLiteralText(" inspect the exact selection");
      await session.sendKeys("Enter");
      await session.waitForPane(
        (pane) =>
          pane.includes("exact picker selection complete") && hasEmptyComposer(pane),
        15_000,
      );

      expect(gateway.requests).toHaveLength(1);
      const firstPrompt = gatewayPromptText(gateway.requests[0]!.body);
      expect(firstPrompt).toContain(
        "Use every successfully loaded skill for this query.",
      );
      expect(firstPrompt).toContain(
        "Report blocked or ambiguous requests.",
      );
      expect(firstPrompt).toContain('<skill_content name="exact-picker"');
      expect(firstPrompt).toContain(fixture.workspaceDescription);
      expect(firstPrompt).toContain(fixture.bodyB);
      expect(firstPrompt).not.toContain(fixture.bodyA);

      const loadScrollback = await session.captureFullScrollback();
      expect(countOccurrences(loadScrollback, "1 requested skill loaded")).toBe(1);
      expect(loadScrollback).toContain("Loaded skill exact-picker");
      expect(loadScrollback.indexOf("1 requested skill loaded")).toBeLessThan(
        loadScrollback.indexOf("exact picker selection complete"),
      );
      expect(loadScrollback).not.toContain("1 tool call");

      const finalScrollback = await session.captureFullScrollback();
      expect(finalScrollback).not.toContain("discovery issue");
      expect(finalScrollback).not.toContain("skill discovery warning:");
      expect(session.isAlive()).toBe(true);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    45_000,
  );

  test(
    "slash menu highlight reaches bottom before the list scrolls",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-slash-highlight-")));
      workDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
        },
        width: 100,
        height: 30,
      });
      await session.waitForComposer(10_000);

      await session.sendLiteralText("/");
      await session.waitForPane((pane) => /^Commands\s*$/m.test(pane), 5_000);

      // Five commands show above the "↓ N more" row: the highlight walks to
      // the last of them before the list scrolls, then stays there.
      for (let i = 0; i < 4; i += 1) {
        await session.sendKeys("Down");
      }

      const selectedRow = selectedSlashRowIndex(await session.capturePaneEscapes());
      expect(selectedRow).toBe(4);

      await session.sendKeys("Down");
      expect(selectedSlashRowIndex(await session.capturePaneEscapes())).toBe(4);
      await session.sendKeys("Up");

      const reversedRow = selectedSlashRowIndex(await session.capturePaneEscapes());
      expect(reversedRow).toBe(3);
      expect(session.isAlive()).toBe(true);

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "submitting clear from the slash menu does not crash",
    async () => {
      session = await TmuxSession.create({ width: 100, height: 30 });
      await session.waitForComposer(10_000);

      await session.sendKeys("-l '/clear'");
      await session.waitForText("start a fresh conversation", 5_000);
      await session.sendKeys("Enter");
      await session.waitForComposer(5_000);

      expect(session.isAlive()).toBe(true);

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );

  test(
    "slash menu remains alive when descriptions clip in a narrow terminal",
    async () => {
      const workDir = mkdtempSync(join(tmpdir(), "fx-slash-narrow-menu-e2e-"));
      workDirs.push(workDir);
      const home = join(workDir, "home");
      const workspace = join(workDir, "workspace");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });

      session = await TmuxSession.create({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
        },
        width: 42,
        height: 18,
      });
      await session.waitForComposer(10_000);

      await session.sendKeys("-l '/mo'");
      await session.waitForText("/model", 5_000);

      const grid = await session.capturePaneGrid();
      const pane = grid.join("\n");
      expect(pane).toMatch(/^Commands\s*$/m);
      expect(pane).toContain("/model");
      expect(pane).toContain("…");
      // The description gives up width so the category stays.
      expect(pane).toMatch(/\sModel\s*$/m);
      expect(session.isAlive()).toBe(true);

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TEST_TIMEOUT,
  );
});

// Profile shortcuts (`shortcuts` in settings.json) act on the active provider:
// a chord selects a model with its effort and Fast mode, or opens the picker.
// Ctrl+2 arrives as the CSI u sequence that a terminal in kitty keyboard mode
// sends. Legacy terminals that send NUL for it are not covered here.
describe.skipIf(SKIP)("tui: custom shortcuts", () => {
  const ACTIVE_MODEL = "private-team/active-model";
  const TARGET_MODEL = "private-team/target-model";
  const CTRL_2 = ["1b", "5b", "35", "30", "3b", "35", "75"];
  const CTRL_O = ["0f"];
  const CTRL_3 = ["1b", "5b", "35", "31", "3b", "35", "75"];
  const ALT_M = ["1b", "6d"];
  const TARGET_PRESET = { provider: "gateway", model: TARGET_MODEL, effort: "high", fast_mode: true };
  const SHORTCUTS = {
    "ctrl+2": TARGET_PRESET,
    "alt+m": "/model",
  };
  // Runs the worktree's own binary through `fx config set`, with HOME and FX_HOME
  // both pinned to the fixture profile, so no mutation reaches the developer's ~/.fx.
  function setterCommand(fixture: { home: string }, chord: string, value: string): string {
    const profileDir = join(fixture.home, ".fx");
    return `HOME=${shellQuote(fixture.home)} FX_HOME=${shellQuote(profileDir)} ${shellQuote(FX_BIN)} ` +
      `config set shortcuts.${chord} ${shellQuote(value)} && printf 'SETTER_%s\\n' OK`;
  }

  const CATALOG = [
    { id: ACTIVE_MODEL, type: "language", released: 200, tags: ["tool-use"], context_window: 128_000 },
    {
      id: TARGET_MODEL,
      type: "language",
      released: 100,
      tags: ["reasoning", "tool-use"],
      reasoning_options: [{ type: "effort", values: ["low", "high", "xhigh"] }],
      fast_options: [{ type: "toggle" }],
      context_window: 1_000_000,
    },
  ];

  // Seeds the fixture profile before fx starts. The setter tests save shortcuts
  // through `fx config set` instead, so they never call this for a shortcut.
  function writeProfile(settingsPath: string, extra: Record<string, unknown> = {}) {
    writeFileSync(settingsPath, `${JSON.stringify({ session_titles: false, ...extra })}\n`);
  }

  // The gateway is stopped, the session killed, and the fixture removed by the
  // file's afterEach, so a failing test cleans up with no extra hook.
  async function openShell(
    fixture: ReturnType<typeof createModelsMenuFixture>,
    fake: ReturnType<typeof startDynamicFakeGateway>,
    model = ACTIVE_MODEL,
  ): Promise<TmuxSession> {
    gateway = fake;
    const shell = await TmuxSession.create({
      cwd: fixture.workspace,
      stderrPath: fixture.stderrPath,
      env: {
        HOME: fixture.home,
        FX_HOME: join(fixture.home, ".fx"),
        AI_GATEWAY_API_KEY: "custom-shortcut-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_PROVIDER: "gateway",
        FX_MODEL: model,
        FX_GATEWAY_BASE_URL: fake.baseUrl,
        FX_GATEWAY_CHAT_URL: fake.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${fake.baseUrl}/coding-agent/v1/models`,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "auto",
      },
      width: 120,
      height: 32,
    });
    await shell.waitForComposer(10_000);
    return shell;
  }

  const replySettled = (text: string) => (pane: string) =>
    pane.includes(text) && turnSettled(pane) && hasEmptyComposer(pane);

  test(
    "custom shortcut saved by the config setter during a turn applies on the key press after that turn",
    async () => {
      const fixture = createModelsMenuFixture();
      writeProfile(fixture.settingsPath);
      // The shell tool runs the worktree's own binary on the fixture profile.
      const setCommand = setterCommand(fixture, "ctrl+2", JSON.stringify(TARGET_PRESET));
      let replies = 0;
      const fake = startDynamicFakeGateway(
        () => {
          replies += 1;
          if (replies === 1) return fakeShellRun("set-ctrl-2", setCommand);
          return fakeGatewayFinalText(`REPLY_${replies}`);
        },
        { models: CATALOG },
      );
      session = await openShell(fixture, fake);

      await session.sendText("configura Ctrl+2");
      await session.waitForPane(replySettled("REPLY_2"), TIMEOUT);
      expect(fake.requests.length).toBeGreaterThanOrEqual(2);

      // Saved during the turn, and the turn still ran on the active model.
      expect(fake.requests[1]!.body).toContain("SETTER_OK");
      expect(JSON.parse(readFileSync(fixture.settingsPath, "utf8")).shortcuts).toEqual({ "ctrl+2": TARGET_PRESET });
      expect(chatModelOf(fake.requests[1]!)).toBe(ACTIVE_MODEL);

      // After the turn ends the saved map is in use, but the active model is unchanged.
      await session.sendText("segundo pedido");
      await session.waitForPane(replySettled("REPLY_3"), TIMEOUT);
      expect(fake.requests.length).toBeGreaterThanOrEqual(3);
      expect(chatModelOf(fake.requests[2]!)).toBe(ACTIVE_MODEL);
      expect(JSON.parse(fake.requests[2]!.body)).not.toHaveProperty("reasoning");

      // The footer shows the switch, which proves the key was handled. The draft
      // stays in the composer, and the key itself sends no turn.
      await session.sendLiteralText("borrador en curso");
      await session.waitForPane((pane) => composerContains(pane, "borrador en curso"), 5_000);
      await session.sendHexBytes(CTRL_2);
      await session.waitForPane(
        (pane) => pane.includes("target-model") && composerContains(pane, "borrador en curso"),
        TIMEOUT,
      );
      expect(fake.requests).toHaveLength(3);

      await session.sendKeys("Enter");
      await session.waitForPane(replySettled("REPLY_4"), TIMEOUT);
      expect(fake.requests.length).toBeGreaterThanOrEqual(4);
      const preset = fake.requests[3]!;
      expect(chatModelOf(preset)).toBe(TARGET_MODEL);
      expect(preset.body).toContain("borrador en curso");
      expect(JSON.parse(preset.body)).toMatchObject({
        reasoning: "high",
        providerOptions: { gateway: { speed: "fast" } },
      });
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    },
    TEST_TIMEOUT,
  );

  test.each([
    { earlier: {}, outcome: "no shortcuts are active", wrong: "previous shortcuts stay active" },
    { earlier: { "ctrl+f": "/fast" }, outcome: "your previous shortcuts stay active", wrong: "no shortcuts are active" },
  ])(
    "custom shortcut edit that does not parse says '$outcome' at the turn end",
    async ({ earlier, outcome, wrong }) => {
      const fixture = createModelsMenuFixture();
      writeProfile(fixture.settingsPath, { shortcuts: earlier });
      const fake = startFakeGateway([fakeGatewayFinalText("EDIT_REPLY")], { models: CATALOG });
      session = await openShell(fixture, fake);

      // The broken edit lands while fx runs; the next turn end reads it.
      writeProfile(fixture.settingsPath, { shortcuts: { ...earlier, "ctrl+not-a-key": "/fast" } });
      await session.sendText("un pedido");
      await session.waitForPane(replySettled("EDIT_REPLY"), TIMEOUT);
      const notice = `profile shortcut "ctrl+not-a-key" is invalid; ${outcome}`;
      await session.waitForPane((pane) => pane.includes(notice), TIMEOUT);
      expect(await session.capturePane()).not.toContain(wrong);
      expect(session.isAlive()).toBe(true);
    },
    TEST_TIMEOUT,
  );

  test("custom shortcut from an existing profile cannot stage a permission command", async () => {
    const fixture = createModelsMenuFixture();
    writeProfile(fixture.settingsPath, {
      shortcuts: { up: "/permissions ask" },
    });
    const before = readFileSync(fixture.settingsPath, "utf8");
    const fake = startFakeGateway([fakeGatewayFinalText("UNCHANGED")], { models: CATALOG });
    session = await openShell(fixture, fake);

    // The refused command never loads: the startup footer counts the issue, and ctrl+o names the key and why.
    await session.waitForPane((screen) => screen.includes("config: 1 configuration issue (ctrl+o to view)"), TIMEOUT);
    await session.sendHexBytes(CTRL_O);
    await session.waitForPane(
      (screen) => screen.includes("the shortcuts map is ignored") && screen.includes("/permissions ask is not available from shortcuts"),
      TIMEOUT,
    );
    await session.sendKeys("Escape");
    await session.waitForPane((screen) => hasEmptyComposer(screen) && !screen.includes("the shortcuts map is ignored"), TIMEOUT);

    // The key does nothing: no command runs, no draft is staged, and the permission mode stays auto.
    await session.sendKeys("Up");
    const pane = await session.capturePane();
    expect(hasEmptyComposer(pane)).toBe(true);
    expect(pane).toContain("auto · active-model");
    expect(pane).not.toContain("/permissions ask");
    expect(fake.requests).toHaveLength(0);
    await session.sendKeys("Enter");
    await session.sendLiteralText("still editing");
    await session.waitForPane((screen) => composerContains(screen, "still editing"), TIMEOUT);
    expect(fake.requests).toHaveLength(0);
    expect(readFileSync(fixture.settingsPath, "utf8")).toBe(before);
  }, TEST_TIMEOUT);

  test("a refused command edited in mid-session is named at the turn end, and the last map stays", async () => {
    const fixture = createModelsMenuFixture();
    writeProfile(fixture.settingsPath, { shortcuts: { "ctrl+f": "/fast" } });
    const fake = startFakeGateway([fakeGatewayFinalText("REFUSED_EDIT")], { models: CATALOG });
    session = await openShell(fixture, fake);

    // The refused command lands while fx runs; the next turn end reads it and keeps the map it had.
    writeProfile(fixture.settingsPath, { shortcuts: { "ctrl+f": "/fast", up: "/permissions ask" } });
    await session.sendText("un pedido");
    await session.waitForPane(replySettled("REFUSED_EDIT"), TIMEOUT);
    // The notice wraps at 120 columns, so the check reads its named key, reason, and outcome separately.
    await session.waitForPane(
      (pane) =>
        pane.includes('profile shortcut "up" is invalid; /permissions ask is not available from shortcuts;') &&
        pane.includes("stay active"),
      TIMEOUT,
    );
    expect(session.isAlive()).toBe(true);
  }, TEST_TIMEOUT);

  test(
    "custom shortcut alt+m opens the model picker and returns the draft",
    async () => {
      const fixture = createModelsMenuFixture();
      writeProfile(fixture.settingsPath, { shortcuts: SHORTCUTS });
      const fake = startFakeGateway([], { models: CATALOG });
      session = await openShell(fixture, fake);

      await session.sendLiteralText("borrador");
      await session.waitForPane((pane) => composerContains(pane, "borrador"), 5_000);
      await session.sendHexBytes(ALT_M);
      const pane = (await waitForModelsMenu(session, 2)).join("\n");
      expect(pane).toContain("Models   < All >");
      expect(hasEmptyComposer(pane)).toBe(true);

      await session.sendKeys("Escape");
      await session.waitForPane(
        (current) => composerContains(current, "borrador") && !current.includes("< All >"),
        5_000,
      );
      expect(fake.requests).toHaveLength(0);
      expect(session.isAlive()).toBe(true);
    },
    TEST_TIMEOUT,
  );

  test(
    "custom shortcut leaves a plain digit and an unassigned chord as composer text",
    async () => {
      const fixture = createModelsMenuFixture();
      writeProfile(fixture.settingsPath, { shortcuts: SHORTCUTS });
      const fake = startFakeGateway([fakeGatewayFinalText("DIGIT_REPLY")], { models: CATALOG });
      session = await openShell(fixture, fake);

      await session.sendLiteralText("pedido v2");
      await session.sendHexBytes(CTRL_3);
      await session.waitForPane((pane) => composerContains(pane, "pedido v2"), 5_000);

      // The next payload is the signal: the digit and the unbound chord stayed text on the active model.
      await session.sendKeys("Enter");
      await session.waitForPane(replySettled("DIGIT_REPLY"), TIMEOUT);
      expect(fake.requests.length).toBeGreaterThanOrEqual(1);
      expect(fake.requests).toHaveLength(1);
      expect(chatModelOf(fake.requests[0]!)).toBe(ACTIVE_MODEL);
      expect(fake.requests[0]!.body).toContain("pedido v2");
    },
    TEST_TIMEOUT,
  );

  // The model the agent's turn context names: main's `model:` line. Effort and Fast
  // are not in that context, so this test checks the model alone.
  function turnContextModelOf(raw: string): string {
    const messages: Array<{ content?: unknown }> = JSON.parse(raw).prompt ?? [];
    const text = messages
      .map((message) => (typeof message.content === "string" ? message.content : ""))
      .find((content) => content.includes("<fx-turn-context>")) ?? "";
    return /^model: (.*)$/m.exec(text)?.[1] ?? "";
  }

  const CURRENT_CATALOG = ["private-team/current-fast", "private-team/current-plain"].map((id) => ({
    id,
    type: "language",
    released: 300,
    tags: ["reasoning", "tool-use"],
    reasoning_options: [{ type: "effort", values: ["low", "high"] }],
    fast_options: [{ type: "toggle" }],
    context_window: 200_000,
  }));

  // Two sessions on different models, with different effort and Fast settings.
  const CURRENT_SESSIONS = [
    { model: "private-team/current-fast", effort: "high", fast: true },
    { model: "private-team/current-plain", effort: "low", fast: false },
  ];

  test.each(CURRENT_SESSIONS)(
    "the turn context names the session's model $model for 'mi modelo actual'",
    async (config) => {
      const fixture = createModelsMenuFixture();
      writeProfile(fixture.settingsPath, { effort: config.effort, fast_mode: config.fast });
      const fake = startFakeGateway([fakeGatewayFinalText("MODEL_REPLY")], { models: CURRENT_CATALOG });
      session = await openShell(fixture, fake, config.model);

      await session.sendText("mi modelo actual");
      await session.waitForPane(replySettled("MODEL_REPLY"), TIMEOUT);
      expect(fake.requests).toHaveLength(1);
      expect(turnContextModelOf(fake.requests[0]!.body)).toBe(config.model);
      expect(chatModelOf(fake.requests[0]!)).toBe(config.model);
    },
    TEST_TIMEOUT,
  );

  // Ctrl+F moves the cursor right by default (raw 0x06). A profile binding that
  // runs a fx command takes the key instead, and the draft and effort stay.
  const CURRENT_FAST = "private-team/current-fast";
  const CTRL_B = ["02"];
  const hexOf = (text: string) => [...Buffer.from(text)].map((byte) => byte.toString(16).padStart(2, "0"));
  const CTRL_F_ENCODINGS = [
    { name: "raw byte", keys: ["06"] },
    { name: "CSI u", keys: hexOf("\x1b[102;5u") },
  ];

  test.each([
    ...CTRL_F_ENCODINGS.map((encoding) => ({ ...encoding, shortcuts: {} })),
    {
      name: "Ctrl+Super+F with only Ctrl+F bound",
      keys: hexOf("\x1b[102;13u"),
      shortcuts: { "ctrl+f": "/fast" },
    },
  ])(
    "custom shortcut keeps the cursor fallback for an unbound report, $name",
    async (encoding) => {
      const fixture = createModelsMenuFixture();
      writeProfile(fixture.settingsPath, { effort: "high", fast_mode: false, shortcuts: encoding.shortcuts });
      const fake = startFakeGateway([fakeGatewayFinalText("ANSWER_PLAIN")], { models: CURRENT_CATALOG });
      session = await openShell(fixture, fake, CURRENT_FAST);

      await session.sendLiteralText("abcd");
      await session.sendHexBytes(CTRL_B);
      await session.sendHexBytes(CTRL_B);
      await session.sendHexBytes(encoding.keys);
      await session.sendLiteralText("X");
      await session.waitForPane((pane) => composerContains(pane, "abcXd"), 5_000);

      await session.sendKeys("Enter");
      await session.waitForPane(replySettled("ANSWER_PLAIN"), TIMEOUT);
      expect(fake.requests.length).toBeGreaterThanOrEqual(1);
      const request = JSON.parse(fake.requests[0]!.body);
      expect(fake.requests[0]!.body).toContain("abcXd");
      expect(request).toMatchObject({ reasoning: "high" });
      expect(request).not.toHaveProperty("providerOptions.gateway.speed");
    },
    TEST_TIMEOUT,
  );

  test.each(CTRL_F_ENCODINGS)(
    "custom shortcut ctrl+f runs /fast for the next request, keeping the draft and effort, $name",
    async (encoding) => {
      const fixture = createModelsMenuFixture();
      writeProfile(fixture.settingsPath, {
        effort: "high",
        fast_mode: false,
        shortcuts: { "ctrl+f": "/fast" },
      });
      const fake = startFakeGateway(
        [fakeGatewayFinalText("ANSWER_ONE"), fakeGatewayFinalText("ANSWER_TWO")],
        { models: CURRENT_CATALOG },
      );
      session = await openShell(fixture, fake, CURRENT_FAST);

      // First press: the next request is Fast.
      await session.sendLiteralText("primer borrador");
      await session.sendHexBytes(encoding.keys);
      await session.waitForPane((pane) => composerContains(pane, "primer borrador"), 5_000);
      expect(fake.requests).toHaveLength(0);
      await session.sendKeys("Enter");
      await session.waitForPane(replySettled("ANSWER_ONE"), TIMEOUT);
      expect(fake.requests.length).toBeGreaterThanOrEqual(1);

      // Second press: the next request is normal again.
      await session.sendLiteralText("segundo borrador");
      await session.sendHexBytes(encoding.keys);
      await session.waitForPane((pane) => composerContains(pane, "segundo borrador"), 5_000);
      expect(fake.requests).toHaveLength(1);
      await session.sendKeys("Enter");
      await session.waitForPane(replySettled("ANSWER_TWO"), TIMEOUT);
      expect(fake.requests.length).toBeGreaterThanOrEqual(2);

      expect(chatModelOf(fake.requests[0]!)).toBe(CURRENT_FAST);
      expect(chatModelOf(fake.requests[1]!)).toBe(CURRENT_FAST);
      expect(fake.requests[0]!.body).toContain("primer borrador");
      expect(fake.requests[1]!.body).toContain("segundo borrador");
      expect(JSON.parse(fake.requests[0]!.body)).toMatchObject({
        reasoning: "high",
        providerOptions: { gateway: { speed: "fast" } },
      });
      expect(JSON.parse(fake.requests[1]!.body)).toMatchObject({ reasoning: "high" });
      expect(JSON.parse(fake.requests[1]!.body)).not.toHaveProperty("providerOptions.gateway.speed");
      expect(session.isAlive()).toBe(true);
    },
    TEST_TIMEOUT,
  );

  test(
    "custom shortcut ctrl+f to /version between two Esc presses ends the double-Esc clear, so the draft stays",
    async () => {
      const fixture = createModelsMenuFixture();
      writeProfile(fixture.settingsPath, { effort: "high", fast_mode: false, shortcuts: { "ctrl+f": "/version" } });
      const fake = startFakeGateway([fakeGatewayFinalText("ANSWER_KEPT")], { models: CURRENT_CATALOG });
      session = await openShell(fixture, fake, CURRENT_FAST);

      await session.sendLiteralText("keep-me");
      await session.waitForPane((pane) => composerContains(pane, "keep-me"), 5_000);

      // Esc arms the clear for 500 ms.
      await session.sendHexBytes(["1b"]);
      await session.waitForText("esc again to clear", 2_000);
      // The shortcut ends the armed clear at once. Left armed, the hint would
      // stay until its window runs out, after this wait gives up.
      await session.sendHexBytes(["06"]);
      await session.waitForPane((pane) => !pane.includes("esc again to clear"), 300);
      // So the next Esc arms the clear again and the draft stays.
      await session.sendHexBytes(["1b"]);
      const pane = await session.waitForText("esc again to clear", 2_000);
      expect(composerContains(pane, "keep-me")).toBe(true);
      expect(fake.requests).toHaveLength(0);
      expect(session.isAlive()).toBe(true);
    },
    TEST_TIMEOUT,
  );

  test.each([
    { name: "Alt+J, which fx ignores", keys: ["1b", "6a"] },
    { name: "Left", keys: ["1b", "5b", "44"] },
  ])(
    "$name between two Esc presses ends the double-Esc clear, so the draft stays",
    async ({ keys }) => {
      const fixture = createModelsMenuFixture();
      writeProfile(fixture.settingsPath, { effort: "high", fast_mode: false });
      const fake = startFakeGateway([fakeGatewayFinalText("ANSWER_KEPT")], { models: CURRENT_CATALOG });
      session = await openShell(fixture, fake, CURRENT_FAST);

      await session.sendLiteralText("keep-me");
      await session.waitForPane((pane) => composerContains(pane, "keep-me"), 5_000);

      // Esc arms the clear for 500 ms.
      await session.sendHexBytes(["1b"]);
      await session.waitForText("esc again to clear", 2_000);
      // The key ends the armed clear at once. Left armed, the hint would stay
      // until its window runs out, after this wait gives up.
      await session.sendHexBytes(keys);
      await session.waitForPane((pane) => !pane.includes("esc again to clear"), 300);
      // So the next Esc arms the clear again and the draft stays.
      await session.sendHexBytes(["1b"]);
      const pane = await session.waitForText("esc again to clear", 2_000);
      expect(composerContains(pane, "keep-me")).toBe(true);
      expect(fake.requests).toHaveLength(0);
    },
    TEST_TIMEOUT,
  );

  test(
    "custom shortcut to a preview command refuses while history browsing holds a draft behind the empty composer",
    async () => {
      const fixture = createModelsMenuFixture();
      writeProfile(fixture.settingsPath, { shortcuts: { "ctrl+f": "/credits" } });
      const fake = startFakeGateway([fakeGatewayFinalText("PRIOR_REPLY_DONE")], { models: CURRENT_CATALOG });
      session = await openShell(fixture, fake, CURRENT_FAST);
      const liveComposer = (pane: string) => {
        const grid = pane.split("\n");
        return grid[composerRow(grid) - 1] ?? "";
      };
      await session.sendText("prior prompt");
      await session.waitForPane(replySettled("PRIOR_REPLY_DONE"), TIMEOUT);

      // Up recalls the last prompt over a typed draft, and Ctrl+U clears it,
      // so history browsing holds the draft behind an empty composer.
      await session.sendLiteralText("keep my browsed draft");
      await session.waitForPane((pane) => liveComposer(pane).includes("keep my browsed draft"), TIMEOUT);
      await session.sendKeys("C-a");
      await session.sendKeys("Up");
      await session.waitForPane((pane) => liveComposer(pane).includes("prior prompt"), TIMEOUT);
      await session.sendKeys("C-u");
      await session.waitForPane((pane) => liveComposer(pane).trim().length === 1, TIMEOUT);

      await session.sendHexBytes(["06"]);
      const refused = await session.waitForText("clear the draft to use this shortcut's command", TIMEOUT);
      expect(liveComposer(refused)).not.toContain("/credits");

      // Down brings the draft back.
      await session.sendKeys("Down");
      await session.waitForPane((pane) => liveComposer(pane).includes("keep my browsed draft"), TIMEOUT);
      expect(fake.requests).toHaveLength(1);
      expect(session.isAlive()).toBe(true);
    },
    TEST_TIMEOUT,
  );

  test.each([
    { draft: "typed", close: "Escape" },
    { draft: "typed", close: "C-c" },
    { draft: "browsed", close: "Escape" },
  ])(
    "custom shortcut to /help over a $draft draft sets it aside, and $close gives it back",
    async ({ draft, close }) => {
      const fixture = createModelsMenuFixture();
      writeProfile(fixture.settingsPath, { shortcuts: { "ctrl+f": "/help" } });
      const fake = startFakeGateway([fakeGatewayFinalText("PRIOR_REPLY_DONE")], { models: CURRENT_CATALOG });
      session = await openShell(fixture, fake, CURRENT_FAST);
      const liveComposer = (pane: string) => {
        const grid = pane.split("\n");
        return grid[composerRow(grid) - 1] ?? "";
      };
      await session.sendText("prior prompt");
      await session.waitForPane(replySettled("PRIOR_REPLY_DONE"), TIMEOUT);

      await session.sendLiteralText("keep my help draft");
      await session.waitForPane((pane) => liveComposer(pane).includes("keep my help draft"), TIMEOUT);
      if (draft === "browsed") {
        // Up recalls the last prompt over the draft, and Ctrl+U clears it,
        // so history browsing holds the draft behind an empty composer.
        await session.sendKeys("C-a");
        await session.sendKeys("Up");
        await session.waitForPane((pane) => liveComposer(pane).includes("prior prompt"), TIMEOUT);
        await session.sendKeys("C-u");
        await session.waitForPane((pane) => liveComposer(pane).trim().length === 1, TIMEOUT);
      }

      // Help opens with an empty query, so the draft is not its search.
      await session.sendHexBytes(["06"]);
      await session.waitForPane(
        (pane) => pane.includes("Commands ") && liveComposer(pane).trim().length === 1,
        TIMEOUT,
      );
      await session.sendLiteral("mo");
      await session.waitForPane((pane) => pane.includes("Commands ") && liveComposer(pane).includes("mo"), TIMEOUT);

      await session.sendKeys(close);
      await session.waitForPane((pane) => !pane.includes("Commands "), TIMEOUT);
      if (draft === "browsed") {
        await session.sendKeys("Down");
      }
      const pane = await session.waitForPane((current) => liveComposer(current).includes("keep my help draft"), TIMEOUT);
      expect(liveComposer(pane)).not.toContain("mo");
      expect(fake.requests).toHaveLength(1);
      expect(session.isAlive()).toBe(true);
    },
    TEST_TIMEOUT,
  );

  test(
    "custom shortcut ctrl+f during a running turn ends the double-Esc interrupt, so the turn keeps running",
    async () => {
      const fixture = createModelsMenuFixture();
      writeProfile(fixture.settingsPath, { effort: "high", fast_mode: false, shortcuts: { "ctrl+f": "/version" } });
      const held = heldFakeGatewayFinalText();
      const fake = startFakeGateway([held.response], { models: CURRENT_CATALOG });
      try {
        session = await openShell(fixture, fake, CURRENT_FAST);
        await session.sendLiteralText("keep running");
        await session.sendKeys("Enter");
        await session.waitForPane(() => fake.requests.length === 1, TIMEOUT);

        // Esc arms the interrupt for one second.
        await session.sendHexBytes(["1b"]);
        await session.waitForText("esc again to interrupt", TIMEOUT);
        // The shortcut ends it at once. Left armed, the hint would stay until
        // its window runs out, after this wait gives up.
        await session.sendHexBytes(["06"]);
        await session.waitForPane((pane) => !pane.includes("esc again to interrupt"), 500);
        // So the next Esc arms the interrupt again instead of stopping the turn.
        await session.sendHexBytes(["1b"]);
        await session.waitForText("esc again to interrupt", 2_000);

        held.release("TURN_KEPT_RUNNING");
        await session.waitForPane(replySettled("TURN_KEPT_RUNNING"), TIMEOUT);
        expect(session.isAlive()).toBe(true);
      } finally {
        held.dispose();
      }
    },
    TEST_TIMEOUT,
  );

  test(
    "custom shortcut ctrl+alt+k runs '/effort low' with its argument and keeps the draft",
    async () => {
      const fixture = createModelsMenuFixture();
      writeProfile(fixture.settingsPath, {
        effort: "high",
        fast_mode: false,
        shortcuts: { "ctrl+alt+k": "/effort low" },
      });
      const fake = startFakeGateway([fakeGatewayFinalText("ANSWER_LOW")], { models: CURRENT_CATALOG });
      session = await openShell(fixture, fake, CURRENT_FAST);

      // CSI u for Ctrl+Alt+K: keycode 107 with modifiers 1 + alt(2) + ctrl(4) = 7.
      await session.sendLiteralText("borrador");
      await session.sendHexBytes(hexOf("\x1b[107;7u"));
      await session.waitForPane((pane) => composerContains(pane, "borrador"), 5_000);
      expect(fake.requests).toHaveLength(0);

      await session.sendKeys("Enter");
      await session.waitForPane(replySettled("ANSWER_LOW"), TIMEOUT);
      expect(fake.requests.length).toBeGreaterThanOrEqual(1);
      expect(chatModelOf(fake.requests[0]!)).toBe(CURRENT_FAST);
      expect(fake.requests[0]!.body).toContain("borrador");
      expect(JSON.parse(fake.requests[0]!.body)).toMatchObject({ reasoning: "low" });
      expect(session.isAlive()).toBe(true);
    },
    TEST_TIMEOUT,
  );

  test(
    "a profile edit with an unknown chord is announced once and keeps the previous shortcuts",
    async () => {
      const fixture = createModelsMenuFixture();
      writeProfile(fixture.settingsPath, { shortcuts: { "ctrl+2": TARGET_PRESET } });
      let replies = 0;
      const fake = startDynamicFakeGateway(
        () => {
          replies += 1;
          return fakeGatewayFinalText(`REPLY_${replies}`);
        },
        { models: CATALOG },
      );
      session = await openShell(fixture, fake);

      await session.sendText("primero");
      await session.waitForPane(replySettled("REPLY_1"), TIMEOUT);

      // `bogus+1` is not a chord fx can bind, so the whole edit is refused.
      const notice = 'profile shortcut "bogus+1" is invalid; your previous shortcuts stay active';
      writeProfile(fixture.settingsPath, { shortcuts: { "bogus+1": "/model" } });
      await session.sendText("segundo");
      await session.waitForPane((screen) => screen.includes(notice) && replySettled("REPLY_2")(screen), TIMEOUT);
      expect((await session.captureFullScrollback()).split(notice).length - 1).toBe(1);

      await session.sendText("tercero");
      await session.waitForPane(replySettled("REPLY_3"), TIMEOUT);
      expect((await session.captureFullScrollback()).split(notice).length - 1).toBe(1);
      expect(session.isAlive()).toBe(true);
    },
    TEST_TIMEOUT,
  );
});

describe.skipIf(SKIP)("tui: /model columns follow the composer text", () => {
  const pickedModel = "anthropic/claude-opus-4.8";
  const columnModels = [
    {
      id: pickedModel,
      type: "language",
      released: 400,
      tags: ["reasoning", "tool-use"],
      reasoning_options: [{ type: "effort", values: ["low", "medium", "high", "xhigh"] }],
      fast_options: [{ type: "toggle" }],
      context_window: 1_000_000,
    },
    { id: "openai/gpt-5.4", type: "language", released: 300, tags: ["tool-use"], context_window: 400_000 },
    // No levels: one model offers Fast mode, the other only Ultrafast mode.
    { id: "provider/fast-only", type: "language", released: 200, tags: ["tool-use"], fast_options: [{ type: "toggle" }], context_window: 128_000 },
    // Ultrafast goes only to OpenAI models with a priced Ultrafast tier.
    {
      id: "openai/ultra-only",
      type: "language",
      owned_by: "openai",
      released: 190,
      tags: ["tool-use"],
      pricing: { service_tiers: { ultrafast: { input: "0.00006", output: "0.0003" } } },
      context_window: 128_000,
    },
  ];

  const hasRow = (pane: string, label: string) => pane.split("\n").some((line) => line.trim() === label);
  const statusRow = (pane: string) =>
    pane.split("\n").find((line) => line.startsWith("auto · ")) ?? "";
  const levelRows = ["default", "low", "medium", "high", "xhigh"];
  const speedRows = ["normal", "fast"];

  /// The row of `labels` that the picker draws highlighted, or "" for none.
  function highlightedRow(escapes: string, labels: readonly string[]): string {
    for (const line of escapes.split("\n")) {
      if (!line.includes(SELECTED_COMPLETION_SGR)) continue;
      const label = labels.find((candidate) => stripAnsi(line).trim() === candidate);
      if (label) return label;
    }
    return "";
  }

  async function waitForHighlight(open: TmuxSession, labels: readonly string[], expected: string) {
    const deadline = Date.now() + 5_000;
    let last = "";
    while (Date.now() < deadline) {
      last = highlightedRow(await open.capturePaneEscapes(), labels);
      if (last === expected) return;
      await Bun.sleep(25);
    }
    throw new Error(`expected the highlight on "${expected}", found "${last}"\n${await open.capturePane()}`);
  }

  async function startColumns(
    profile: Record<string, unknown> = {},
  ): Promise<{ fixture: ReturnType<typeof createModelsMenuFixture>; session: TmuxSession }> {
    const fixture = createModelsMenuFixture();
    writeFileSync(fixture.settingsPath, `${JSON.stringify(profile)}\n`);
    gateway = startFakeGateway([], { models: columnModels });
    session = await TmuxSession.create({
      cwd: fixture.workspace,
      env: {
        HOME: fixture.home,
        AI_GATEWAY_API_KEY: "fake-model-columns-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: pickedModel,
        FX_AUTO_UPGRADE: "0",
      },
      width: 110,
      height: 30,
      stderrPath: fixture.stderrPath,
    });
    await session.waitForComposer(10_000);
    return { fixture, session };
  }

  async function openColumns(
    profile: Record<string, unknown> = {},
  ): Promise<{ fixture: ReturnType<typeof createModelsMenuFixture>; session: TmuxSession }> {
    const { fixture, session } = await startColumns(profile);
    await session.sendLiteralText("/model opus");
    await session.waitForPane((pane) => hasRow(pane, pickedModel), 5_000);
    await session.sendKeys("Enter");
    await session.waitForPane(
      (pane) => composerContains(pane, `/model ${pickedModel}`) && hasRow(pane, "xhigh"),
      5_000,
    );
    return { fixture, session };
  }

  async function quit(open: TmuxSession, fixture: ReturnType<typeof createModelsMenuFixture>) {
    expect(open.isAlive()).toBe(true);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    await open.sendKeys("Escape");
    await open.sendKeys("C-u");
    await open.waitForPane(hasEmptyComposer, 5_000);
    await open.sendText("/quit");
    expect(await open.waitForSessionEnd(TIMEOUT)).toBe(true);
    session = null;
  }

  test(
    "erasing from the speed column shows the effort column with the typed level",
    async () => {
      const { fixture, session: open } = await openColumns();
      await open.sendLiteralText("high");
      await open.sendKeys("Enter");
      await open.waitForPane(
        (pane) => composerContains(pane, `/model ${pickedModel} high`) && hasRow(pane, "normal") && hasRow(pane, "fast"),
        5_000,
      );

      await open.sendKeys("BSpace");
      let pane = await open.waitForPane((current) => hasRow(current, "high") && !hasRow(current, "normal"), 5_000);
      expect(pane).not.toContain("No matching models");
      expect(hasRow(pane, pickedModel)).toBe(false);

      await open.sendKeys("BSpace");
      pane = await open.waitForPane(
        (current) => composerContains(current, `/model ${pickedModel} hig`) && hasRow(current, "high"),
        5_000,
      );
      expect(pane).not.toContain("No matching models");

      await open.sendKeys("Enter");
      await open.waitForPane(
        (current) => composerContains(current, `/model ${pickedModel} high`) && hasRow(current, "normal"),
        5_000,
      );
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "a word deletion in the effort column keeps the effort column",
    async () => {
      const { fixture, session: open } = await openColumns();
      for (const key of ["C-w", "M-BSpace"]) {
        await open.sendLiteralText("me");
        await open.waitForPane((pane) => hasRow(pane, "medium") && !hasRow(pane, "xhigh"), 5_000);
        await open.sendKeys(key);
        const pane = await open.waitForPane((current) => hasRow(current, "xhigh"), 5_000);
        expect(hasRow(pane, pickedModel)).toBe(false);
      }
      await open.sendLiteralText("h");
      const pane = await open.waitForPane((current) => hasRow(current, "high") && !hasRow(current, "low"), 5_000);
      expect(hasRow(pane, pickedModel)).toBe(false);
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "the status line shows no pending pick once Esc hides the effort column",
    async () => {
      const { fixture, session: open } = await openColumns();
      await open.sendKeys("Escape");
      const pane = await open.waitForPane((current) => !hasRow(current, "xhigh"), 5_000);
      expect(statusRow(pane)).not.toContain("⚡");
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "the effort highlight stays on its level while a filter shows it and goes back to the session's level",
    async () => {
      const { fixture, session: open } = await openColumns({ effort: "medium" });
      await waitForHighlight(open, levelRows, "medium");

      // A filter that hides the level, then erased, shows the session's level again.
      await open.sendLiteralText("x");
      await open.waitForPane((pane) => hasRow(pane, "xhigh") && !hasRow(pane, "medium"), 5_000);
      await open.sendKeys("BSpace");
      await open.waitForPane((pane) => hasRow(pane, "medium") && hasRow(pane, "low"), 5_000);
      await waitForHighlight(open, levelRows, "medium");

      // A level the arrows chose stays highlighted while the filter shows it.
      await open.sendKeys("Down");
      await waitForHighlight(open, levelRows, "high");
      await open.sendKeys("Down");
      await waitForHighlight(open, levelRows, "xhigh");
      await open.sendLiteralText("h");
      await open.waitForPane((pane) => hasRow(pane, "high") && !hasRow(pane, "low"), 5_000);
      await waitForHighlight(open, levelRows, "xhigh");
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  for (const fast of [false, true]) {
    test(
      `Enter on every column keeps the session's level and ${fast ? "fast" : "normal"} speed`,
      async () => {
        const { fixture, session: open } = await openColumns({ effort: "medium", fast_mode: fast });
        await waitForHighlight(open, levelRows, "medium");
        await open.sendKeys("Enter");
        await open.waitForPane(
          (pane) => composerContains(pane, `/model ${pickedModel} medium`) && hasRow(pane, "normal"),
          5_000,
        );
        await waitForHighlight(open, speedRows, fast ? "fast" : "normal");

        await open.sendKeys("Enter");
        const pane = await open.waitForPane(
          (current) => hasEmptyComposer(current) && statusRow(current).includes("medium"),
          5_000,
        );
        expect(statusRow(pane).includes("⚡")).toBe(fast);
        await quit(open, fixture);
      },
      TEST_TIMEOUT,
    );
  }

  test(
    "Tab after a typed level highlights the level it wrote",
    async () => {
      const { fixture, session: open } = await openColumns();
      await open.sendLiteralText("hi");
      await open.waitForPane((pane) => hasRow(pane, "xhigh") && hasRow(pane, "high") && !hasRow(pane, "low"), 5_000);
      await open.sendKeys("Tab");
      await open.waitForPane((pane) => composerContains(pane, `/model ${pickedModel} high`), 5_000);
      await waitForHighlight(open, levelRows, "high");
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  for (const speedModel of [
    { id: "provider/fast-only", speed: "fast" },
    { id: "openai/ultra-only", speed: "ultrafast" },
  ]) {
    test(
      `Space and Enter on default or auto take ${speedModel.id}, which has no levels, to its speed column`,
      async () => {
        const { fixture, session: open } = await startColumns();
        const speedColumn = (pane: string) =>
          composerContains(pane, `/model ${speedModel.id} default`) && hasRow(pane, "normal") && hasRow(pane, speedModel.speed);
        // Picking the model writes its only level, `default`, and opens the speed column.
        await open.sendLiteralText(`/model ${speedModel.id}`);
        await open.waitForPane((pane) => hasRow(pane, speedModel.id), 5_000);
        await open.sendKeys("Enter");
        await open.waitForPane(speedColumn, 5_000);

        // Backspace into `default` shows the effort column, and Space goes back.
        await open.sendKeys("BSpace");
        await open.waitForPane((pane) => hasRow(pane, "default") && !hasRow(pane, "normal"), 5_000);
        await open.sendKeys("Space");
        await open.waitForPane(speedColumn, 5_000);

        // Enter goes back too, on `default` and on `auto`, which also names it.
        for (const word of ["default", "auto"]) {
          for (let erased = 0; erased < "default ".length; erased += 1) await open.sendKeys("BSpace");
          await open.waitForPane((pane) => composerContains(pane, `/model ${speedModel.id}`) && !composerContains(pane, "default"), 5_000);
          await open.sendLiteralText(word);
          await open.waitForPane((pane) => composerContains(pane, `/model ${speedModel.id} ${word}`) && !hasRow(pane, "normal"), 5_000);
          await open.sendKeys("Enter");
          await open.waitForPane(speedColumn, 5_000);
        }
        await quit(open, fixture);
      },
      TEST_TIMEOUT,
    );
  }

  test(
    "typed fast on openai/ultra-only highlights ultrafast, and Tab and Enter take it",
    async () => {
      const { fixture, session: open } = await startColumns();
      const typedFast = `/model openai/ultra-only default fast`;
      await open.sendLiteralText("/model openai/ultra-only");
      await open.waitForPane((pane) => hasRow(pane, "openai/ultra-only"), 5_000);
      await open.sendKeys("Enter");
      await open.waitForPane((pane) => composerContains(pane, "/model openai/ultra-only default") && hasRow(pane, "ultrafast"), 5_000);
      await open.sendLiteralText("fast");
      await open.waitForPane((pane) => composerContains(pane, typedFast) && hasRow(pane, "ultrafast") && !hasRow(pane, "normal"), 5_000);
      await waitForHighlight(open, ["ultrafast"], "ultrafast");
      // The status line previews the highlighted speed: the model offers no Fast, so the badge is Ultrafast.
      await open.waitForPane((pane) => statusRow(pane).includes("ultra-only") && statusRow(pane).includes("⚡"), 5_000);

      await open.sendKeys("Tab");
      await open.waitForPane((pane) => composerContains(pane, "/model openai/ultra-only default ultrafast"), 5_000);

      for (let erased = 0; erased < "ultrafast".length; erased += 1) await open.sendKeys("BSpace");
      await open.sendLiteralText("fast");
      await open.waitForPane((pane) => composerContains(pane, typedFast) && hasRow(pane, "ultrafast"), 5_000);
      await open.sendKeys("Enter");
      await open.waitForText("Switched to openai/ultra-only (effort: default, speed: ultrafast)", 5_000);
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "a typed /effort starts on the session's level, as Tab on /effort does",
    async () => {
      const { fixture, session: open } = await startColumns({ effort: "medium" });
      await open.sendLiteralText("/effort ");
      await open.waitForPane((pane) => hasRow(pane, "xhigh"), 5_000);
      await waitForHighlight(open, levelRows, "medium");
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );
});

describe.skipIf(SKIP)("tui: Esc hides a picker list until the next edit", () => {
  const listRow = (pane: string, text: string) =>
    pane.split("\n").some((line) => !isComposerLine(line) && line.includes(text));
  const escModels = [
    { id: "anthropic/claude-opus-4.8", type: "language", released: 400, tags: ["tool-use"], context_window: 1_000_000 },
    { id: "openai/gpt-5.4", type: "language", released: 300, tags: ["tool-use"], context_window: 400_000 },
  ];

  async function start(withGateway: boolean, options: { replies?: string[]; history?: string; skill?: string } = {}) {
    const fixture = createSkillRankingFixture();
    writeFileSync(join(fixture.workspace, "notes-alpha.md"), "alpha\n");
    if (options.skill !== undefined) {
      mkdirSync(join(fixture.home, ".fx", "skills", options.skill), { recursive: true });
      writeFileSync(
        join(fixture.home, ".fx", "skills", options.skill, "SKILL.md"),
        `---\nname: ${options.skill}\ndescription: a skill with a UTF-8 name\n---\n\nBody\n`,
      );
    }
    if (options.history !== undefined) {
      // Prompt history reads only a private profile folder and file.
      chmodSync(join(fixture.home, ".fx"), 0o700);
      writeFileSync(
        join(fixture.home, ".fx", "history.jsonl"),
        `${JSON.stringify({ schema_version: 1, timestamp_ms: 1, workspace_root: fixture.workspace, text: options.history })}\n`,
        { mode: 0o600 },
      );
    }
    const env: Record<string, string | undefined> = {
      HOME: fixture.home,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_AUTO_UPGRADE: "0",
    };
    if (withGateway) {
      gateway = startFakeGateway((options.replies ?? []).map((reply) => fakeGatewayFinalText(reply)), { models: escModels });
      Object.assign(env, {
        AI_GATEWAY_API_KEY: "fake-esc-key",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: "anthropic/claude-opus-4.8",
      });
    }
    session = await TmuxSession.create({ cwd: fixture.workspace, env, width: 120, height: 32, stderrPath: fixture.stderrPath });
    await session.waitForComposer(10_000);
    return { fixture, open: session };
  }

  async function quit(open: TmuxSession, fixture: ReturnType<typeof createSkillRankingFixture>) {
    expect(open.isAlive()).toBe(true);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    await open.sendKeys("C-u");
    await open.waitForPane(hasEmptyComposer, 5_000);
    await open.sendText("/quit");
    expect(await open.waitForSessionEnd(TIMEOUT)).toBe(true);
    session = null;
  }

  const cases = [
    { name: "slash", gateway: false, typed: "/mo", row: "/model", edit: "d" },
    { name: "/model", gateway: true, typed: "/model gp", row: "openai/gpt-5.4", edit: "BSpace" },
    { name: "@ file", gateway: false, typed: "@notes", row: "notes-alpha.md", edit: "BSpace" },
    { name: "$ skill", gateway: false, typed: "$zig", row: "zig-best-practices", edit: "BSpace" },
  ];
  for (const c of cases) {
    test(
      `the ${c.name} list comes back on the next edit after Esc`,
      async () => {
        const { fixture, open } = await start(c.gateway);
        await open.sendLiteralText(c.typed);
        await open.waitForPane((pane) => listRow(pane, c.row), 5_000);
        await open.sendKeys("Escape");
        await open.waitForPane((pane) => !listRow(pane, c.row), 5_000);
        if (c.edit === "BSpace") await open.sendKeys("BSpace");
        else await open.sendLiteralText(c.edit);
        await open.waitForPane((pane) => listRow(pane, c.row), 5_000);
        await quit(open, fixture);
      },
      TEST_TIMEOUT,
    );
  }

  test(
    "the $ skill list comes back when Backspace returns into its word",
    async () => {
      const { fixture, open } = await start(false);
      await open.sendLiteralText("$zig");
      await open.waitForPane((pane) => listRow(pane, "zig-best-practices"), 5_000);
      await open.sendLiteralText(" ");
      await open.waitForPane((pane) => !listRow(pane, "zig-best-practices"), 5_000);
      await open.sendKeys("BSpace");
      await open.waitForPane((pane) => listRow(pane, "zig-best-practices"), 5_000);
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "a $ typed before text opens the skill list, Esc hides it until the next edit, and Enter replaces only its word",
    async () => {
      const { fixture, open } = await start(false);
      await open.sendLiteralText(" fix this");
      await open.waitForPane((pane) => composerContains(pane, " fix this"), 5_000);
      await open.sendKeys("Home");
      await open.sendLiteralText("$z");
      await open.waitForPane((pane) => composerContains(pane, "$z fix this") && listRow(pane, "zig-best-practices"), 5_000);
      await open.sendKeys("Escape");
      await open.waitForPane((pane) => !listRow(pane, "zig-best-practices"), 5_000);
      await open.sendLiteralText("i");
      await open.waitForPane((pane) => composerContains(pane, "$zi fix this") && listRow(pane, "zig-best-practices"), 5_000);
      // The bound skill draws as its name, without the `$`.
      await open.sendKeys("Enter");
      await open.waitForPane(
        (pane) =>
          composerContains(pane, "zig-best-practices fix this") &&
          !composerContains(pane, "$zi") &&
          !listRow(pane, "zig-best-practices"),
        5_000,
      );
      // Ctrl+U in `quit` clears only the text before the cursor.
      await open.sendKeys("End");
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "a $ typed right before a word reads the list's query to the cursor, and Enter keeps that word, as @ does",
    async () => {
      const { fixture, open } = await start(false);
      await open.sendLiteralText("s tail");
      await open.waitForPane((pane) => composerContains(pane, "s tail"), 5_000);
      await open.sendKeys("Home");
      await open.sendLiteralText("$zig");
      await open.waitForPane((pane) => composerContains(pane, "$zigs tail") && listRow(pane, "zig-best-practices"), 5_000);
      // The bound skill draws as its name, without the `$`.
      await open.sendKeys("Enter");
      await open.waitForPane(
        (pane) => composerContains(pane, "zig-best-practices s tail") && !listRow(pane, "zig-best-practices"),
        5_000,
      );
      // Ctrl+U in `quit` clears only the text before the cursor.
      await open.sendKeys("End");
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "the $ skill list comes back when Down brings its draft back after Up",
    async () => {
      const fixture = createSkillRankingFixture();
      // Prompt history reads only a private profile folder and file.
      chmodSync(join(fixture.home, ".fx"), 0o700);
      writeFileSync(
        join(fixture.home, ".fx", "history.jsonl"),
        `${JSON.stringify({ schema_version: 1, timestamp_ms: 1, workspace_root: fixture.workspace, text: "ESC_HISTORY_ENTRY" })}\n`,
        { mode: 0o600 },
      );
      session = await TmuxSession.create({
        cwd: fixture.workspace,
        env: { HOME: fixture.home, AI_GATEWAY_API_KEY: undefined, VERCEL_OIDC_TOKEN: undefined, FX_AUTO_UPGRADE: "0" },
        width: 120,
        height: 32,
        stderrPath: fixture.stderrPath,
      });
      const open = session;
      await open.waitForComposer(10_000);
      await open.sendLiteralText("$zig");
      await open.waitForPane((pane) => listRow(pane, "zig-best-practices"), 5_000);
      await open.sendKeys("Escape");
      await open.waitForPane((pane) => !listRow(pane, "zig-best-practices"), 5_000);
      await open.sendKeys("Home");
      await open.sendKeys("Up");
      await open.waitForPane((pane) => composerContains(pane, "ESC_HISTORY_ENTRY"), 5_000);
      await open.sendKeys("Down");
      await open.waitForPane((pane) => composerContains(pane, "$zig") && listRow(pane, "zig-best-practices"), 5_000);
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  const skillNames = ["zig-best-practices", "workflow-helper"];

  // The skill whose row draws in the selected style. tmux carries a style
  // from one line to the next, so it is read from every SGR since a reset.
  function highlightedSkill(escapes: string): string {
    let style = "";
    for (const line of escapes.split("\n")) {
      for (const part of line.split(/(\x1b\[[0-9;]*m)/)) {
        if (part.startsWith("\x1b[")) {
          style = part === "\x1b[0m" || part === "\x1b[m" ? "" : style + part;
          continue;
        }
        const name = skillNames.find((candidate) => part.trimStart().startsWith(candidate));
        if (name && style.includes("\x1b[1m") && style.includes("38;5;255")) return name;
      }
    }
    return "";
  }

  const firstListedSkill = (pane: string) =>
    pane
      .split("\n")
      .filter((line) => !isComposerLine(line))
      .map((line) => skillNames.find((name) => line.trimStart().startsWith(name)))
      .find((name) => name !== undefined);

  // The list reorders for its query in the frame that moves the highlight.
  async function waitForListHighlighting(open: TmuxSession, expected: string) {
    await open.waitForPane((pane) => firstListedSkill(pane) === expected, 5_000);
    expect(highlightedSkill(await open.capturePaneEscapes())).toBe(expected);
  }

  // The prompt the fake gateway was sent, after the turn that answers it ends.
  async function waitForSentPrompt(open: TmuxSession, reply: string, prompt: string) {
    await open.waitForReplyAndTurnEnd(reply, 15_000);
    expect(gateway!.requests.map((request) => gatewayPromptText(request.body)).some((text) => text.includes(prompt))).toBe(true);
  }

  test(
    "a history recall shows no $ list until an edit, even while a $ list with no rows is open",
    async () => {
      const { fixture, open } = await start(true, { replies: ["RECALL_SENT"], history: "$zig" });
      await open.sendLiteralText("$zzzz");
      await open.waitForPane((pane) => composerContains(pane, "$zzzz"), 5_000);
      await open.sendKeys("Home");
      await open.sendKeys("Up");
      const recalled = await open.waitForPane((pane) => composerContains(pane, "$zig") && !composerContains(pane, "$zzzz"), 5_000);
      expect(listRow(recalled, "zig-best-practices")).toBe(false);
      await open.sendKeys("Enter");
      await waitForSentPrompt(open, "RECALL_SENT", "$zig");
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "a $ list typed before text closes once the cursor leaves its word, and Enter sends the text",
    async () => {
      const { fixture, open } = await start(true, { replies: ["MID_TEXT_SENT"] });
      await open.sendLiteralText(" fix this");
      await open.waitForPane((pane) => composerContains(pane, " fix this"), 5_000);
      await open.sendKeys("Home");
      await open.sendLiteralText("$z");
      await open.waitForPane((pane) => composerContains(pane, "$z fix this") && listRow(pane, "zig-best-practices"), 5_000);
      await open.sendKeys("End");
      await open.sendLiteralText("!");
      await open.waitForPane((pane) => composerContains(pane, "$z fix this!") && !listRow(pane, "zig-best-practices"), 5_000);
      await open.sendKeys("Enter");
      await waitForSentPrompt(open, "MID_TEXT_SENT", "$z fix this!");
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "a cursor move in a $ word moves the list's query with it, so Enter takes the row it highlights",
    async () => {
      const { fixture, open } = await start(false);
      await open.sendLiteralText("s tail");
      await open.waitForPane((pane) => composerContains(pane, "s tail"), 5_000);
      await open.sendKeys("Home");
      await open.sendLiteralText("$zig");
      await open.waitForPane((pane) => composerContains(pane, "$zigs tail"), 5_000);
      await waitForListHighlighting(open, "zig-best-practices");
      // `$|zigs tail`: the query is empty, so the list starts at the fx skill.
      for (let step = 0; step < 3; step += 1) await open.sendKeys("Left");
      await waitForListHighlighting(open, "workflow-helper");
      // The bound skill draws as its name, without the `$`.
      await open.sendKeys("Enter");
      await open.waitForPane(
        (pane) => composerContains(pane, "workflow-helper zigs tail") && !listRow(pane, "workflow-helper"),
        5_000,
      );
      // Ctrl+U in `quit` clears only the text before the cursor.
      await open.sendKeys("End");
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  // Polls the frames until the list draws `expected` highlighted.
  async function waitForHighlightedSkill(open: TmuxSession, expected: string) {
    const deadline = Date.now() + 5_000;
    for (;;) {
      const highlighted = highlightedSkill(await open.capturePaneEscapes());
      if (highlighted === expected) return;
      if (Date.now() > deadline) throw new Error(`the $ list highlights "${highlighted}", not "${expected}"`);
      await Bun.sleep(25);
    }
  }

  test(
    "a $ word typed while another $ list shows starts its own list on its first row",
    async () => {
      const { fixture, open } = await start(false);
      // With no query yet, the list starts at the fx skill.
      await open.sendLiteralText("$");
      await waitForHighlightedSkill(open, "workflow-helper");
      await open.sendKeys("Down");
      await waitForHighlightedSkill(open, "zig-best-practices");
      // A `$` right after the first starts another `$` word, a new query.
      await open.sendLiteralText("$");
      await open.waitForPane((pane) => composerContains(pane, "$$") && listRow(pane, "workflow-helper"), 5_000);
      await waitForHighlightedSkill(open, "workflow-helper");
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "a cursor move that leaves a $ word's matches closes the list, so Enter sends the text",
    async () => {
      const { fixture, open } = await start(true, { replies: ["RIGHT_SENT"] });
      await open.sendLiteralText("x tail");
      await open.waitForPane((pane) => composerContains(pane, "x tail"), 5_000);
      await open.sendKeys("Home");
      await open.sendLiteralText("$zig");
      await open.waitForPane((pane) => composerContains(pane, "$zigx tail") && listRow(pane, "zig-best-practices"), 5_000);
      // `$zigx| tail` matches no skill.
      await open.sendKeys("Right");
      await open.waitForPane((pane) => !listRow(pane, "zig-best-practices"), 5_000);
      await open.sendKeys("Enter");
      await waitForSentPrompt(open, "RIGHT_SENT", "$zigx tail");
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "a $ name with UTF-8 letters keeps its list at the cursor, and Enter puts in the whole skill name",
    async () => {
      const { fixture, open } = await start(false, { skill: "café-tools" });
      const composerLine = (pane: string) => pane.split("\n").find(isComposerLine)?.trim() ?? "";
      await open.sendLiteralText("$caf");
      await open.waitForPane((pane) => listRow(pane, "café-tools"), 5_000);
      await open.sendLiteralText("é");
      await open.waitForPane((pane) => composerContains(pane, "$café") && listRow(pane, "café-tools"), 5_000);
      // The bound skill draws as its name, without the `$`.
      await open.sendKeys("Enter");
      await open.waitForPane((pane) => composerLine(pane) === "┃ café-tools" && !listRow(pane, "café-tools"), 5_000);
      await open.sendKeys("C-u");
      await open.waitForPane(hasEmptyComposer, 5_000);

      await open.sendLiteralText(" tail");
      await open.waitForPane((pane) => composerContains(pane, " tail"), 5_000);
      await open.sendKeys("Home");
      await open.sendLiteralText("$café");
      await open.waitForPane((pane) => composerContains(pane, "$café tail") && listRow(pane, "café-tools"), 5_000);
      await open.sendKeys("Enter");
      await open.waitForPane((pane) => composerLine(pane) === "┃ café-tools tail" && !listRow(pane, "café-tools"), 5_000);
      // Ctrl+U in `quit` clears only the text before the cursor.
      await open.sendKeys("End");
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "the $ list follows the cursor as the @ list does, and a list Esc hid stays hidden while the cursor moves",
    async () => {
      const { fixture, open } = await start(false);
      await open.sendLiteralText("x tail");
      await open.waitForPane((pane) => composerContains(pane, "x tail"), 5_000);
      await open.sendKeys("Home");
      await open.sendLiteralText("$zig");
      await open.waitForPane((pane) => listRow(pane, "zig-best-practices"), 5_000);
      for (const [leave, back] of [["Home", "Right"], ["End", "C-a"], ["C-e", "C-a"]] as const) {
        await open.sendKeys(leave);
        await open.waitForPane((pane) => !listRow(pane, "zig-best-practices"), 5_000);
        await open.sendKeys(back);
        if (back === "C-a") await open.sendKeys("Right");
        await open.waitForPane((pane) => listRow(pane, "zig-best-practices"), 5_000);
      }
      // `$|zigx tail`
      const afterDollar = await open.waitForCursor(() => true);
      await open.sendKeys("Escape");
      await open.waitForPane((pane) => !listRow(pane, "zig-best-practices"), 5_000);
      await open.sendKeys("Right");
      await open.sendKeys("Right");
      await open.sendKeys("Left");
      // fx draws the frame before it places the cursor.
      await open.waitForCursor((at) => at.row === afterDollar.row && at.col === afterDollar.col + 1);
      expect(listRow(await open.capturePane(), "zig-best-practices")).toBe(false);
      // `$|igx tail`: the edit shows the list again.
      await open.sendKeys("BSpace");
      await open.waitForPane((pane) => composerContains(pane, "$igx tail") && listRow(pane, "zig-best-practices"), 5_000);
      // Ctrl+U in `quit` clears only the text before the cursor.
      await open.sendKeys("End");
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );
});

describe.skipIf(SKIP)("tui: every menu search is the composer text", () => {
  const longId = `acme/${"a".repeat(300)}`;
  const searchModels = [
    { id: "openai/gpt-alpha", type: "language", released: 300, tags: ["tool-use"], context_window: 128_000 },
    { id: "anthropic/claude-beta", type: "language", released: 200, tags: ["tool-use"], context_window: 128_000 },
    { id: longId, type: "language", released: 100, tags: ["tool-use"], context_window: 128_000 },
  ];
  // A row of the model list that `/settings` draws under its Model row,
  // which holds only the model's id.
  const nestedModelRow = (pane: string, id: string) =>
    pane.split("\n").some((line) => !isComposerLine(line) && line.trim() === id && /^\s{4,}/.test(line));
  const longSearch = `${"a".repeat(256)}zz`;

  async function start() {
    const fixture = createSkillRankingFixture();
    mkdirSync(join(fixture.home, ".fx", "skills", "long-notes"), { recursive: true });
    writeFileSync(
      join(fixture.home, ".fx", "skills", "long-notes", "SKILL.md"),
      `---\nname: long-notes\ndescription: ${"a".repeat(300)}\n---\n\nLong body\n`,
    );
    gateway = startFakeGateway([], { models: searchModels });
    session = await TmuxSession.create({
      cwd: fixture.workspace,
      env: {
        HOME: fixture.home,
        AI_GATEWAY_API_KEY: "fake-menu-search-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: "openai/gpt-alpha",
        FX_AUTO_UPGRADE: "0",
      },
      width: 120,
      height: 40,
      stderrPath: fixture.stderrPath,
    });
    await session.waitForComposer(10_000);
    return { fixture, open: session };
  }

  async function quit(open: TmuxSession, fixture: ReturnType<typeof createSkillRankingFixture>) {
    expect(open.isAlive()).toBe(true);
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    await open.sendKeys("Escape");
    await open.sendKeys("C-u");
    await open.waitForPane(hasEmptyComposer, 5_000);
    await open.sendText("/quit");
    expect(await open.waitForSessionEnd(TIMEOUT)).toBe(true);
    session = null;
  }

  async function openSettingsModelList(open: TmuxSession) {
    await open.sendText("/settings");
    await waitForSettingsMenu(open);
    await open.sendLiteralText("model");
    await open.waitForPane((pane) => /^\s*Model\s+openai\/gpt-alpha/m.test(pane) && !pane.includes("Permission mode"), 5_000);
    await open.sendKeys("Enter");
  }

  test(
    "the /settings Model list opens with the composer cleared and owns the search",
    async () => {
      const { fixture, open } = await start();
      await openSettingsModelList(open);
      await open.waitForPane(
        (pane) =>
          hasEmptyComposer(pane) &&
          nestedModelRow(pane, "openai/gpt-alpha") &&
          nestedModelRow(pane, "anthropic/claude-beta"),
        5_000,
      );

      // The search filters the model list, not the setting rows.
      await open.sendLiteralText("beta");
      const filtered = await open.waitForPane(
        (pane) => composerContains(pane, "beta") && nestedModelRow(pane, "anthropic/claude-beta") && !nestedModelRow(pane, "openai/gpt-alpha"),
        5_000,
      );
      expect(filtered).toContain("Permission mode");
      await open.sendKeys("BSpace");
      await open.waitForPane(
        (pane) => composerContains(pane, "bet") && nestedModelRow(pane, "anthropic/claude-beta") && pane.includes("Permission mode"),
        5_000,
      );

      // Choosing a model gives the search back to the setting rows, empty.
      await open.sendKeys("Enter");
      const chosen = await open.waitForPane(
        (pane) => /^\s*Model\s+anthropic\/claude-beta/m.test(pane) && hasEmptyComposer(pane),
        5_000,
      );
      expect(chosen).toContain("Permission mode");
      expect(nestedModelRow(chosen, "openai/gpt-alpha")).toBe(false);
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "Tab in the /settings Model list changes the provider tab, as in the /model catalog",
    async () => {
      const { fixture, open } = await start();
      await openSettingsModelList(open);
      await open.waitForPane((pane) => nestedModelRow(pane, "openai/gpt-alpha") && nestedModelRow(pane, "anthropic/claude-beta"), 5_000);

      await open.sendKeys("Tab");
      const anthropic = await open.waitForPane(
        (pane) => nestedModelRow(pane, "anthropic/claude-beta") && !nestedModelRow(pane, "openai/gpt-alpha"),
        5_000,
      );
      expect(anthropic).toContain("models  < Anthropic >");
      expect(anthropic).toContain("tab provider");
      await open.sendKeys("BTab");
      await open.waitForPane((pane) => nestedModelRow(pane, "openai/gpt-alpha") && nestedModelRow(pane, "anthropic/claude-beta"), 5_000);
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "a /model search longer than 256 bytes filters with the whole text",
    async () => {
      const { fixture, open } = await start();
      await open.sendText("/model");
      await waitForModelsMenu(open, 3);
      // Only the first 256 bytes match the long id: the whole text matches nothing.
      await open.pasteText(longSearch);
      await waitForModelsMenu(open, 0);
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );

  test(
    "a /skills search longer than 256 bytes filters with the whole text",
    async () => {
      const { fixture, open } = await start();
      await open.sendText("/skills");
      const opened = await waitForSkillsMenu(open, 3);
      expect(opened.join("\n")).toContain("long-notes");
      await open.pasteText(longSearch.slice(0, 256));
      await waitForSkillsMenu(open, 1);
      await open.sendLiteralText("zz");
      await waitForSkillsMenu(open, 0);
      await quit(open, fixture);
    },
    TEST_TIMEOUT,
  );
});
