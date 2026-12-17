import { afterEach, describe, expect, test } from "bun:test";
import { processAlive } from "./process-alive";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  unlinkSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN, HAS_API_KEY, runFx } from "../evals/eval-helpers";
import { waitForCondition, waitForPath } from "./fixtures/shared-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  heldFakeGatewayFinalText,
  isComposerLine,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
  shellQuote,
  rethrowUnlessNothingFound,
} from "./tmux-helpers";

const HAS_TMUX = tmuxAvailable();
const tmuxTest = test.skipIf(!HAS_TMUX);
const liveTmuxTest = test.skipIf(
  !HAS_TMUX || !HAS_API_KEY || process.env.FX_E2E_REAL_API !== "1",
);
const TIMEOUT = 60_000;
const LIFECYCLE_FILE_COUNT = 12_024;
const PART4_STRESS_CANDIDATE_COUNT = stressCandidateCount();
const PART4_STRESS = PART4_STRESS_CANDIDATE_COUNT > 0;
const LIFECYCLE_CANDIDATE_COUNT = PART4_STRESS
  ? PART4_STRESS_CANDIDATE_COUNT
  : LIFECYCLE_FILE_COUNT + 1;
const LIFECYCLE_CYCLES = boundedEnvInt(
  "FX_FILE_PICKER_LIFECYCLE_CYCLES",
  PART4_STRESS ? 100 : 25,
  PART4_STRESS ? 100 : 2,
  10_000,
);
const LIFECYCLE_MEASURED_CYCLES = boundedEnvInt(
  "FX_FILE_PICKER_MEASURED_CYCLES",
  PART4_STRESS ? 120 : 12,
  PART4_STRESS ? 100 : 2,
  1_000,
);
const LIFECYCLE_QUERY = "@stable-blackout-target";
const LIFECYCLE_RESULT = "stable-blackout-target.txt";
const LIFECYCLE_TEST_TIMEOUT = PART4_STRESS ? 600_000 : 180_000;
const FIXTURE_CLEANUP_TIMEOUT = PART4_STRESS ? 180_000 : 30_000;
const PROVISIONAL_STRESS_P95_MS = 500;
const PROVISIONAL_STRESS_MAX_MS = 1_000;

function stressCandidateCount(): number {
  const raw = process.env.FX_FILE_PICKER_PART4_CANDIDATE_COUNT;
  if (raw === undefined || raw === "0") return 0;
  const value = Number.parseInt(raw, 10);
  if (!Number.isSafeInteger(value) || value < 50_000 || value > 100_000) {
    throw new Error(
      "FX_FILE_PICKER_PART4_CANDIDATE_COUNT must be 0 or an integer in [50000, 100000]",
    );
  }
  return value;
}

function boundedEnvInt(
  name: string,
  fallback: number,
  minimum: number,
  maximum: number,
): number {
  const raw = process.env[name];
  if (raw === undefined) return fallback;
  const value = Number.parseInt(raw, 10);
  if (!Number.isSafeInteger(value) || value < minimum || value > maximum) {
    throw new Error(`${name} must be an integer in [${minimum}, ${maximum}]`);
  }
  return value;
}

type LatencySummary = {
  count: number;
  p50Ms: number;
  p95Ms: number;
  p99Ms: number;
  maxMs: number;
};

function summarizeLatencies(values: number[]): LatencySummary {
  const sorted = values.toSorted((a, b) => a - b);
  const percentile = (fraction: number) =>
    sorted[Math.min(sorted.length - 1, Math.ceil(sorted.length * fraction) - 1)]!;
  return {
    count: sorted.length,
    p50Ms: percentile(0.5),
    p95Ms: percentile(0.95),
    p99Ms: percentile(0.99),
    maxMs: sorted.at(-1)!,
  };
}

function linearSlope(values: number[]): number {
  if (values.length < 2) return 0;
  const xMean = (values.length - 1) / 2;
  const yMean = values.reduce((sum, value) => sum + value, 0) / values.length;
  let numerator = 0;
  let denominator = 0;
  for (const [index, value] of values.entries()) {
    const x = index - xMean;
    numerator += x * (value - yMean);
    denominator += x * x;
  }
  return denominator === 0 ? 0 : numerator / denominator;
}

function processRssKb(pid: number): number {
  const output = execFileSync("ps", ["-o", "rss=", "-p", String(pid)], {
    encoding: "utf8",
    timeout: 10_000,
  }).trim();
  const rss = Number.parseInt(output, 10);
  if (!Number.isSafeInteger(rss) || rss <= 0) {
    throw new Error(`invalid RSS for pid ${pid}: ${JSON.stringify(output)}`);
  }
  return rss;
}

// The @ menu rows: the lines between the two rules below the composer.
function pickerRows(grid: string[]): string[] {
  const composer = grid.findIndex(isComposerLine);
  const rules = grid.flatMap((line, index) =>
    index > composer && /^─+$/.test(line.trim()) ? [index] : []
  );
  if (composer < 0 || rules.length < 2) return [];
  return grid.slice(rules[0]! + 1, rules[1]!).map((line) => line.trim()).filter((row) => row.length > 0 && !isMentionTabsRow(row));
}

// The @ list's tabs row, such as `[All]  Agents  Files`: chrome, not a choice.
function isMentionTabsRow(row: string): boolean {
  return /^\[?All\]?\s+\[?Agents\]?\s+\[?Files\]?$/.test(row);
}

// The @ menu rows without the notice of a stale selection.
function pickerChoices(pane: string): string[] {
  return pickerRows(pane.split("\n")).filter((row) => !row.startsWith("Selection unavailable"));
}

function composerTextFromPane(pane: string): string {
  return pane.split("\n")
    .filter(isComposerLine)
    .map((line) => line.replace(/^[ \t]*(?:┃|❯)[ \t]?/, ""))
    .join("")
    .trimEnd();
}

type Fixture = {
  root: string;
  home: string;
  workspace: string;
  stderrPath: string;
  tracePath: string;
  tapePath: string;
};

let session: TmuxSession | null = null;
let gateway: ReturnType<typeof startFakeGateway> | null = null;
let fixture: Fixture | null = null;
let stressSamplerCleanup: (() => Promise<void>) | null = null;

afterEach(async () => {
  await stressSamplerCleanup?.();
  stressSamplerCleanup = null;
  await session?.kill();
  session = null;
  gateway?.stop();
  gateway = null;
  if (fixture) rmSync(fixture.root, { recursive: true, force: true });
  fixture = null;
}, FIXTURE_CLEANUP_TIMEOUT);

function createFixture(prefix: string): Fixture {
  const root = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  const created = {
    root,
    home,
    workspace: realpathSync(workspace),
    stderrPath: join(root, "stderr.log"),
    tracePath: join(root, "trace.log"),
    tapePath: join(root, "session.fxtape"),
  };
  writeFileSync(created.stderrPath, "");
  writeFileSync(created.tracePath, "");
  fixture = created;
  return created;
}

function git(cwd: string, ...args: string[]): void {
  execFileSync("git", ["--no-optional-locks", ...args], {
    cwd,
    stdio: "pipe",
  });
}

function initGit(workspace: string): void {
  git(workspace, "init", "--quiet");
}

async function startMockFx(
  current: Fixture,
  responses: Response[] = [],
  startupWaitMs = 0,
  extraEnv: Record<string, string | undefined> = {},
): Promise<TmuxSession> {
  gateway = startFakeGateway(responses);
  session = await TmuxSession.create({
    cmd: shellQuote(FX_BIN),
    cwd: current.workspace,
    env: mockFxEnvironment(current, gateway, extraEnv),
    width: 112,
    height: 32,
    stderrPath: current.stderrPath,
    startupWaitMs,
  });
  await session.waitForComposer(TIMEOUT);
  return session;
}

function mockFxEnvironment(
  current: Fixture,
  activeGateway: ReturnType<typeof startFakeGateway>,
  extraEnv: Record<string, string | undefined> = {},
): Record<string, string | undefined> {
  return {
    HOME: current.home,
    AI_GATEWAY_API_KEY: "fake-file-picker-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: activeGateway.baseUrl,
    FX_GATEWAY_CHAT_URL: activeGateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_TRACE_LOG: current.tracePath,
    FX_TRACE_SCOPES: "input,core,prompt,gateway,resize",
    FX_RECORD: current.tapePath,
    FX_RECORD_INPUT: "1",
    ...extraEnv,
  };
}

async function clearComposer(active: TmuxSession): Promise<void> {
  await active.sendKeys("C-u");
}

async function composerPlainText(active: TmuxSession): Promise<string> {
  return (await active.capturePaneGrid())
    .filter(isComposerLine)
    .map((line) => line.replace(/^[ \t]*(?:┃|❯)[ \t]?/, ""))
    .join("")
    .trimEnd();
}

async function waitForGatewayRequestCount(expected: number): Promise<void> {
  const started = Date.now();
  while (Date.now() - started < TIMEOUT) {
    if ((gateway?.requests.length ?? 0) >= expected) return;
    await Bun.sleep(25);
  }
  throw new Error(
    `Timed out waiting for ${expected} gateway request(s); received ${
      gateway?.requests.length ?? 0
    }`,
  );
}

async function waitForFileText(
  path: string,
  needle: string,
  occurrences = 1,
): Promise<string> {
  const started = Date.now();
  let last = "";
  while (Date.now() - started < TIMEOUT) {
    last = existsSync(path) ? readFileSync(path, "utf8") : "";
    if (last.split(needle).length - 1 >= occurrences) return last;
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for ${JSON.stringify(needle)} in ${path}\n${last}`);
}

async function waitForFileSlice(
  path: string,
  offset: number,
  needles: string[],
): Promise<string> {
  const started = Date.now();
  let last = "";
  while (Date.now() - started < TIMEOUT) {
    last = existsSync(path) ? readFileSync(path, "utf8").slice(offset) : "";
    if (needles.some((needle) => last.includes(needle))) return last;
    await Bun.sleep(25);
  }
  throw new Error(
    `Timed out waiting for ${needles.map((needle) => JSON.stringify(needle)).join(" or ")} in ${path}\n${last}`,
  );
}

async function waitForReadyAndAdoptedFileIndex(
  path: string,
  count: number,
  minimumGeneration = 1,
): Promise<number> {
  const started = Date.now();
  let last = "";
  while (Date.now() - started < TIMEOUT) {
    last = existsSync(path) ? readFileSync(path, "utf8") : "";
    for (const match of last.matchAll(
      /file index generation ready generation=(\d+) count=(\d+)/g,
    )) {
      if (Number.parseInt(match[2]!, 10) !== count) continue;
      const generation = Number.parseInt(match[1]!, 10);
      if (generation < minimumGeneration) continue;
      if (last.includes(
        `file index generation adopted generation=${generation} count=${count}`,
      )) return generation;
    }
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for a ready and adopted ${count}-file index\n${last}`);
}

function traceGenerationNumbers(trace: string, fact: string): number[] {
  return trace.split("\n").flatMap((line) => {
    if (!line.includes(fact)) return [];
    const match = line.match(/generation=(\d+)/);
    return match ? [Number.parseInt(match[1]!, 10)] : [];
  });
}

function nextFileIndexAdoption(path: string): string {
  const trace = existsSync(path) ? readFileSync(path, "utf8") : "";
  const generation = Math.max(
    0,
    ...traceGenerationNumbers(trace, "file index generation started"),
  ) + 1;
  return `file index generation adopted generation=${generation}`;
}

function traceThreadIds(trace: string, pattern: RegExp): number[] {
  return [...trace.matchAll(pattern)].map((match) =>
    Number.parseInt(match[1]!, 10)
  );
}

function expectFileDiscoveryOffMainThread(trace: string): void {
  const callerThreads = traceThreadIds(
    trace,
    /file index generation started generation=\d+ caller_thread=(\d+)/g,
  );
  const loaderThreads = new Set(
    traceThreadIds(
      trace,
      /file index loader entered generation=\d+ worker_thread=(\d+)/g,
    ),
  );
  const discoveryThreads = traceThreadIds(
    trace,
    /file index root (?:scanned|reused) root=\d+ .*thread=(\d+)/g,
  );
  const mainThreads = new Set(callerThreads);

  expect(mainThreads.size).toBe(1);
  expect(loaderThreads.size).toBeGreaterThan(0);
  expect(discoveryThreads.length).toBeGreaterThan(0);
  for (const thread of discoveryThreads) {
    expect(loaderThreads.has(thread)).toBe(true);
    expect(mainThreads.has(thread)).toBe(false);
  }
}

function replacementIncomplete(trace: string): boolean {
  const started = traceGenerationNumbers(trace, "file index generation started");
  const finished = new Set([
    ...traceGenerationNumbers(trace, "file index generation ready"),
    ...traceGenerationNumbers(trace, "file index generation failed"),
    ...traceGenerationNumbers(trace, "file index generation canceled"),
  ]);
  return started.some((generation) => generation > 1 && !finished.has(generation));
}

function replacementSettled(trace: string): boolean {
  const started = traceGenerationNumbers(trace, "file index generation started");
  if (started.length < 2) return false;
  const finished = new Set([
    ...traceGenerationNumbers(trace, "file index generation ready"),
    ...traceGenerationNumbers(trace, "file index generation failed"),
    ...traceGenerationNumbers(trace, "file index generation canceled"),
  ]);
  const joined = new Set(
    traceGenerationNumbers(trace, "file index generation joined"),
  );
  return started.every((generation) =>
    finished.has(generation) && joined.has(generation)
  );
}

async function waitForReplacementSettled(path: string): Promise<string> {
  const started = Date.now();
  let last = "";
  while (Date.now() - started < TIMEOUT) {
    last = readFileSync(path, "utf8");
    if (replacementSettled(last)) return last;
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for file-index generations to settle\n${last}`);
}

function expectCleanRuntime(current: Fixture, active: TmuxSession): void {
  expect(active.isPaneAlive()).toBe(true);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
}

async function replayTape(current: Fixture): Promise<void> {
  await session?.kill();
  session = null;
  const replay = await runFx(["replay", current.tapePath], {
    cwd: current.workspace,
    env: { HOME: current.home },
    timeoutMs: TIMEOUT,
  });
  expect(replay.code).toBe(0);
  expect(replay.stderr).toBe("");
}

describe("@ file picker", () => {
  tmuxTest(
    "a typed slash opens a folder that lists itself first, and Enter selects a folder",
    async () => {
      const current = createFixture("fx-file-picker-folder-");
      mkdirSync(join(current.workspace, "notes", "drafts"), { recursive: true });
      writeFileSync(join(current.workspace, "notes", "todo.md"), "todo");
      writeFileSync(join(current.workspace, "notes", "drafts", "idea.md"), "idea");
      const active = await startMockFx(current, [], 1000);

      await active.sendLiteral("Review @notes");
      await active.waitForText("notes/", TIMEOUT);
      await active.sendLiteral("/");
      await active.waitForText("notes/todo.md", TIMEOUT);
      expect(await composerPlainText(active)).toBe("Review @notes/");
      expect(pickerRows(await active.capturePaneGrid())).toEqual(["notes/", "notes/drafts/", "notes/todo.md"]);

      // Enter on the first row selects the opened folder itself.
      await active.sendKeys("Enter");
      await active.sendLiteral("please");
      await active.waitForPane((pane) => composerTextFromPane(pane) === "Review @notes/ please", TIMEOUT);
      expect(pickerRows(await active.capturePaneGrid())).toEqual([]);

      // Enter on a listed child folder selects that folder.
      await clearComposer(active);
      await active.sendLiteral("@notes/");
      await active.waitForText("notes/drafts/", TIMEOUT);
      await active.sendKeys("Down");
      await active.sendKeys("Enter");
      await active.sendLiteral("x");
      await active.waitForPane((pane) => composerTextFromPane(pane) === "@notes/drafts/ x", TIMEOUT);
      expect(gateway?.requests ?? []).toHaveLength(0);
      expectCleanRuntime(current, active);
      await clearComposer(active);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TIMEOUT,
  );

  tmuxTest(
    "Tab and Shift+Tab move between the All, Agents, and Files tabs without changing the draft, and Agents says when there are none",
    async () => {
      const current = createFixture("fx-file-picker-filter-");
      mkdirSync(join(current.workspace, "notes"), { recursive: true });
      writeFileSync(join(current.workspace, "notes", "todo.md"), "todo");
      const active = await startMockFx(current, [], 1000);

      await active.sendLiteral("Review @notes");
      await active.waitForText("notes/", TIMEOUT);
      await active.sendKeys("Tab");
      await active.waitForPane((pane) => pane.includes("All  [Agents]  Files") && pane.includes("No subagents in this conversation"), TIMEOUT);
      expect(await composerPlainText(active)).toBe("Review @notes");
      await active.sendKeys("Tab");
      await active.waitForPane((pane) => pane.includes("All  Agents  [Files]") && pickerRows(pane.split("\n")).includes("notes/"), TIMEOUT);
      expect(await composerPlainText(active)).toBe("Review @notes");
      await active.sendKeys("Tab");
      await active.waitForPane((pane) => pane.includes("[All]  Agents  Files") && pickerRows(pane.split("\n")).includes("notes/"), TIMEOUT);
      expect(await composerPlainText(active)).toBe("Review @notes");
      // Shift+Tab walks back and wraps: All, Files, Agents.
      await active.sendKeys("BTab");
      await active.waitForPane((pane) => pane.includes("All  Agents  [Files]"), TIMEOUT);
      await active.sendKeys("BTab");
      await active.waitForPane((pane) => pane.includes("All  [Agents]  Files"), TIMEOUT);
      expect(await composerPlainText(active)).toBe("Review @notes");
      await active.sendKeys("BTab");
      await active.waitForPane((pane) => pane.includes("[All]  Agents  Files") && pickerRows(pane.split("\n")).includes("notes/"), TIMEOUT);
      expect(await composerPlainText(active)).toBe("Review @notes");
      // The filter ends with the list: a new `@` shows both kinds again.
      await clearComposer(active);
      await active.sendLiteral("@notes");
      await active.waitForText("notes/", TIMEOUT);
      await active.sendKeys("Tab Tab");
      await active.waitForText("All  Agents  [Files]", TIMEOUT);
      await active.sendKeys("Escape");
      await clearComposer(active);
      await active.sendLiteral("@notes");
      await active.waitForPane((pane) => pane.includes("[All]  Agents  Files") && pickerRows(pane.split("\n")).includes("notes/"), TIMEOUT);
      expect(gateway?.requests ?? []).toHaveLength(0);
      expectCleanRuntime(current, active);
      await clearComposer(active);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TIMEOUT,
  );

  tmuxTest(
    "shows ten rows when the terminal has room and scrolls the rows it shows",
    async () => {
      const current = createFixture("fx-file-picker-rows-");
      const names = Array.from({ length: 30 }, (_, i) => `item-${String(i).padStart(2, "0")}.txt`);
      for (const name of names) writeFileSync(join(current.workspace, name), "x");
      gateway = startFakeGateway([]);
      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN), cwd: current.workspace, env: mockFxEnvironment(current, gateway),
        isolated: true, width: 112, height: 40, stderrPath: current.stderrPath,
      });
      const active = session;
      await active.waitForComposer(TIMEOUT);
      await active.sendLiteral("@item-");
      await active.waitForPane((pane) => pickerRows(pane.split("\n")).join("|") === names.slice(0, 10).join("|"), TIMEOUT);

      // Results sit two cells in from the tabs, one blank row under them.
      const grid = (await active.capturePane()).split("\n");
      const tabsAt = grid.findIndex((line) => line.trimStart().startsWith("[All]"));
      expect(grid[tabsAt + 1]!.trim()).toBe("");
      const firstResult = grid[tabsAt + 2]!;
      expect(firstResult.trim()).toBe(names[0]);
      expect(firstResult.length - firstResult.trimStart().length).toBe(grid[tabsAt]!.length - grid[tabsAt]!.trimStart().length + 2);

      // A short terminal keeps six rows, the tabs, the blank row, and four
      // results, and navigation scrolls those four: moving back up leaves the
      // window in place until the selection passes its top row.
      await active.resizeWindow(112, 16);
      await active.waitForPane((pane) => pane.includes("[All]  Agents  Files") && pickerRows(pane.split("\n")).join("|") === names.slice(0, 4).join("|"), TIMEOUT);
      for (let i = 0; i < 7; i++) await active.sendKeys("Down");
      await active.waitForPane((pane) => pickerRows(pane.split("\n")).join("|") === names.slice(4, 8).join("|"), TIMEOUT);
      for (let i = 0; i < 6; i++) await active.sendKeys("Up");
      await active.waitForPane((pane) => pickerRows(pane.split("\n")).join("|") === names.slice(1, 5).join("|"), TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => composerTextFromPane(pane) === "@item-01.txt", TIMEOUT);
      expect(gateway.requests).toHaveLength(0);
      expectCleanRuntime(current, active);
      await clearComposer(active);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TIMEOUT,
  );

  tmuxTest(
    "paints a folder's rows with the keystroke instead of a loading frame",
    async () => {
      const current = createFixture("fx-file-picker-folder-frame-");
      mkdirSync(join(current.workspace, "tree", "inner"), { recursive: true });
      writeFileSync(join(current.workspace, "tree", "top.txt"), "top");
      writeFileSync(join(current.workspace, "tree", "inner", "leaf-a.txt"), "a");
      writeFileSync(join(current.workspace, "tree", "inner", "leaf-b.txt"), "b");
      const active = await startMockFx(current, [], 1000);

      await active.sendLiteral("@./tree/");
      await active.waitForText("./tree/top.txt", TIMEOUT);
      // Typing the folder's name and a slash opens it.
      await active.sendLiteral("inner/");
      await active.waitForText("./tree/inner/leaf-a.txt", TIMEOUT);
      await active.sendLiteral("leaf-b");
      await active.waitForPane((pane) => pickerRows(pane.split("\n")).join("|") === "./tree/inner/leaf-b.txt", TIMEOUT);
      expectCleanRuntime(current, active);
      await clearComposer(active);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;

      // Every frame fx wrote, interleaved with the keystrokes that caused them.
      const framesDir = join(current.root, "frames");
      const replay = await runFx(["replay", current.tapePath, "--frames-dir", framesDir], {
        cwd: current.workspace, env: { HOME: current.home }, timeoutMs: TIMEOUT,
      });
      expect(replay.code).toBe(0);
      const frames = readdirSync(join(framesDir, "frames"))
        .filter((name) => name.endsWith(".json"))
        .map((name) => JSON.parse(readFileSync(join(framesDir, "frames", name), "utf8")) as {
          index: number;
          elapsed_ms: number;
          kind: string;
        })
        .sort((a, b) => a.index - b.index);
      let lastInputMs = Number.NEGATIVE_INFINITY;
      let folderRowsPainted = false;
      for (const frame of frames) {
        if (frame.kind === "stdin") {
          lastInputMs = frame.elapsed_ms;
          continue;
        }
        if (frame.kind !== "stdout") continue;
        // Grid files frame each terminal row as |row|.
        const grid = readFileSync(
          join(framesDir, "frames", `${String(frame.index).padStart(4, "0")}.grid.txt`),
          "utf8",
        ).split("\n").map((line) => line.replace(/^\|(.*)\|$/, "$1"));
        if (!composerTextFromPane(grid.join("\n")).startsWith("@./tree/")) continue;
        if (pickerRows(grid).includes("./tree/inner/leaf-a.txt")) folderRowsPainted = true;
        // A folder that lists within one 8 ms tick paints together with its
        // keystroke. A loading frame is allowed only once that wait has run
        // out; 7 allows for millisecond rounding between the tape and the wait.
        if (grid.some((line) => line.includes("indexing files..."))) {
          expect(frame.elapsed_ms - lastInputMs).toBeGreaterThanOrEqual(7);
        }
      }
      expect(folderRowsPainted).toBe(true);
    },
    TIMEOUT,
  );

  tmuxTest(
    "searches the index for a relative folder that does not exist and still lists real folders",
    async () => {
      const current = createFixture("fx-file-picker-missing-folder-");
      initGit(current.workspace);
      mkdirSync(join(current.workspace, "src", "core", "workspace"), { recursive: true });
      mkdirSync(join(current.workspace, "zig-out", "bin"), { recursive: true });
      writeFileSync(join(current.workspace, ".gitignore"), "zig-out/\n");
      writeFileSync(join(current.workspace, "src", "main.zig"), "main");
      writeFileSync(join(current.workspace, "src", "core", "workspace", "file_index.zig"), "index");
      writeFileSync(join(current.workspace, "zig-out", "bin", "fx"), "binary");
      const active = await startMockFx(current, [], 1000);

      // No folder `core/workspace` exists at the root, so the index answers.
      await active.sendLiteral("@core/workspace/file");
      await active.waitForPane((pane) => pickerChoices(pane)[0] === "src/core/workspace/file_index.zig", TIMEOUT);
      // The trace names the route that answered: the index, never a folder listing.
      await waitForFileText(current.tracePath, "file picker prepared revision=");
      const missingFolderTrace = readFileSync(current.tracePath, "utf8")
        .split("\n")
        .filter((line) => line.includes("file picker prepared revision="));
      expect(missingFolderTrace.length).toBeGreaterThan(0);
      expect(missingFolderTrace.filter((line) => line.includes("indexed=false"))).toEqual([]);
      await active.sendKeys("Enter");
      await active.sendLiteral("x");
      await active.waitForPane((pane) => composerTextFromPane(pane) === "@src/core/workspace/file_index.zig x", TIMEOUT);

      // Folders that exist still list, ignored ones too.
      for (const [query, rows] of [
        ["@src/", ["src/", "src/core/", "src/main.zig"]],
        ["@./src/", ["./src/", "./src/core/", "./src/main.zig"]],
        ["@zig-out/bin/", ["zig-out/bin/", "zig-out/bin/fx"]],
      ] as const) {
        await clearComposer(active);
        await active.sendLiteral(query);
        await active.waitForPane((pane) => pickerChoices(pane).join("|") === rows.join("|"), TIMEOUT);
      }
      expect(gateway?.requests ?? []).toHaveLength(0);
      expectCleanRuntime(current, active);
      await clearComposer(active);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;

      const framesDir = join(current.root, "frames");
      const replay = await runFx(["replay", current.tapePath, "--frames-dir", framesDir], {
        cwd: current.workspace, env: { HOME: current.home }, timeoutMs: TIMEOUT,
      });
      expect(replay.code).toBe(0);
      const frames = readdirSync(join(framesDir, "frames"))
        .filter((name) => name.endsWith(".json"))
        .map((name) => JSON.parse(readFileSync(join(framesDir, "frames", name), "utf8")) as {
          index: number;
          elapsed_ms: number;
          kind: string;
        })
        .sort((a, b) => a.index - b.index);
      let lastInputMs = Number.NEGATIVE_INFINITY;
      for (const frame of frames) {
        if (frame.kind === "stdin") {
          lastInputMs = frame.elapsed_ms;
          continue;
        }
        if (frame.kind !== "stdout") continue;
        const grid = readFileSync(
          join(framesDir, "frames", `${String(frame.index).padStart(4, "0")}.grid.txt`),
          "utf8",
        ).split("\n").map((line) => line.replace(/^\|(.*)\|$/, "$1"));
        if (!composerTextFromPane(grid.join("\n")).startsWith("@core/")) continue;
        expect(grid.some((line) => line.includes("Directory unavailable"))).toBe(false);
        // As for a folder listing, a loading frame is allowed only once the
        // 8 ms wait has run out; 7 allows for millisecond rounding.
        if (grid.some((line) => line.includes("indexing files..."))) {
          expect(frame.elapsed_ms - lastInputMs).toBeGreaterThanOrEqual(7);
        }
      }
    },
    TIMEOUT,
  );

  tmuxTest(
    "lists mentioned and edited files first, then root agent files, and keeps them across launches and resumes",
    async () => {
      const current = createFixture("fx-file-picker-recent-");
      mkdirSync(join(current.workspace, "docs"), { recursive: true });
      mkdirSync(join(current.workspace, "src"), { recursive: true });
      for (const name of [".gitignore", "2026-07-21-notes.md", "AGENTS.md", "README.md", "docs/guide.md", "src/main.zig"]) {
        writeFileSync(join(current.workspace, name), "x\n");
      }
      const active = await startMockFx(
        current,
        [
          fakeGatewayToolCall("write_helper", "write_file", { path: "src/helper.zig", content: "pub fn help() void {}\n" }),
          fakeGatewayFinalText("RECENT_TURN_DONE"),
        ],
        0,
        { FX_PERMISSION_MODE: "full-access" },
      );

      // With no history, the root agent file comes first.
      await active.sendLiteral("@");
      await active.waitForPane(
        (pane) => pickerChoices(pane).slice(0, 3).join("|") === "AGENTS.md|.gitignore|2026-07-21-notes.md",
        TIMEOUT,
      );
      await clearComposer(active);

      await active.sendText("Check @docs/guide.md and add a helper");
      await active.waitForReplyAndTurnEnd("RECENT_TURN_DONE", TIMEOUT);
      await active.sendLiteral("@");
      await active.waitForPane(
        (pane) => pickerChoices(pane).slice(0, 3).join("|") === "docs/guide.md|src/helper.zig|AGENTS.md",
        TIMEOUT,
      );
      await clearComposer(active);
      expectCleanRuntime(current, active);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
      gateway?.stop();

      // A new launch keeps the mention from the prompt history; the edit
      // belonged to the earlier chat.
      const next = await startMockFx(current, []);
      await next.sendLiteral("@");
      await next.waitForPane(
        (pane) => pickerChoices(pane).slice(0, 3).join("|") === "docs/guide.md|AGENTS.md|.gitignore",
        TIMEOUT,
      );
      await clearComposer(next);
      expectCleanRuntime(current, next);
      await next.sendText("/quit");
      expect(await next.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
      gateway?.stop();

      // Resuming the chat that made the edit lists it again.
      gateway = startFakeGateway([]);
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: current.workspace,
        env: mockFxEnvironment(current, gateway),
        width: 112,
        height: 32,
        stderrPath: current.stderrPath,
      });
      const resumed = session;
      await resumed.waitForComposer(TIMEOUT);
      await resumed.waitForText("RECENT_TURN_DONE", TIMEOUT);
      await resumed.sendLiteral("@");
      await resumed.waitForPane(
        (pane) => pickerChoices(pane).slice(0, 3).join("|") === "docs/guide.md|src/helper.zig|AGENTS.md",
        TIMEOUT,
      );
      await clearComposer(resumed);
      expectCleanRuntime(current, resumed);
      await resumed.sendText("/quit");
      expect(await resumed.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TIMEOUT,
  );

  tmuxTest(
    "lists the edits of a chat opened with /resume, and not the edits of the chat before",
    async () => {
      const current = createFixture("fx-file-picker-recent-resume-");
      for (const name of ["AGENTS.md", "README.md", "zz.md"]) writeFileSync(join(current.workspace, name), "x\n");
      const first = await startMockFx(
        current,
        [
          fakeGatewayToolCall("write_alpha", "write_file", { path: "alpha_edit.txt", content: "a\n" }),
          fakeGatewayFinalText("ALPHA_DONE"),
        ],
        0,
        { FX_PERMISSION_MODE: "full-access" },
      );
      await first.sendText("make alpha now please");
      await first.waitForReplyAndTurnEnd("ALPHA_DONE", TIMEOUT);
      await first.sendText("/quit");
      expect(await first.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
      gateway?.stop();

      const active = await startMockFx(
        current,
        [
          fakeGatewayToolCall("write_beta", "write_file", { path: "beta_edit.txt", content: "b\n" }),
          fakeGatewayFinalText("BETA_DONE"),
        ],
        0,
        { FX_PERMISSION_MODE: "full-access" },
      );
      await active.sendText("make beta now please");
      await active.waitForReplyAndTurnEnd("BETA_DONE", TIMEOUT);
      await active.sendLiteral("@");
      await active.waitForPane((pane) => pickerChoices(pane)[0] === "beta_edit.txt", TIMEOUT);
      await clearComposer(active);

      // The picker leaves out the open chat, so the earlier one is its only row.
      await active.sendText("/resume");
      await active.waitForPane((pane) => pane.includes("Sessions 1") && pane.includes("make alpha now please"), TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForText("ALPHA_DONE", TIMEOUT);
      await active.waitForComposer(TIMEOUT);
      await active.sendLiteral("@");
      await active.waitForPane(
        (pane) => pickerChoices(pane).slice(0, 2).join("|") === "alpha_edit.txt|AGENTS.md",
        TIMEOUT,
      );
      await clearComposer(active);
      expectCleanRuntime(current, active);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
    },
    TIMEOUT,
  );

  tmuxTest(
    "opens and selects a file while a turn is in flight",
    async () => {
      const current = createFixture("fx-file-picker-in-flight-");
      initGit(current.workspace);
      writeFileSync(join(current.workspace, "in-flight-context.txt"), "context");
      git(current.workspace, "add", "in-flight-context.txt");
      const held = heldFakeGatewayFinalText();

      try {
        const active = await startMockFx(current, [held.response], 1_000);
        await active.sendText("Keep this turn active.");
        await waitForGatewayRequestCount(1);

        await active.sendLiteral("@in-flight");
        await active.waitForPane(
          (pane) => pane.includes("in-flight-context.txt"),
          5_000,
        );
        await active.sendKeys("Enter");
        await active.waitForPane(
          (pane) => composerTextFromPane(pane).includes("@in-flight-context.txt"),
          5_000,
        );

        expect(gateway?.requests).toHaveLength(1);
        held.release("IN_FLIGHT_FILE_PICKER_COMPLETE");
        await active.waitForText("IN_FLIGHT_FILE_PICKER_COMPLETE", TIMEOUT);
        expectCleanRuntime(current, active);
        await clearComposer(active);
        await active.sendText("/quit");
        expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      } finally {
        held.dispose();
      }
    },
    TIMEOUT,
  );

  tmuxTest(
    "keeps the completed result visible through rapid large-index refreshes",
    async () => {
      const current = createFixture("fx-file-picker-stable-refresh-");
      const artifactDir = process.env.FX_FILE_PICKER_LIFECYCLE_ARTIFACT_DIR;
      const fixtureStartedAt = performance.now();
      let fixtureFileCount = 0;
      let fixtureFileBytes = 0;
      let fixturePathBytes = 0;
      let fixtureLargestFileBytes = 0;
      let fixtureLongestPathBytes = 0;
      const writeFixtureFile = (relativePath: string, contents: string): void => {
        writeFileSync(join(current.workspace, relativePath), contents);
        fixtureFileCount += 1;
        fixtureFileBytes += Buffer.byteLength(contents);
        fixturePathBytes += Buffer.byteLength(relativePath);
        fixtureLargestFileBytes = Math.max(
          fixtureLargestFileBytes,
          Buffer.byteLength(contents),
        );
        fixtureLongestPathBytes = Math.max(
          fixtureLongestPathBytes,
          Buffer.byteLength(relativePath),
        );
      };
      initGit(current.workspace);
      const bulk = join(current.workspace, "bulk");
      mkdirSync(bulk);
      const bulkFileCount = PART4_STRESS
        ? LIFECYCLE_CANDIDATE_COUNT - 21
        : LIFECYCLE_FILE_COUNT - 1;
      const stressSentinels = [
        "bulk/adversarial-head-sentinel.txt",
        "bulk/adversarial-middle-sentinel-界.md",
        "bulk/adversarial-tail-sentinel-with-a-long-distinguishing-name.zig",
      ] as const;
      for (let index = 0; index < bulkFileCount; index += 1) {
        const ordinal = index.toString().padStart(5, "0");
        const relativePath = PART4_STRESS && index === 0
          ? stressSentinels[0]
          : PART4_STRESS && index === Math.floor(bulkFileCount / 2)
          ? stressSentinels[1]
          : PART4_STRESS && index === bulkFileCount - 1
          ? stressSentinels[2]
          : `bulk/tracked-${ordinal}-${
            [
              "short.txt",
              "component_with_underscores.ts",
              "component-with-a-long-descriptive-name.zig",
              "Ärger-unicode.md",
            ][index % 4]
          }`;
        const contents = index % 7 === 0
          ? `line one ${index}\nline two with 界 and Cafe\u{0301}\n`
          : index % 5 === 0
          ? `tool-like payload ${index}: \u001b[31mdata\u001b[0m`
          : `fixture-${index}`;
        writeFixtureFile(relativePath, contents);
      }
      writeFixtureFile(LIFECYCLE_RESULT, "stable");
      if (PART4_STRESS) {
        writeFixtureFile(
          ".gitignore",
          "ignored-profile.txt\nignored-profile-dir/\n",
        );
        mkdirSync(join(current.workspace, ".hidden"));
        mkdirSync(join(current.workspace, "duplicate-a"));
        mkdirSync(join(current.workspace, "duplicate-b"));
        mkdirSync(join(current.workspace, "nested", "deep"), { recursive: true });
        mkdirSync(join(current.workspace, "flip-kind-dir"));
        mkdirSync(join(current.workspace, "ignored-profile-dir"));
        mkdirSync(join(current.workspace, "empty-profile-dir"));
        writeFixtureFile("tracked-profile.txt", "tracked");
        writeFixtureFile("untracked-profile.txt", "untracked");
        writeFixtureFile(".hidden/tracked.txt", "tracked");
        writeFixtureFile(
          ".hidden/untracked.txt",
          "untracked",
        );
        writeFixtureFile("Ärger-profile.txt", "unicode");
        writeFixtureFile(
          "duplicate-a/shared-profile.txt",
          "first",
        );
        writeFixtureFile(
          "duplicate-b/shared-profile.txt",
          "second",
        );
        writeFixtureFile("nested/deep/item.txt", "nested");
        writeFixtureFile("stale-kind-file.txt", "stale");
        writeFixtureFile("flip-kind-file.txt", "file");
        writeFixtureFile("flip-kind-dir/item.txt", "directory");
        writeFixtureFile("ignored-profile.txt", "ignored");
        writeFixtureFile(
          "ignored-profile-dir/item.txt",
          "ignored",
        );
        writeFixtureFile(
          ".git/internal-profile.txt",
          "internal",
        );
        git(
          current.workspace,
          "add",
          ".gitignore",
          "bulk",
          LIFECYCLE_RESULT,
          "tracked-profile.txt",
          ".hidden/tracked.txt",
          "Ärger-profile.txt",
          "duplicate-a/shared-profile.txt",
          "duplicate-b/shared-profile.txt",
          "nested/deep/item.txt",
          "stale-kind-file.txt",
          "flip-kind-file.txt",
          "flip-kind-dir/item.txt",
        );
      } else {
        git(current.workspace, "add", ".");
      }
      const fixtureConstructionMs = performance.now() - fixtureStartedAt;

      const active = await startMockFx(
        current,
        PART4_STRESS ? [fakeGatewayFinalText("PART4_PROFILE_PROMPT_OK")] : [],
      );
      await active.sendLiteral(LIFECYCLE_QUERY);
      await active.waitForText(LIFECYCLE_RESULT, TIMEOUT);
      const initialGeneration = await waitForReadyAndAdoptedFileIndex(
        current.tracePath,
        LIFECYCLE_CANDIDATE_COUNT,
      );
      const firstReplacementGeneration = initialGeneration + 1;

      const targetPid = active.processPid();
      const workloadStartedAt = performance.now();
      const rssStartedKb = processRssKb(targetPid);
      type RssSample = {
        elapsedMs: number;
        rssKb: number;
        source: "sampler" | "cycle";
        cycle?: number;
      };
      const rssSamples: RssSample[] = [];
      let rssSampling = true;
      let frameSampling = false;
      let frameSampler: Promise<void> | null = null;
      const rssSampler = (async () => {
        while (rssSampling) {
          rssSamples.push({
            elapsedMs: performance.now() - workloadStartedAt,
            rssKb: processRssKb(targetPid),
            source: "sampler",
          });
          await Bun.sleep(25);
        }
      })();
      let samplersStopped = false;
      const stopSamplers = async (suppressErrors: boolean): Promise<void> => {
        if (samplersStopped) return;
        rssSampling = false;
        frameSampling = false;
        const settled = await Promise.allSettled([
          rssSampler,
          ...(frameSampler ? [frameSampler] : []),
        ]);
        samplersStopped = true;
        if (suppressErrors) return;
        for (const result of settled) {
          if (result.status === "rejected") throw result.reason;
        }
      };
      stressSamplerCleanup = () => stopSamplers(true);
      const profileReadyPath = process.env.FX_FILE_PICKER_PROFILE_READY;
      const profileGoPath = process.env.FX_FILE_PICKER_PROFILE_GO;
      if (profileReadyPath && profileGoPath) {
        writeFileSync(profileReadyPath, `${targetPid}\n`);
        await waitForPath(profileGoPath, TIMEOUT);
      }

      type Snapshot = {
        pane: string;
        trace: string;
        cols: number;
        rows: number;
        stableSize: boolean;
        resizeStormActive: boolean;
      };
      const snapshots: Snapshot[] = [];
      let resizeStormActive = false;
      const captureSnapshot = async (): Promise<void> => {
        const beforeSize = active.paneSize();
        const pane = await active.capturePane();
        const afterSize = active.paneSize();
        snapshots.push({
          pane,
          trace: readFileSync(current.tracePath, "utf8"),
          cols: afterSize.cols,
          rows: afterSize.rows,
          stableSize: beforeSize.cols === afterSize.cols &&
            beforeSize.rows === afterSize.rows,
          resizeStormActive,
        });
      };
      frameSampling = true;
      frameSampler = (async () => {
        while (frameSampling) {
          await captureSnapshot();
          await Bun.sleep(5);
        }
      })();

      // A refresh of an unchanged tree reuses the saved listing in a few
      // milliseconds. Touching the git index, as `git add` would, makes each
      // refresh rescan every file without changing the result, so frames can
      // observe a replacement in flight.
      const gitIndexPath = join(current.workspace, ".git", "index");
      const injectCycle = () => {
        const now = new Date();
        utimesSync(gitIndexPath, now, now);
        active.sendKeysImmediate(["Escape", "C-u"]);
        active.sendLiteralImmediate(`${LIFECYCLE_QUERY.slice(0, -1)}`);
        active.sendLiteralImmediate(LIFECYCLE_QUERY.slice(-1));
      };

      injectCycle();
      await waitForFileText(
        current.tracePath,
        `file index generation started generation=${firstReplacementGeneration}`,
      );
      let resizeTransitions = 0;
      resizeStormActive = true;
      for (let cycle = 1; cycle < LIFECYCLE_CYCLES; cycle += 1) {
        injectCycle();
        if (cycle % 4 === 0) {
          const [cols, rows] = cycle % 8 === 0 ? [32, 8] : [200, 70];
          await active.resizeWindow(cols, rows, 0);
          if (rows < 12) {
            await active.waitForPane(
              (pane) => composerTextFromPane(pane) === LIFECYCLE_QUERY,
              TIMEOUT,
            );
            await captureSnapshot();
          }
          active.sendKeysImmediate(["Down", "Down", "Up", "Up"]);
          resizeTransitions += 1;
          if (rows < 12) {
            await active.waitForPane(
              (pane) => composerTextFromPane(pane) === LIFECYCLE_QUERY,
              TIMEOUT,
            );
          }
          await Bun.sleep(5);
        }
        if (cycle % 5 === 0) await Bun.sleep(0);
      }
      if (resizeTransitions > 0) await active.resizeWindow(112, 32);

      await waitForFileText(current.tracePath, "file index refresh coalesced");
      await active.waitForPane(
        (pane) => pane.includes(LIFECYCLE_QUERY) && pane.includes(LIFECYCLE_RESULT),
        TIMEOUT,
      );
      resizeStormActive = false;
      const replacementGeneration = await waitForReadyAndAdoptedFileIndex(
        current.tracePath,
        LIFECYCLE_CANDIDATE_COUNT,
        firstReplacementGeneration,
      );

      const interactionLatenciesMs: number[] = [];
      for (let cycle = 0; cycle < LIFECYCLE_MEASURED_CYCLES; cycle += 1) {
        const query = cycle % 2 === 0
          ? LIFECYCLE_QUERY.slice(0, -1)
          : LIFECYCLE_QUERY;
        const cycleStartedAt = performance.now();
        active.sendKeysImmediate(["Escape", "C-u"]);
        active.sendLiteralImmediate(query);
        await active.waitForPane(
          (pane) =>
            composerTextFromPane(pane) === query && pane.includes(LIFECYCLE_RESULT),
          TIMEOUT,
        );
        interactionLatenciesMs.push(performance.now() - cycleStartedAt);
        rssSamples.push({
          elapsedMs: performance.now() - workloadStartedAt,
          rssKb: processRssKb(targetPid),
          source: "cycle",
          cycle,
        });
      }
      await waitForReplacementSettled(current.tracePath);
      await Bun.sleep(250);
      const rssQuiescentKb = processRssKb(targetPid);
      await stopSamplers(false);
      stressSamplerCleanup = null;
      const rssEndedKb = processRssKb(targetPid);
      const rssPeakKb = Math.max(
        rssStartedKb,
        rssEndedKb,
        ...rssSamples.map((sample) => sample.rssKb),
      );
      const latency = summarizeLatencies(interactionLatenciesMs);
      const workloadRuntimeMs = performance.now() - workloadStartedAt;
      const cycleRssSamples = rssSamples.filter((sample) => sample.source === "cycle");
      const steadyRssStartKb = cycleRssSamples[0]!.rssKb;
      const steadyRssEndKb = cycleRssSamples.at(-1)!.rssKb;
      const steadyRssGrowthKb = steadyRssEndKb - steadyRssStartKb;
      const steadyRssSlopeKbPerCycle = linearSlope(
        cycleRssSamples.map((sample) => sample.rssKb),
      );
      if (artifactDir) {
        mkdirSync(artifactDir, { recursive: true });
        writeFileSync(
          join(artifactDir, "live-metrics.json"),
          JSON.stringify(
            {
              candidateCount: LIFECYCLE_CANDIDATE_COUNT,
              rapidCycles: LIFECYCLE_CYCLES,
              measuredCycles: LIFECYCLE_MEASURED_CYCLES,
              resizeTransitions,
              workloadRuntimeMs,
              fixture: {
                constructionMs: fixtureConstructionMs,
                filesCreated: fixtureFileCount,
                fileBytes: fixtureFileBytes,
                pathBytes: fixturePathBytes,
                largestFileBytes: fixtureLargestFileBytes,
                longestPathBytes: fixtureLongestPathBytes,
                sentinels: PART4_STRESS ? stressSentinels : [],
              },
              latency,
              rssKb: {
                start: rssStartedKb,
                end: rssEndedKb,
                peak: rssPeakKb,
                quiescent: rssQuiescentKb,
                growth: rssEndedKb - rssStartedKb,
                steadyStart: steadyRssStartKb,
                steadyEnd: steadyRssEndKb,
                steadyGrowth: steadyRssGrowthKb,
                steadySlopePerCycle: steadyRssSlopeKbPerCycle,
              },
              perCycleRss: cycleRssSamples,
            },
            null,
            2,
          ),
        );
      }
      // A leak climbs every cycle, so check the trend across all of them. The
      // last sample minus the first swings by about 2 MB on Linux, where one
      // cycle's RSS moves that much without growing.
      expect(steadyRssSlopeKbPerCycle * (cycleRssSamples.length - 1)).toBeLessThan(4 * 1024);
      expect(rssPeakKb - rssStartedKb).toBeLessThan(32 * 1024);
      if (PART4_STRESS) {
        expect(latency.count).toBeGreaterThanOrEqual(100);
        expect(latency.p95Ms).toBeLessThan(PROVISIONAL_STRESS_P95_MS);
        expect(latency.maxMs).toBeLessThan(PROVISIONAL_STRESS_MAX_MS);
      }

      const activeQueryFrames = snapshots.filter((snapshot) =>
        snapshot.pane.split("\n").filter(isComposerLine).join("").includes(
          LIFECYCLE_QUERY,
        )
      );
      const steadyActiveQueryFrames = activeQueryFrames.filter(
        (snapshot) => !snapshot.resizeStormActive,
      );
      const constrainedActiveQueryFrames = activeQueryFrames.filter(
        (snapshot) =>
          snapshot.resizeStormActive && snapshot.stableSize && snapshot.rows < 12,
      );
      expect(steadyActiveQueryFrames.length).toBeGreaterThan(0);
      expect(constrainedActiveQueryFrames.length).toBeGreaterThan(0);
      for (const snapshot of steadyActiveQueryFrames) {
        expect(snapshot.pane).toContain(LIFECYCLE_RESULT);
      }
      for (const snapshot of activeQueryFrames) {
        expect(snapshot.pane).not.toContain("indexing files...");
      }
      // A replacement finishes in tens of milliseconds, close to one frame
      // capture, so a frame inside it is luck. What must hold is that
      // replacements began while the query was on screen and every frame
      // around them kept the completed result.
      expect(
        activeQueryFrames.some((snapshot) =>
          traceGenerationNumbers(snapshot.trace, "file index generation started")
            .some((generation) => generation >= firstReplacementGeneration)
        ),
      ).toBe(true);

      let acceptedFilePrompt = "";
      let acceptedDirectoryPrompt = "";
      let normalProofFrame = "";
      let escapedProofFrame = "";
      if (PART4_STRESS) {
        await active.sendKeys("Enter");
        await active.waitForText(`@${LIFECYCLE_RESULT}`, TIMEOUT);
        acceptedFilePrompt = await composerPlainText(active);
        expect(acceptedFilePrompt).toBe(`@${LIFECYCLE_RESULT}`);

        await clearComposer(active);
        await active.sendLiteral("@bt");
        await active.waitForText("bulk/tracked-", TIMEOUT);

        for (const sentinel of stressSentinels) {
          await clearComposer(active);
          const basename = sentinel.slice(sentinel.lastIndexOf("/") + 1);
          await active.sendLiteral(`@${basename.replace(/\.[^.]+$/, "")}`);
          await active.waitForText(sentinel, TIMEOUT);
        }

        await clearComposer(active);
        await active.sendLiteral("@ärger");
        await active.waitForText("Ärger-profile.txt", TIMEOUT);
        escapedProofFrame = await active.capturePaneEscapes();

        await clearComposer(active);
        await active.sendLiteral("@.hidden/untracked");
        await active.waitForText(".hidden/untracked.txt", TIMEOUT);

        await clearComposer(active);
        await active.sendLiteral("Review @nested/deep");
        await active.waitForText("nested/deep/", TIMEOUT);
        await active.sendLiteral("/");
        // A file index adoption can hold the input pass, so the key may land
        // after a fixed pause. Wait for the frame that shows its result.
        await active.waitForPane(
          (pane) => composerTextFromPane(pane) === "Review @nested/deep/",
          TIMEOUT,
        );
        acceptedDirectoryPrompt = await composerPlainText(active);
        expect(acceptedDirectoryPrompt).toBe("Review @nested/deep/");
        normalProofFrame = await active.capturePane();

        await clearComposer(active);
        await active.sendLiteral("@shared-profile");
        await active.waitForText("duplicate-a/shared-profile.txt", TIMEOUT);
        await active.waitForText("duplicate-b/shared-profile.txt", TIMEOUT);
        await active.sendKeys("Down");
        await active.sendKeys("Down");
        await active.sendKeys("Up");
        await active.sendKeys("Down");
        await active.sendKeys("Enter");
        await waitForFileText(
          current.tracePath,
          "file picker Enter consumed selected=true",
          2,
        );
        // The trace line comes before the frame that shows the chosen path.
        const duplicateChoices = [
          "@duplicate-a/shared-profile.txt",
          "@duplicate-b/shared-profile.txt",
        ];
        await active.waitForPane(
          (pane) => duplicateChoices.includes(composerTextFromPane(pane)),
          TIMEOUT,
        );
        expect(duplicateChoices).toContain(await composerPlainText(active));

        await clearComposer(active);
        await active.sendLiteral("@stale-kind-file");
        await active.waitForText("stale-kind-file.txt", TIMEOUT);
        const staleFileTraceOffset = readFileSync(current.tracePath, "utf8").length;
        rmSync(join(current.workspace, "stale-kind-file.txt"));
        mkdirSync(join(current.workspace, "stale-kind-file.txt"));
        await clearComposer(active);
        await active.waitForComposer(TIMEOUT);
        await active.sendLiteral("@stale-kind-file");
        await waitForFileSlice(current.tracePath, staleFileTraceOffset, [
          "file index generation adopted",
        ]);
        // The query's first frame can still show the old file row. Then the
        // refreshed rows no longer hold the selected row, the picker marks the
        // selection stale, and Enter waits for a choice. Down chooses the only
        // row in both cases.
        await active.waitForPane(
          (pane) => pickerChoices(pane).join("\n") === "stale-kind-file.txt/",
          TIMEOUT,
        );
        const refreshedFileTraceOffset = readFileSync(current.tracePath, "utf8").length;
        await active.sendKeys("Down Enter");
        await waitForFileSlice(current.tracePath, refreshedFileTraceOffset, [
          "file picker Enter consumed selected=true",
        ]);
        await active.waitForPane(
          (pane) => composerTextFromPane(pane) === "@stale-kind-file.txt/",
          TIMEOUT,
        );
        expect(await composerPlainText(active)).toContain("@stale-kind-file.txt/");

        await clearComposer(active);
        await active.sendLiteral("@flip-kind-dir");
        await active.waitForText("flip-kind-dir/", TIMEOUT);
        const staleDirectoryTraceOffset = readFileSync(current.tracePath, "utf8").length;
        rmSync(join(current.workspace, "flip-kind-dir"), {
          recursive: true,
          force: true,
        });
        writeFileSync(join(current.workspace, "flip-kind-dir"), "now a file");
        await clearComposer(active);
        await active.waitForComposer(TIMEOUT);
        await active.sendLiteral("@flip-kind-dir");
        await waitForFileSlice(current.tracePath, staleDirectoryTraceOffset, [
          "file index generation adopted",
        ]);
        // The adopted index reaches the picker only at the next frame commit,
        // and a key sent before it acts on the old flip-kind-dir/ rows. Wait
        // until only the refreshed file row is painted; Down chooses it when
        // the selection went stale, as above.
        await active.waitForPane(
          (pane) => pickerChoices(pane).join("\n") === "flip-kind-dir",
          TIMEOUT,
        );
        const refreshedDirectoryTraceOffset = readFileSync(
          current.tracePath,
          "utf8",
        ).length;
        await active.sendKeys("Down Enter");
        await waitForFileSlice(current.tracePath, refreshedDirectoryTraceOffset, [
          "file picker Enter consumed selected=true",
        ]);
        await active.waitForPane(
          (pane) => composerTextFromPane(pane) === "@flip-kind-dir",
          TIMEOUT,
        );
        expect(await composerPlainText(active)).toBe("@flip-kind-dir");

        await clearComposer(active);
        await active.sendLiteral("Review @nested/deep");
        await active.waitForText("nested/deep/", TIMEOUT);
        await active.sendLiteral("/");
        await active.sendLiteral(" inspect");
        await active.sendKeys("Enter");
        await active.waitForText("PART4_PROFILE_PROMPT_OK", TIMEOUT);
        expect(gateway?.requests).toHaveLength(1);
        expect(gateway?.requests[0]?.body).toContain(
          "Review @nested/deep/ inspect",
        );
      }

      await active.sendKeys("Escape C-u");
      const terminalRecording = await active.captureFullScrollback();
      const terminalRecordingEscapes = await active.captureFullScrollbackEscapes();
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(active.isAlive()).toBe(false);
      expect(processAlive(targetPid)).toBe(false);
      expect(readFileSync(current.stderrPath, "utf8")).toBe("");

      const finalTrace = await waitForFileText(
        current.tracePath,
        "file index shutdown requested",
      );
      const replacementStart = finalTrace.indexOf(
        `file index generation started generation=${replacementGeneration}`,
      );
      const replacementReady = finalTrace.indexOf(
        `file index generation ready generation=${replacementGeneration}`,
      );
      const replacementAdopted = finalTrace.indexOf(
        `file index generation adopted generation=${replacementGeneration}`,
      );
      expect(replacementStart).toBeGreaterThanOrEqual(0);
      expect(replacementReady).toBeGreaterThan(replacementStart);
      expect(replacementAdopted).toBeGreaterThan(replacementReady);
      expect(finalTrace).toContain("file index refresh coalesced");
      expectFileDiscoveryOffMainThread(finalTrace);

      if (artifactDir) {
        mkdirSync(artifactDir, { recursive: true });
        writeFileSync(join(artifactDir, "trace.log"), finalTrace);
        writeFileSync(
          join(artifactDir, "frames.json"),
          JSON.stringify(snapshots, null, 2),
        );
        writeFileSync(
          join(artifactDir, "metadata.json"),
          JSON.stringify(
            {
              candidateCount: LIFECYCLE_CANDIDATE_COUNT,
              rapidCycles: LIFECYCLE_CYCLES,
              measuredCycles: LIFECYCLE_MEASURED_CYCLES,
              resizeTransitions,
              targetPid,
              activeQueryFrames: activeQueryFrames.length,
              steadyActiveQueryFrames: steadyActiveQueryFrames.length,
              constrainedActiveQueryFrames: constrainedActiveQueryFrames.length,
              incompleteActiveQueryFrames: activeQueryFrames.filter((snapshot) =>
                replacementIncomplete(snapshot.trace)
              ).length,
              workloadRuntimeMs,
              fixture: {
                constructionMs: fixtureConstructionMs,
                filesCreated: fixtureFileCount,
                fileBytes: fixtureFileBytes,
                pathBytes: fixturePathBytes,
                largestFileBytes: fixtureLargestFileBytes,
                longestPathBytes: fixtureLongestPathBytes,
                sentinels: PART4_STRESS ? stressSentinels : [],
              },
              interactionLatency: latency,
              rss: {
                startKb: rssStartedKb,
                endKb: rssEndedKb,
                peakKb: rssPeakKb,
                quiescentKb: rssQuiescentKb,
                growthKb: rssEndedKb - rssStartedKb,
                steadyStartKb: steadyRssStartKb,
                steadyEndKb: steadyRssEndKb,
                steadyGrowthKb: steadyRssGrowthKb,
                steadySlopeKbPerCycle: steadyRssSlopeKbPerCycle,
                samples: rssSamples.length,
              },
            },
            null,
            2,
          ),
        );
        writeFileSync(join(artifactDir, "normal-frame.txt"), normalProofFrame);
        writeFileSync(join(artifactDir, "escaped-frame.txt"), escapedProofFrame);
        writeFileSync(
          join(artifactDir, "accepted-prompts.json"),
          JSON.stringify(
            {
              file: acceptedFilePrompt,
              directory: acceptedDirectoryPrompt,
              gatewayRequestBody: gateway?.requests[0]?.body ?? null,
            },
            null,
            2,
          ),
        );
        writeFileSync(
          join(artifactDir, "stderr.log"),
          readFileSync(current.stderrPath, "utf8"),
        );
        writeFileSync(
          join(artifactDir, "metrics.json"),
          JSON.stringify(
            {
              workload: {
                candidateCount: LIFECYCLE_CANDIDATE_COUNT,
                rapidCycles: LIFECYCLE_CYCLES,
                measuredCycles: LIFECYCLE_MEASURED_CYCLES,
                resizeTransitions,
                runtimeMs: workloadRuntimeMs,
                fixtureConstructionMs,
                filesCreated: fixtureFileCount,
                fileBytes: fixtureFileBytes,
                pathBytes: fixturePathBytes,
                largestFileBytes: fixtureLargestFileBytes,
                longestPathBytes: fixtureLongestPathBytes,
                sentinels: PART4_STRESS ? stressSentinels : [],
              },
              interactionLatencyMs: {
                summary: latency,
                samples: interactionLatenciesMs,
              },
              rssKb: {
                start: rssStartedKb,
                end: rssEndedKb,
                peak: rssPeakKb,
                quiescent: rssQuiescentKb,
                growth: rssEndedKb - rssStartedKb,
                steadyStart: steadyRssStartKb,
                steadyEnd: steadyRssEndKb,
                steadyGrowth: steadyRssGrowthKb,
                steadySlopePerCycle: steadyRssSlopeKbPerCycle,
                perCycle: cycleRssSamples,
              },
            },
            null,
            2,
          ),
        );
        writeFileSync(
          join(artifactDir, "rss-samples.jsonl"),
          rssSamples.map((sample) => JSON.stringify(sample)).join("\n") + "\n",
        );
        writeFileSync(join(artifactDir, "terminal.txt"), terminalRecording);
        writeFileSync(
          join(artifactDir, "terminal-escapes.txt"),
          terminalRecordingEscapes,
        );
        copyFileSync(current.tapePath, join(artifactDir, "session.fxtape"));
      }

      await active.kill();
      session = null;
    },
    LIFECYCLE_TEST_TIMEOUT,
  );

  tmuxTest(
    "refreshes a completed startup index on the first picker episode",
    async () => {
      const current = createFixture("fx-file-picker-first-episode-refresh-");
      initGit(current.workspace);
      writeFileSync(join(current.workspace, "startup-visible.txt"), "startup");
      git(current.workspace, "add", "startup-visible.txt");

      const active = await startMockFx(current, [], 1000);
      const initialGeneration = await waitForReadyAndAdoptedFileIndex(
        current.tracePath,
        1,
      );

      const latePath = "first-episode-late-file.txt";
      writeFileSync(join(current.workspace, latePath), "created after adoption");
      await active.sendLiteral("@first-episode-late");
      await active.waitForText(latePath, 5_000);

      const trace = readFileSync(current.tracePath, "utf8");
      expect(trace).toContain(
        `file index generation started generation=${initialGeneration + 1}`,
      );
      expectCleanRuntime(current, active);
    },
    TIMEOUT,
  );

  tmuxTest(
    "submits an unmatched file mention without requiring dismissal",
    async () => {
      const current = createFixture("fx-file-picker-unmatched-submit-");
      const active = await startMockFx(current, [
        fakeGatewayFinalText("UNMATCHED_FILE_PROMPT_OK"),
      ]);

      await active.sendLiteral("review @definitely-not-present");
      await active.waitForText("no matching files", TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForText("UNMATCHED_FILE_PROMPT_OK", TIMEOUT);

      expect(gateway?.requests).toHaveLength(1);
      expect(gateway?.requests[0]?.body).toContain(
        "review @definitely-not-present",
      );
      expect(readFileSync(current.tracePath, "utf8")).not.toContain(
        "file picker Enter consumed",
      );
      expectCleanRuntime(current, active);
      await replayTape(current);
    },
    TIMEOUT,
  );

  tmuxTest(
    "opens after quotes and parentheses and submits the selected path",
    async () => {
      const current = createFixture("fx-file-picker-boundaries-");
      initGit(current.workspace);
      mkdirSync(join(current.workspace, "src"));
      writeFileSync(join(current.workspace, "src", "main.zig"), "fixture");
      git(current.workspace, "add", "src/main.zig");

      const active = await startMockFx(
        current,
        [fakeGatewayFinalText("FILE_BOUNDARY_PROMPT_OK")],
        1000,
      );
      await active.sendLiteral('Compare "@src/main');
      await active.waitForText("src/main.zig", TIMEOUT);

      await clearComposer(active);
      await active.sendLiteral("Review (@src/main");
      await active.waitForText("src/main.zig", TIMEOUT);
      await active.sendKeys("Enter");
      await active.sendLiteral("now)");
      await active.sendKeys("Enter");
      await active.waitForText("FILE_BOUNDARY_PROMPT_OK", TIMEOUT);

      expect(gateway?.requests).toHaveLength(1);
      expect(gateway?.requests[0]?.body).toContain(
        "Review (@src/main.zig now)",
      );
      expectCleanRuntime(current, active);
    },
    TIMEOUT,
  );

  tmuxTest(
    "keeps shared-prefix paths distinguishable at narrow widths",
    async () => {
      const current = createFixture("fx-file-picker-narrow-prefix-");
      initGit(current.workspace);
      const directory = join(
        current.workspace,
        "deeply-nested-source-directory",
      );
      mkdirSync(directory);
      for (let index = 1; index <= 40; index += 1) {
        writeFileSync(
          join(
            directory,
            `alpha-component-${index.toString().padStart(2, "0")}-with-a-very-long-descriptive-name.zig`,
          ),
          "fixture",
        );
      }
      git(current.workspace, "add", "deeply-nested-source-directory");

      const active = await startMockFx(current, [], 1000);
      await active.resizeWindow(40, 12);
      await active.sendLiteral("@alpha");
      await active.waitForText("alpha-component-01", TIMEOUT);

      const rows = (await active.capturePaneGrid())
        .filter((line) => line.includes("/alpha-component-"))
        .map((line) => line.trim());
      expect(rows.length).toBeGreaterThan(1);
      expect(new Set(rows).size).toBe(rows.length);
      expect(rows.some((line) => line.includes("alpha-component-01"))).toBe(true);
      expect(rows.some((line) => line.includes("alpha-component-02"))).toBe(true);
      expectCleanRuntime(current, active);
    },
    TIMEOUT,
  );

  tmuxTest(
    "keeps duplicate basenames distinguishable at narrow widths",
    async () => {
      const current = createFixture("fx-file-picker-duplicate-basename-");
      initGit(current.workspace);
      const basename = "shared-component-id-with-a-very-long-name.zig";
      const directories = [
        "first-distinguishing-parent-with-long-name",
        "second-distinguishing-parent-with-long-name",
      ];
      for (const directory of directories) {
        mkdirSync(join(current.workspace, directory));
        writeFileSync(join(current.workspace, directory, basename), "fixture");
      }
      git(current.workspace, "add", ...directories);

      const active = await startMockFx(current, [], 1000);
      await active.resizeWindow(40, 12);
      await active.sendLiteral("@shared-component");
      const resultPane = await active.waitForPane((pane) => {
        const rows = pane.split("\n").filter((line) =>
          line.includes("/shared-component")
        );
        return rows.length === 2 &&
          rows.some((line) => line.includes("first")) &&
          rows.some((line) => line.includes("second"));
      }, TIMEOUT);

      const rows = resultPane.split("\n")
        .filter((line) => line.includes("/shared-component"))
        .map((line) => line.trim());
      expect(rows).toHaveLength(2);
      expect(new Set(rows).size).toBe(2);
      expect(rows.some((line) => line.includes("first"))).toBe(true);
      expect(rows.some((line) => line.includes("second"))).toBe(true);
      expectCleanRuntime(current, active);
    },
    TIMEOUT,
  );

  tmuxTest(
    "workspace mutation exposes absolute added-root files and directories",
    async () => {
      const current = createFixture("fx-file-picker-added-root-");
      const shared = join(current.root, "shared");
      mkdirSync(join(shared, "added-root-directory"), { recursive: true });
      const sharedRoot = realpathSync(shared);
      const addedFile = join(sharedRoot, "added-root-unique.txt");
      const addedDirectory = join(sharedRoot, "added-root-directory");
      writeFileSync(addedFile, "added root picker fixture");
      writeFileSync(join(addedDirectory, "member.txt"), "directory member");

      const active = await startMockFx(current, [], 1000, {
      });
      await active.sendText(`/workspace add ${sharedRoot}`);
      await active.waitForText("saved_changed=true runtime_changed=true", TIMEOUT);
      await waitForFileText(current.tracePath, "file index generation ready", 2);

      await active.sendLiteral("@added-root-unique");
      await active.waitForText("added-root-unique.txt", TIMEOUT);
      await active.sendKeys("Enter");
      await waitForFileText(current.tracePath, "file picker Enter consumed selected=true");
      // The trace line comes before the frame that shows the chosen path.
      await active.waitForPane(
        (pane) => composerTextFromPane(pane).replace(/\s/g, "") === `@${addedFile}`,
        TIMEOUT,
      );
      const composerText = (await active.capturePaneGrid())
        .filter(isComposerLine)
        .map((line) => line.replace(/^[ \t]*(?:┃|❯)[ \t]?/, ""))
        .join("")
        .replace(/\s/g, "");
      expect(composerText).toContain(`@${addedFile}`);

      await clearComposer(active);
      await active.sendLiteral("@added-root-directory");
      await active.waitForText("added-root-directory/", TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane(
        (pane) => composerTextFromPane(pane).replace(/\s/g, "") === `@${addedDirectory}/`,
        TIMEOUT,
      );
      const directoryComposerText = (await active.capturePaneGrid())
        .filter(isComposerLine)
        .map((line) => line.replace(/^[ \t]*(?:┃|❯)[ \t]?/, ""))
        .join("")
        .replace(/\s/g, "");
      expect(directoryComposerText).toContain(`@${addedDirectory}/`);
      expectCleanRuntime(current, active);
    },
    TIMEOUT,
  );

  tmuxTest(
    "shows a 50k result, brings a zero-match list back on the next edit, and releases Enter after dismissal",
    async () => {
      const current = createFixture("fx-file-picker-repaint-");
      for (let index = 0; index < 50_000; index += 1) {
        writeFileSync(
          join(current.workspace, `bulk-${index.toString().padStart(5, "0")}.txt`),
          "x",
        );
      }
      writeFileSync(join(current.workspace, "z_target_unique.txt"), "target");

      const active = await startMockFx(current, [
        fakeGatewayFinalText("dismissed file prompt submitted"),
      ]);
      await active.sendLiteral("@z_target_unique");
      await active.waitForText("z_target_unique.txt", TIMEOUT);
      await waitForFileText(
        current.tracePath,
        "file index generation ready generation=1 count=50001",
      );

      await clearComposer(active);
      await active.sendLiteral("@not_present_anywhere");
      await active.waitForText("no matching files", TIMEOUT);
      await active.sendKeys("Escape");
      await active.waitForPane(
        (pane) =>
          pane.includes("@not_present_anywhere") &&
          !pane.includes("no matching files"),
        TIMEOUT,
      );
      // The next edit shows the list again, and Esc hides it again.
      await active.sendLiteral("x");
      await active.waitForPane(
        (pane) =>
          pane.includes("@not_present_anywherex") &&
          pane.includes("no matching files"),
        TIMEOUT,
      );
      await active.sendKeys("Escape");
      await active.waitForPane(
        (pane) =>
          pane.includes("@not_present_anywherex") &&
          !pane.includes("no matching files"),
        TIMEOUT,
      );
      await active.sendKeys("Enter");
      await active.waitForText("dismissed file prompt submitted", TIMEOUT);
      expect(gateway?.requests).toHaveLength(1);
      expectCleanRuntime(current, active);
      await replayTape(current);
    },
    120_000,
  );

  tmuxTest(
    "updates tracked and untracked membership while preserving ignores",
    async () => {
      const current = createFixture("fx-file-picker-refresh-");
      initGit(current.workspace);
      writeFileSync(join(current.workspace, ".gitignore"), "ignored.txt\n");
      writeFileSync(join(current.workspace, "tracked.txt"), "tracked");
      writeFileSync(join(current.workspace, "stale.txt"), "stale");
      writeFileSync(join(current.workspace, "ignored.txt"), "ignored");
      writeFileSync(join(current.workspace, "untracked.txt"), "untracked");
      git(current.workspace, "add", ".gitignore", "tracked.txt", "stale.txt");

      const active = await startMockFx(current, [], 1000);
      await active.sendLiteral("@track");
      await active.waitForText("tracked.txt", TIMEOUT);
      await active.sendKeys("Enter");
      await waitForFileText(current.tracePath, "file picker Enter consumed selected=true");
      await active.waitForText("@tracked.txt", TIMEOUT);

      await clearComposer(active);
      await active.sendLiteral("@ignored");
      await waitForFileText(
        current.tracePath,
        "file index generation ready generation=2",
      );
      await active.waitForText("no matching files", TIMEOUT);
      expect(gateway?.requests).toHaveLength(0);

      await clearComposer(active);
      await active.sendLiteral("@untracked");
      await waitForFileText(
        current.tracePath,
        "file index generation ready generation=3",
      );
      await active.waitForText("untracked.txt", TIMEOUT);
      const untrackedPane = await active.capturePane();
      expect(untrackedPane).toContain("@untracked");
      expect(untrackedPane).toContain("untracked.txt");
      expect(gateway?.requests).toHaveLength(0);

      await clearComposer(active);
      writeFileSync(join(current.workspace, "newly-tracked.txt"), "new");
      git(current.workspace, "add", "newly-tracked.txt");
      await active.sendLiteral("@newly-");
      await active.waitForText("newly-tracked.txt", TIMEOUT);

      await clearComposer(active);
      await active.sendLiteral("@stale");
      await active.waitForText("stale.txt", TIMEOUT);
      const staleRefreshOffset = readFileSync(current.tracePath, "utf8").length;
      unlinkSync(join(current.workspace, "stale.txt"));
      await clearComposer(active);
      await active.sendLiteral("@stale");
      await waitForFileSlice(current.tracePath, staleRefreshOffset, [
        "file index generation adopted",
      ]);
      await active.waitForText("no matching files", TIMEOUT);
      expect(gateway?.requests).toHaveLength(0);
      expectCleanRuntime(current, active);
    },
    TIMEOUT,
  );

  tmuxTest(
    "omits unsafe filenames while Unicode matches remain selectable",
    async () => {
      const current = createFixture("fx-file-picker-safety-");
      initGit(current.workspace);
      const unsafe = "evil-\x1b[2J.txt";
      writeFileSync(join(current.workspace, unsafe), "unsafe");
      writeFileSync(join(current.workspace, "evil-safe.txt"), "safe");
      writeFileSync(join(current.workspace, "Ärger-file.txt"), "unicode");
      git(current.workspace, "add", unsafe, "evil-safe.txt", "Ärger-file.txt");

      const active = await startMockFx(current, [], 1000);
      await active.sendLiteral("@evil-");
      await active.waitForText("evil-safe.txt", TIMEOUT);
      await waitForFileText(current.tracePath, "file index omitted unsafe candidate");
      expect((await active.capturePaneEscapes()).includes("\x1b[2J.txt")).toBe(false);

      await clearComposer(active);
      await active.sendLiteral("@ärger");
      await active.waitForText("Ärger-file.txt", TIMEOUT);
      await active.sendKeys("Enter");
      await waitForFileText(current.tracePath, "file picker Enter consumed selected=true");
      await active.waitForText("@Ärger-file.txt", TIMEOUT);
      expectCleanRuntime(current, active);
      await replayTape(current);
    },
    TIMEOUT,
  );

  tmuxTest(
    "renders and accepts fuzzy results across typed file kind changes",
    async () => {
      const current = createFixture("fx-file-picker-typed-integration-");
      initGit(current.workspace);
      writeFileSync(
        join(current.workspace, ".gitignore"),
        "ignored.txt\nignored-dir/\n",
      );
      mkdirSync(join(current.workspace, ".hidden"));
      mkdirSync(join(current.workspace, "nested", "deep"), { recursive: true });
      mkdirSync(join(current.workspace, "ignored-dir"));
      mkdirSync(join(current.workspace, "flip-dir"));
      writeFileSync(join(current.workspace, "tracked.txt"), "tracked");
      writeFileSync(join(current.workspace, "untracked.txt"), "untracked");
      writeFileSync(join(current.workspace, ".hidden", "tracked.txt"), "tracked");
      writeFileSync(
        join(current.workspace, ".hidden", "untracked.txt"),
        "untracked",
      );
      writeFileSync(join(current.workspace, "nested", "deep", "item.txt"), "item");
      writeFileSync(join(current.workspace, "ignored.txt"), "ignored");
      writeFileSync(join(current.workspace, "ignored-dir", "item.txt"), "ignored");
      writeFileSync(join(current.workspace, "alpha-component.txt"), "alpha");
      writeFileSync(join(current.workspace, "beta-component.txt"), "beta");
      writeFileSync(join(current.workspace, "flip-file.txt"), "file");
      writeFileSync(join(current.workspace, "flip-dir", "item.txt"), "dir");
      writeFileSync(
        join(current.workspace, ".git", "internal-secret-picker.txt"),
        "internal",
      );
      git(
        current.workspace,
        "add",
        ".gitignore",
        "tracked.txt",
        ".hidden/tracked.txt",
        "alpha-component.txt",
        "beta-component.txt",
        "flip-file.txt",
        "flip-dir/item.txt",
      );

      const active = await startMockFx(
        current,
        [fakeGatewayFinalText("TYPED_PATH_PROMPT_OK")],
        1000,
      );

      await active.sendLiteral("@.hidden/untracked");
      await active.waitForText(".hidden/untracked.txt", TIMEOUT);

      await clearComposer(active);
      await active.sendLiteral("@ignored");
      await active.waitForText("no matching files", TIMEOUT);
      expect(await active.capturePane()).not.toContain("ignored.txt");

      await clearComposer(active);
      await active.sendLiteral("@internal-secret-picker");
      await active.waitForText("no matching files", TIMEOUT);

      await clearComposer(active);
      await active.sendLiteral("Review @nstdp");
      await active.waitForText("nested/deep/", TIMEOUT);
      const escaped = await active.capturePaneEscapes();
      expect(escaped).toMatch(/\x1b\[1m[nstdp]\x1b\[0m/);
      // Enter takes the fuzzy match's folder and the space after it.
      await active.sendKeys("Enter");
      await active.waitForText("Review @nested/deep/", TIMEOUT);
      await active.sendLiteral("now");
      await active.sendKeys("Enter");
      await active.waitForReplyAndTurnEnd("TYPED_PATH_PROMPT_OK", TIMEOUT);
      expect(gateway?.requests).toHaveLength(1);
      expect(gateway?.requests[0]?.body).toContain("Review @nested/deep/ now");

      await clearComposer(active);
      const componentAdoption = nextFileIndexAdoption(current.tracePath);
      await active.sendLiteral("@component");
      await active.waitForText("alpha-component.txt", TIMEOUT);
      await active.waitForText("beta-component.txt", TIMEOUT);
      await waitForFileText(current.tracePath, componentAdoption);
      await active.sendKeys("Down Down Enter");
      await active.waitForText("@beta-component.txt", TIMEOUT);

      await clearComposer(active);
      const stableFileAdoption = nextFileIndexAdoption(current.tracePath);
      await active.sendLiteral("@flip-file");
      await active.waitForText("flip-file.txt", TIMEOUT);
      await waitForFileText(current.tracePath, stableFileAdoption);
      const fileDraft = await composerPlainText(active);
      rmSync(join(current.workspace, "flip-file.txt"));
      mkdirSync(join(current.workspace, "flip-file.txt"));
      await active.sendKeys("Enter");
      await active.waitForText("Selection unavailable", TIMEOUT);
      expect(await composerPlainText(active)).toBe(fileDraft);
      const refreshedFileAdoption = nextFileIndexAdoption(current.tracePath);
      await active.sendKeys("Enter");
      await waitForFileText(current.tracePath, refreshedFileAdoption);
      await active.waitForText("flip-file.txt/", TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForText("Selection unavailable", TIMEOUT);
      expect(await composerPlainText(active)).toBe(fileDraft);
      const refreshedFileTraceOffset = readFileSync(current.tracePath, "utf8").length;
      await active.sendKeys("Down Enter");
      await waitForFileSlice(current.tracePath, refreshedFileTraceOffset, [
        "file picker Enter consumed selected=true",
      ]);
      // The trace line comes before the frame that shows the chosen path. The
      // submitted prompt above also starts with the composer's bar, and
      // fileDraft includes it.
      await active.waitForPane(
        (pane) => composerTextFromPane(pane) === `${fileDraft}.txt/`,
        TIMEOUT,
      );
      expect((await active.capturePane()).split("\n").filter(isComposerLine).join(""))
        .toContain("@flip-file.txt/");
      expect(gateway?.requests).toHaveLength(1);

      await clearComposer(active);
      const stableDirectoryAdoption = nextFileIndexAdoption(current.tracePath);
      await active.sendLiteral("@flip-dir");
      await active.waitForText("flip-dir/", TIMEOUT);
      await waitForFileText(current.tracePath, stableDirectoryAdoption);
      const directoryDraft = await composerPlainText(active);
      rmSync(join(current.workspace, "flip-dir"), { recursive: true, force: true });
      writeFileSync(join(current.workspace, "flip-dir"), "now a file");
      await active.sendKeys("Enter");
      await active.waitForText("Selection unavailable", TIMEOUT);
      expect(await composerPlainText(active)).toBe(directoryDraft);
      const refreshedDirectoryAdoption = nextFileIndexAdoption(current.tracePath);
      await active.sendKeys("Enter");
      await waitForFileText(current.tracePath, refreshedDirectoryAdoption);
      // The adopted index reaches the picker only at the next frame commit, and
      // a Down sent before it acts on the old flip-dir/ rows. Wait until the
      // refreshed file row is painted.
      await active.waitForPane((pane) => {
        const rows = pickerRows(pane.split("\n"));
        return rows.at(-1) === "flip-dir" && !rows.some((row) => row.startsWith("flip-dir/"));
      }, TIMEOUT);
      const refreshedDirectoryTraceOffset = readFileSync(
        current.tracePath,
        "utf8",
      ).length;
      await active.sendKeys("Down Enter");
      await waitForFileSlice(current.tracePath, refreshedDirectoryTraceOffset, [
        "file picker Enter consumed selected=true",
      ]);
      expect((await active.capturePane()).split("\n").filter(isComposerLine).join(""))
        .toContain("@flip-dir");
      expect(gateway?.requests).toHaveLength(1);
      expectCleanRuntime(current, active);
      await replayTape(current);
    },
    120_000,
  );

  tmuxTest(
    "consumes loading Tab and Enter without duplicate directory jobs or delayed submit",
    async () => {
      const current = createFixture("fx-file-picker-directory-job-");
      initGit(current.workspace);
      mkdirSync(join(current.workspace, "first"));
      mkdirSync(join(current.workspace, "second"));
      writeFileSync(join(current.workspace, "first", "alpha.txt"), "first");
      writeFileSync(join(current.workspace, "second", "beta.txt"), "second");
      gateway = startFakeGateway([]);
      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN), cwd: current.workspace, env: mockFxEnvironment(current, gateway),
        isolated: true, width: 112, height: 32, stderrPath: current.stderrPath,
      });
      const active = session;
      await active.waitForComposer(TIMEOUT);
      // One input batch arrives before any directory rowset can be presented.
      active.sendLiteralImmediate("@./first/\t\t\r");
      await active.waitForText("./first/alpha.txt", TIMEOUT);
      expect(await composerPlainText(active)).toBe("@./first/");
      expect(gateway.requests).toHaveLength(0);
      const starts = () => readFileSync(current.tracePath, "utf8").split("directory completion started request=").length - 1;
      expect(starts()).toBe(1);
      await active.resizeWindow(100, 30);
      await active.waitForText("./first/alpha.txt", TIMEOUT);
      await active.sendKeys("Down Up");
      expect(starts()).toBe(1);
      expect(gateway.requests).toHaveLength(0);
      await clearComposer(active);
      active.sendLiteralImmediate("@./second/\r");
      await active.waitForText("./second/beta.txt", TIMEOUT);
      expect(await composerPlainText(active)).toBe("@./second/");
      expect(starts()).toBe(2);
      expect(gateway.requests).toHaveLength(0);
      // The first row is the opened folder itself; its file follows.
      await active.sendKeys("Down Enter");
      await active.waitForPane((pane) => composerTextFromPane(pane) === "@./second/beta.txt", TIMEOUT);
      expect(await composerPlainText(active)).toBe("@./second/beta.txt");
      await clearComposer(active);
      const scrollback = await active.captureFullScrollbackEscapes();
      expect(scrollback).not.toContain("./first/alpha.txt");
      expect(scrollback).not.toContain("./second/beta.txt");
      expectCleanRuntime(current, active);
      await active.sendText("/quit");
      await active.waitForSessionEnd(TIMEOUT);
      expect(active.paneStatus()).toEqual({ dead: true, status: 0 });
      expect(readFileSync(current.stderrPath, "utf8")).toBe("");
      const replay = await runFx(["replay", current.tapePath, "--frames"], {
        cwd: current.workspace, env: { HOME: current.home }, timeoutMs: TIMEOUT,
      });
      expect(replay.code).toBe(0);
      expect(replay.stderr).toBe("");
      expect(replay.stdout).toContain("./first/alpha.txt");
      expect(replay.stdout).toContain("./second/beta.txt");
    },
    TIMEOUT,
  );

  tmuxTest(
    "keeps presented file identity without rescanning on navigation and repaint",
    async () => {
      const current = createFixture("fx-file-picker-presented-");
      initGit(current.workspace);
      writeFileSync(join(current.workspace, "b.txt"), "b");
      writeFileSync(join(current.workspace, "c.txt"), "c");
      git(current.workspace, "add", "b.txt", "c.txt");
      gateway = startFakeGateway([fakeGatewayFinalText("PRESENTED_PICKER_OK")]);
      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN), cwd: current.workspace, env: mockFxEnvironment(current, gateway),
        isolated: true, width: 112, height: 32, stderrPath: current.stderrPath,
      });
      const active = session;
      await active.waitForComposer(TIMEOUT);
      await active.sendLiteral("@./");
      await active.waitForText("./c.txt", TIMEOUT);
      // .git is also listed by explicit completion. Select c from the end.
      await active.sendKeys("Up");
      const prepared = () => readFileSync(current.tracePath, "utf8").split("file picker prepared revision=").length - 1;
      const before = prepared();
      await active.resizeWindow(100, 30);
      await active.waitForText("./c.txt", TIMEOUT);
      await active.sendKeys("Up Down");
      expect(prepared()).toBe(before);
      writeFileSync(join(current.workspace, "a.txt"), "a");
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => composerTextFromPane(pane) === "@./c.txt", TIMEOUT);
      expect(await composerPlainText(active)).toBe("@./c.txt");
      expect(prepared()).toBe(before);
      expect(gateway?.requests).toHaveLength(0);

      mkdirSync(join(current.workspace, "retry"));
      writeFileSync(join(current.workspace, "retry", "b.txt"), "b");
      writeFileSync(join(current.workspace, "retry", "c.txt"), "c");
      await clearComposer(active);
      await active.sendLiteral("@./retry/");
      await active.waitForText("./retry/c.txt", TIMEOUT);
      await active.sendKeys("Up");
      unlinkSync(join(current.workspace, "retry", "c.txt"));
      await active.sendKeys("Enter");
      await active.waitForText("Selection unavailable", TIMEOUT);
      const retryOffset = readFileSync(current.tracePath, "utf8").length;
      await active.sendKeys("Enter");
      await waitForFileSlice(current.tracePath, retryOffset, ["file picker prepared revision="]);
      await active.waitForPane(pane => pane.includes("./retry/b.txt") && !pane.includes("./retry/c.txt"), TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForText("Selection unavailable", TIMEOUT);
      expect(await composerPlainText(active)).toBe("@./retry/");
      expect(gateway?.requests).toHaveLength(0);
      // The rows are now the folder and b.txt; move from the stale slot to b.txt.
      await active.sendKeys("Down Down Enter");
      await active.waitForPane((pane) => composerTextFromPane(pane) === "@./retry/b.txt", TIMEOUT);
      expect(await composerPlainText(active)).toBe("@./retry/b.txt");

      await clearComposer(active);
      await active.sendLiteral("@./missing/");
      await active.waitForText("Directory unavailable.", TIMEOUT);
      await active.sendKeys("Enter");
      expect(await composerPlainText(active)).toBe("@./missing/");
      expect(gateway?.requests).toHaveLength(0);
      mkdirSync(join(current.workspace, "missing"));
      writeFileSync(join(current.workspace, "missing", "recovered.txt"), "recovered");
      await active.sendKeys("Enter");
      await active.waitForText("./missing/recovered.txt", TIMEOUT);
      expect(await composerPlainText(active)).toBe("@./missing/");
      // The recovered folder lists itself first; its file follows.
      await active.sendKeys("Down Enter");
      await active.waitForPane((pane) => composerTextFromPane(pane) === "@./missing/recovered.txt", TIMEOUT);
      expect(await composerPlainText(active)).toBe("@./missing/recovered.txt");
      await active.sendLiteral(" Reply with the words PRESENTED, PICKER, and OK joined by underscores.");
      await active.sendKeys("Enter");
      await active.waitForReplyAndTurnEnd("PRESENTED_PICKER_OK", TIMEOUT);
      await active.waitForStableComposer(TIMEOUT);
      expect(gateway?.requests).toHaveLength(1);
      expect(gateway!.requests[0]!.body).toContain("@./missing/recovered.txt Reply with the words PRESENTED, PICKER, and OK joined by underscores.");
      const scrollback = await active.captureFullScrollbackEscapes();
      expect(scrollback).toContain("PRESENTED_PICKER_OK");
      expectCleanRuntime(current, active);
      await active.sendText("/quit");
      await active.waitForSessionEnd(TIMEOUT);
      expect(active.paneStatus()).toEqual({ dead: true, status: 0 });
      expect(readFileSync(current.stderrPath, "utf8")).toBe("");
      const replay = await runFx(["replay", current.tapePath, "--frames"], {
        cwd: current.workspace, env: { HOME: current.home }, timeoutMs: TIMEOUT,
      });
      expect(replay.code).toBe(0);
      expect(replay.stderr).toBe("");
      expect(replay.stdout).toContain("Directory unavailable.");
      expect(replay.stdout).toContain("@./c.txt");
    },
    120_000,
  );

  tmuxTest(
    "fuzzy home basenames match suffixes and subsequences without scanning descendants",
    async () => {
      const current = createFixture("fx-file-picker-fuzzy-home-");
      initGit(current.workspace);
      mkdirSync(join(current.home, "Desktop"));
      mkdirSync(join(current.home, "other"));
      writeFileSync(join(current.home, "Desktop", "note.txt"), "DO_NOT_ATTACH_DESKTOP_CONTENT");
      writeFileSync(join(current.home, "other", "ktop.txt"), "not an immediate child");
      gateway = startFakeGateway([fakeGatewayFinalText("FUZZY_HOME_OK")]);
      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN), cwd: current.workspace, env: mockFxEnvironment(current, gateway),
        isolated: true, width: 112, height: 32, stderrPath: current.stderrPath,
      });
      const active = session;
      await active.waitForComposer(TIMEOUT);
      for (const query of ["@~/ktop", "@~/dsktp"]) {
        await clearComposer(active);
        await active.sendLiteral(query);
        await active.waitForText("~/Desktop/", TIMEOUT);
        expect(await active.capturePane()).not.toContain("ktop.txt");
        await active.sendKeys("Enter");
        await active.waitForPane((pane) => composerTextFromPane(pane) === "@~/Desktop/", TIMEOUT);
        expect(await composerPlainText(active)).toBe("@~/Desktop/");
        expect(gateway.requests).toHaveLength(0);
      }
      await clearComposer(active);
      await active.sendLiteral("@~/Desktop/ote");
      await active.waitForText("~/Desktop/note.txt", TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => composerTextFromPane(pane) === "@~/Desktop/note.txt", TIMEOUT);
      expect(await composerPlainText(active)).toBe("@~/Desktop/note.txt");
      await active.sendLiteral(" Reply briefly.");
      await active.sendKeys("Enter");
      await active.waitForReplyAndTurnEnd("FUZZY_HOME_OK", TIMEOUT);
      await active.waitForStableComposer(TIMEOUT);
      expect(gateway.requests).toHaveLength(1);
      expect(gateway.requests[0]!.body).toContain("@~/Desktop/note.txt Reply briefly.");
      expect(gateway.requests[0]!.body).not.toContain("DO_NOT_ATTACH_DESKTOP_CONTENT");
      expectCleanRuntime(current, active);
      await active.sendText("/quit");
      await active.waitForSessionEnd(TIMEOUT);
      expect(active.paneStatus()).toEqual({ dead: true, status: 0 });
      expect(readFileSync(current.stderrPath, "utf8")).toBe("");
      await replayTape(current);
    },
    TIMEOUT,
  );

  tmuxTest(
    "browses bare directory shortcuts from startup through submission and exit",
    async () => {
      const current = createFixture("fx-file-picker-shortcuts-");
      initGit(current.workspace);
      writeFileSync(join(current.home, "home-target.txt"), "DO_NOT_ATTACH_HOME_CONTENT");
      writeFileSync(join(current.workspace, "local-target.txt"), "local");
      writeFileSync(join(current.workspace, ".gitignore"), "ignored/\n");
      writeFileSync(join(current.root, "parent-target.txt"), "parent");
      git(current.workspace, "add", "local-target.txt", ".gitignore");
      gateway = startFakeGateway([fakeGatewayFinalText("SHORTCUT_FLOW_OK")]);
      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: current.workspace,
        env: mockFxEnvironment(current, gateway),
        isolated: true,
        width: 112,
        height: 32,
        stderrPath: current.stderrPath,
      });
      const active = session;
      await active.waitForComposer(TIMEOUT);

      for (const [shortcut, label] of [
        ["~", "~/home-target.txt"],
        [".", "./local-target.txt"],
        ["..", "../parent-target.txt"],
      ] as const) {
        await clearComposer(active);
        await active.sendLiteral(`@${shortcut}`);
        await active.waitForText(label, TIMEOUT);
        expect(await composerPlainText(active)).toBe(`@${shortcut}`);
        await active.sendLiteral("/");
        await active.waitForText(label, TIMEOUT);
        await active.sendKeys("BSpace");
        await active.waitForPane((pane) =>
          composerTextFromPane(pane) === `@${shortcut}` && pane.includes(label), TIMEOUT);
        await active.sendKeys("Escape");
        await active.waitForPane((pane) => !pane.includes(label), TIMEOUT);
      }

      await clearComposer(active);
      await active.sendLiteral("@.gitig");
      await active.waitForText(".gitignore", TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => composerTextFromPane(pane) === "@.gitignore", TIMEOUT);
      expect(await composerPlainText(active)).toBe("@.gitignore");
      await clearComposer(active);
      await active.sendLiteral("@lcltrgt");
      await active.waitForText("local-target.txt", TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => composerTextFromPane(pane) === "@local-target.txt", TIMEOUT);
      expect(await composerPlainText(active)).toBe("@local-target.txt");

      await clearComposer(active);
      await active.sendLiteral("@~");
      await active.waitForText("~/home-target.txt", TIMEOUT);
      // Rows: the home folder itself, ~/.fx/, then ~/home-target.txt.
      await active.sendKeys("Down Down Enter");
      await active.waitForPane((pane) => composerTextFromPane(pane) === "@~/home-target.txt", TIMEOUT);
      expect(await composerPlainText(active)).toBe("@~/home-target.txt");
      expect(gateway?.requests).toHaveLength(0);
      await active.sendLiteral(" Reply with the words SHORTCUT, FLOW, and OK joined by underscores.");
      await active.sendKeys("Enter");
      await active.waitForText("SHORTCUT_FLOW_OK", TIMEOUT);
      await active.waitForStableComposer(TIMEOUT);
      expect(gateway?.requests).toHaveLength(1);
      const request = JSON.parse(gateway!.requests[0]!.body);
      expect(request.prompt.at(-1)).toEqual({
        role: "user",
        content: [{ type: "text", text: "@~/home-target.txt Reply with the words SHORTCUT, FLOW, and OK joined by underscores." }],
      });
      expect(gateway!.requests[0]!.body).not.toContain("DO_NOT_ATTACH_HOME_CONTENT");
      const scrollback = await active.captureFullScrollbackEscapes();
      expect(scrollback).toContain("SHORTCUT_FLOW_OK");
      expect(scrollback).not.toContain("no matching files");
      expectCleanRuntime(current, active);
      await active.sendText("/quit");
      await active.waitForSessionEnd(TIMEOUT);
      expect(active.paneStatus()).toEqual({ dead: true, status: 0 });
      expect(readFileSync(current.stderrPath, "utf8")).toBe("");

      const replay = await runFx(["replay", current.tapePath, "--frames"], {
        cwd: current.workspace,
        env: { HOME: current.home },
        timeoutMs: TIMEOUT,
      });
      expect(replay.code).toBe(0);
      expect(replay.stderr).toBe("");
      for (const text of ["~/home-target.txt", "./local-target.txt", "../parent-target.txt", "SHORTCUT_FLOW_OK"]) {
        expect(replay.stdout).toContain(text);
      }
    },
    120_000,
  );

  tmuxTest(
    "browses current, parent, home, and absolute filesystem paths",
    async () => {
      const current = createFixture("fx-file-picker-filesystem-");
      initGit(current.workspace);
      mkdirSync(join(current.workspace, "empty-workspace"));
      mkdirSync(join(current.workspace, "filled-dir"));
      mkdirSync(join(current.workspace, "build"));
      mkdirSync(join(current.workspace, "scoped", "@types"), { recursive: true });
      mkdirSync(join(current.home, "home-folder"));
      mkdirSync(join(current.home, "space dir"));
      mkdirSync(join(current.root, "absolute-dir"));
      writeFileSync(join(current.workspace, "filled-dir", "inside.txt"), "inside");
      writeFileSync(join(current.workspace, "build", "tracked.txt"), "tracked");
      writeFileSync(join(current.workspace, "scoped", "@types", "index.d.ts"), "types");
      writeFileSync(join(current.root, "parent-target.txt"), "parent");
      writeFileSync(join(current.home, "home-folder", "home-target.txt"), "home");
      writeFileSync(
        join(current.home, "space dir", "item.txt"),
        "FILE_CONTENT_MUST_NOT_BE_ATTACHED_7C91",
      );
      writeFileSync(join(current.root, "absolute-dir", "absolute.txt"), "absolute");
      git(current.workspace, "add", "filled-dir/inside.txt", "build/tracked.txt");

      const active = await startMockFx(
        current,
        [fakeGatewayFinalText("FILESYSTEM_PATH_PROMPT_OK")],
        1000,
      );

      await active.sendLiteral("@empty-workspace");
      await active.waitForText("empty-workspace/", TIMEOUT);
      await active.sendLiteral("/");
      await active.waitForPane((pane) => composerTextFromPane(pane) === "@empty-workspace/", TIMEOUT);
      expect(await composerPlainText(active)).toBe("@empty-workspace/");
      // An opened empty folder still lists itself, so it can be selected.
      await active.waitForPane((pane) => pickerRows(pane.split("\n")).join("|") === "empty-workspace/", TIMEOUT);
      await active.sendLiteral("zzz");
      await active.waitForText("no matching files", TIMEOUT);
      await active.sendKeys("Escape");
      await active.waitForPane((pane) => !pane.includes("no matching files"), TIMEOUT);

      await clearComposer(active);
      await active.sendLiteral("@build");
      await active.waitForText("build/", TIMEOUT);
      await active.sendKeys("Escape");

      await clearComposer(active);
      await active.sendLiteral("@./filled");
      await active.waitForText("./filled-dir/", TIMEOUT);
      await active.sendLiteral("-dir/");
      await active.sendLiteral("inside");
      await active.waitForText("./filled-dir/inside.txt", TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => composerTextFromPane(pane) === "@./filled-dir/inside.txt", TIMEOUT);
      expect(await composerPlainText(active)).toBe("@./filled-dir/inside.txt");

      await clearComposer(active);
      await active.sendLiteral("@./scoped/@t");
      await active.waitForText("./scoped/@types/", TIMEOUT);
      // A path with an `@` in it is typed quoted to browse it.
      await clearComposer(active);
      await active.sendLiteral('@"./scoped/@types/');
      await active.waitForPane((pane) => composerTextFromPane(pane) === '@"./scoped/@types/', TIMEOUT);
      expect(await composerPlainText(active)).toBe('@"./scoped/@types/');
      await active.sendLiteral("index");
      await active.waitForText("./scoped/@types/index.d.ts", TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => composerTextFromPane(pane) === '@"./scoped/@types/index.d.ts"', TIMEOUT);
      expect(await composerPlainText(active)).toBe('@"./scoped/@types/index.d.ts"');

      await clearComposer(active);
      await active.sendLiteral("@../parent");
      await active.waitForText("../parent-target.txt", TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => composerTextFromPane(pane) === "@../parent-target.txt", TIMEOUT);
      expect(await composerPlainText(active)).toBe("@../parent-target.txt");

      await clearComposer(active);
      await active.sendLiteral("@~/home");
      await active.waitForText("~/home-folder/", TIMEOUT);
      await active.sendLiteral("-folder/");
      await active.sendLiteral("home-target");
      await active.waitForText("~/home-folder/home-target.txt", TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => composerTextFromPane(pane) === "@~/home-folder/home-target.txt", TIMEOUT);
      expect(await composerPlainText(active)).toBe("@~/home-folder/home-target.txt");

      await clearComposer(active);
      const absolutePrefix = join(current.root, "absolute-dir");
      await active.sendLiteral(`@${absolutePrefix}/ab`);
      await active.waitForText("absolute.txt", TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => composerTextFromPane(pane) === `@${absolutePrefix}/absolute.txt`, TIMEOUT);
      expect(await composerPlainText(active)).toBe(`@${absolutePrefix}/absolute.txt`);

      await clearComposer(active);
      await active.sendLiteral('@"~/space');
      await active.waitForText("~/space dir/", TIMEOUT);
      await active.sendLiteral(" dir/");
      await active.sendLiteral("item");
      await active.waitForText("~/space dir/item.txt", TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => composerTextFromPane(pane) === '@"~/space dir/item.txt"', TIMEOUT);
      expect(await composerPlainText(active)).toBe('@"~/space dir/item.txt"');
      await active.sendLiteral(" Reply with FILESYSTEM_PATH_PROMPT_OK.");
      await active.sendKeys("Enter");
      await waitForGatewayRequestCount(1);
      await active.waitForText("FILESYSTEM_PATH_PROMPT_OK", TIMEOUT);

      expect(gateway?.requests).toHaveLength(1);
      const request = JSON.parse(gateway!.requests[0]!.body) as {
        prompt: Array<{ role: string; content: unknown }>;
      };
      expect(request.prompt.at(-1)).toEqual({
        role: "user",
        content: [{
          type: "text",
          text: '@"~/space dir/item.txt" Reply with FILESYSTEM_PATH_PROMPT_OK.',
        }],
      });
      expect(gateway?.requests[0]?.body).not.toContain(
        "FILE_CONTENT_MUST_NOT_BE_ATTACHED_7C91",
      );
      expectCleanRuntime(current, active);
    },
    120_000,
  );

  tmuxTest(
    "claims a typed separator after end completion without duplicating it",
    async () => {
      const current = createFixture("fx-file-picker-owned-spacing-");
      initGit(current.workspace);
      writeFileSync(join(current.workspace, "AGENTS.md"), "agents");
      writeFileSync(join(current.workspace, "README.md"), "readme");
      git(current.workspace, "add", "AGENTS.md", "README.md");

      const active = await startMockFx(
        current,
        [fakeGatewayFinalText("FILE_PICKER_OWNED_SPACING_OK")],
        1000,
      );
      await active.sendLiteral("@AGEN");
      await active.waitForText("AGENTS.md", TIMEOUT);
      await active.sendKeys("Enter");
      await active.sendLiteral(" @READ");
      await active.waitForText("@AGENTS.md @READ", TIMEOUT);
      expect((await active.capturePane()).includes("@AGENTS.md  @READ")).toBe(false);

      await active.waitForText("README.md", TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForText("@AGENTS.md @README.md", TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForText("FILE_PICKER_OWNED_SPACING_OK", TIMEOUT);
      expect(gateway?.requests).toHaveLength(1);
      expect(gateway?.requests[0]?.body).toContain("@AGENTS.md @README.md ");
      expectCleanRuntime(current, active);
    },
    TIMEOUT,
  );

  tmuxTest(
    "middle completion preserves one separator and submits the exact prompt",
    async () => {
      const current = createFixture("fx-file-picker-spacing-");
      initGit(current.workspace);
      writeFileSync(join(current.workspace, "first-file.txt"), "first");
      git(current.workspace, "add", "first-file.txt");

      const active = await startMockFx(
        current,
        [fakeGatewayFinalText("FILE_PICKER_MOCK_OK")],
        1000,
      );
      await active.sendLiteral("Read @first- suffix");
      await active.sendKeys("Left Left Left Left Left Left Left");
      await active.waitForText("first-file.txt", TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForText("Read @first-file.txt suffix", TIMEOUT);
      expect((await active.capturePane()).includes("first-file.txt  suffix")).toBe(false);

      await active.sendKeys("Enter");
      await active.waitForText("FILE_PICKER_MOCK_OK", TIMEOUT);
      expect(gateway?.requests).toHaveLength(1);
      expect(gateway?.requests[0]?.body).toContain("Read @first-file.txt suffix");
      expectCleanRuntime(current, active);
    },
    TIMEOUT,
  );

  tmuxTest(
    "persists a selected plain-text path across two process resume cycles",
    async () => {
      const current = createFixture("fx-file-picker-resume-");
      initGit(current.workspace);
      writeFileSync(
        join(current.workspace, "resume-context.txt"),
        "plain text path persistence fixture",
      );
      git(current.workspace, "add", "resume-context.txt");

      const responses = [
        "FILE_PICKER_RESUME_SEEDED",
        "FILE_PICKER_RESUME_ONE",
        "FILE_PICKER_RESUME_TWO",
      ];
      const active = await startMockFx(
        current,
        responses.map((text) => fakeGatewayFinalText(text)),
        1_000,
      );
      await active.sendLiteral("Remember @resume-context");
      await active.waitForText("resume-context.txt", TIMEOUT);
      await active.sendKeys("Enter");
      await active.sendLiteral(" exactly");
      await active.sendKeys("Enter");
      await active.waitForText(responses[0]!, TIMEOUT);
      expect(gateway?.requests).toHaveLength(1);
      expect(gateway?.requests[0]?.body).toContain(
        "Remember @resume-context.txt exactly",
      );

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd(TIMEOUT)).toBe(true);
      session = null;
      expect(readFileSync(current.stderrPath, "utf8")).toBe("");

      const listed = await runFx(["sessions", "--json"], {
        cwd: current.workspace,
        env: { HOME: current.home },
        timeoutMs: TIMEOUT,
      });
      expect(listed.code).toBe(0);
      expect(listed.stderr).toBe("");
      const sessionId = (JSON.parse(listed.stdout) as {
        sessions: Array<{ id: string }>;
      }).sessions[0]?.id;
      expect(sessionId).toBeDefined();
      const saved = await runFx(["session", "--id", sessionId!, "--json"], {
        cwd: current.workspace,
        env: { HOME: current.home },
        timeoutMs: TIMEOUT,
      });
      expect(saved.code).toBe(0);
      expect(saved.stderr).toBe("");
      expect(saved.stdout).toContain("Remember @resume-context.txt exactly");

      for (const cycle of [1, 2] as const) {
        writeFileSync(current.stderrPath, "");
        const activeGateway = gateway!;
        session = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)} --resume last`,
          cwd: current.workspace,
          env: mockFxEnvironment(current, activeGateway, {
            FX_RECORD: join(current.root, `resume-${cycle}.fxtape`),
          }),
          width: cycle === 1 ? 48 : 160,
          height: cycle === 1 ? 12 : 50,
          stderrPath: current.stderrPath,
          startupWaitMs: 1_000,
        });
        await session.waitForComposer(TIMEOUT);
        await session.waitForText("@resume-context.txt", TIMEOUT);
        await session.sendText(`Resume cycle ${cycle} keeps the path.`);
        await session.waitForText(responses[cycle]!, TIMEOUT);
        expect(activeGateway.requests).toHaveLength(cycle + 1);
        expect(activeGateway.requests[cycle]?.body).toContain(
          "Remember @resume-context.txt exactly",
        );
        expect(activeGateway.requests[cycle]?.body).toContain(
          `Resume cycle ${cycle} keeps the path.`,
        );
        expect(readFileSync(current.stderrPath, "utf8")).toBe("");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;
      }

      const resumedSaved = await runFx(
        ["session", "--id", sessionId!, "--json"],
        {
          cwd: current.workspace,
          env: { HOME: current.home },
          timeoutMs: TIMEOUT,
        },
      );
      expect(resumedSaved.code).toBe(0);
      expect(resumedSaved.stderr).toBe("");
      expect(resumedSaved.stdout).toContain("@resume-context.txt");
      expect(resumedSaved.stdout).toContain("Resume cycle 1 keeps the path.");
      expect(resumedSaved.stdout).toContain("Resume cycle 2 keeps the path.");
    },
    240_000,
  );

  liveTmuxTest(
    "browses a bare home shortcut through the live Gateway and exits cleanly",
    async () => {
      const current = createFixture("fx-file-picker-live-");
      initGit(current.workspace);
      mkdirSync(join(current.home, "live space"));
      writeFileSync(
        join(current.home, "live space", "live-context.txt"),
        "live picker fixture",
      );

      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: current.workspace,
        env: {
          HOME: current.home,
          AI_GATEWAY_API_KEY: process.env.AI_GATEWAY_API_KEY,
          VERCEL_OIDC_TOKEN: process.env.VERCEL_OIDC_TOKEN,
          FX_AUTO_UPGRADE: "0",
          FX_MODEL: process.env.FX_FILE_PICKER_LIVE_MODEL ?? "anthropic/claude-sonnet-4.6",
          FX_TRACE_LOG: current.tracePath,
          FX_TRACE_SCOPES: "input,prompt,gateway",
          FX_RECORD: current.tapePath,
        },
        isolated: true,
        width: 112,
        height: 32,
        stderrPath: current.stderrPath,
        startupWaitMs: 1000,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendLiteral('@"~');
      await session.waitForText("~/live space/", TIMEOUT);
      expect(await composerPlainText(session)).toBe('@"~');
      await session.sendLiteral("/live space/");
      await session.waitForPane((pane) => composerTextFromPane(pane) === '@"~/live space/', TIMEOUT);
      expect(await composerPlainText(session)).toBe('@"~/live space/');
      await session.sendLiteral("live-context");
      await session.waitForText("live-context.txt", TIMEOUT);
      await session.sendKeys("Enter");
      await session.sendLiteral(
        " Reply with the words LIVE, PICKER, and OK joined by underscores, and nothing else.",
      );
      await session.sendKeys("Enter");
      await session.waitForText("LIVE_PICKER_OK", 180_000);
      await session.waitForStableComposer(TIMEOUT);
      expect(await session.captureFullScrollback()).toContain("LIVE_PICKER_OK");
      expectCleanRuntime(current, session);
      await session.sendText("/quit");
      await session.waitForSessionEnd(TIMEOUT);
      expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
      expect(readFileSync(current.stderrPath, "utf8")).toBe("");
      const replay = await runFx(["replay", current.tapePath, "--frames"], {
        cwd: current.workspace,
        env: { HOME: current.home },
        timeoutMs: TIMEOUT,
      });
      expect(replay.code).toBe(0);
      expect(replay.stderr).toBe("");
      expect(replay.stdout).toContain("~/live space/");
      expect(replay.stdout).toContain("LIVE_PICKER_OK");
    },
    180_000,
  );
});

// The @ snapshot that glob_files and grep_files reuse must keep the entries a
// scan skipped by name, so their note is the same from it as from a scan
// (tests/tla/indexer/SkipNote.tla).
const SKIP_NOTE_FILES = ["src/app.py", "build/config.py", "dist/old.py", "coverage/c.py", "app/build/gen.py"];
const SKIP_NOTE_SEARCHES = [
  { name: "grep_files", input: { pattern: "MAX_RETRIES", mode: "files_with_matches" } },
  { name: "grep_files", input: { pattern: "MAX_RETRIES", mode: "files_with_matches", path: "app" } },
  { name: "glob_files", input: { pattern: "**/*.py" } },
];
const SKIP_NOTE_ROOT = "... skipped 4 entries named build, coverage, dist outside a git repository; pass path to search one\n";
const SKIP_NOTE_RESULTS = [
  `[grep] 1 files with matches for MAX_RETRIES\n - src/app.py\n${SKIP_NOTE_ROOT}`,
  "[grep] no files with matches for MAX_RETRIES\n... skipped 1 entry named build outside a git repository; pass path to search one\n",
  `[glob] 1 matches for **/*.py\n - src/app.py\n${SKIP_NOTE_ROOT}`,
];
// A stamp counts only once it is older than the scan by the indexer's margin
// (src/core/indexer/tree.zig granularity_margin_ns, 2 s).
const STAMP_MARGIN_MS = 2_300;

function writeSearchFiles(workspace: string, files: string[]): void {
  const made = new Set<string>();
  for (const path of files) {
    const folder = join(workspace, path, "..");
    if (!made.has(folder)) mkdirSync(folder, { recursive: true });
    made.add(folder);
    writeFileSync(join(workspace, path), "MAX_RETRIES = 3\n");
  }
}

function fileIndexDir(current: Fixture): string {
  return join(current.home, ".fx", "file-index");
}

function savedSnapshot(current: Fixture): string | null {
  const dir = fileIndexDir(current);
  if (!existsSync(dir)) return null;
  const name = readdirSync(dir).find((entry) => entry.endsWith(".idx"));
  return name ? join(dir, name) : null;
}

/// Starts the TUI without waiting for anything; its file index starts at launch.
async function launchFileIndex(current: Fixture): Promise<TmuxSession> {
  gateway = startFakeGateway([]);
  session = await TmuxSession.create({
    cmd: shellQuote(FX_BIN),
    cwd: current.workspace,
    env: mockFxEnvironment(current, gateway, { FX_HOME: join(current.home, ".fx") }),
    width: 112,
    height: 32,
    stderrPath: current.stderrPath,
    startupWaitMs: 0,
  });
  return session;
}

/// The process group of the fx process under `pane`, once fx has started.
async function fxProcessGroup(pane: number): Promise<number> {
  const started = Date.now();
  while (Date.now() - started < TIMEOUT) {
    const queue = [pane];
    while (queue.length > 0) {
      const pid = queue.shift()!;
      let name = "";
      let children = "";
      try {
        name = execFileSync("ps", ["-o", "comm=", "-p", String(pid)], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 10_000 }).trim();
      } catch (error) {
        // ps exits 1 for a process that is gone; any other failure throws.
        rethrowUnlessNothingFound(error, `ps -o comm= -p ${pid}`);
      }
      if (name.split("/").pop() === "fx") {
        return Number(execFileSync("ps", ["-o", "pgid=", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 }).trim());
      }
      try {
        children = execFileSync("pgrep", ["-P", String(pid)], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 10_000 });
      } catch (error) {
        // pgrep exits 1 for no child; any other failure throws.
        rethrowUnlessNothingFound(error, `pgrep -P ${pid}`);
      }
      queue.push(...children.split("\n").map(Number).filter((child) => Number.isSafeInteger(child) && child > 0));
    }
    await Bun.sleep(5);
  }
  throw new Error("fx never started in the tmux pane");
}

/// Kills everything in the pane's process group with SIGKILL, fx included,
/// as a crash would, and waits until none of it is left.
async function crashPane(pane: number): Promise<void> {
  process.kill(-pane, "SIGKILL");
  const started = Date.now();
  while (Date.now() - started < TIMEOUT) {
    try {
      execFileSync("pgrep", ["-g", String(pane)], { stdio: "pipe", timeout: 10_000 });
    } catch (error) {
      // pgrep exits 1 once the group is empty; a pgrep that did not answer
      // throws, so the crash is never taken as done.
      rethrowUnlessNothingFound(error, `pgrep -g ${pane}`);
      return;
    }
    await Bun.sleep(5);
  }
  throw new Error(`processes of pane ${pane} outlived SIGKILL`);
}

/// Waits until the file index's loader has started once more than `before`
/// times, so a kill lands while it scans or saves.
async function waitForLoaderStart(current: Fixture, before: number): Promise<void> {
  const started = Date.now();
  while (Date.now() - started < TIMEOUT) {
    const trace = existsSync(current.tracePath) ? readFileSync(current.tracePath, "utf8") : "";
    if (trace.split("file index loader entered").length - 1 > before) return;
    await Bun.sleep(1);
  }
  throw new Error(`the file index loader never started\n${readFileSync(current.tracePath, "utf8")}`);
}

function loaderStarts(current: Fixture): number {
  return readFileSync(current.tracePath, "utf8").split("file index loader entered").length - 1;
}

async function closeFileIndex(): Promise<void> {
  await session?.kill();
  session = null;
  gateway?.stop();
  gateway = null;
}

async function saveFileIndexSnapshot(current: Fixture): Promise<string> {
  await launchFileIndex(current);
  const started = Date.now();
  while (!savedSnapshot(current) && Date.now() - started < TIMEOUT) await Bun.sleep(25);
  await closeFileIndex();
  const saved = savedSnapshot(current);
  if (!saved) throw new Error(`the TUI saved no file-index snapshot\n${readFileSync(current.tracePath, "utf8")}`);
  return saved;
}

function toolResultText(body: string, callId: string): string {
  const text = (value: unknown): string => {
    if (typeof value === "string") return value;
    if (Array.isArray(value)) return value.map(text).join("");
    if (value && typeof value === "object") {
      const record = value as Record<string, unknown>;
      return [text(record.text), text(record.value), text(record.content)].join("");
    }
    return "";
  };
  const prompt = (JSON.parse(body) as { prompt: Array<{ content: unknown }> }).prompt;
  const parts = prompt.flatMap((message) => Array.isArray(message.content) ? message.content : []) as Array<Record<string, unknown>>;
  const result = parts.find((part) => part.type === "tool-result" && part.toolCallId === callId);
  if (!result) throw new Error(`Missing tool result for ${callId}`);
  return text(result.output);
}

/// One `fx ask` turn that runs each search, with the tool results and
/// whether each listing reused the snapshot, from fx's trace log.
async function runSearches(
  current: Fixture,
  label: string,
  searches: Array<{ name: string; input: object }>,
): Promise<{ outputs: string[]; listings: string[] }> {
  const tracePath = join(current.root, `${label}.trace.log`);
  const responses = searches.map((search, index) => fakeGatewayToolCall(`search_${index}`, search.name, search.input));
  responses.push(fakeGatewayFinalText("searched"));
  const searchGateway = startFakeGateway(responses);
  try {
    const result = await runFx(["ask", "--auto", "--json", "--no-save", "Search the folder."], {
      cwd: current.workspace,
      env: {
        HOME: current.home,
        FX_HOME: join(current.home, ".fx"),
        AI_GATEWAY_API_KEY: "fake-file-picker-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: searchGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: searchGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: searchGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${searchGateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "core",
      },
      timeoutMs: TIMEOUT,
    });
    expect(result.code).toBe(0);
    expect(searchGateway.requests).toHaveLength(searches.length + 1);
    const last = searchGateway.requests.at(-1)!.body;
    const outputs = searches.map((_, index) => toolResultText(last, `search_${index}`));
    const listings = readFileSync(tracePath, "utf8").split("\n").flatMap((line) =>
      line.includes("tool files reused snapshot") ? ["reused"] : line.includes("tool files scanned") ? ["scanned"] : []
    );
    expect(listings).toHaveLength(searches.length);
    return { outputs, listings };
  } finally {
    searchGateway.stop();
  }
}

/// The saved snapshot with another format line, under a digest that matches
/// its payload (src/core/indexer/snapshot.zig).
function withFormatLine(saved: Buffer, line: string): Buffer {
  const payload = saved.subarray(saved.indexOf(0x0a) + 1 + 32);
  return Buffer.concat([Buffer.from(line), createHash("sha256").update(payload).digest(), payload]);
}

describe("glob_files and grep_files with the @ snapshot", () => {
  tmuxTest(
    "the skipped-entry note is the same from the snapshot and when it is cut short, readable by others, older, or never saved",
    async () => {
      const current = createFixture("fx-skip-note-snapshot-");
      writeSearchFiles(current.workspace, SKIP_NOTE_FILES);
      await Bun.sleep(STAMP_MARGIN_MS);
      const saved = await saveFileIndexSnapshot(current);
      const good = readFileSync(saved);

      const reused = await runSearches(current, "reused", SKIP_NOTE_SEARCHES);
      expect(reused.outputs).toEqual(SKIP_NOTE_RESULTS);
      expect(reused.listings).toEqual(["reused", "reused", "reused"]);

      const faults: Array<[string, () => void]> = [
        ["truncated", () => writeFileSync(saved, good.subarray(0, Math.floor(good.length / 2)))],
        ["readable", () => {
          writeFileSync(saved, good);
          chmodSync(saved, 0o644);
        }],
        ["older", () => writeFileSync(saved, withFormatLine(good, "fx-file-index-v3\n"))],
      ];
      for (const [label, apply] of faults) {
        chmodSync(saved, 0o600);
        apply();
        const result = await runSearches(current, label, SKIP_NOTE_SEARCHES);
        expect({ label, ...result }).toEqual({ label, outputs: SKIP_NOTE_RESULTS, listings: ["scanned", "scanned", "scanned"] });
      }

      // A save the file system refuses leaves no snapshot to reuse.
      rmSync(saved);
      chmodSync(fileIndexDir(current), 0o500);
      try {
        await launchFileIndex(current);
        await waitForFileText(current.tracePath, "file index cache not saved");
        await closeFileIndex();
      } finally {
        chmodSync(fileIndexDir(current), 0o700);
      }
      expect(savedSnapshot(current)).toBeNull();
      const unsaved = await runSearches(current, "unsaved", SKIP_NOTE_SEARCHES);
      expect(unsaved).toEqual({ outputs: SKIP_NOTE_RESULTS, listings: ["scanned", "scanned", "scanned"] });
    },
    120_000,
  );

  tmuxTest(
    "a TUI killed while it saves or refreshes the @ snapshot leaves the skipped-entry note right",
    async () => {
      const current = createFixture("fx-skip-note-crash-");
      const files: string[] = [];
      // Enough folders that the scan and the save take a while.
      for (let i = 0; i < 800; i++) {
        files.push(`pkg${i}/src/index.py`, `pkg${i}/dist/out.py`, `pkg${i}/build/b.py`, `pkg${i}/node_modules/x/i.py`);
      }
      writeSearchFiles(current.workspace, files);
      await Bun.sleep(STAMP_MARGIN_MS);
      const counts = [
        { name: "grep_files", input: { pattern: "MAX_RETRIES", mode: "count" } },
        { name: "glob_files", input: { pattern: "**/*.py", mode: "count" } },
      ];
      const expectCounts = (outputs: string[], note: string) => expect(outputs).toEqual([
        `[grep] count 800 matching lines in 800 files for MAX_RETRIES\n${note}`,
        `[glob] count 800 matches for **/*.py\n${note}`,
      ]);
      const first = "... skipped 2400 entries named build, dist, node_modules outside a git repository; pass path to search one\n";
      // fx runs in its pane's process group, so killing the group kills fx.
      const probe = (await launchFileIndex(current)).panePid();
      expect(await fxProcessGroup(probe)).toBe(probe);
      await closeFileIndex();
      const outcomes: string[] = [];
      // Measured from the loader's start: early kills land in the scan, later
      // ones in or after the save.
      for (const delayMs of [0, 40, 120, 400]) {
        rmSync(fileIndexDir(current), { recursive: true, force: true });
        const before = loaderStarts(current);
        const pane = (await launchFileIndex(current)).panePid();
        await waitForLoaderStart(current, before);
        await Bun.sleep(delayMs);
        await crashPane(pane);
        await closeFileIndex();
        const result = await runSearches(current, `kill-${delayMs}`, counts);
        expectCounts(result.outputs, first);
        outcomes.push(`${delayMs}ms:${result.listings[0]}`);
      }

      // A refresh killed after an edit: the old snapshot no longer matches the
      // folder, and a new one holds the new skip.
      await saveFileIndexSnapshot(current);
      writeSearchFiles(current.workspace, ["pkg0/coverage/c.py"]);
      await Bun.sleep(STAMP_MARGIN_MS);
      const beforeRefresh = loaderStarts(current);
      const refreshPane = (await launchFileIndex(current)).panePid();
      await waitForLoaderStart(current, beforeRefresh);
      await Bun.sleep(40);
      await crashPane(refreshPane);
      await closeFileIndex();
      const refreshed = await runSearches(current, "kill-refresh", counts);
      expectCounts(refreshed.outputs, "... skipped 2401 entries named build, coverage, dist, node_modules outside a git repository; pass path to search one\n");
      console.log(`kill outcomes: ${outcomes.join(", ")}; after the refresh: ${refreshed.listings[0]}`);
    },
    120_000,
  );
});
