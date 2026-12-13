import { describe, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import {
  appendFileSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { MAX_TAPE_FRAME_BYTES, readTapeFrames, readWholeStdoutFrames, readWholeTape, type TapeFrame } from "./render-lab/tape";
import { tapeHoldsText, writtenBytes, writtenBytesHolding, writtenBytesThroughEcho } from "./tape-writes";
import { tapeBytes } from "./render-lab/joined-stdout";
import {
  composerContains,
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  hasEmptyComposer,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
  shellQuote,
} from "./tmux-helpers";

const ENABLED = process.env.FX_TUI_PERFORMANCE === "1";
const LIVE_ENABLED = process.env.FX_E2E_REAL_API === "1" &&
  typeof process.env.AI_GATEWAY_API_KEY === "string" &&
  process.env.AI_GATEWAY_API_KEY.length > 0;
const WARMUPS = 5;
const SAMPLES = 50;
const LOCAL_BUDGETS_MS = { p50: 8, p90: 12, p95: 17 } as const;
const BACKGROUND_WORK_BUDGETS_MS = { p50: 12, p90: 17, p95: 17 } as const;
const EXTERNAL_REFRESH_BUDGETS_MS = { p50: 17, p90: 17, p95: 17 } as const;
const ACTIVE_TURN_DESCRIPTOR_BUDGET = 7;
const TIMEOUT = 60_000;
const TAPE_FRAME_WAIT_TIMEOUT_MS = 100;
// After the query, a frame repaints only the changed cells. The first row the
// query changes is drawn whole; the rows under it change only their digits,
// and the count of `↓ 139 more` too.
const SKILLS_QUERY_TAPE_MARKER = "needle-skill-002";
// The open skills list's header. The slash menu for a typed `/skills` lists
// the same skill names, so a name alone does not show the list is open.
const SKILLS_LIST_MARKER = "skills   < All >";
const CONTROL_U = 0x15;

const LOCAL_MENU_ACTIONS = [
  { name: "helpOpen", command: "/help", marker: "[All]  General" },
  { name: "settingsOpen", command: "/settings", marker: "Settings" },
  { name: "modelOpen", command: "/model", marker: "models" },
  { name: "resumeOpen", command: "/resume", marker: "Sessions " },
  { name: "mcpOpen", command: "/mcp", marker: "no MCP servers." },
  { name: "usageOpen", command: "/usage", marker: "Usage: API key" },
  { name: "statuslineOpen", command: "/statusline", marker: "Status line" },
  { name: "workspaceOpen", command: "/workspace", marker: "Additional directories" },
] as const;

const MEASURED_ACTION_NAMES = [
  "composerEdit",
  "slashOpen",
  "slashQuery",
  "dollarOpen",
  "dollarQuery",
  "fileQuery",
  "questionNavigate",
  "approvalNavigate",
  "fullOpen",
  "fullScroll",
  "fullScrollCacheMiss",
  "skillsOpen",
  "skillsQuery",
  "loginOpen",
  ...LOCAL_MENU_ACTIONS.map((action) => action.name),
] as const;

const INFORMATIONAL_PANE_ACTION_NAMES = new Set<string>();

type Samples = {
  firstPaint: number[];
  contentReady: number[];
};

type ResourceSnapshot = {
  rssKib: number;
  threads: number;
  descriptors: number;
};

function findSessionId(value: unknown): string | undefined {
  if (typeof value === "string") {
    try {
      return findSessionId(JSON.parse(value));
    } catch {
      return undefined;
    }
  }
  if (Array.isArray(value)) {
    for (const item of value) {
      const found = findSessionId(item);
      if (found !== undefined) return found;
    }
    return undefined;
  }
  if (value === null || typeof value !== "object") return undefined;
  const record = value as Record<string, unknown>;
  if (typeof record.session_id === "string") return record.session_id;
  for (const child of Object.values(record)) {
    const found = findSessionId(child);
    if (found !== undefined) return found;
  }
  return undefined;
}

function percentile(values: readonly number[], fraction: number): number {
  const sorted = [...values].sort((left, right) => left - right);
  return sorted[Math.min(sorted.length - 1, Math.ceil(sorted.length * fraction) - 1)]!;
}

function summary(values: readonly number[]) {
  return {
    count: values.length,
    p50: percentile(values, 0.5),
    p90: percentile(values, 0.9),
    p95: percentile(values, 0.95),
    max: Math.max(...values),
    failures: 0,
  };
}

function stripTerminalEscapes(text: string): string {
  // CSI and OSC first, then every other ECMA-35 escape, such as ESC 7 or
  // ESC ( B, so no byte of one is left as text (FXC-4133).
  return text.replace(/\x1b\[[0-9:;<=>?]*[ -\/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[ -\/]*[0-~]/g, "");
}

function frameLatency(
  frames: readonly TapeFrame[],
  fromIndex: number,
  contentMarker?: string,
): { firstPaint: number; contentReady: number } | undefined {
  const inputIndex = frames.findIndex((frame, index) =>
    index >= fromIndex && frame.kind === 2
  );
  if (inputIndex < 0) throw new Error("recording did not contain the measured stdin frame");

  let elapsed = 0;
  let firstPaint: number | undefined;
  let lastPaint: number | undefined;
  let output = "";
  for (let index = inputIndex + 1; index < frames.length; index += 1) {
    const frame = frames[index]!;
    elapsed += frame.deltaMs;
    if (frame.kind === 2) break;
    if (frame.kind !== 1) continue;
    firstPaint ??= elapsed;
    lastPaint = elapsed;
    output += frame.payload.toString("utf8");
    if (
      contentMarker !== undefined &&
      (output.includes(contentMarker) || stripTerminalEscapes(output).includes(contentMarker))
    ) {
      return { firstPaint, contentReady: elapsed };
    }
  }
  // A marker that is not on the tape yet is not a result: the caller re-reads.
  if (contentMarker !== undefined) return undefined;
  if (firstPaint !== undefined && lastPaint !== undefined) {
    return { firstPaint, contentReady: lastPaint };
  }
  throw new Error(
    `recording did not contain content-ready stdout after input; marker=${JSON.stringify(contentMarker)}`,
  );
}

async function measureAction(
  tapePath: string,
  action: () => void,
  waitReady: () => Promise<unknown>,
  contentMarker?: string,
  // fx writes each tape frame after handing the bytes to the terminal, so the
  // pane can show a frame before the tape has it. The tape is read again until
  // it holds the action's frames: a marked action's marker, or an unmarked
  // action's first paint after its input. A frame that never lands still fails
  // at this bound, and the read before the action waits for a whole tape
  // within it too.
  tapeWaitMs = TIMEOUT,
): Promise<{ firstPaint: number; contentReady: number }> {
  const fromIndex = (await readWholeTape(tapePath, tapeWaitMs)).length;
  action();
  await waitReady();
  const deadline = Date.now() + tapeWaitMs;
  let lastError: unknown;
  while (true) {
    try {
      const frames = await readWholeTape(tapePath, Math.max(0, deadline - Date.now()));
      const latency = frameLatency(frames, fromIndex, contentMarker);
      if (latency !== undefined) return latency;
      lastError = new Error(
        `recording did not contain content-ready stdout after input; marker=${JSON.stringify(contentMarker)}`,
      );
    } catch (error) {
      lastError = error;
    }
    if (Date.now() >= deadline) throw lastError;
    await Bun.sleep(1);
  }
}

async function waitForPaneText(
  session: TmuxSession,
  marker: string,
  before: string,
  timeoutMs = TIMEOUT,
): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const pane = await session.capturePane();
    if (pane !== before && pane.includes(marker)) return;
    await Bun.sleep(1);
  }
  throw new Error(`terminal pane did not show ${JSON.stringify(marker)}`);
}

async function waitForTapeQuiescence(
  tapePath: string,
  quietMs = 20,
  timeoutMs = TIMEOUT,
): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  let lastLength = (await readWholeTape(tapePath, timeoutMs)).length;
  let quietSince = Date.now();
  while (Date.now() < deadline) {
    await Bun.sleep(2);
    const length = (await readWholeTape(tapePath, Math.max(0, deadline - Date.now()))).length;
    if (length !== lastLength) {
      lastLength = length;
      quietSince = Date.now();
      continue;
    }
    if (Date.now() - quietSince >= quietMs) return;
  }
  throw new Error("recording did not become quiescent before the next action");
}

async function waitForEscapedPaneChange(
  session: TmuxSession,
  before: string,
  label: string,
  timeoutMs = TIMEOUT,
): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await session.capturePaneEscapes() !== before) return;
    await Bun.sleep(2);
  }
  throw new Error(`${label} did not produce a changed escaped pane`);
}

// Clears the composer and returns once fx has read the C-u, as its stdin
// frame on the tape shows. In an empty composer C-u changes nothing on the
// pane, so a pane wait alone can return before fx reads the key; the next
// measureAction would then start at that late frame, not at its own input.
async function clearComposerReadByFx(
  session: Pick<TmuxSession, "sendKeysImmediate" | "waitForComposer">,
  tapePath: string,
  timeoutMs = TIMEOUT,
): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  const fromIndex = (await readWholeTape(tapePath, timeoutMs)).length;
  session.sendKeysImmediate(["C-u"]);
  while (
    !(await readWholeTape(tapePath, Math.max(0, deadline - Date.now())))
      .slice(fromIndex)
      .some((frame) => frame.kind === 2 && frame.payload.includes(CONTROL_U))
  ) {
    if (Date.now() >= deadline) throw new Error("recording did not contain the C-u stdin frame");
    await Bun.sleep(1);
  }
  await session.waitForComposer(Math.max(1, deadline - Date.now()));
}

async function closeSurface(
  session: TmuxSession,
  visibleMarker: string,
  closeKey = "Escape",
): Promise<void> {
  session.sendKeysImmediate([closeKey, "C-u"]);
  await session.waitForPane(
    (pane) => hasEmptyComposer(pane) && !pane.includes(visibleMarker),
    TIMEOUT,
  );
}

function appendMeasured(samples: Samples, value: { firstPaint: number; contentReady: number }) {
  samples.firstPaint.push(value.firstPaint);
  samples.contentReady.push(value.contentReady);
}

function resourceSnapshot(pid: number): ResourceSnapshot {
  const rssKib = Number.parseInt(
    execFileSync("ps", ["-o", "rss=", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 }).trim(),
    10,
  );
  const threads = process.platform === "linux"
    ? Number.parseInt(
      readFileSync(`/proc/${pid}/status`, "utf8").match(/^Threads:\s+(\d+)$/m)?.[1] ?? "0",
      10,
    )
    : execFileSync("ps", ["-M", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 })
      .trim().split("\n").length - 1;
  const descriptors = process.platform === "linux"
    ? readdirSync(`/proc/${pid}/fd`).length
    : execFileSync("lsof", ["-p", String(pid), "-Fn"], { encoding: "utf8", timeout: 10_000 })
      .split("\n").filter((line) => line.startsWith("n")).length;
  return { rssKib, threads, descriptors };
}

async function peakResourcesWhile(
  pid: number,
  work: () => Promise<unknown>,
): Promise<ResourceSnapshot> {
  let settled = false;
  const pending = work().finally(() => {
    settled = true;
  });
  let peak = resourceSnapshot(pid);
  while (!settled) {
    const current = resourceSnapshot(pid);
    peak = {
      rssKib: Math.max(peak.rssKib, current.rssKib),
      threads: Math.max(peak.threads, current.threads),
      descriptors: Math.max(peak.descriptors, current.descriptors),
    };
    await Bun.sleep(5);
  }
  await pending;
  return peak;
}

async function waitForResourceQuiescence(
  pid: number,
  expected: ResourceSnapshot,
  timeoutMs = 5_000,
): Promise<ResourceSnapshot> {
  const deadline = Date.now() + timeoutMs;
  let current = resourceSnapshot(pid);
  while (Date.now() < deadline) {
    if (
      current.threads === expected.threads &&
      current.descriptors === expected.descriptors
    ) return current;
    await Bun.sleep(25);
    current = resourceSnapshot(pid);
  }
  throw new Error(
    `resources did not return to baseline: ` +
      `expected threads/fds=${expected.threads}/${expected.descriptors} ` +
      `received=${current.threads}/${current.descriptors}`,
  );
}

async function waitForResourceStability(
  pid: number,
  quietMs = 500,
  timeoutMs = 5_000,
): Promise<ResourceSnapshot> {
  const deadline = Date.now() + timeoutMs;
  let current = resourceSnapshot(pid);
  let stableSince = Date.now();
  while (Date.now() < deadline) {
    await Bun.sleep(25);
    const next = resourceSnapshot(pid);
    if (
      next.threads !== current.threads ||
      next.descriptors !== current.descriptors
    ) {
      current = next;
      stableSince = Date.now();
      continue;
    }
    current = next;
    if (Date.now() - stableSince >= quietMs) return current;
  }
  throw new Error("resources did not become stable after feature warmup");
}

function longTranscript(): string {
  const rows: string[] = [];
  for (let index = 0; index < 2_100; index += 1) {
    if (index === 0) rows.push("PERF_TRANSCRIPT_HEAD");
    else if (index === 1_050) rows.push("PERF_TRANSCRIPT_MIDDLE");
    else if (index === 2_099) rows.push("PERF_TRANSCRIPT_TAIL");
    else if (index % 17 === 0) rows.push(`| ${index} | wide unicode 𝒇x 漢字 | wrapped ${"x".repeat(96)} |`);
    else if (index % 11 === 0) rows.push("");
    else rows.push(`transcript row ${String(index).padStart(4, "0")}`);
  }
  return rows.join("\n");
}

function createFixture() {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tui-performance-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const skillsRoot = join(workspace, ".agents", "skills");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(skillsRoot, { recursive: true });
  const hash = createHash("sha256");
  let generationSkillPath = "";
  for (let index = 0; index < 289; index += 1) {
    const name = index === 0
      ? "generation-skill-000"
      : index % 2 === 0
      ? `needle-skill-${String(index).padStart(3, "0")}`
      : `other-skill-${String(index).padStart(3, "0")}`;
    const body = `---\nname: ${name}\ndescription: performance fixture ${index}\n---\nbody ${index}\n`;
    const dir = join(skillsRoot, name);
    mkdirSync(dir, { recursive: true });
    const skillPath = join(dir, "SKILL.md");
    writeFileSync(skillPath, body);
    if (index === 0) generationSkillPath = skillPath;
    hash.update(body);
  }
  const transcript = longTranscript();
  writeFileSync(join(workspace, "performance-target.txt"), "fixture\n");
  hash.update(transcript);
  return {
    root,
    home,
    workspace: realpathSync(workspace),
    tapePath: join(root, "performance.fxtape"),
    stderrPath: join(root, "stderr.log"),
    fixtureHash: hash.digest("hex"),
    transcript,
    generationSkillPath,
  };
}

function writeGenerationSkill(path: string, generation: number): string {
  const name = `generation-skill-${String(generation).padStart(3, "0")}`;
  writeFileSync(
    path,
    `---\nname: ${name}\ndescription: current catalog generation ${generation}\n---\nbody ${generation}\n`,
  );
  return name;
}

function sendOverlappingSkillCommands(
  session: TmuxSession,
  newestSkill: string,
): void {
  session.run([
    "send-keys", "-t", session.name, "-l", "--", "/skills",
    ";", "send-keys", "-t", session.name, "Enter",
    ";", "send-keys", "-t", session.name, "-l", "--",
    `/skills show ${newestSkill}`,
    ";", "send-keys", "-t", session.name, "Enter",
  ]);
}

test.skipIf(!tmuxAvailable())(
  "overlapping skill commands keep the latest action and the shell alive",
  async () => {
    const fixture = createFixture();
    let session: TmuxSession | null = null;
    try {
      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          NO_COLOR: "1",
        },
        stderrPath: fixture.stderrPath,
        width: 104,
        height: 30,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/skills");
      await session.waitForText("↓ 284 more", TIMEOUT);
      await closeSurface(session, "skills   < All >");

      const newest = writeGenerationSkill(fixture.generationSkillPath, 999);
      sendOverlappingSkillCommands(session, newest);
      await session.waitForText(newest, TIMEOUT);
      await session.waitForText("↓ 284 more", TIMEOUT);
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    } finally {
      await session?.kill();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  },
  120_000,
);

test.skipIf(!tmuxAvailable())(
  "prompt admission treats missing HOME as an empty optional skill catalog",
  async () => {
    const fixture = createFixture();
    const noHomeGateway = startFakeGateway([
      fakeGatewayFinalText("MISSING_HOME_PROMPT_OK"),
    ]);
    let active: TmuxSession | null = null;
    try {
      active = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: fixture.workspace,
        env: {
          HOME: undefined,
          AI_GATEWAY_API_KEY: "missing-home-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: noHomeGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: noHomeGateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_SOUND: "0",
          NO_COLOR: "1",
        },
        stderrPath: fixture.stderrPath,
        width: 104,
        height: 30,
      });
      await active.waitForComposer(TIMEOUT);
      await active.sendText("Submit without an optional home directory.");
      const pane = await active.waitForText("MISSING_HOME_PROMPT_OK", 5_000);
      expect(pane).not.toContain("HomeNotSet");
      // With no HOME the chat cannot be saved, and fx says so in words (RULES R3.8).
      expect(pane).toContain("Sessions are not saved: HOME is not set");
      expect(noHomeGateway.requestCount()).toBe(1);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    } finally {
      await active?.kill();
      noHomeGateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  },
  30_000,
);

test.skipIf(!tmuxAvailable())(
  "skills refresh discovers SKILL.md added inside an existing candidate directory",
  async () => {
    const fixture = createFixture();
    const candidate = join(
      fixture.workspace,
      ".agents",
      "skills",
      "late-skill",
    );
    mkdirSync(candidate);
    let active: TmuxSession | null = null;
    try {
      active = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          NO_COLOR: "1",
        },
        stderrPath: fixture.stderrPath,
        width: 104,
        height: 30,
      });
      await active.waitForComposer(TIMEOUT);
      await active.sendText("/skills");
      await active.waitForText("↓ 284 more", TIMEOUT);
      await closeSurface(active, "skills   < All >");

      writeFileSync(
        join(candidate, "SKILL.md"),
        "---\nname: late-skill\ndescription: created inside an existing candidate\n---\nbody\n",
      );
      await active.sendText("/skills");
      const refreshed = await active.waitForText("late-skill", TIMEOUT);
      expect(refreshed).toContain("↓ 285 more");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    } finally {
      await active?.kill();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  },
  30_000,
);

test.skipIf(!tmuxAvailable())(
  "skills refresh preserves the canonical catalog for a symlinked HOME",
  async () => {
    const fixture = createFixture();
    const linkedHome = join(fixture.root, "linked-home");
    const globalSkill = join(
      fixture.home,
      ".agents",
      "skills",
      "global-skill",
    );
    mkdirSync(globalSkill, { recursive: true });
    writeFileSync(
      join(globalSkill, "SKILL.md"),
      "---\nname: global-skill\ndescription: survives canonical home refresh\n---\nbody\n",
    );
    symlinkSync(fixture.home, linkedHome, "dir");
    const linkedHomeGateway = startFakeGateway([
      fakeGatewayFinalText("SYMLINKED_HOME_PROMPT_OK"),
    ]);
    let active: TmuxSession | null = null;
    try {
      active = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: fixture.workspace,
        env: {
          HOME: linkedHome,
          AI_GATEWAY_API_KEY: "symlinked-home-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: linkedHomeGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: linkedHomeGateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_SOUND: "0",
          NO_COLOR: "1",
        },
        stderrPath: fixture.stderrPath,
        width: 104,
        height: 30,
      });
      await active.waitForComposer(TIMEOUT);
      active.sendLiteralImmediate("$global");
      await active.waitForText("global-skill", TIMEOUT);
      await closeSurface(active, "skills   < All >");

      sendOverlappingSkillCommands(active, "global-skill");
      await active.waitForText("global-skill", 5_000);
      await closeSurface(active, "skills   <");
      // `/skills show` scrolls to its skill; from the top, the more row
      // counts the whole catalog: 5 shown and 285 below.
      await active.sendText("/skills");
      await active.waitForText("↓ 285 more", 5_000);
      await closeSurface(active, "skills   <");

      await active.sendText("Submit after canonical home refresh.");
      await active.waitForText("SYMLINKED_HOME_PROMPT_OK", TIMEOUT);
      expect(linkedHomeGateway.requestCount()).toBe(1);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    } finally {
      await active?.kill();
      linkedHomeGateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  },
  60_000,
);

test.skipIf(!ENABLED || !tmuxAvailable())(
  "interactive terminal surfaces stay within one frame at p95",
  async () => {
    const fixture = createFixture();
    const secondTranscript = fixture.transcript.replace(
      "PERF_TRANSCRIPT_TAIL",
      "PERF_SECOND_TRANSCRIPT_TAIL",
    );
    let hostedTerminalSessionId = "";
    const gateway = startFakeGateway([
      fakeGatewayFinalText(fixture.transcript),
      fakeGatewayToolCall("performance-question", "ask_user_question", {
        questions: [{
          question: "Which performance path should I use?",
          options: [
            { label: "Alpha path", description: "Use the first path." },
            { label: "Beta path", description: "Use the second path." },
          ],
        }],
      }),
      fakeGatewayFinalText("PERF_QUESTION_DONE"),
      fakeGatewayToolCall("performance-approval", "shell", {
        request: {
          action: "run",
          command: "touch performance-approval.txt",
          profile: "clean",
          timeout_ms: 600_000,
        },
      }),
      fakeGatewayFinalText("PERF_APPROVAL_DONE"),
      fakeGatewayToolCall("performance-terminal", "shell", {
        request: {
          action: "run",
          cwd: fixture.workspace,
          command:
            "printf 'PERF_TERMINAL_READY\\n'; " +
            "while :; do sleep 1; done",
          profile: "clean",
          tty: true,
          yield_time_ms: 0,
        },
      }),
      (body) => {
        hostedTerminalSessionId = findSessionId(JSON.parse(body)) ?? "";
        if (hostedTerminalSessionId.length === 0) {
          throw new Error("terminal start result did not contain a session id");
        }
        return fakeGatewayFinalText("PERF_TERMINAL_AGENT_READY");
      },
      () => fakeGatewayToolCall("performance-terminal-close", "shell", {
        request: {
          action: "stop",
          session_id: hostedTerminalSessionId,
          force: true,
        },
      }),
      fakeGatewayFinalText("PERF_TERMINAL_CLOSED"),
      fakeGatewayFinalText(secondTranscript),
    ]);
    let session: TmuxSession | null = null;
    try {
      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-performance-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_PERMISSION_MODE: "ask",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_RECORD: fixture.tapePath,
          FX_RECORD_INPUT: "1",
          NO_COLOR: "1",
        },
        stderrPath: fixture.stderrPath,
        width: 104,
        height: 30,
        minimumHistoryLines: 20_000,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Build the performance transcript.");
      await session.waitForText("PERF_TRANSCRIPT_TAIL", TIMEOUT);

      // One correctness cycle also fences the inline prewarm before timing.
      session.sendKeysImmediate(["C-o"]);
      await session.waitForText("esc close · pgup/pgdn scroll", TIMEOUT);
      expect(await session.captureFullScrollback()).toContain("PERF_TRANSCRIPT_HEAD");
      session.sendKeysImmediate(["Escape"]);
      await session.waitForComposer(TIMEOUT);

      const samples = Object.fromEntries(
        MEASURED_ACTION_NAMES.map((name) => [
          name,
          { firstPaint: [], contentReady: [] } as Samples,
        ]),
      ) as Record<(typeof MEASURED_ACTION_NAMES)[number], Samples>;
      const pid = session.processPid();
      const preFeatureResources = resourceSnapshot(pid);

      for (let cycle = 0; cycle < WARMUPS + SAMPLES; cycle += 1) {
        const open = await measureAction(
          fixture.tapePath,
          () => session!.sendKeysImmediate(["C-o"]),
          () => session!.waitForText("esc close · pgup/pgdn scroll", TIMEOUT),
          "esc close · pgup/pgdn scroll",
        );
        const beforeScroll = await session.capturePane();
        const scroll = await measureAction(
          fixture.tapePath,
          () => session!.sendKeysImmediate(["Up"]),
          () => session!.waitForPane(
            (pane) => pane !== beforeScroll && pane.includes("esc close · pgup/pgdn scroll"),
            TIMEOUT,
          ),
        );
        session.sendKeysImmediate(["Escape"]);
        await session.waitForComposer(TIMEOUT);
        if (cycle >= WARMUPS) {
          appendMeasured(samples.fullOpen, open);
          appendMeasured(samples.fullScroll, scroll);
        }
      }

      session.sendKeysImmediate(["C-o"]);
      await session.waitForText("esc close · pgup/pgdn scroll", TIMEOUT);
      let beforePrime = await session.capturePane();
      // The first key moves one viewport into the three-viewport prepared
      // window. Each loop then moves to its edge before the measured key
      // crosses that edge and waits for the replacement window.
      session.sendKeysImmediate(["PageUp"]);
      await session.waitForPane(
        (pane) => pane !== beforePrime && pane.includes("esc close · pgup/pgdn scroll"),
        TIMEOUT,
      );
      await waitForTapeQuiescence(fixture.tapePath);
      for (let cycle = 0; cycle < WARMUPS + SAMPLES; cycle += 1) {
        const key = cycle % 2 === 0 ? "PageUp" : "PageDown";
        beforePrime = await session.capturePane();
        session.sendKeysImmediate([key]);
        await session.waitForPane(
          (pane) => pane !== beforePrime && pane.includes("esc close · pgup/pgdn scroll"),
          TIMEOUT,
        );
        await waitForTapeQuiescence(fixture.tapePath);
        const beforeMiss = await session.capturePane();
        const cacheMiss = await measureAction(
          fixture.tapePath,
          () => session!.sendKeysImmediate([key]),
          () => session!.waitForPane(
            (pane) => pane !== beforeMiss && pane.includes("esc close · pgup/pgdn scroll"),
            TIMEOUT,
          ),
        );
        if (cycle >= WARMUPS) {
          appendMeasured(samples.fullScrollCacheMiss, cacheMiss);
        }
      }
      session.sendKeysImmediate(["Escape"]);
      await session.waitForComposer(TIMEOUT);

      for (let cycle = 0; cycle < WARMUPS + SAMPLES; cycle += 1) {
        const generationName = writeGenerationSkill(
          fixture.generationSkillPath,
          cycle + 1,
        );
        await session.sendLiteralText("/skills");
        await session.waitForPane((pane) => composerContains(pane, "/skills"), TIMEOUT);
        const open = await measureAction(
          fixture.tapePath,
          () => session!.sendKeysImmediate(["Enter"]),
          () => session!.waitForPane(
            (pane) => pane.includes(SKILLS_LIST_MARKER) && pane.includes(generationName),
            TIMEOUT,
          ),
          generationName,
        );
        const query = await measureAction(
          fixture.tapePath,
          () => session!.sendLiteralImmediate("needle"),
          () => session!.waitForText("↓ 139 more", TIMEOUT),
          SKILLS_QUERY_TAPE_MARKER,
        );
        session.sendKeysImmediate(["Escape"]);
        await session.waitForComposer(TIMEOUT);
        if (cycle >= WARMUPS) {
          appendMeasured(samples.skillsOpen, open);
          appendMeasured(samples.skillsQuery, query);
        }
      }

      for (let cycle = 0; cycle < WARMUPS + SAMPLES; cycle += 1) {
        await clearComposerReadByFx(session, fixture.tapePath);
        const open = await measureAction(
          fixture.tapePath,
          () => session!.sendLiteralImmediate("/login "),
          () => session!.waitForPane(
            (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
            TIMEOUT,
          ),
          "vercel",
        );
        if (cycle >= WARMUPS) appendMeasured(samples.loginOpen, open);
      }

      for (let cycle = 0; cycle < WARMUPS + SAMPLES; cycle += 1) {
        await clearComposerReadByFx(session, fixture.tapePath);
        const marker = `performance-edit-${cycle}`;
        const edit = await measureAction(
          fixture.tapePath,
          () => session!.sendLiteralImmediate(marker),
          () => session!.waitForText(marker, TIMEOUT),
          marker,
        );
        session.sendKeysImmediate(["C-u"]);
        await session.waitForComposer(TIMEOUT);
        if (cycle >= WARMUPS) appendMeasured(samples.composerEdit, edit);
      }

      for (let cycle = 0; cycle < WARMUPS + SAMPLES; cycle += 1) {
        const slashOpen = await measureAction(
          fixture.tapePath,
          () => session!.sendLiteralImmediate("/"),
          // The first command's description marks the menu's first rows.
          () => session!.waitForText("show available slash commands", TIMEOUT),
          "show available slash commands",
        );
        const slashQuery = await measureAction(
          fixture.tapePath,
          () => session!.sendLiteralImmediate("he"),
          () => session!.waitForPane(
            (pane) => composerContains(pane, "/he") &&
              pane.includes("show available slash commands"),
            TIMEOUT,
          ),
          "show available slash commands",
        );
        await closeSurface(session, "show available slash commands");
        if (cycle >= WARMUPS) {
          appendMeasured(samples.slashOpen, slashOpen);
          appendMeasured(samples.slashQuery, slashQuery);
        }
      }

      for (let cycle = 0; cycle < WARMUPS + SAMPLES; cycle += 1) {
        const dollarOpen = await measureAction(
          fixture.tapePath,
          () => session!.sendLiteralImmediate("$"),
          () => session!.waitForText("↓ 284 more", TIMEOUT),
          "↓ 284 more",
        );
        const dollarQuery = await measureAction(
          fixture.tapePath,
          () => session!.sendLiteralImmediate("needle"),
          () => session!.waitForText("↓ 139 more", TIMEOUT),
          SKILLS_QUERY_TAPE_MARKER,
        );
        await closeSurface(session, "skills   < All >");
        if (cycle >= WARMUPS) {
          appendMeasured(samples.dollarOpen, dollarOpen);
          appendMeasured(samples.dollarQuery, dollarQuery);
        }
      }

      for (let cycle = 0; cycle < WARMUPS + SAMPLES; cycle += 1) {
        const fileQuery = await measureAction(
          fixture.tapePath,
          () => session!.sendLiteralImmediate("@performance"),
          () => session!.waitForText("performance-target.txt", TIMEOUT),
          "performance-target.txt",
        );
        await closeSurface(session, "performance-target.txt");
        if (cycle >= WARMUPS) appendMeasured(samples.fileQuery, fileQuery);
      }

      for (const action of LOCAL_MENU_ACTIONS) {
        for (let cycle = 0; cycle < WARMUPS + SAMPLES; cycle += 1) {
          await session.sendLiteralText(action.command);
          await session.waitForPane((pane) => composerContains(pane, action.command), TIMEOUT);
          const before = await session.capturePane();
          const open = await measureAction(
            fixture.tapePath,
            () => session!.sendKeysImmediate(["Enter"]),
            () => waitForPaneText(session!, action.marker, before),
            action.marker,
          );
          await closeSurface(session, action.marker);
          if (cycle >= WARMUPS) appendMeasured(samples[action.name], open);
        }
      }

      await session.sendText("Open the performance question.");
      await session.waitForText("Which performance path should I use?", TIMEOUT);
      for (let cycle = 0; cycle < WARMUPS + SAMPLES; cycle += 1) {
        const before = await session.capturePaneEscapes();
        const key = cycle % 2 === 0 ? "Down" : "Up";
        const navigation = await measureAction(
          fixture.tapePath,
          () => session!.sendKeysImmediate([key]),
          () => waitForEscapedPaneChange(session!, before, `questionNavigate.${cycle}`),
        );
        if (cycle >= WARMUPS) appendMeasured(samples.questionNavigate, navigation);
      }
      session.sendKeysImmediate(["2"]);
      await session.waitForReplyAndTurnEnd("PERF_QUESTION_DONE", TIMEOUT);
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Open the performance approval.");
      await session.waitForText("touch performance-approval.txt", TIMEOUT);
      for (let cycle = 0; cycle < WARMUPS + SAMPLES; cycle += 1) {
        const before = await session.capturePaneEscapes();
        const key = cycle % 2 === 0 ? "Down" : "Up";
        const navigation = await measureAction(
          fixture.tapePath,
          () => session!.sendKeysImmediate([key]),
          () => waitForEscapedPaneChange(session!, before, `approvalNavigate.${cycle}`),
        );
        if (cycle >= WARMUPS) appendMeasured(samples.approvalNavigate, navigation);
      }
      session.sendKeysImmediate(["3"]);
      await session.waitForReplyAndTurnEnd("PERF_APPROVAL_DONE", TIMEOUT);
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Start the performance terminal.");
      await session.waitForText("PERF_TERMINAL_READY", TIMEOUT);
      session.sendKeysImmediate(["1"]);
      await session.waitForReplyAndTurnEnd("PERF_TERMINAL_AGENT_READY", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Close the performance terminal.");
      await session.waitForText("shell stop", TIMEOUT);
      session.sendKeysImmediate(["1"]);
      await session.waitForReplyAndTurnEnd("PERF_TERMINAL_CLOSED", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      const resourcesBefore = await waitForResourceStability(pid);
      expect(resourcesBefore.threads - preFeatureResources.threads).toBeLessThanOrEqual(2);
      // Three terminal routes, the in-process terminal store's profile and
      // sessions folders, plus command-replay logs, commands, and tool-results routes.
      expect(resourcesBefore.descriptors - preFeatureResources.descriptors).toBeLessThanOrEqual(8);
      expect(resourcesBefore.rssKib - preFeatureResources.rssKib).toBeLessThan(16 * 1024);

      const peakResources = await peakResourcesWhile(pid, async () => {
        await session!.sendText("Build the second performance transcript.");
        await session!.waitForText("PERF_SECOND_TRANSCRIPT_TAIL", TIMEOUT);
      });
      const resourcesAfter = await waitForResourceQuiescence(pid, resourcesBefore);
      const report = {
        boundary: "recorded application stdin frame to recorded stdout frame",
        buildMode: "ReleaseSafe",
        warmups: WARMUPS,
        measuredSamples: SAMPLES,
        actions: MEASURED_ACTION_NAMES,
        terminal: { cols: 104, rows: 30 },
        fixture: {
          hash: fixture.fixtureHash,
          skills: 289,
          transcriptLines: 2_100,
          transcriptBytes: Buffer.byteLength(fixture.transcript),
        },
        budgetsMs: {
          local: LOCAL_BUDGETS_MS,
          backgroundWork: BACKGROUND_WORK_BUDGETS_MS,
          externalRefresh: EXTERNAL_REFRESH_BUDGETS_MS,
        },
        informationalActions: [...INFORMATIONAL_PANE_ACTION_NAMES],
        results: Object.fromEntries(
          Object.entries(samples).map(([name, values]) => [name, {
            firstPaint: summary(values.firstPaint),
            contentReady: summary(values.contentReady),
          }]),
        ),
        resources: {
          preFeature: preFeatureResources,
          postWarmup: resourcesBefore,
          peak: peakResources,
          after: resourcesAfter,
        },
      };
      const reportPath = process.env.FX_TUI_PERFORMANCE_REPORT;
      if (reportPath) writeFileSync(reportPath, `${JSON.stringify(report, null, 2)}\n`);

      for (const [name, values] of Object.entries(samples)) {
        const actionBudget = name === "skillsOpen" || name === "loginOpen"
          ? EXTERNAL_REFRESH_BUDGETS_MS
          : name === "fullScrollCacheMiss"
          ? BACKGROUND_WORK_BUDGETS_MS
          : LOCAL_BUDGETS_MS;
        for (const distribution of [values.firstPaint, values.contentReady]) {
          const measured = summary(distribution);
          expect(measured.count).toBe(SAMPLES);
          if (INFORMATIONAL_PANE_ACTION_NAMES.has(name)) continue;
          const budget = name === "fullScrollCacheMiss"
            ? actionBudget
            : distribution === values.firstPaint
            ? LOCAL_BUDGETS_MS
            : actionBudget;
          const phase = distribution === values.firstPaint ? "firstPaint" : "contentReady";
          if (measured.p50 > budget.p50 ||
              measured.p90 > budget.p90 ||
              measured.p95 > budget.p95) {
            throw new Error(
              `${name}.${phase} exceeded budget: ` +
                `measured=${measured.p50}/${measured.p90}/${measured.p95}ms ` +
                `budget=${budget.p50}/${budget.p90}/${budget.p95}ms`,
            );
          }
        }
      }
      expect(resourcesAfter.threads).toBe(resourcesBefore.threads);
      expect(resourcesAfter.descriptors).toBe(resourcesBefore.descriptors);
      expect(resourcesAfter.rssKib - resourcesBefore.rssKib).toBeLessThan(16 * 1024);
      expect(peakResources.threads - resourcesBefore.threads).toBeLessThanOrEqual(3);
      expect(peakResources.descriptors - resourcesBefore.descriptors).toBeLessThanOrEqual(
        ACTIVE_TURN_DESCRIPTOR_BUDGET,
      );
      expect(peakResources.rssKib - resourcesBefore.rssKib).toBeLessThan(32 * 1024);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    } finally {
      await session?.kill();
      gateway.stop();
      if (process.env.FX_TUI_PERFORMANCE_KEEP !== "1") {
        rmSync(fixture.root, { recursive: true, force: true });
      } else {
        console.error(`retained TUI performance fixture at ${fixture.root}`);
      }
    }
  },
  900_000,
);

test.skipIf(!LIVE_ENABLED || !tmuxAvailable())(
  "live provider preserves the fast menu and prepared transcript pipeline",
  async () => {
    const fixture = createFixture();
    let session: TmuxSession | null = null;
    try {
      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: process.env.AI_GATEWAY_API_KEY,
          VERCEL_OIDC_TOKEN: process.env.VERCEL_OIDC_TOKEN,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          NO_COLOR: "1",
        },
        stderrPath: fixture.stderrPath,
        width: 104,
        height: 30,
        minimumHistoryLines: 20_000,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText(
        "Write 120 short numbered lines, then write LIVE_PERFORMANCE_DONE on its own line.",
      );
      await session.waitForText("LIVE_PERFORMANCE_DONE", TIMEOUT);

      session.sendKeysImmediate(["C-o"]);
      await session.waitForText("esc close · pgup/pgdn scroll", TIMEOUT);
      session.sendKeysImmediate(["Up"]);
      await Bun.sleep(25);
      session.sendKeysImmediate(["Escape"]);
      await session.waitForComposer(TIMEOUT);

      await session.sendText("/skills");
      await session.waitForText("↓ 284 more", TIMEOUT);
      session.sendKeysImmediate(["Escape"]);
      await session.waitForComposer(TIMEOUT);

      session.sendKeysImmediate(["C-u"]);
      await session.waitForComposer(TIMEOUT);
      await session.sendLiteralText("/login ");
      await session.waitForPane(
        (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
        TIMEOUT,
      );
      session.sendKeysImmediate(["Escape"]);
      await session.waitForComposer(TIMEOUT);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    } finally {
      await session?.kill();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  },
  180_000,
);

describe("tape helpers", () => {
  function tapeFrames(rows: { kind: number; deltaMs: number; text: string }[]): TapeFrame[] {
    return rows.map((row, offset) => ({
      index: offset + 1,
      deltaMs: row.deltaMs,
      kind: row.kind,
      payload: Buffer.from(row.text),
    }));
  }

  test("stripTerminalEscapes removes CSI sequences with SGR, colons, private markers, and intermediates", () => {
    expect(stripTerminalEscapes("\x1b[1;31mred\x1b[0m")).toBe("red");
    expect(stripTerminalEscapes("\x1b[38:2::255:0:0m[All]")).toBe("[All]");
    expect(stripTerminalEscapes("\x1b[>4;2m[All]")).toBe("[All]");
    expect(stripTerminalEscapes("\x1b[0 q[All]")).toBe("[All]");
  });

  test("stripTerminalEscapes leaves no byte of ESC 7 or ESC ( B", () => {
    expect(stripTerminalEscapes("pa01\x1b7pa02\x1b(Bpa03\x1b$(Bpa04")).toBe("pa01pa02pa03pa04");
  });

  test("stripTerminalEscapes removes OSC sequences ended by BEL or by ST", () => {
    expect(stripTerminalEscapes("\x1b]0;title\x07[All]")).toBe("[All]");
    expect(stripTerminalEscapes("[All]\x1b]7501;state=idle\x1b\\")).toBe("[All]");
  });

  test("frameLatency reports a marker that is in the first paint", () => {
    const frames = tapeFrames([
      { kind: 2, deltaMs: 0, text: "/help" },
      { kind: 1, deltaMs: 3, text: "[All]  General" },
      { kind: 1, deltaMs: 9, text: "tail" },
    ]);
    expect(frameLatency(frames, 0, "[All]  General")).toEqual({ firstPaint: 3, contentReady: 3 });
  });

  test("frameLatency waits for a marker in a later paint and reports that paint's time", () => {
    const partial = tapeFrames([
      { kind: 2, deltaMs: 0, text: "/skills" },
      { kind: 1, deltaMs: 2, text: "skills header" },
    ]);
    expect(frameLatency(partial, 0, "generation-skill-1")).toBeUndefined();

    const complete = tapeFrames([
      { kind: 2, deltaMs: 0, text: "/skills" },
      { kind: 1, deltaMs: 2, text: "skills header" },
      { kind: 1, deltaMs: 25, text: "generation-skill-1" },
      { kind: 1, deltaMs: 10, text: "late tail" },
    ]);
    expect(frameLatency(complete, 0, "generation-skill-1")).toEqual({ firstPaint: 2, contentReady: 27 });
  });

  test("frameLatency matches a marker that an escape splits in the raw bytes", () => {
    const frames = tapeFrames([
      { kind: 2, deltaMs: 0, text: "/help" },
      { kind: 1, deltaMs: 4, text: "[All]\x1b[38:2::255:0:0m  General" },
      { kind: 1, deltaMs: 5, text: "tail" },
    ]);
    expect(frameLatency(frames, 0, "[All]  General")).toEqual({ firstPaint: 4, contentReady: 4 });
  });

  test("frameLatency returns no result when the marker never appears", () => {
    const frames = tapeFrames([
      { kind: 2, deltaMs: 0, text: "/help" },
      { kind: 1, deltaMs: 2, text: "unrelated" },
    ]);
    expect(frameLatency(frames, 0, "MARKER_THAT_NEVER_APPEARS")).toBeUndefined();
  });

  function tapeHeader(): Buffer {
    return Buffer.concat([
      Buffer.from("FXTP\x01", "binary"),
      Buffer.alloc(2 + 2 + 8),
      Buffer.from([0]),
    ]);
  }

  function tapeFrameBytes(kind: number, deltaMs: number, text: string): Buffer {
    const payload = Buffer.from(text);
    const head = Buffer.alloc(9);
    head.writeInt32LE(deltaMs, 0);
    head.writeUInt8(kind, 4);
    head.writeUInt32LE(payload.length, 5);
    return Buffer.concat([head, payload]);
  }

  // What `promise` settles to, its value or its error. When it has not
  // settled once `ms` pass, this throws, naming `what`: a read that never
  // stops then fails its test instead of holding the run, since Bun reports
  // a timed-out test only once its body ends.
  async function settledWithin(what: string, promise: Promise<unknown>, ms: number): Promise<unknown> {
    const late = new Error(`${what} did not settle within ${ms} ms`);
    let guard: ReturnType<typeof setTimeout> | undefined;
    try {
      const outcome = await Promise.race([
        promise.then(
          (value) => value,
          (error: unknown) => error,
        ),
        new Promise((resolve) => {
          guard = setTimeout(() => resolve(late), ms);
        }),
      ]);
      if (outcome === late) throw late;
      return outcome;
    } finally {
      clearTimeout(guard);
    }
  }

  test("readWholeTape waits for a frame whose header is half-written", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const tapePath = join(dir, "tape.fxtape");
    let late: ReturnType<typeof setTimeout> | undefined;
    try {
      const paint = tapeFrameBytes(1, 4, "paint");
      writeFileSync(tapePath, Buffer.concat([tapeHeader(), tapeFrameBytes(2, 0, "x"), paint.subarray(0, 5)]));
      expect(() => readTapeFrames(tapePath)).toThrow("truncated tape frame header");
      late = setTimeout(() => appendFileSync(tapePath, paint.subarray(5)), 20);
      const frames = await readWholeTape(tapePath, TAPE_FRAME_WAIT_TIMEOUT_MS * 10);
      expect(frames.map((frame) => [frame.kind, frame.deltaMs, frame.payload.toString()])).toEqual([
        [2, 0, "x"],
        [1, 4, "paint"],
      ]);
    } finally {
      clearTimeout(late);
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("readWholeTape throws a frame's own error when it is still half-written at the time limit", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    try {
      const paint = tapeFrameBytes(1, 4, "paint");
      for (const [cut, error] of [
        [5, "truncated tape frame header"],
        [12, "truncated tape frame payload"],
      ] as const) {
        const tapePath = join(dir, `cut-${cut}.fxtape`);
        writeFileSync(tapePath, Buffer.concat([tapeHeader(), paint.subarray(0, cut)]));
        const started = Date.now();
        const outcome = await settledWithin(
          `readWholeTape of a tape whose last frame stays cut at byte ${cut}`,
          readWholeTape(tapePath, TAPE_FRAME_WAIT_TIMEOUT_MS),
          TAPE_FRAME_WAIT_TIMEOUT_MS * 20,
        );
        expect(outcome).toBeInstanceOf(Error);
        expect((outcome as Error).message).toContain(error);
        // The message says the read waited, so a reader can tell a frame
        // that never finished from one that was cut as fx ended.
        expect((outcome as Error).message).toContain(`still half-written after a wait of ${TAPE_FRAME_WAIT_TIMEOUT_MS} ms`);
        expect((outcome as Error).cause).toBeInstanceOf(Error);
        expect(Date.now() - started).toBeGreaterThanOrEqual(TAPE_FRAME_WAIT_TIMEOUT_MS);
      }
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("readWholeTape throws any other tape error at once", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const limit = TAPE_FRAME_WAIT_TIMEOUT_MS * 20;
    try {
      const magic = Buffer.from("FXTP\x01", "binary");
      // A frame header whose length no write in a test comes near: a cut can
      // shorten a header, but never changes the length it holds.
      const corrupt = tapeFrameBytes(1, 0, "x");
      corrupt.writeUInt32LE(MAX_TAPE_FRAME_BYTES + 1, 5);
      for (const [name, bytes, error] of [
        ["missing", undefined, "ENOENT"],
        ["not-a-tape", Buffer.from("not a tape at all"), "invalid tape magic"],
        ["short-header", magic, "truncated tape header"],
        ["short-version", Buffer.concat([magic, Buffer.alloc(2 + 2 + 8), Buffer.from([3])]), "truncated tape version"],
        ["corrupt-length", Buffer.concat([tapeHeader(), tapeFrameBytes(1, 3, "paint"), corrupt]), "corrupt tape frame at"],
      ] as const) {
        const tapePath = join(dir, `${name}.fxtape`);
        if (bytes !== undefined) writeFileSync(tapePath, bytes);
        const outcome = await settledWithin(`readWholeTape of the ${name} tape`, readWholeTape(tapePath, limit), limit / 2);
        expect(outcome).toBeInstanceOf(Error);
        expect((outcome as Error).message).toContain(error);
      }
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  // FXC-4196: two checks that a secret never reached the terminal searched
  // the tape file, where a frame header sits between two writes, so a secret
  // that fx wrote in two writes passed them unseen.
  test("tapeHoldsText finds a text that two writes split, and one in a frame of another kind", () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-secret-"));
    try {
      const secret = "vck_split_secret_0123456789";
      const tapeOf = (name: string, frames: { kind: number; payload: string }[]) => {
        const tapePath = join(dir, `${name}.fxtape`);
        writeFileSync(tapePath, tapeBytes(frames));
        return tapePath;
      };
      for (let cut = 1; cut < secret.length; cut += 1) {
        const tapePath = tapeOf(`cut-${cut}`, [
          { kind: 1, payload: `key ${secret.slice(0, cut)}` },
          { kind: 1, payload: `${secret.slice(cut)} shown` },
        ]);
        // The file alone misses it, as the old checks did.
        expect({ cut, held: tapeHoldsText(tapePath, secret), inFile: readFileSync(tapePath).includes(Buffer.from(secret)) })
          .toEqual({ cut, held: true, inFile: false });
      }
      expect(tapeHoldsText(tapeOf("input", [{ kind: 2, payload: secret }]), secret)).toBe(true);
      expect(tapeHoldsText(tapeOf("none", [{ kind: 1, payload: `key ${"\u2022".repeat(8)} shown` }]), secret)).toBe(false);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("writtenBytes reads a tape whose header fx is still writing as no writes, and a bad tape as an error", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const limit = TAPE_FRAME_WAIT_TIMEOUT_MS * 20;
    try {
      const version = Buffer.from("0.0.20");
      const fixed = Buffer.concat([Buffer.from("FXTP\x01", "binary"), Buffer.alloc(2 + 2 + 8), Buffer.from([version.length])]);
      const header = Buffer.concat([fixed, version]);
      // fx creates the tape, then writes the fixed header, then the version,
      // so a read can find the header cut at any of these bytes.
      for (const cut of [0, 3, 5, 12, fixed.length - 1, fixed.length, header.length - 1]) {
        const tapePath = join(dir, `header-cut-${cut}.fxtape`);
        writeFileSync(tapePath, header.subarray(0, cut));
        const outcome = await settledWithin(`writtenBytes of a header cut at byte ${cut}`, writtenBytes(tapePath, limit), limit / 2);
        expect([cut, outcome]).toEqual([cut, Buffer.alloc(0)]);
      }

      const painted = join(dir, "painted.fxtape");
      writeFileSync(painted, Buffer.concat([header, tapeFrameBytes(2, 0, "x"), tapeFrameBytes(1, 4, "paint")]));
      expect((await writtenBytes(painted, limit)).toString()).toBe("paint");

      for (const [name, bytes] of [
        ["not-a-tape", Buffer.from("not a tape at all")],
        ["short-not-a-tape", Buffer.from("FXQ")],
      ] as const) {
        const tapePath = join(dir, `${name}.fxtape`);
        writeFileSync(tapePath, bytes);
        const outcome = await settledWithin(`writtenBytes of the ${name} tape`, writtenBytes(tapePath, limit), limit / 2);
        expect(outcome).toBeInstanceOf(Error);
        expect((outcome as Error).message).toContain("invalid tape magic");
      }
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  // fx records a write after the terminal takes it, so a test that read the
  // tape once right after the screen showed a state could miss the write that
  // drew it (FXC-4296).
  test("writtenBytesHolding waits for a write fx records late, and names what never came", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const timers: ReturnType<typeof setTimeout>[] = [];
    try {
      const tapePath = join(dir, "late.fxtape");
      writeFileSync(tapePath, Buffer.concat([tapeHeader(), tapeFrameBytes(1, 3, "screen ")]));
      // One read misses the write, as the old checks did. It ends before the
      // write is scheduled, so a slow read cannot see it.
      expect((await writtenBytes(tapePath, 1_000)).includes("LATE_WRITE")).toBe(false);
      timers.push(setTimeout(() => appendFileSync(tapePath, tapeFrameBytes(1, 4, "LATE_WRITE")), 300));
      const held = await writtenBytesHolding(tapePath, "the late write", (bytes) => bytes.includes("LATE_WRITE"), 5_000);
      expect(held.toString()).toBe("screen LATE_WRITE");

      // A tape fx has not created yet holds nothing until it appears.
      const created = join(dir, "created.fxtape");
      timers.push(setTimeout(() => writeFileSync(created, Buffer.concat([tapeHeader(), tapeFrameBytes(1, 3, "first")])), 300));
      expect((await writtenBytesHolding(created, "the first write", (bytes) => bytes.length > 0, 5_000)).toString()).toBe("first");

      const outcome = await settledWithin(
        "writtenBytesHolding of a write that never comes",
        writtenBytesHolding(tapePath, "the missing write", (bytes) => bytes.includes("NEVER"), 200),
        5_000,
      );
      expect(outcome).toBeInstanceOf(Error);
      expect((outcome as Error).message).toBe(`the tape ${tapePath} did not hold the missing write within 200 ms`);
    } finally {
      for (const timer of timers) clearTimeout(timer);
      rmSync(dir, { recursive: true, force: true });
    }
  });

  // FXC-4464: the echo was searched from the tape's start, so a second call
  // with the same marker matched the first call's echo and returned before
  // fx recorded the writes it was to wait for.
  test("writtenBytesThroughEcho waits for its own echo when the tape holds an earlier one", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const timers: ReturnType<typeof setTimeout>[] = [];
    try {
      const marker = "tapebarrier";
      const tapePath = join(dir, "echo.fxtape");
      writeFileSync(tapePath, Buffer.concat([tapeHeader(), tapeFrameBytes(1, 3, `first ${marker}`)]));
      const typed: string[] = [];
      let echoes = true;
      // The composer's draw that the test saw, and the marker's echo after
      // it, both reach the tape late.
      const session = {
        sendLiteral: async (text: string) => {
          typed.push(text);
          if (!echoes) return;
          timers.push(setTimeout(() => appendFileSync(tapePath, Buffer.concat([
            tapeFrameBytes(1, 4, " SCREEN_DRAWN "),
            tapeFrameBytes(1, 5, text),
          ])), 300));
        },
        sendKeys: async () => {},
        waitForPane: async (predicate: (pane: string) => boolean) => {
          expect(predicate("")).toBe(true);
          return "";
        },
      } as unknown as TmuxSession;

      const bytes = await writtenBytesThroughEcho(session, tapePath, marker, 5_000);
      expect(typed).toEqual([marker]);
      expect(bytes.toString()).toBe(`first ${marker} SCREEN_DRAWN ${marker}`);

      echoes = false;
      const outcome = await settledWithin(
        "writtenBytesThroughEcho of an echo that never comes",
        writtenBytesThroughEcho(session, tapePath, marker, 200),
        5_000,
      );
      expect(outcome).toBeInstanceOf(Error);
      expect((outcome as Error).message).toBe(`the tape ${tapePath} did not hold the echo of ${marker} within 200 ms`);
    } finally {
      for (const timer of timers) clearTimeout(timer);
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("readTapeFrames throws a corrupt frame length even when it leaves out a cut tail", () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    try {
      const tapePath = join(dir, "corrupt.fxtape");
      const corrupt = tapeFrameBytes(1, 0, "x");
      corrupt.writeUInt32LE(MAX_TAPE_FRAME_BYTES + 1, 5);
      writeFileSync(tapePath, Buffer.concat([tapeHeader(), tapeFrameBytes(1, 3, "paint"), corrupt]));
      expect(() => readTapeFrames(tapePath, { ignoreTruncatedTail: true })).toThrow("corrupt tape frame at");
      // A cut tail with a length a frame can have is still left out.
      writeFileSync(tapePath, Buffer.concat([tapeHeader(), tapeFrameBytes(1, 3, "paint"), tapeFrameBytes(1, 4, "late").subarray(0, 11)]));
      expect(readTapeFrames(tapePath, { ignoreTruncatedTail: true }).map((frame) => frame.payload.toString())).toEqual(["paint"]);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("readWholeStdoutFrames returns only the stdout frames once a half-written tail is whole", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const tapePath = join(dir, "tape.fxtape");
    let late: ReturnType<typeof setTimeout> | undefined;
    try {
      const last = tapeFrameBytes(1, 5, "second paint");
      writeFileSync(
        tapePath,
        Buffer.concat([
          tapeHeader(),
          tapeFrameBytes(2, 0, "x"),
          tapeFrameBytes(1, 3, "first paint"),
          tapeFrameBytes(3, 1, "resize"),
          last.subarray(0, 12),
        ]),
      );
      late = setTimeout(() => appendFileSync(tapePath, last.subarray(12)), 20);
      const frames = await readWholeStdoutFrames(tapePath, TAPE_FRAME_WAIT_TIMEOUT_MS * 10);
      expect(frames.map((frame) => [frame.index, frame.kind, frame.payload.toString()])).toEqual([
        [2, 1, "first paint"],
        [4, 1, "second paint"],
      ]);
    } finally {
      clearTimeout(late);
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("measureAction gives up within tapeWaitMs when a frame before the action stays half-written", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const tapePath = join(dir, "tape.fxtape");
    try {
      writeFileSync(tapePath, Buffer.concat([tapeHeader(), tapeFrameBytes(1, 1, "earlier paint").subarray(0, 5)]));
      let acted = false;
      const started = Date.now();
      const outcome = await settledWithin(
        "measureAction with a frame that stays half-written before the action",
        measureAction(
          tapePath,
          () => {
            acted = true;
          },
          async () => {},
          "[All]  General",
          TAPE_FRAME_WAIT_TIMEOUT_MS,
        ),
        TAPE_FRAME_WAIT_TIMEOUT_MS * 20,
      );
      expect(outcome).toBeInstanceOf(Error);
      expect((outcome as Error).message).toContain("truncated tape frame header");
      expect(Date.now() - started).toBeGreaterThanOrEqual(TAPE_FRAME_WAIT_TIMEOUT_MS);
      expect(acted).toBe(false);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("measureAction returns the latency of a marker written late, after a half-written tail", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const tapePath = join(dir, "tape.fxtape");
    let late: ReturnType<typeof setTimeout> | undefined;
    try {
      writeFileSync(tapePath, tapeHeader());
      const marker = tapeFrameBytes(1, 3, "[All]  General");
      const latency = await measureAction(
        tapePath,
        () => {
          appendFileSync(tapePath, tapeFrameBytes(2, 0, "/help"));
          appendFileSync(tapePath, tapeFrameBytes(1, 2, "skills header"));
          appendFileSync(tapePath, marker.subarray(0, 12));
          late = setTimeout(() => appendFileSync(tapePath, marker.subarray(12)), 5);
        },
        async () => {},
        "[All]  General",
      );
      expect(latency).toEqual({ firstPaint: 2, contentReady: 5 });
    } finally {
      clearTimeout(late);
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("measureAction throws naming the marker when the tape never gets it", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const tapePath = join(dir, "tape.fxtape");
    try {
      writeFileSync(tapePath, tapeHeader());
      const started = Date.now();
      await expect(
        measureAction(
          tapePath,
          () => {
            appendFileSync(tapePath, tapeFrameBytes(2, 0, "/help"));
            appendFileSync(tapePath, tapeFrameBytes(1, 2, "unrelated"));
          },
          async () => {},
          "MARKER_THAT_NEVER_APPEARS",
          TAPE_FRAME_WAIT_TIMEOUT_MS,
        ),
      ).rejects.toThrow("MARKER_THAT_NEVER_APPEARS");
      expect(Date.now() - started).toBeGreaterThanOrEqual(TAPE_FRAME_WAIT_TIMEOUT_MS);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("measureAction reads the tape until it holds a marker the pane showed first", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const tapePath = join(dir, "tape.fxtape");
    let late: ReturnType<typeof setTimeout> | undefined;
    try {
      writeFileSync(tapePath, tapeHeader());
      const latency = await measureAction(
        tapePath,
        () => appendFileSync(tapePath, tapeFrameBytes(2, 0, "/help")),
        async () => {
          late = setTimeout(
            () => appendFileSync(tapePath, tapeFrameBytes(1, 3, "[All]  General")),
            TAPE_FRAME_WAIT_TIMEOUT_MS + 50,
          );
        },
        "[All]  General",
      );
      expect(latency).toEqual({ firstPaint: 3, contentReady: 3 });
    } finally {
      clearTimeout(late);
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("measureAction reads the tape until an unmarked action's first paint lands", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const tapePath = join(dir, "tape.fxtape");
    let late: ReturnType<typeof setTimeout> | undefined;
    try {
      writeFileSync(tapePath, tapeHeader());
      const latency = await measureAction(
        tapePath,
        () => appendFileSync(tapePath, tapeFrameBytes(2, 0, "\x1b[5~")),
        async () => {
          late = setTimeout(
            () => appendFileSync(tapePath, tapeFrameBytes(1, 4, "page")),
            TAPE_FRAME_WAIT_TIMEOUT_MS + 50,
          );
        },
      );
      expect(latency).toEqual({ firstPaint: 4, contentReady: 4 });
    } finally {
      clearTimeout(late);
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("measureAction counts a paint half-written at its start as before the action", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const tapePath = join(dir, "tape.fxtape");
    // fx writes one frame at a time: it ends the earlier paint at 20 ms, and
    // the action's key and paint follow 20 ms after the action.
    let earlierEnd: ReturnType<typeof setTimeout> | undefined;
    let actionFrames: ReturnType<typeof setTimeout> | undefined;
    try {
      const earlier = tapeFrameBytes(1, 1, "earlier paint");
      writeFileSync(tapePath, Buffer.concat([tapeHeader(), earlier.subarray(0, 12)]));
      earlierEnd = setTimeout(() => appendFileSync(tapePath, earlier.subarray(12)), 20);
      const latency = await measureAction(
        tapePath,
        () => {
          actionFrames = setTimeout(() => {
            appendFileSync(tapePath, tapeFrameBytes(2, 0, "/help"));
            appendFileSync(tapePath, tapeFrameBytes(1, 3, "[All]  General"));
          }, 20);
        },
        async () => {},
        "[All]  General",
      );
      expect(latency).toEqual({ firstPaint: 3, contentReady: 3 });
    } finally {
      clearTimeout(earlierEnd);
      clearTimeout(actionFrames);
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("measureAction does not take a key half-written at its start for the action's input", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const tapePath = join(dir, "tape.fxtape");
    // An earlier key is half-written when the count starts. fx ends it at
    // 20 ms with its own paint, which holds the same marker, and writes the
    // action's key and paint, 7 ms after the key, 20 ms after the action.
    let earlierEnd: ReturnType<typeof setTimeout> | undefined;
    let actionFrames: ReturnType<typeof setTimeout> | undefined;
    try {
      const earlierKey = tapeFrameBytes(2, 0, "/help");
      writeFileSync(tapePath, Buffer.concat([tapeHeader(), earlierKey.subarray(0, 9)]));
      earlierEnd = setTimeout(() => {
        appendFileSync(tapePath, earlierKey.subarray(9));
        appendFileSync(tapePath, tapeFrameBytes(1, 4, "[All]  General"));
      }, 20);
      const latency = await measureAction(
        tapePath,
        () => {
          actionFrames = setTimeout(() => {
            appendFileSync(tapePath, tapeFrameBytes(2, 0, "/help"));
            appendFileSync(tapePath, tapeFrameBytes(1, 7, "[All]  General"));
          }, 20);
        },
        async () => {},
        "[All]  General",
      );
      expect(latency).toEqual({ firstPaint: 7, contentReady: 7 });
    } finally {
      clearTimeout(earlierEnd);
      clearTimeout(actionFrames);
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("measureAction waits for an unmarked action's last paint that is half-written", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const tapePath = join(dir, "tape.fxtape");
    let late: ReturnType<typeof setTimeout> | undefined;
    try {
      writeFileSync(tapePath, tapeHeader());
      const last = tapeFrameBytes(1, 5, "second paint");
      const latency = await measureAction(
        tapePath,
        () => {
          appendFileSync(tapePath, tapeFrameBytes(2, 0, "\x1b[5~"));
          appendFileSync(tapePath, tapeFrameBytes(1, 3, "first paint"));
          appendFileSync(tapePath, last.subarray(0, 12));
          late = setTimeout(() => appendFileSync(tapePath, last.subarray(12)), 20);
        },
        async () => {},
      );
      expect(latency).toEqual({ firstPaint: 3, contentReady: 8 });
    } finally {
      clearTimeout(late);
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("waitForTapeQuiescence waits through a half-written frame longer than its quiet time", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const tapePath = join(dir, "tape.fxtape");
    let late: ReturnType<typeof setTimeout> | undefined;
    try {
      const frame = tapeFrameBytes(1, 1, "paint");
      writeFileSync(tapePath, Buffer.concat([tapeHeader(), frame.subarray(0, 9)]));
      late = setTimeout(() => appendFileSync(tapePath, frame.subarray(9)), 60);
      await waitForTapeQuiescence(tapePath, 20, TAPE_FRAME_WAIT_TIMEOUT_MS * 10);
      expect(readTapeFrames(tapePath).length).toBe(1);
    } finally {
      clearTimeout(late);
      rmSync(dir, { recursive: true, force: true });
    }
  });

  // A session that only writes the tape, for clearComposerReadByFx.
  function tapeOnlySession(sendKeys: () => void): Pick<TmuxSession, "sendKeysImmediate" | "waitForComposer"> {
    return {
      sendKeysImmediate: () => sendKeys(),
      waitForComposer: async () => "",
    };
  }

  test("clearComposerReadByFx waits for a C-u frame that fx writes in two parts", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const tapePath = join(dir, "tape.fxtape");
    let late: ReturnType<typeof setTimeout> | undefined;
    try {
      writeFileSync(tapePath, tapeHeader());
      const controlU = tapeFrameBytes(2, 0, "\x15");
      let written = false;
      await clearComposerReadByFx(
        tapeOnlySession(() => {
          appendFileSync(tapePath, controlU.subarray(0, 9));
          late = setTimeout(() => {
            appendFileSync(tapePath, controlU.subarray(9));
            written = true;
          }, 20);
        }),
        tapePath,
      );
      expect(written).toBe(true);
    } finally {
      clearTimeout(late);
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("clearComposerReadByFx does not count a C-u that fx read before it", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const tapePath = join(dir, "tape.fxtape");
    let late: ReturnType<typeof setTimeout> | undefined;
    try {
      writeFileSync(tapePath, Buffer.concat([tapeHeader(), tapeFrameBytes(2, 0, "\x15")]));
      let written = false;
      await clearComposerReadByFx(
        tapeOnlySession(() => {
          late = setTimeout(() => {
            appendFileSync(tapePath, tapeFrameBytes(2, 0, "\x15"));
            written = true;
          }, 20);
        }),
        tapePath,
      );
      expect(written).toBe(true);
    } finally {
      clearTimeout(late);
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("clearComposerReadByFx does not take a C-u half-written at its start for its own", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const tapePath = join(dir, "tape.fxtape");
    let early: ReturnType<typeof setTimeout> | undefined;
    let late: ReturnType<typeof setTimeout> | undefined;
    try {
      const earlier = tapeFrameBytes(2, 0, "\x15");
      writeFileSync(tapePath, Buffer.concat([tapeHeader(), earlier.subarray(0, 9)]));
      early = setTimeout(() => appendFileSync(tapePath, earlier.subarray(9)), 20);
      let written = false;
      await clearComposerReadByFx(
        tapeOnlySession(() => {
          late = setTimeout(() => {
            appendFileSync(tapePath, tapeFrameBytes(2, 0, "\x15"));
            written = true;
          }, 60);
        }),
        tapePath,
      );
      expect(written).toBe(true);
    } finally {
      clearTimeout(early);
      clearTimeout(late);
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("clearComposerReadByFx throws when fx never reads the C-u", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tape-helpers-"));
    const tapePath = join(dir, "tape.fxtape");
    try {
      writeFileSync(tapePath, Buffer.concat([tapeHeader(), tapeFrameBytes(2, 0, "\x15")]));
      await expect(
        clearComposerReadByFx(tapeOnlySession(() => {}), tapePath, TAPE_FRAME_WAIT_TIMEOUT_MS),
      ).rejects.toThrow("recording did not contain the C-u stdin frame");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
