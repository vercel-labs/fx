// `/effort` opens a footer menu of the current model's reasoning effort
// levels, like the `/model` menu, and `/effort <level>` applies one directly.
// Ctrl+T steps through default and the model's levels without opening anything.
// Every view of the menu is read back from the recorded tape through
// `fx replay`, and the highlight from the bytes fx wrote for it, so these
// tests check what the terminal showed, not the live pane alone.
import { afterEach, expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { FX_BIN, makeSkillFixtureRoot } from "../evals/eval-helpers";
import { keystrokeFrames, lastTranscriptRow, replayGrids } from "./info-panel";
import { readTapeFrames } from "./render-lab/tape";
import { createConfiguredProviderFixture as configuredProvider } from "./fixtures/chat-completions";
import { onlySessionId } from "./saved-sessions";
import {
  composerContains,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  heldFakeGatewayFinalText,
  isComposerLine,
  isEmptyComposerLine,
  lastComposerLine,
  startDynamicFakeGateway,
  TmuxSession,
  tmuxAvailable,
  shellQuote,
} from "./tmux-helpers";
import { catalogMenuItemCount, catalogMenuShown, menuShown, helpMenuShown } from "./tui-render-assertions";

const TIMEOUT = 60_000;
const MODEL = "acme/thinker";
const PLAIN_MODEL = "acme/plain";
const LEVELS = ["default", "low", "medium", "high", "xhigh"];
const HINT = "↑↓ move   enter use   esc close";
const STDOUT = 1;
const STDIN = 2;

const catalog = [
  {
    id: MODEL,
    type: "language",
    released: 200,
    tags: ["reasoning", "tool-use"],
    reasoning_options: [{ type: "effort", values: ["low", "medium", "high", "xhigh"] }],
    context_window: 1_000_000,
    max_tokens: 32_000,
  },
  { id: PLAIN_MODEL, type: "language", released: 100, tags: ["tool-use"], context_window: 128_000 },
];

type Shell = {
  session: TmuxSession;
  gateway: ReturnType<typeof startDynamicFakeGateway>;
  root: string;
  home: string;
  tape: string;
  trace: string;
  stderrPath: string;
};

let shell: Shell | null = null;
const roots: string[] = [];

afterEach(async () => {
  if (shell) {
    await shell.session.kill();
    shell.gateway.stop();
    shell = null;
  }
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

/// A shell on `model` over a fake gateway whose catalog gives `MODEL` four
/// levels and `PLAIN_MODEL` none, recording every byte to a tape. Returns once
/// the catalog has been served, so `/effort` sees the levels.
async function launch(options: {
  model?: string;
  catalog?: typeof catalog;
  width?: number;
  height?: number;
  respond?: (body: string) => Response | Promise<Response>;
  /// Writes files into the workspace before fx starts, such as a skill.
  prepare?: (workspace: string) => void;
  /// Command-line arguments for fx, such as `--instances 2`.
  args?: string;
  /// The profile's settings.json before fx starts, such as a saved effort.
  settings?: Record<string, unknown>;
  /// Answers the catalog request in place of `catalog`, such as one held.
  models?: () => typeof catalog | Response | Promise<typeof catalog | Response>;
  /// Waits for the catalog before the first prompt; true unless set.
  awaitCatalog?: boolean;
  traceScopes?: string;
  /// Starts fx again in the profile and workspace of an earlier launch.
  reuse?: Pick<Shell, "root" | "home">;
  /// Changes to fx's environment, such as `FX_MODEL: undefined`.
  env?: Record<string, string | undefined>;
} = {}): Promise<Shell> {
  const root = options.reuse?.root ?? makeSkillFixtureRoot();
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  if (!options.reuse) {
    roots.push(root);
    mkdirSync(home);
    mkdirSync(workspace);
  }
  options.prepare?.(workspace);
  if (options.settings) {
    mkdirSync(join(home, ".fx"));
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify(options.settings));
  }
  let catalogServed = 0;
  const gateway = startDynamicFakeGateway(options.respond ?? (() => fakeGatewayFinalText("ANSWER")), {
    models: async () => {
      const answer = options.models ? await options.models() : options.catalog ?? catalog;
      catalogServed += 1;
      return answer;
    },
  });
  const run = options.reuse ? `-${Date.now()}` : "";
  const tape = join(root, `session${run}.fxtape`);
  const trace = join(root, `trace${run}.log`);
  const stderrPath = join(root, `stderr${run}.log`);
  const session = await TmuxSession.create({
    cmd: options.args ? `${JSON.stringify(FX_BIN)} ${options.args}` : shellQuote(FX_BIN),
    cwd: workspace,
    stderrPath,
    isolated: true,
    width: options.width ?? 80,
    height: options.height ?? 24,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: "effort-menu-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_MODEL: options.model ?? MODEL,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_PERMISSION_MODE: "auto",
      FX_RECORD: tape,
      FX_RECORD_INPUT: "1",
      FX_TRACE_LOG: trace,
      FX_TRACE_SCOPES: options.traceScopes ?? "input",
      ...options.env,
    },
  });
  shell = { session, gateway, root, home, tape, trace, stderrPath };
  await session.waitForComposer(10_000);
  if (options.awaitCatalog === false) return shell;
  await session.waitForPane(() => catalogServed > 0, 10_000);
  // The shell adopts the served catalog on its next loop turn.
  await Bun.sleep(300);
  return shell;
}

/// Presses `key` and waits until the pane shows something new. A moved
/// highlight changes only styles, so the pane is compared with them.
async function press(session: TmuxSession, key: string): Promise<void> {
  const before = await session.capturePaneEscapes();
  await session.sendKeys(key);
  const deadline = Date.now() + 5_000;
  while ((await session.capturePaneEscapes()) === before) {
    if (Date.now() > deadline) throw new Error(`the pane did not change after ${key}:\n${await session.capturePane()}`);
    await Bun.sleep(25);
  }
}

async function quit(current: Shell): Promise<void> {
  await current.session.sendText("/quit");
  expect(await current.session.waitForSessionEnd(10_000)).toBe(true);
  current.gateway.stop();
  shell = null;
}

/// What the `/effort` menu shows in `grid`, or null: its `effort` title
/// with the model, then one row per level, the one in
/// use marked `current`.
type EffortMenuView = { count: number; model: string; levels: string[]; current: string | null };

function effortMenu(grid: string[]): EffortMenuView | null {
  const rows = grid.map((row) => row.trimEnd());
  const top = rows.findIndex((row) => /^Effort(?: {2}\S.*)?$/.test(row));
  if (top < 0) return null;
  const header = /^Effort(?: {2}(.*))?$/.exec(rows[top]!)!;
  const levels: string[] = [];
  let current: string | null = null;
  for (let at = top + 1; at < rows.length; at++) {
    const row = rows[at]!;
    if (row === "" && levels.length === 0) continue;
    const level = /^ {2}(\S+)(?: +(current))?$/.exec(row);
    if (!level) break;
    levels.push(level[1]!);
    if (level[2]) current = level[1]!;
  }
  return { count: levels.length, model: header[1] ?? "", levels, current };
}

/// Each grid of the tape that shows the menu, in order, with its frame.
function menuViews(current: Pick<Shell, "tape" | "root">, label: string): { frame: number; grid: string[]; menu: EffortMenuView }[] {
  const grids = replayGrids(FX_BIN, current.tape, join(current.root, `${label}.frames`));
  const views: { frame: number; grid: string[]; menu: EffortMenuView }[] = [];
  for (const [frame, grid] of [...grids.entries()].sort((a, b) => a[0] - b[0])) {
    const menu = effortMenu(grid);
    if (menu) views.push({ frame, grid, menu });
  }
  return views;
}

/// The level highlighted after each keystroke in the tape that `key`
/// matches, read from the bytes fx wrote before the next keystroke: the label
/// it drew bold. fx repaints only the cells that changed, so a move redraws
/// the old level dim and the new one bold, with bold set apart from the color
/// that follows it.
function highlightsAfter(current: Shell, key: RegExp): string[] {
  const frames = readTapeFrames(current.tape, { ignoreTruncatedTail: true });
  const keystrokes = keystrokeFrames(current.tape);
  const pressed = frames.filter((frame) => frame.kind === STDIN && key.test(frame.payload.toString("latin1")));
  const labels = LEVELS.join("|");
  return pressed.map((press) => {
    const next = keystrokes.find((index) => index > press.index) ?? Number.MAX_SAFE_INTEGER;
    const painted = frames
      .filter((frame) => frame.kind === STDOUT && frame.index > press.index && frame.index < next)
      .map((frame) => frame.payload.toString("utf8"))
      .join("");
    const bold = [...painted.matchAll(new RegExp(`\\x1b\\[1m(?:\\x1b\\[[0-9;]*m)*(${labels})(?![a-z])`, "g"))];
    return bold.at(-1)?.[1] ?? "<none>";
  });
}

type Traced = { session: TmuxSession; tape: string; trace: string };

/// Waits for the `/effort` menu to list that many levels, or to show that text, after `/effort` and Enter. CI keeps
/// no tape or trace, so when the menu does not show it this prints what fx
/// read and what its input code did, then fails as the wait failed.
async function waitForEffortMenu(current: Traced, expected: number | string = LEVELS.length): Promise<void> {
  try {
    await current.session.waitForPane((pane) => typeof expected === "number" ? menuShown(pane, "Effort", expected) : pane.includes(expected), 5_000);
  } catch (error) {
    console.error(effortMenuDiagnostics(current));
    throw error;
  }
}

/// Each read fx made from the terminal, with its time in milliseconds since
/// the epoch, and fx's last input trace lines, which carry the same clock and
/// say whether Enter reached the submit step.
function effortMenuDiagnostics(current: Traced): string {
  const lines = ["The /effort menu did not open. Input fx read, oldest first:"];
  try {
    // The tape header holds its start time after the magic, columns, and rows.
    let atMs = Number(readFileSync(current.tape).readBigInt64LE(9));
    for (const frame of readTapeFrames(current.tape, { ignoreTruncatedTail: true })) {
      atMs += frame.deltaMs;
      if (frame.kind === STDIN) lines.push(`  ${atMs} ${JSON.stringify(frame.payload.toString("latin1"))}`);
    }
  } catch (error) {
    lines.push(`  tape unreadable: ${error}`);
  }
  lines.push("Last input trace lines:");
  try {
    const trace = readFileSync(current.trace, "utf8").split("\n").filter((line) => line.length > 0);
    for (const line of trace.slice(-60)) lines.push(`  ${line}`);
  } catch (error) {
    lines.push(`  trace unreadable: ${error}`);
  }
  return lines.join("\n");
}

const ARROW = /^\x1b(?:\[|O)[AB]$/;
const TAB = /^\t$/;

/// The running column `/effort ` opens under the composer in `grid`, or
/// null: the levels it lists, as `/model`'s effort column lists them, and the
/// status line under it.
function effortColumn(grid: string[]): { composer: string; levels: string[]; status: string } | null {
  const rows = grid.map((row) => row.trimEnd());
  const composer = rows.findLastIndex((row) => /^┃ \/effort\b/.test(row));
  if (composer < 0 || !/^─+$/.test(rows[composer + 1] ?? "")) return null;
  const end = rows.findIndex((row, at) => at > composer + 1 && /^─+$/.test(row));
  if (end < 0) return null;
  const levels = rows.slice(composer + 2, end).map((row) => row.trim()).filter((row) => row !== "");
  // A level is one word; the slash command list under a typed `/effort` is not.
  if (levels.length === 0 || levels.some((level) => !/^[\w.-]+$/.test(level))) return null;
  return { composer: rows[composer]!, levels, status: rows[end + 1] ?? "" };
}

function columnViews(current: Shell, label: string): { composer: string; levels: string[]; status: string }[] {
  const grids = replayGrids(FX_BIN, current.tape, join(current.root, `${label}.frames`));
  return [...grids.entries()]
    .sort((a, b) => a[0] - b[0])
    .map(([, grid]) => effortColumn(grid))
    .filter((view) => view !== null);
}

function savedEffort(current: Shell): string | undefined {
  const path = join(current.home, ".fx", "settings.json");
  if (!existsSync(path)) return undefined;
  return (JSON.parse(readFileSync(path, "utf8")) as { effort?: string }).effort;
}

function count(text: string, needle: string): number {
  return text.split(needle).length - 1;
}

test.skipIf(!tmuxAvailable())("/effort lists the model's levels with the one in use marked, and Enter applies the highlighted one", async () => {
  const current = await launch();
  const { session } = current;
  await session.sendText("/effort");
  await waitForEffortMenu(current);
  // ↑ from the first level wraps to the last, as the /model menu does.
  for (const key of ["Up", "Down", "Down", "Down", "Down"]) await press(session, key);
  await session.sendKeys("Enter");
  await session.waitForText("Reasoning effort set to high for acme/thinker", 5_000);
  expect(savedEffort(current)).toBe("high");

  // Opened again, the menu marks and highlights the level now in use. Esc
  // closes it without a change.
  await session.sendText("/effort");
  await waitForEffortMenu(current, "high     current");
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !menuShown(pane, "Effort"), 5_000);
  // A typed character stays in the composer as the menu's query, and Esc
  // closes the menu.
  await session.sendText("/effort");
  await waitForEffortMenu(current);
  await session.sendLiteral("x");
  await session.waitForPane((pane) => menuShown(pane, "Effort", 1) && /^┃ x$/m.test(pane), 5_000);
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !menuShown(pane, "Effort"), 5_000);
  await session.sendKeys("C-u");
  expect(savedEffort(current)).toBe("high");
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);

  const views = menuViews(current, "apply");
  const first = views[0]!;
  expect(first.menu).toEqual({ count: 5, model: MODEL, levels: LEVELS, current: "default" });
  expect(first.grid.some((row) => row.trimEnd() === HINT)).toBe(true);
  expect(highlightsAfter(current, ARROW)).toEqual(["xhigh", "default", "low", "medium", "high"]);
  const reopened = views.find((view) => view.menu.current === "high");
  expect(reopened?.menu.levels).toEqual(LEVELS);
  // The menu leaves no row in the transcript; the one line Enter added names
  // the level once.
  const grids = replayGrids(FX_BIN, current.tape, join(current.root, "apply-final.frames"));
  const last = [...grids.entries()].sort((a, b) => a[0] - b[0]).at(-1)![1].join("\n");
  expect(count(last, "Reasoning effort set to high for acme/thinker")).toBe(1);
  expect(menuShown(last, "Effort", 5)).toBe(false);
  expect(last).not.toMatch(/^ {2}medium$/m);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("/effort <level> applies the level directly, and the next request carries it", async () => {
  const current = await launch();
  const { session, gateway } = current;
  await session.sendText("/effort xhigh");
  await session.waitForText("Reasoning effort set to xhigh for acme/thinker", 5_000);
  expect(savedEffort(current)).toBe("xhigh");
  await session.sendText("first question");
  await session.waitForReplyAndTurnEnd("ANSWER", 10_000);
  await session.waitForComposer(10_000);

  await session.sendText("/effort default");
  await session.waitForText("Reasoning effort set to default for acme/thinker", 5_000);
  expect(savedEffort(current)).toBe("auto");
  await session.sendText("second question");
  await session.waitForPane(() => gateway.requests.some((request) => request.body.includes("second question")), 10_000);
  await session.waitForComposer(10_000);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);

  const turn = (prompt: string) => gateway.requests
    .filter((request) => request.body.includes(prompt))
    .map((request) => JSON.parse(request.body) as { reasoning?: string })[0];
  expect(turn("first question")?.reasoning).toBe("xhigh");
  // The model's default sends no effort at all.
  expect(turn("second question")).not.toHaveProperty("reasoning");
  expect(menuViews(current, "direct")).toEqual([]);
}, TIMEOUT);

const LOADING_MODELS = /Loading models/;
const TURN_ROW_WITH_SECONDS = /^[• ] ?Working \([1-9]\d*s\)\s*$/m;

/// Waits until a turn that waits for the catalog has shown its row for a
/// second. The row is the turn's own Working row, which counts from the
/// turn's start, and never a row of the catalog's own.
async function waitForTurnRowWhileCatalogLoads(session: TmuxSession): Promise<void> {
  const pane = await session.waitForPane((pane) => LOADING_MODELS.test(pane) || TURN_ROW_WITH_SECONDS.test(pane), 10_000);
  expect(pane).not.toMatch(LOADING_MODELS);
}

/// Reads every frame of the tape from the send of `prompt` until its
/// request goes out, which shows its token counts, a notice, or the answer:
/// none says Loading models, the row above the composer is the turn's
/// Working row in each, and the composer never moves, so the row neither
/// empties nor jumps while the turn waits for the catalog.
function expectOneTurnRowWhileWaiting(current: Shell, prompt: string, label: string): void {
  const grids = replayGrids(FX_BIN, current.tape, join(current.root, `${label}.frames`));
  const composerOf = (grid: string[]) => grid.findLastIndex((row) => isComposerLine(row));
  const sent = (grid: string[]) => {
    const composer = composerOf(grid);
    return composer > 1 && isEmptyComposerLine(grid[composer]!) && grid.slice(0, composer).some((row) => row.includes(prompt));
  };
  const requestShows = (grid: string[]) =>
    grid.some((row) => row.includes("↑") || row.includes("ANSWER") || row.includes("is not available for model"));
  const frames = [...grids.entries()].sort((a, b) => a[0] - b[0]).map(([, grid]) => grid);
  const first = frames.findIndex(sent);
  expect(first).toBeGreaterThanOrEqual(0);
  const end = frames.findIndex((grid, at) => at > first && requestShows(grid));
  const waiting = frames.slice(first, end < 0 ? frames.length : end);
  const composerRows = new Set<number>();
  for (const grid of waiting) {
    expect(grid.join("\n")).not.toMatch(LOADING_MODELS);
    const composer = composerOf(grid);
    composerRows.add(composer);
    expect(grid[composer - 2]!.trimEnd()).toMatch(/^[• ] ?Working(?: \(\d+s\))?$/);
  }
  expect([...composerRows]).toHaveLength(1);
}

const threeLevels = () => [{ ...catalog[0]!, reasoning_options: [{ type: "effort", values: ["low", "medium", "high"] }] }, catalog[1]!];
const unlistedNotice = `Reasoning effort "xhigh" is not available for model "${MODEL}" (available: low, medium, high). fx uses the model's default effort instead.`;
const requestEffort = (current: Shell, prompt: string) =>
  current.gateway.requests
    .filter((request) => request.body.includes(prompt))
    .map((request) => (JSON.parse(request.body) as { reasoning?: string }).reasoning ?? "default");

// A launch `--effort` meets the model's levels where the turn starts, before
// its first request: an unlisted one never holds the prompt.
test.skipIf(!tmuxAvailable())("a launch --effort the model does not list sends the first prompt at once at the session's effort, and says so once", async () => {
  const current = await launch({ args: "--effort xhigh", catalog: threeLevels(), width: 220, traceScopes: "input,effort" });
  const { session } = current;
  await session.sendText("first question");
  await session.waitForReplyAndTurnEnd("ANSWER", 10_000);
  await session.waitForText(unlistedNotice, 5_000);
  await session.waitForComposer(10_000);
  expect(requestEffort(current, "first question")).toEqual(["default"]);

  // The next turns run at the session's effort with no second notice.
  await session.sendText("second question");
  await session.waitForPane(() => current.gateway.requests.some((request) => request.body.includes("second question")), 10_000);
  await session.waitForComposer(10_000);
  expect(requestEffort(current, "second question")).toEqual(["default"]);
  expect(count(await session.captureFullScrollback(), "is not available for model")).toBe(1);
  expect(readFileSync(current.trace, "utf8")).toContain("launch effort checked effort=xhigh verdict=unlisted turn_effort=auto");
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
}, TIMEOUT);

// A launch --effort equal to the saved one is still the person's choice for
// this launch: the model does not list it, so the turn says so and names the
// level the requests fit to. A saved effort alone fits without a notice.
test.skipIf(!tmuxAvailable())("a launch --effort equal to a saved effort the model does not list says so once and names the level the requests fit to", async () => {
  const current = await launch({ args: "--effort xhigh", settings: { effort: "xhigh" }, catalog: threeLevels(), width: 220, traceScopes: "input,effort" });
  const { session } = current;
  await session.sendText("first question");
  await session.waitForReplyAndTurnEnd("ANSWER", 10_000);
  await session.waitForText(`Reasoning effort "xhigh" is not available for model "${MODEL}" (available: low, medium, high). fx uses high instead.`, 5_000);
  await session.waitForComposer(10_000);
  expect(requestEffort(current, "first question")).toEqual(["high"]);

  await session.sendText("second question");
  await session.waitForPane(() => current.gateway.requests.some((request) => request.body.includes("second question")), 10_000);
  await session.waitForComposer(10_000);
  expect(requestEffort(current, "second question")).toEqual(["high"]);
  expect(count(await session.captureFullScrollback(), "is not available for model")).toBe(1);
  expect(readFileSync(current.trace, "utf8")).toContain("launch effort checked effort=xhigh verdict=unlisted turn_effort=high");
  // The session keeps the saved wish, for the models that list it.
  expect(savedEffort(current)).toBe("xhigh");
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("a launch --effort waits for a catalog that is still loading, so the first prompt meets the check", async () => {
  let release: () => void = () => {};
  const held = new Promise<void>((resolve) => (release = resolve));
  let asked = false;
  const current = await launch({
    args: "--effort xhigh",
    width: 220,
    awaitCatalog: false,
    traceScopes: "input,effort,catalog",
    models: async () => {
      asked = true;
      await held;
      return threeLevels();
    },
  });
  const { session } = current;
  await session.waitForPane(() => asked, 10_000);
  await session.sendText("first question");
  // The turn waits for the catalog, so no request has gone out.
  await session.waitForPane(() => existsSync(current.trace) && readFileSync(current.trace, "utf8").includes("launch effort catalog wait begin"), 10_000);
  expect(requestEffort(current, "first question")).toEqual([]);
  await waitForTurnRowWhileCatalogLoads(session);
  expect(requestEffort(current, "first question")).toEqual([]);
  release();
  await session.waitForReplyAndTurnEnd("ANSWER", 10_000);
  await session.waitForText(unlistedNotice, 5_000);
  expect(requestEffort(current, "first question")).toEqual(["default"]);
  expect(readFileSync(current.trace, "utf8")).toMatch(/launch effort catalog wait outcome=ready waited_ms=\d+/);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
  expectOneTurnRowWhileWaiting(current, "first question", "launch-effort-wait");
}, TIMEOUT);

// The first request waits a moment for a catalog that is still loading
// (`resolveForRequest` in src/core/app/model_cache_runtime.zig). The turn
// keeps its Working row through that wait, and the prompt goes out once.
test.skipIf(!tmuxAvailable())("a first prompt that waits for a catalog still loading keeps the turn's Working row and is sent once", async () => {
  let release: () => void = () => {};
  const held = new Promise<void>((resolve) => (release = resolve));
  let asked = false;
  const current = await launch({
    width: 120,
    awaitCatalog: false,
    traceScopes: "input,gateway,catalog",
    models: async () => {
      asked = true;
      await held;
      return catalog;
    },
  });
  const { session } = current;
  await session.waitForPane(() => asked, 10_000);
  await session.sendText("first question");
  await waitForTurnRowWhileCatalogLoads(session);
  release();
  await session.waitForReplyAndTurnEnd("ANSWER", 10_000);
  expect(requestEffort(current, "first question")).toHaveLength(1);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
  expectOneTurnRowWhileWaiting(current, "first question", "first-prompt-wait");
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("a launch --effort stands when the catalog cannot be read", async () => {
  const current = await launch({
    args: "--effort xhigh",
    width: 220,
    traceScopes: "input,effort,catalog",
    models: () => new Response("down", { status: 500 }),
  });
  const { session } = current;
  await session.sendText("first question");
  await session.waitForReplyAndTurnEnd("ANSWER", 10_000);
  await session.waitForComposer(10_000);
  expect(await session.captureFullScrollback()).not.toContain("is not available for model");
  const trace = readFileSync(current.trace, "utf8");
  expect(trace).toContain("launch effort catalog wait outcome=failed");
  expect(trace).toContain("launch effort checked effort=xhigh verdict=catalog_unread turn_effort=xhigh");
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
}, TIMEOUT);

// Every model takes the default effort, so `--effort default` needs no
// catalog: the first prompt goes out while the catalog is still loading.
test.skipIf(!tmuxAvailable())("a launch --effort default sends the first prompt without waiting for a catalog that is still loading", async () => {
  let release: () => void = () => {};
  const held = new Promise<void>((resolve) => (release = resolve));
  let asked = false;
  const current = await launch({
    args: "--effort default",
    settings: { effort: "high" },
    width: 220,
    awaitCatalog: false,
    traceScopes: "input,effort,catalog",
    models: async () => {
      asked = true;
      await held;
      return threeLevels();
    },
  });
  const { session } = current;
  try {
    await session.waitForPane(() => asked, 10_000);
    await session.sendText("first question");
    // The catalog is still held. A turn that waited for it would hold the
    // request for the whole 10 s bound, past this wait.
    await session.waitForReplyAndTurnEnd("ANSWER", 5_000);
    expect(requestEffort(current, "first question")).toEqual(["default"]);
    const trace = readFileSync(current.trace, "utf8");
    expect(trace).not.toContain("launch effort catalog wait");
    expect(trace).not.toContain("launch effort checked");
  } finally {
    release();
  }
  await session.waitForComposer(10_000);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
}, TIMEOUT);

// The person's latest choice wins: an /effort before the first prompt
// replaces a launch --effort, so the launch's is not checked or used.
test.skipIf(!tmuxAvailable())("an /effort before the first prompt replaces an unlisted launch --effort, and the prompt goes out with it", async () => {
  const current = await launch({ args: "--effort xhigh", catalog: threeLevels(), width: 220 });
  const { session, gateway } = current;
  await session.sendText("/effort low");
  await session.waitForText("Reasoning effort set to low", 10_000);
  await session.sendText("first question");
  await session.waitForReplyAndTurnEnd("ANSWER", 10_000);
  await session.waitForComposer(10_000);
  expect(gateway.requests).toHaveLength(1);
  expect(JSON.parse(gateway.requests[0]!.body).reasoning).toBe("low");
  expect(await session.capturePane()).not.toContain("is not available for model");
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("a launch --effort the model lists goes out with the first prompt", async () => {
  const current = await launch({ args: "--effort xhigh" });
  const { session, gateway } = current;
  await session.sendText("first question");
  await session.waitForReplyAndTurnEnd("ANSWER", 10_000);
  await session.waitForComposer(10_000);
  expect(gateway.requests).toHaveLength(1);
  expect(JSON.parse(gateway.requests[0]!.body).reasoning).toBe("xhigh");
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
}, TIMEOUT);

/// Launches fx with `args`, sends one prompt, and quits. Returns the shell
/// and the model and effort the prompt's request carried.
async function askOnce(
  args: string,
  env: Record<string, string | undefined>,
  reuse?: Shell,
  catalogFor?: typeof catalog,
  prepare?: (workspace: string) => void,
) {
  const current = await launch({ args, env, reuse, catalog: catalogFor, prepare });
  await current.session.sendText("question");
  await current.session.waitForReplyAndTurnEnd("ANSWER", 10_000);
  await current.session.waitForComposer(10_000);
  const request = current.gateway.requests.at(-1)!;
  const body = JSON.parse(request.body) as { reasoning?: string };
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
  return { current, model: request.headers.get("ai-language-model-id"), reasoning: body.reasoning ?? "default" };
}

// A flag on any launch is the person's choice for its session from then on,
// as fx ask's are (`session_codec.runChoices`): a later resume with no flag
// goes on with it, and a flag on a resume replaces it.
test.skipIf(!tmuxAvailable())("a launch's --model and --effort stay the session's on a resume with no flags, and a flag on a resume replaces them", async () => {
  const env = { FX_MODEL: undefined };
  const first = await askOnce(`--model ${MODEL} --effort low`, env);
  expect([first.model, first.reasoning]).toEqual([MODEL, "low"]);
  const resumed = await askOnce("--resume last", env, first.current);
  expect([resumed.model, resumed.reasoning]).toEqual([MODEL, "low"]);
  const changed = await askOnce("--resume last --effort high", env, first.current);
  expect([changed.model, changed.reasoning]).toEqual([MODEL, "high"]);
  const kept = await askOnce("--resume last", env, first.current);
  expect([kept.model, kept.reasoning]).toEqual([MODEL, "high"]);
  const plain = await askOnce(`--resume last --model ${PLAIN_MODEL}`, env, first.current);
  expect(plain.model).toBe(PLAIN_MODEL);
  const plainKept = await askOnce("--resume last", env, first.current);
  expect(plainKept.model).toBe(PLAIN_MODEL);
}, TIMEOUT * 3);

// An environment value applies to every run of its shell, so the session
// does not keep it.
test.skipIf(!tmuxAvailable())("FX_MODEL chooses the model for its launch only, and a resume without it does not keep it", async () => {
  const first = await askOnce("", { FX_MODEL: MODEL });
  expect(first.model).toBe(MODEL);
  const resumed = await askOnce("--resume last", { FX_MODEL: undefined }, first.current);
  expect(resumed.model).not.toBe(MODEL);
}, TIMEOUT * 2);

// A launch profile is a settings source: its model and effort apply while it
// is active, and the session keeps only what it keeps without one.
test.skipIf(!tmuxAvailable())("a launch profile's model and effort apply while it is active, and the session does not keep them", async () => {
  const env = { FX_MODEL: undefined };
  const profile = (workspace: string) => {
    const dir = join(workspace, "..", "home", ".fx", "agents", "picky");
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "profile.json"), JSON.stringify({ description: "picky", model: MODEL, effort: "low" }));
  };
  const first = await askOnce("--profile picky", env, undefined, undefined, profile);
  expect([first.model, first.reasoning]).toEqual([MODEL, "low"]);
  const resumed = await askOnce("--resume last", env, first.current);
  expect(resumed.model).not.toBe(MODEL);
  expect(resumed.reasoning).toBe("default");
  const again = await askOnce("--resume last --profile picky", env, first.current);
  expect([again.model, again.reasoning]).toEqual([MODEL, "low"]);
}, TIMEOUT * 3);

// A launch --effort is the session's only once a turn's check accepts it: one
// the model does not list runs the turn at the session's effort, and no
// session keeps it.
test.skipIf(!tmuxAvailable())("a launch --effort the model does not list is not kept by the session", async () => {
  const env = { FX_MODEL: undefined };
  const first = await askOnce(`--model ${MODEL} --effort xhigh`, env, undefined, threeLevels());
  expect([first.model, first.reasoning]).toEqual([MODEL, "default"]);
  const resumed = await askOnce("--resume last", env, first.current, threeLevels());
  expect([resumed.model, resumed.reasoning]).toEqual([MODEL, "default"]);
}, TIMEOUT * 2);

// A launch --model that its provider's catalog does not list runs, but no
// session keeps it, as fx ask's run does not, and fx says so once the
// catalog has answered (`settleLaunchPair`).
test.skipIf(!tmuxAvailable())("a launch --model the catalog does not list runs, fx says it is not kept, and the session does not keep it", async () => {
  const env = { FX_MODEL: undefined };
  const unlisted = "acme/unlisted";
  const current = await launch({ args: `--model ${unlisted}`, env, width: 200 });
  await current.session.waitForText(`--model ${unlisted} is not kept for this session`, 15_000);
  await current.session.sendText("question");
  await current.session.waitForReplyAndTurnEnd("ANSWER", 10_000);
  await current.session.waitForComposer(10_000);
  expect(current.gateway.requests.at(-1)!.headers.get("ai-language-model-id")).toBe(unlisted);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
  const resumed = await askOnce("--resume last", env, current);
  expect(resumed.model).not.toBe(unlisted);
}, TIMEOUT * 2);

/// The models of the chat requests `requests` holds, in order.
function sentModels(requests: ReturnType<typeof startDynamicFakeGateway>["requests"]): (string | null)[] {
  return requests.map((request) => request.headers.get("ai-language-model-id"));
}

/// Sends `prompt` and waits until a model request has gone out and its turn
/// has ended, whichever provider it went to.
async function sendAndSettle(current: Shell, prompt: string, sent: () => number): Promise<void> {
  const before = sent();
  await current.session.sendText(prompt);
  await current.session.waitForPane(() => sent() > before, 15_000);
  await current.session.waitForComposer(15_000);
}

// The person's own choice in a session wins over a launch flag, also one
// still waiting for its catalog: after `/provider remote`, no late catalog
// moves the session back to the launch's provider, so no later run sends
// the conversation there (R4.7).
test.skipIf(!tmuxAvailable())("a /provider switch before the catalog answers keeps the session on the provider the person chose", async () => {
  const remote = configuredProvider();
  try {
    const env = { FX_MODEL: undefined, FX_TEST_PROVIDER_TOKEN: "own-provider-token" };
    const remoteChats = () => remote.requests.filter((request) => request.path === "/v1/chat/completions");
    let release = () => {};
    const held = new Promise<void>((resolve) => { release = resolve; });
    const current = await launch({
      args: "--model acme/unlisted",
      env,
      width: 200,
      settings: { providers: { remote: remote.settings.providers.remote }, models: { remote: "remote-model" } },
      models: async () => { await held; return catalog; },
      awaitCatalog: false,
    });
    await current.session.sendText("/provider remote");
    await current.session.waitForText("Switched to remote", 15_000);
    release();
    await sendAndSettle(current, "question", () => remoteChats().length + current.gateway.requests.length);
    expect(remoteChats().map((request) => request.body.model)).toEqual(["remote-model"]);
    expect(readFileSync(current.stderrPath, "utf8")).toBe("");
    await quit(current);

    const resumed = await launch({ args: "--resume last", env, reuse: current, awaitCatalog: false });
    await sendAndSettle(resumed, "again", () => remoteChats().length + resumed.gateway.requests.length);
    expect(sentModels(resumed.gateway.requests)).toEqual([]);
    expect(remoteChats().map((request) => request.body.model)).toEqual(["remote-model", "remote-model"]);
    await quit(resumed);
  } finally {
    remote.close();
  }
}, TIMEOUT * 2);

// `/model` chooses the pair, and turns Fast off on a model without it: both
// win over the launch's `--model` and `--fast` in a session the launch opens
// later, which goes on with what it saved.
test.skipIf(!tmuxAvailable())("a /model choice wins over the launch's --model and --fast in a session /resume opens later", async () => {
  const env = { FX_MODEL: undefined };
  const swift = { ...quickFast, id: "acme/swift" };
  const models = [...catalog, quickFast, swift];
  const first = await askOnce("--model acme/quick", env, undefined, models);
  const saved = onlySessionId(first.current.home);
  const current = await launch({ args: "--model acme/swift --fast", env, reuse: first.current, catalog: models, width: 200 });
  await current.session.sendText(`/model ${PLAIN_MODEL}`);
  await current.session.waitForPane((pane) => pane.includes("· plain"), 10_000);
  // This launch saved no turn yet, so the picker lists the first session only.
  await current.session.sendText("/resume");
  await current.session.waitForPane((pane) => menuShown(pane, "Sessions", 1) && pane.includes("enter resume"), 15_000);
  await current.session.sendKeys("Enter");
  await current.session.waitForText("session resumed", 15_000);
  await current.session.waitForComposer(10_000);
  await sendAndSettle(current, "question", () => current.gateway.requests.length);
  const request = current.gateway.requests.at(-1)!;
  expect(request.headers.get("ai-language-model-id")).toBe("acme/quick");
  expect((JSON.parse(request.body) as { providerOptions?: { gateway?: { speed?: string } } }).providerOptions?.gateway?.speed).toBeUndefined();
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
  const again = await askOnce(`--resume ${saved}`, env, current, models);
  expect(again.model).toBe("acme/quick");
}, TIMEOUT * 3);

// A `--provider` alone pairs with that provider's own model from the
// settings, which no catalog check refuses, as fx ask's does: only a flagged
// `--model` waits for a catalog to list it.
test.skipIf(!tmuxAvailable())("a launch --provider with no --model is kept with the provider's settings model, unlisted or not, and says nothing of a --model", async () => {
  const local = configuredProvider();
  try {
    const env = { FX_MODEL: undefined };
    const settingsModel = "acme/settings-unlisted";
    const localChats = () => local.requests.filter((request) => request.path === "/v1/chat/completions");
    const current = await launch({
      args: "--provider gateway",
      env,
      width: 200,
      settings: { provider: "local", providers: { local: local.settings.providers.local }, models: { local: "local-model", gateway: settingsModel } },
    });
    await sendAndSettle(current, "question", () => localChats().length + current.gateway.requests.length);
    expect(sentModels(current.gateway.requests)).toEqual([settingsModel]);
    expect(await current.session.captureFullScrollback()).not.toContain("is not kept");
    await quit(current);

    const resumed = await launch({ args: "--resume last", env, reuse: current });
    await sendAndSettle(resumed, "again", () => localChats().length + resumed.gateway.requests.length);
    expect(localChats()).toEqual([]);
    expect(sentModels(resumed.gateway.requests)).toEqual([settingsModel]);
    expect(readFileSync(resumed.stderrPath, "utf8")).toBe("");
    await quit(resumed);
  } finally {
    local.close();
  }
}, TIMEOUT * 2);

// `fx --resume --model` opens the startup picker before any session: the
// model waits for the session the person picks, and for the catalog of the
// provider that session runs on, never the settings provider's.
test.skipIf(!tmuxAvailable())("fx --resume --model waits for the picked session and its own provider before it keeps the model", async () => {
  const remote = configuredProvider();
  try {
    const env = { FX_MODEL: undefined, FX_TEST_PROVIDER_TOKEN: "own-provider-token" };
    const remoteChats = () => remote.requests.filter((request) => request.path === "/v1/chat/completions");
    const first = await launch({
      args: "--provider remote",
      env,
      width: 200,
      awaitCatalog: false,
      settings: { providers: { remote: remote.settings.providers.remote }, models: { remote: "remote-model" } },
    });
    await sendAndSettle(first, "question", () => remoteChats().length + first.gateway.requests.length);
    expect(remoteChats().map((request) => request.body.model)).toEqual(["remote-model"]);
    await quit(first);

    const picking = await launch({
      args: "--resume --model remote-new",
      env,
      width: 200,
      reuse: first,
      awaitCatalog: false,
      traceScopes: "input,catalog",
    });
    const catalogLoaded = () => existsSync(picking.trace) && readFileSync(picking.trace, "utf8").includes("model catalog load end outcome=loaded");
    await picking.session.waitForPane((pane) => pane.includes("enter resume") && catalogLoaded(), 15_000);
    // A filter key the picker shows is a loop turn after the settings
    // provider's catalog has answered; nothing settles against that catalog.
    await picking.session.sendLiteralText("q");
    await picking.session.waitForPane((pane) => pane.includes("┃ q"), 10_000);
    expect(await picking.session.captureFullScrollback()).not.toContain("is not kept");
    await picking.session.sendKeys("Enter");
    await picking.session.waitForText("session resumed", 15_000);
    await picking.session.waitForComposer(10_000);
    await sendAndSettle(picking, "again", () => remoteChats().length + picking.gateway.requests.length);
    expect(remoteChats().map((request) => request.body.model)).toEqual(["remote-model", "remote-new"]);
    expect(await picking.session.captureFullScrollback()).not.toContain("is not kept");
    expect(readFileSync(picking.stderrPath, "utf8")).toBe("");
    await quit(picking);

    const resumed = await launch({ args: "--resume last", env, reuse: first, awaitCatalog: false });
    await sendAndSettle(resumed, "last", () => remoteChats().length + resumed.gateway.requests.length);
    expect(sentModels(resumed.gateway.requests)).toEqual([]);
    expect(remoteChats().map((request) => request.body.model)).toEqual(["remote-model", "remote-new", "remote-new"]);
    await quit(resumed);
  } finally {
    remote.close();
  }
}, TIMEOUT * 3);

test.skipIf(!tmuxAvailable())("a /fast off choice wins over the launch's --fast in a session /resume opens later", async () => {
  const env = { FX_MODEL: undefined };
  const models = [...catalog, quickFast];
  const first = await askOnce("--model acme/quick", env, undefined, models);
  const current = await launch({ args: "--model acme/quick --fast", env, reuse: first.current, catalog: models, width: 200 });
  await current.session.sendText("/fast off");
  await current.session.waitForText("fast: off", 10_000);
  await current.session.sendText("/resume");
  await current.session.waitForPane((pane) => menuShown(pane, "Sessions", 1) && pane.includes("enter resume"), 15_000);
  await current.session.sendKeys("Enter");
  await current.session.waitForText("session resumed", 15_000);
  await current.session.waitForComposer(10_000);
  await sendAndSettle(current, "question", () => current.gateway.requests.length);
  const request = current.gateway.requests.at(-1)!;
  expect(request.headers.get("ai-language-model-id")).toBe("acme/quick");
  expect((JSON.parse(request.body) as { providerOptions?: { gateway?: { speed?: string } } }).providerOptions?.gateway?.speed).toBeUndefined();
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
}, TIMEOUT * 2);

/// An OpenAI model with Fast and Ultrafast tiers.
const ultraModel = {
  ...catalog[0]!,
  id: "openai/gpt-6-astra",
  owned_by: "openai",
  pricing: { service_tiers: { priority: { input: "0.00003", output: "0.00015" }, ultrafast: { input: "0.00006", output: "0.0003" } } },
};

/// The speed a gateway request asked for: `ultrafast`, `fast`, or `standard`.
function requestSpeed(request: { body: string }): string {
  const body = JSON.parse(request.body) as { providerOptions?: { gateway?: { speed?: string }; openai?: { serviceTier?: string } } };
  if (body.providerOptions?.openai?.serviceTier === "ultrafast") return "ultrafast";
  return body.providerOptions?.gateway?.speed === "fast" ? "fast" : "standard";
}

/// Saves a session from `saveArgs`, then launches `args`, runs `command`, and
/// resumes that session with `/resume`. Returns the speed of the resumed
/// session's first request.
async function resumedSpeedAfter(saveArgs: string, args: string, command: string, notice: string): Promise<string> {
  const env = { FX_MODEL: undefined };
  const models = [...catalog, ultraModel] as typeof catalog;
  const first = await askOnce(saveArgs, env, undefined, models);
  const current = await launch({ args, env, reuse: first.current, catalog: models, width: 200 });
  await current.session.sendText(command);
  await current.session.waitForText(notice, 10_000);
  // This launch saved no turn yet, so the picker lists the first session only.
  await current.session.sendText("/resume");
  await current.session.waitForPane((pane) => menuShown(pane, "Sessions", 1) && pane.includes("enter resume"), 15_000);
  await current.session.sendKeys("Enter");
  await current.session.waitForText("session resumed", 15_000);
  await current.session.waitForComposer(10_000);
  await sendAndSettle(current, "question", () => current.gateway.requests.length);
  const request = current.gateway.requests.at(-1)!;
  expect(request.headers.get("ai-language-model-id")).toBe(ultraModel.id);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
  return requestSpeed(request);
}

// `/ultrafast` and `/fast` are the person's choices for the session on
// screen; a session a later `/resume` opens goes on at the speed it saved,
// never on this one's paid Ultrafast tier.
test.skipIf(!tmuxAvailable())("/ultrafast on leaves a session /resume opens later at the speed it saved", async () => {
  expect(await resumedSpeedAfter(`--model ${ultraModel.id} --fast`, `--model ${ultraModel.id}`, "/ultrafast on", "ultrafast: requested on")).toBe("fast");
}, TIMEOUT * 2);

test.skipIf(!tmuxAvailable())("/ultrafast off leaves a session /resume opens later at the Ultrafast it saved", async () => {
  expect(await resumedSpeedAfter(`--model ${ultraModel.id} --ultrafast`, `--model ${ultraModel.id} --ultrafast`, "/ultrafast off", "ultrafast: requested off")).toBe("ultrafast");
}, TIMEOUT * 2);

test.skipIf(!tmuxAvailable())("/fast on leaves a session /resume opens later at the Ultrafast it saved", async () => {
  expect(await resumedSpeedAfter(`--model ${ultraModel.id} --ultrafast`, `--model ${ultraModel.id} --ultrafast`, "/fast on", "fast: on")).toBe("ultrafast");
}, TIMEOUT * 2);

test.skipIf(!tmuxAvailable())("/effort on GPT-6 keeps the session's first effort and sends the change as an update before the next message", async () => {
  // GPT-6 drops its whole prompt cache when the request's own effort changes
  // (D106).
  const gpt6 = "openai/gpt-6.1-sol";
  const current = await launch({ model: gpt6, catalog: [{ ...catalog[0]!, id: gpt6 }, catalog[1]!] });
  const { session, gateway } = current;
  await session.sendText("/effort low");
  await session.waitForText(`Reasoning effort set to low for ${gpt6}`, 5_000);
  await session.sendText("first question");
  await session.waitForReplyAndTurnEnd("ANSWER", 10_000);
  await session.waitForComposer(10_000);

  await session.sendText("/effort high");
  await session.waitForText(`Reasoning effort set to high for ${gpt6}`, 5_000);
  await session.sendText("second question");
  await session.waitForPane(() => gateway.requests.some((request) => request.body.includes("second question")), 10_000);
  await session.waitForComposer(10_000);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);

  const turn = (prompt: string) => gateway.requests
    .filter((request) => request.body.includes(prompt))
    .map((request) => JSON.parse(request.body) as { prompt: unknown[]; reasoning?: string })[0]!;
  const first = turn("first question"), second = turn("second question");
  expect(first.reasoning).toBe("low");
  expect(second.reasoning).toBe("low");
  expect(second.prompt.slice(0, first.prompt.length)).toEqual(first.prompt);
  const update = { role: "system", content: "", providerOptions: { openai: { reasoningEffortUpdate: "high" } } };
  const at = second.prompt.findIndex((message) => JSON.stringify(message).includes("reasoningEffortUpdate"));
  expect(second.prompt[at]).toEqual(update);
  expect(JSON.stringify(second.prompt[at + 1])).toContain("second question");
  expect(second.prompt.filter((message) => JSON.stringify(message).includes("reasoningEffortUpdate"))).toHaveLength(1);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("typing over the open /effort menu filters its levels, as typing over the /model menu filters its models", async () => {
  const current = await launch();
  const { session, gateway } = current;
  await session.sendText("/effort");
  await waitForEffortMenu(current);
  // The typed text stays in the composer as the query, and the first match
  // is highlighted.
  await session.sendLiteral("h");
  await session.waitForPane((pane) => menuShown(pane, "Effort", 2) && /^┃ h$/m.test(pane), 5_000);
  await press(session, "Down");
  await session.sendKeys("Enter");
  await session.waitForText("Reasoning effort set to xhigh for acme/thinker", 5_000);
  expect(savedEffort(current)).toBe("xhigh");

  // A query with no match lists no level, and Enter neither applies one nor
  // sends the query as a prompt: Backspace still edits the menu's query, and
  // an empty query lists every level again with the one in use highlighted.
  await session.sendText("/effort");
  await waitForEffortMenu(current, "xhigh    current");
  await session.sendLiteral("zz");
  await session.waitForPane((pane) => menuShown(pane, "Effort", 0) && pane.includes("No levels found.") && /^┃ zz$/m.test(pane), 5_000);
  await session.sendKeys("Enter");
  await session.sendKeys("BSpace");
  await session.sendKeys("BSpace");
  await session.waitForPane((pane) => menuShown(pane, "Effort", 5) && /^┃ *$/m.test(pane), 5_000);
  await session.sendKeys("Enter");
  await session.waitForPane((pane) => count(pane, "Reasoning effort set to xhigh for acme/thinker") === 2, 5_000);
  expect(savedEffort(current)).toBe("xhigh");
  expect(gateway.requests.some((request) => request.body.includes("zz"))).toBe(false);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);

  const views = menuViews(current, "filter").map((view) => view.menu);
  expect(views).toContainEqual({ count: 2, model: MODEL, levels: ["high", "xhigh"], current: null });
  expect(views).toContainEqual({ count: 0, model: MODEL, levels: [], current: null });
  expect(views.at(-1)).toEqual({ count: 5, model: MODEL, levels: LEVELS, current: "xhigh" });
  expect(highlightsAfter(current, /^h$/)).toEqual(["high"]);
  expect(highlightsAfter(current, ARROW)).toEqual(["xhigh"]);
  expect(highlightsAfter(current, /^\x7f$/).at(-1)).toBe("xhigh");
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("Ctrl+P over the open /effort menu closes it with its query, and the /model menu it opens takes the typing and Enter", async () => {
  const current = await launch();
  const { session } = current;
  await session.sendText("/effort");
  await waitForEffortMenu(current);
  await session.sendLiteral("h");
  await session.waitForPane((pane) => menuShown(pane, "Effort", 2) && /^┃ h$/m.test(pane), 5_000);
  await session.sendKeys("C-p");
  await session.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "Models") === 2 && !menuShown(pane, "Effort") && /^┃ *$/m.test(pane), 5_000);
  await session.sendLiteral("plain");
  await session.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "Models") === 1, 5_000);
  await session.sendKeys("Enter");
  await session.waitForText(`» Switched to ${PLAIN_MODEL}`, 5_000);
  // The effort query is not given back as a draft when the /model menu closes.
  await session.waitForPane((pane) => /^┃ *$/m.test(pane) && catalogMenuItemCount(pane.split("\n"), "Models") === null, 5_000);
  expect(savedEffort(current)).toBeUndefined();
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
  expect(readFileSync(current.trace, "utf8")).toContain("effort menu closed and its query cleared reason=model_menu_opened query_bytes=1");
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("a typed $ over the open /effort menu is part of its query and opens no skill list", async () => {
  const current = await launch();
  const { session } = current;
  await session.sendText("/effort");
  await waitForEffortMenu(current);
  await session.sendLiteral("$");
  await session.waitForPane((pane) => menuShown(pane, "Effort", 0) && pane.includes("No levels found.") && /^┃ \$$/m.test(pane), 5_000);
  // Enter applies nothing for a query with no match, even the level that
  // was highlighted before the $.
  await session.sendKeys("Enter");
  await session.sendKeys("BSpace");
  await session.sendLiteral("x");
  await session.waitForPane((pane) => menuShown(pane, "Effort", 1) && /^┃ x$/m.test(pane), 5_000);
  await session.sendKeys("Enter");
  await session.waitForText("Reasoning effort set to xhigh for acme/thinker", 5_000);
  expect(await session.capturePane()).not.toContain("Reasoning effort set to default");
  expect(savedEffort(current)).toBe("xhigh");
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("Tab over the open /effort menu leaves its query as typed, even when the query reads like a command", async () => {
  const current = await launch();
  const { session } = current;
  await session.sendText("/effort");
  await waitForEffortMenu(current);
  for (const query of ["/effort h", "/model", "/effort"]) {
    await session.sendLiteral(query);
    await session.waitForPane((pane) => menuShown(pane, "Effort", 0) && new RegExp(`^┃ ${query.replace("/", "\\/")}$`, "m").test(pane), 5_000);
    await session.sendKeys("Tab");
    await session.sendKeys("C-u");
    await session.waitForPane((pane) => menuShown(pane, "Effort", 5) && /^┃ *$/m.test(pane), 5_000);
  }
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !menuShown(pane, "Effort"), 5_000);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
  // No frame showed a completion that Tab wrote into the query.
  const rows = [...replayGrids(FX_BIN, current.tape, join(current.root, "tab.frames")).values()]
    .flatMap((grid) => grid.map((row) => row.trimEnd()));
  expect(rows.filter((row) => row.includes("┃ /effort high"))).toEqual([]);
  expect(rows.filter((row) => /^┃ \/model \S/.test(row))).toEqual([]);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("the /effort menu sets an image draft aside while its query filters, and gives it back on Esc", async () => {
  const current = await launch();
  const { session } = current;
  const image = join(current.root, "workspace", "i.png");
  writeFileSync(image, Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==", "base64"));
  await session.sendHexBytes([...Buffer.from(`\x1b[200~${image}\x1b[201~`)].map((byte) => byte.toString(16).padStart(2, "0")));
  await session.waitForPane((pane) => /^┃ \[Image 1\]/m.test(pane), 5_000);
  await session.sendLiteral("/effort");
  await session.sendKeys("Enter");
  await waitForEffortMenu(current);
  // The query starts empty: the image waits outside the composer.
  await session.sendLiteral("h");
  await session.waitForPane((pane) => menuShown(pane, "Effort", 2) && /^┃ h$/m.test(pane), 5_000);
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !menuShown(pane, "Effort") && /^┃ \[Image 1\]/m.test(pane), 5_000);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await session.sendKeys("C-u");
  await quit(current);
  expect(readFileSync(current.trace, "utf8")).toContain("effort menu closed and its query cleared reason=escape query_bytes=1 pasted_blocks=0 image_tokens=0 skill_tokens=0 draft_restored=true");
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("a failed prompt that fx gives back closes the open /effort menu and stays in the composer", async () => {
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  let attempts = 0;
  const current = await launch({
    respond: (body) => {
      if (!body.includes("first question")) return fakeGatewayFinalText("ANSWER");
      attempts += 1;
      // A dropped stream, which fx resends, then a reply no retry can fix,
      // so the turn stops and gives the prompt back.
      if (attempts === 1) return held.then(() => new Response("", { headers: { "content-type": "text/event-stream" } }));
      return new Response(`data: ${"[".repeat(300)}${"]".repeat(300)}\n\n`, { headers: { "content-type": "text/event-stream" } });
    },
  });
  const { session } = current;
  await session.sendText("first question");
  await session.waitForText("Working", 10_000);
  await session.sendText("/effort");
  await waitForEffortMenu(current);
  await session.sendLiteral("h");
  await session.waitForPane((pane) => menuShown(pane, "Effort", 2) && /^┃ h$/m.test(pane), 5_000);
  release();
  const restored = await session.waitForPane((pane) => lastComposerLine(pane) === "┃ first question" && !menuShown(pane, "Effort"), 20_000);
  expect(lastComposerLine(restored)).toBe("┃ first question");
  expect(attempts).toBe(2);
  expect(savedEffort(current)).toBeUndefined();
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await session.sendKeys("C-u");
  await quit(current);
  expect(readFileSync(current.trace, "utf8")).toContain("effort menu closed and its query cleared reason=prompt_given_back query_bytes=1");
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("switching models from the out-of-credits card closes the open /effort menu, and the prompt, not its query, comes back as the draft", async () => {
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  const current = await launch({
    respond: (body) => body.includes("first question")
      ? held.then(() => new Response(
        JSON.stringify({ error: { code: "credit_card_required", message: "Buy credits to use AI Gateway." } }),
        { status: 403, headers: { "content-type": "application/json" } },
      ))
      : fakeGatewayFinalText("ANSWER"),
  });
  const { session } = current;
  await session.sendText("first question");
  await session.waitForText("Working", 10_000);
  await session.sendText("/effort");
  await waitForEffortMenu(current);
  await session.sendLiteral("h");
  await session.waitForPane((pane) => menuShown(pane, "Effort", 2) && /^┃ h$/m.test(pane), 5_000);
  release();
  await session.waitForText("Switch to another model", 10_000);
  await session.sendKeys("Down");
  await session.sendKeys("Enter");
  await session.waitForPane((pane) => /^┃ \/model *$/m.test(pane) && !menuShown(pane, "Effort"), 5_000);
  await session.sendKeys("Escape");
  const restored = await session.waitForPane((pane) => lastComposerLine(pane) === "┃ first question", 5_000);
  expect(lastComposerLine(restored)).toBe("┃ first question");
  expect(savedEffort(current)).toBeUndefined();
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await session.sendKeys("C-u");
  await quit(current);
  // The card gives the prompt back before it opens the picker, and that
  // closes the menu first.
  expect(readFileSync(current.trace, "utf8")).toContain("effort menu closed and its query cleared reason=prompt_given_back query_bytes=1");
}, TIMEOUT);

const ONE_PIXEL_PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

async function bracketPaste(session: TmuxSession, text: string): Promise<void> {
  await session.sendHexBytes([...Buffer.from(`\x1b[200~${text}\x1b[201~`)].map((byte) => byte.toString(16).padStart(2, "0")));
}

/// The images the last user message in a request body carries. The test
/// model has no vision, so fx lists each pending image by name in an
/// `<available_images>` block instead of sending its bytes.
function userImages(body: string): number {
  const prompt = (JSON.parse(body) as { prompt: { role: string; content: { type: string; text?: string }[] | string }[] }).prompt;
  const content = prompt.findLast((entry) => entry.role === "user")?.content;
  const text = Array.isArray(content) ? content.map((part) => part.text ?? "").join("") : content ?? "";
  const listed = /<available_images>([\s\S]*?)<\/available_images>/.exec(text)?.[1] ?? "";
  return (listed.match(/\[Image #\d+\]/g) ?? []).length;
}

test.skipIf(!tmuxAvailable())("Ctrl+U, Ctrl+C, and Ctrl+D over the open /effort menu keep the image draft it set aside", async () => {
  const current = await launch();
  const { session, gateway } = current;
  const image = join(current.root, "workspace", "i.png");
  writeFileSync(image, Buffer.from(ONE_PIXEL_PNG, "base64"));
  await bracketPaste(session, image);
  await session.waitForPane((pane) => /^┃ \[Image 1\]/m.test(pane), 5_000);

  // Ctrl+U clears only the query; the menu stays.
  await session.sendLiteral("/effort");
  await session.sendKeys("Enter");
  await waitForEffortMenu(current);
  await session.sendLiteral("h");
  await session.waitForPane((pane) => menuShown(pane, "Effort", 2) && /^┃ h$/m.test(pane), 5_000);
  await session.sendKeys("C-u");
  await session.waitForPane((pane) => menuShown(pane, "Effort", 5) && /^┃ *$/m.test(pane), 5_000);
  // Ctrl+C closes the menu and gives the draft back.
  await session.sendLiteral("h");
  await session.waitForPane((pane) => menuShown(pane, "Effort", 2), 5_000);
  await session.sendKeys("C-c");
  await session.waitForPane((pane) => !menuShown(pane, "Effort") && /^┃ \[Image 1\]/m.test(pane), 5_000);
  // Ctrl+D on an empty query closes the menu too, and fx keeps running.
  await session.sendLiteral("/effort");
  await session.sendKeys("Enter");
  await waitForEffortMenu(current);
  await session.sendKeys("C-d");
  await session.waitForPane((pane) => !menuShown(pane, "Effort") && /^┃ \[Image 1\]/m.test(pane), 5_000);

  await session.sendLiteral(" describe this");
  await session.sendKeys("Enter");
  await session.waitForPane(() => gateway.requests.some((request) => request.body.includes("describe this")), 10_000);
  const sent = gateway.requests.find((request) => request.body.includes("describe this"))!;
  expect(userImages(sent.body)).toBe(1);
  await session.waitForComposer(10_000);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
  const trace = readFileSync(current.trace, "utf8");
  expect(trace).not.toContain("draft cleared reason=");
  expect(trace).toContain("effort menu closed and its query cleared reason=ctrl_c");
  expect(trace).toContain("effort menu closed and its query cleared reason=ctrl_d");
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("an image path pasted over the open /effort menu stays text in its query and attaches nothing", async () => {
  const current = await launch();
  const { session, gateway } = current;
  const image = join(current.root, "workspace", "secret.png");
  writeFileSync(image, Buffer.from(ONE_PIXEL_PNG, "base64"));
  await session.sendText("/effort");
  await waitForEffortMenu(current);
  await bracketPaste(session, image);
  await session.waitForPane((pane) => menuShown(pane, "Effort", 0) && pane.includes("secret.png") && !pane.includes("[Image 1]"), 5_000);
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !menuShown(pane, "Effort") && /^┃ *$/m.test(pane), 5_000);
  // Enter on the empty composer starts nothing; the next prompt carries no image.
  await session.sendKeys("Enter");
  await session.sendText("hello");
  await session.waitForText("ANSWER", 10_000);
  await session.waitForComposer(10_000);
  const chats = gateway.requests.filter((request) => request.body.includes("\"prompt\""));
  expect(chats.some((request) => request.body.includes("hello"))).toBe(true);
  expect(chats.every((request) => userImages(request.body) === 0)).toBe(true);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("Ctrl+Y over the open /effort menu yanks no killed image into its query", async () => {
  const current = await launch();
  const { session, gateway } = current;
  const image = join(current.root, "workspace", "i.png");
  writeFileSync(image, Buffer.from(ONE_PIXEL_PNG, "base64"));
  await bracketPaste(session, image);
  await session.waitForPane((pane) => /^┃ \[Image 1\]/m.test(pane), 5_000);
  // Ctrl+U kills the image token, and its image, into the kill ring.
  await session.sendKeys("C-u");
  await session.waitForPane((pane) => /^┃ *$/m.test(pane), 5_000);
  await session.sendText("/effort");
  await waitForEffortMenu(current);
  await session.sendKeys("C-y");
  await session.sendLiteral("h");
  await session.waitForPane((pane) => menuShown(pane, "Effort", 2) && /^┃ h$/m.test(pane), 5_000);
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !menuShown(pane, "Effort") && /^┃ *$/m.test(pane), 5_000);
  // Enter on the empty composer starts nothing; the next prompt carries no image.
  await session.sendKeys("Enter");
  await session.sendText("hello");
  await session.waitForText("ANSWER", 10_000);
  await session.waitForComposer(10_000);
  const chats = gateway.requests.filter((request) => request.body.includes("\"prompt\""));
  expect(chats.some((request) => request.body.includes("hello"))).toBe(true);
  expect(chats.every((request) => userImages(request.body) === 0)).toBe(true);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
  expect(readFileSync(current.trace, "utf8")).toContain("yank skipped reason=menu_borrows_composer images=1");
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("Space after a model name in the /effort query switches no model", async () => {
  const current = await launch();
  const { session } = current;
  await session.sendText("/effort");
  await waitForEffortMenu(current);
  await session.sendLiteral(`/model ${PLAIN_MODEL}`);
  await session.waitForPane((pane) => menuShown(pane, "Effort", 0) && pane.includes(`┃ /model ${PLAIN_MODEL}`), 5_000);
  await session.sendLiteral(" x");
  await session.waitForPane((pane) => pane.includes(`┃ /model ${PLAIN_MODEL} x`) && menuShown(pane, "Effort", 0), 5_000);
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !menuShown(pane, "Effort"), 5_000);
  const pane = await session.capturePane();
  expect(pane).not.toContain("Switched to");
  expect(pane).toMatch(/^auto · thinker/m);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("a $skill pasted over the open /effort menu opens no skill list, so one Esc closes the menu", async () => {
  const current = await launch({
    prepare: (workspace) => {
      const dir = join(workspace, ".agents", "skills", "demo");
      mkdirSync(dir, { recursive: true });
      writeFileSync(join(dir, "SKILL.md"), "---\nname: demo\ndescription: A skill for the effort menu test\n---\n\nbody\n");
    },
  });
  const { session } = current;
  await session.sendText("/effort");
  await waitForEffortMenu(current);
  await bracketPaste(session, "$demo");
  await session.waitForPane((pane) => menuShown(pane, "Effort", 0) && /^┃ \$demo$/m.test(pane), 5_000);
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !menuShown(pane, "Effort") && /^┃ *$/m.test(pane), 5_000);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("a level the model does not offer, or a malformed one, changes nothing and names the levels", async () => {
  const current = await launch();
  const { session } = current;
  await session.sendText("/effort turbo");
  // The status line says it, cut with "…" where an 80-column row ends.
  await session.waitForText("effort: turbo is not available for acme/thinker; levels: default, low", 5_000);
  await session.sendText("/effort !!");
  await session.waitForText("levels for acme/thinker: default, low, medium, high, xhigh", 5_000);
  expect(savedEffort(current)).toBeUndefined();
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
  expect(menuViews(current, "rejected")).toEqual([]);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("a model without levels gets a notice instead of a menu", async () => {
  const current = await launch({ model: PLAIN_MODEL });
  const { session } = current;
  await session.sendText("/effort");
  await session.waitForText("acme/plain has no levels to choose from", 5_000);
  // The note goes from the status line after a few seconds, then the next command says the same.
  await session.waitForPane((pane) => !pane.includes("acme/plain has no levels to choose from"), 10_000);
  await session.sendText("/effort high");
  await session.waitForText("acme/plain has no levels to choose from", 5_000);
  expect(savedEffort(current)).toBeUndefined();
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
  expect(menuViews(current, "plain")).toEqual([]);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("a level chosen during a turn applies to the next turn", async () => {
  const held = heldFakeGatewayFinalText();
  const current = await launch({
    respond: (body) => body.includes("first question") && !body.includes("second question")
      ? held.response
      : fakeGatewayFinalText("SECOND_ANSWER"),
  });
  const { session, gateway } = current;
  await session.sendText("first question");
  await session.waitForText("Working", 10_000);
  await session.sendText("/effort");
  await waitForEffortMenu(current);
  await press(session, "Up");
  await session.sendKeys("Enter");
  await session.waitForText("Next turn will use reasoning effort xhigh for acme/thinker", 5_000);
  held.release("FIRST_ANSWER");
  await session.waitForReplyAndTurnEnd("FIRST_ANSWER", 10_000);
  await session.waitForComposer(10_000);
  await session.sendText("second question");
  await session.waitForReplyAndTurnEnd("SECOND_ANSWER", 10_000);
  await session.waitForComposer(10_000);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);

  const bodies = gateway.requests.map((request) => JSON.parse(request.body) as { reasoning?: string });
  const first = gateway.requests.findIndex((request) => request.body.includes("first question"));
  const second = gateway.requests.findIndex((request) => request.body.includes("second question"));
  expect(bodies[first]).not.toHaveProperty("reasoning");
  expect(bodies[second]?.reasoning).toBe("xhigh");
  // The menu opened over the running turn, above its activity row.
  const views = menuViews(current, "turn");
  expect(views[0]?.grid.some((row) => row.includes("Working"))).toBe(true);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("a short terminal shows one level at a time, ↓ scrolls to the last, and the transcript stays in view", async () => {
  const current = await launch({ width: 60, height: 12 });
  const { session } = current;
  const kept = lastTranscriptRow((await session.capturePane()).split("\n"));
  await session.sendText("/effort");
  await waitForEffortMenu(current, "Effort  acme/thinker");
  for (let step = 1; step < LEVELS.length; step++) await press(session, "Down");
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !menuShown(pane, "Effort"), 5_000);
  await quit(current);

  const views = menuViews(current, "short");
  // One level shows under the title, and each ↓ shows the next one.
  const shown = views.map((view) => view.menu.levels);
  expect(shown.every((levels) => levels.length === 1)).toBe(true);
  expect([...new Set(shown.map((levels) => levels[0]))]).toEqual(LEVELS);
  // The menu leaves the end of the transcript in view rather than cover it.
  for (const view of views) expect(view.grid.map((row) => row.trimEnd())).toContain(kept);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("Tab opens /effort's running column, as Tab opens /model's: ↑↓ previews a level, Tab completes it, and Enter applies it", async () => {
  const current = await launch();
  const { session } = current;
  // Tab on a partial command completes it and opens the column.
  await session.sendLiteral("/eff");
  await session.sendKeys("Tab");
  await session.waitForText("xhigh", 5_000);
  await press(session, "Down");
  await press(session, "Down");
  await session.waitForText("auto · thinker · medium", 5_000);
  await session.sendKeys("Enter");
  await session.waitForText("Reasoning effort set to medium for acme/thinker", 5_000);
  expect(savedEffort(current)).toBe("medium");

  // Tab on the whole command opens it on the level in use; typing filters
  // it, Tab writes the highlighted level out, and Enter applies it.
  await session.sendLiteral("/effort");
  await session.sendKeys("Tab");
  await session.waitForText("xhigh", 5_000);
  await session.sendLiteral("x");
  await session.waitForPane((pane) => /^┃ \/effort x$/m.test(pane), 5_000);
  await session.sendKeys("Tab");
  await session.waitForPane((pane) => /^┃ \/effort xhigh$/m.test(pane), 5_000);
  await session.sendKeys("Enter");
  await session.waitForText("Reasoning effort set to xhigh for acme/thinker", 5_000);
  expect(savedEffort(current)).toBe("xhigh");

  // A level with no match runs as the command, which names the levels.
  await session.sendText("/effort tur");
  await session.waitForText("effort: tur is not available for acme/thinker; levels: default, low", 5_000);
  expect(savedEffort(current)).toBe("xhigh");

  // /model keeps its own effort column after the model.
  await session.sendLiteral("/model");
  await session.sendKeys("Tab");
  await session.waitForText("acme/plain", 5_000);
  await session.sendKeys("Enter");
  await session.waitForPane((pane) => /^┃ \/model acme\/thinker$/m.test(pane) && pane.includes("xhigh"), 5_000);
  await session.sendKeys("Escape");
  await session.sendKeys("C-u");
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);

  const views = columnViews(current, "column");
  expect(views[0]).toMatchObject({ composer: "┃ /effort", levels: LEVELS });
  // ↓ moved the preview in the status line with the highlight.
  expect(views.some((view) => view.status === "auto · thinker · medium" && view.levels.length === LEVELS.length)).toBe(true);
  expect(views.some((view) => view.composer === "┃ /effort x" && view.levels.join() === "xhigh")).toBe(true);
  expect(views.some((view) => view.composer === "┃ /effort xhigh" && view.levels.join() === "xhigh")).toBe(true);
  expect(highlightsAfter(current, ARROW).slice(0, 2)).toEqual(["low", "medium"]);
  // Tab on `/eff` starts at the first level; Tab on `/effort` at the one in use.
  const [partial, whole] = highlightsAfter(current, TAB);
  expect(partial).toBe("default");
  expect(whole).toBe("medium");
  expect(menuViews(current, "column-menu")).toEqual([]);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("a model without levels opens no /effort column, and Enter says why", async () => {
  const current = await launch({ model: PLAIN_MODEL });
  const { session } = current;
  await session.sendLiteral("/effort");
  await session.sendKeys("Tab");
  await session.waitForPane((pane) => /^┃ \/effort$/m.test(pane), 5_000);
  await session.sendKeys("Enter");
  await session.waitForText("acme/plain has no levels to choose from", 5_000);
  expect(savedEffort(current)).toBeUndefined();
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
  expect(columnViews(current, "plain-column")).toEqual([]);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("Ctrl+T steps from default through the model's levels and back to default, and the next request carries the one in use", async () => {
  const current = await launch();
  const { session, gateway } = current;
  // Over the open /effort menu, Ctrl+T closes it and steps from the level in
  // use, here from default to the lowest, whatever the menu highlights.
  await session.sendText("/effort");
  await waitForEffortMenu(current);
  await press(session, "Up");
  await session.sendKeys("C-t");
  await session.waitForPane((pane) => !menuShown(pane, "Effort") && pane.includes("auto · thinker · low"), 5_000);
  expect(savedEffort(current)).toBe("low");

  // The status line names each level, and the draft stays as typed. After
  // the highest level comes default, which the status line leaves out.
  await session.sendLiteral("keep this draft");
  for (const level of ["medium", "high", "xhigh", "default", "low", "medium"]) {
    await session.sendKeys("C-t");
    if (level === "default") {
      await session.waitForPane((pane) => /^auto · thinker *$/m.test(pane), 5_000);
      expect(savedEffort(current)).toBe("auto");
    } else {
      await session.waitForText(`auto · thinker · ${level}`, 5_000);
      expect(savedEffort(current)).toBe(level);
    }
  }
  const pane = await session.capturePane();
  expect(pane).toMatch(/^┃ keep this draft$/m);
  // The shortcut writes nothing to the transcript.
  expect(pane).not.toContain("Reasoning effort");

  await session.sendKeys("Enter");
  await session.waitForReplyAndTurnEnd("ANSWER", 10_000);
  await session.waitForComposer(10_000);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);

  const sent = gateway.requests
    .filter((request) => request.body.includes("keep this draft"))
    .map((request) => JSON.parse(request.body) as { reasoning?: string })[0];
  expect(sent?.reasoning).toBe("medium");
  // Only the /effort command opened the menu, before any level was chosen.
  const views = menuViews(current, "cycle");
  expect(views.length).toBeGreaterThan(0);
  expect(views.every((view) => view.menu.current === "default")).toBe(true);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("Ctrl+T on a model without levels says why and saves nothing", async () => {
  const current = await launch({ model: PLAIN_MODEL });
  const { session } = current;
  await session.sendLiteral("keep this draft");
  await session.sendKeys("C-t");
  await session.waitForText("acme/plain has no levels to choose from", 5_000);
  expect(await session.capturePane()).toMatch(/^┃ keep this draft$/m);
  expect(savedEffort(current)).toBeUndefined();
  await session.sendKeys("C-u");
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
  expect(menuViews(current, "plain-cycle")).toEqual([]);
}, TIMEOUT);

/// A shell on a custom model connection (`fixtures/chat-completions.ts`)
/// whose model declares `levels`, recording every byte to a tape.
async function launchCustom(levels: Record<string, Record<string, unknown>>, settings: Record<string, unknown> = {}) {
  const f = configuredProvider();
  Object.assign((f.settings.providers.local.model_metadata as any)["local-model"], { reasoning_efforts: levels });
  Object.assign(f.settings, settings);
  f.save();
  const tape = join(f.home, "session.fxtape");
  const trace = join(f.home, "trace.log");
  const stderrPath = join(f.home, "stderr.log");
  const session = await TmuxSession.create({
    cwd: f.workspace,
    stderrPath,
    isolated: true,
    width: 80,
    height: 24,
    env: {
      ...f.env,
      FX_DISABLE_KEYCHAIN: "1",
      FX_PERMISSION_MODE: "auto",
      FX_RECORD: tape,
      FX_RECORD_INPUT: "1",
      FX_TRACE_LOG: trace,
      FX_TRACE_SCOPES: "input",
    },
  });
  await session.waitForComposer(10_000);
  return { f, session, tape, trace, stderrPath, root: f.home };
}

test.skipIf(!tmuxAvailable())("on a custom connection, /effort lists the levels the model's settings declare, in their order, and the request carries the chosen one's fields", async () => {
  const current = await launchCustom({ high: { reasoning_effort: "high" }, low: { reasoning_effort: "low" } });
  const { session, f } = current;
  try {
    await session.sendText("/effort");
    await waitForEffortMenu(current, 3);
    // default, high, low: Down twice reaches low.
    await press(session, "Down");
    await press(session, "Down");
    await session.sendKeys("Enter");
    await session.waitForText("Reasoning effort set to low for local-model", 5_000);
    await session.sendText("say hello");
    await session.waitForText("local reply", 10_000);
    await session.waitForComposer(10_000);
    expect(readFileSync(current.stderrPath, "utf8")).toBe("");
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(10_000)).toBe(true);
    const chat = f.requests.filter((request) => request.path === "/v1/chat/completions");
    expect(chat.map((request) => request.body.reasoning_effort)).toEqual(["low"]);
    const views = menuViews(current, "custom");
    expect(views[0]?.menu).toEqual({ count: 3, model: "local-model", levels: ["default", "high", "low"], current: "default" });
  } finally {
    await session.kill();
    f.close();
  }
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("/settings selects the level the model runs at for a saved effort it does not list, and Right steps on from it", async () => {
  const current = await launch({ settings: { effort: "max" } });
  const { session } = current;
  await session.waitForPane((pane) => /^auto · thinker · xhigh *$/m.test(pane), 5_000);
  await session.sendText("/settings");
  await session.waitForText("←→ change", 5_000);
  await session.sendLiteral("reason");
  await session.waitForText("Reasoning effort", 5_000);
  // xhigh is the last level, so Right wraps to default.
  await session.sendKeys("Right");
  const deadline = Date.now() + 5_000;
  while (savedEffort(current) === "max" && Date.now() < deadline) await Bun.sleep(25);
  expect(savedEffort(current)).toBe("auto");
  await session.sendKeys("Escape");
  await session.waitForComposer(5_000);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("a typed /model <id> <effort> saves the typed level even when it is the level the saved effort runs at", async () => {
  // acme/narrow lists low and high; acme/quick also offers Fast mode.
  const narrow = { ...catalog[0]!, id: "acme/narrow", released: 150, reasoning_options: [{ type: "effort", values: ["low", "high"] }] };
  const quick = { ...narrow, id: "acme/quick", released: 140, tags: ["reasoning", "tool-use", "fast"], pricing: { fast: { input: "0.1", output: "0.2" } } };
  for (const typed of [{ line: "/model acme/narrow high", fast: undefined }, { line: "/model acme/quick high fast", fast: true }]) {
    const current = await launch({ settings: { effort: "xhigh" }, catalog: [...catalog, narrow, quick] });
    const { session } = current;
    await session.waitForPane((pane) => /^auto · thinker · xhigh/m.test(pane), 5_000);
    await session.sendLiteral(typed.line);
    await session.waitForText(typed.line, 5_000);
    await session.sendKeys("Enter");
    const deadline = Date.now() + 5_000;
    while (savedEffort(current) === "xhigh" && Date.now() < deadline) await Bun.sleep(25);
    // The person named high, so high is saved, not the older xhigh.
    expect(savedEffort(current), typed.line).toBe("high");
    if (typed.fast) {
      const stored = JSON.parse(readFileSync(join(current.home, ".fx", "settings.json"), "utf8")) as { fast_mode?: boolean };
      expect(stored.fast_mode, typed.line).toBe(true);
    }
    expect(readFileSync(current.stderrPath, "utf8")).toBe("");
    await quit(current);
    shell = null;
  }
}, TIMEOUT * 2);

// acme/quick lists low and high and offers Fast mode, so a saved xhigh runs at high.
const quickFast = { ...catalog[0]!, id: "acme/quick", released: 140, tags: ["reasoning", "tool-use", "fast"], pricing: { fast: { input: "0.1", output: "0.2" } }, reasoning_options: [{ type: "effort", values: ["low", "high"] }] };
const quickCommand = "/model acme/quick";

/// The model step of a /model acme/quick pick, before Enter opens its levels.
function onQuickModelStep(pane: string): boolean {
  return composerContains(pane, quickCommand) && !pane.includes("default");
}

/// The effort step of a /model acme/quick pick: its levels show and the
/// composer names no level yet.
function onQuickEffortStep(pane: string): boolean {
  return pane.includes("default") && pane.includes("low") && pane.includes("high") && composerContains(pane, quickCommand) && !composerContains(pane, `${quickCommand} low`) && !composerContains(pane, `${quickCommand} high`);
}

/// The Fast step of a /model acme/quick pick at `level`, before a speed is written.
function onQuickFastStep(level: string): (pane: string) => boolean {
  return (pane) => pane.includes("normal") && pane.includes("fast") && composerContains(pane, `${quickCommand} ${level}`) && !composerContains(pane, `${quickCommand} ${level} fast`) && !composerContains(pane, `${quickCommand} ${level} normal`);
}

/// One key of a picker flow and the pane it must lead to before the next key.
type PickStep = { key: string; until: (pane: string) => boolean };

function savedFastMode(current: Shell): boolean | undefined {
  return (JSON.parse(readFileSync(join(current.home, ".fx", "settings.json"), "utf8")) as { fast_mode?: boolean }).fast_mode;
}

/// The Fast step starts on the session's normal speed, so each flow presses
/// Down there to choose fast.
/// Runs a /model acme/quick pick with a saved xhigh: types `typed` and waits
/// for `opened`, presses each step's key and waits for its pane, then presses
/// Enter on the Fast step. Returns the saved effort and Fast mode once the
/// footer shows `footerLevel`.
async function pickQuick(typed: string, opened: (pane: string) => boolean, steps: PickStep[], footerLevel: string): Promise<{ effort?: string; fast?: boolean }> {
  const current = await launch({ settings: { effort: "xhigh" }, catalog: [...catalog, quickFast] });
  const { session } = current;
  await session.waitForPane((pane) => /^auto · thinker · xhigh/m.test(pane), 5_000);
  await session.sendLiteral(typed);
  await session.waitForPane(opened, 5_000);
  for (const step of steps) {
    await session.sendKeys(step.key);
    await session.waitForPane(step.until, 5_000);
  }
  await session.sendKeys("Enter");
  await session.waitForPane((pane) => new RegExp(`^auto · quick · ${footerLevel}`, "m").test(pane), 5_000);
  await session.waitForComposer(5_000);
  const deadline = Date.now() + 5_000;
  while (savedFastMode(current) !== true && Date.now() < deadline) await Bun.sleep(25);
  const saved = { effort: savedEffort(current), fast: savedFastMode(current) };
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
  return saved;
}

test.skipIf(!tmuxAvailable())("Tab on the Fast step and Left back to the effort step keep the saved effort of an untouched /model pick", async () => {
  const flows: Array<{ name: string; steps: PickStep[] }> = [
    {
      name: "Tab on Fast",
      steps: [
        { key: "Enter", until: onQuickEffortStep },
        { key: "Enter", until: onQuickFastStep("high") },
        { key: "Down", until: onQuickFastStep("high") },
        { key: "Tab", until: (pane) => composerContains(pane, `${quickCommand} high fast`) },
      ],
    },
    {
      name: "Left from Fast",
      steps: [
        { key: "Enter", until: onQuickEffortStep },
        { key: "Enter", until: onQuickFastStep("high") },
        { key: "Left", until: onQuickEffortStep },
        { key: "Enter", until: onQuickFastStep("high") },
        { key: "Down", until: onQuickFastStep("high") },
      ],
    },
  ];
  for (const flow of flows) {
    // Nothing was typed, so the saved wish stays xhigh, and the Fast step's speed is saved.
    expect(await pickQuick(quickCommand, onQuickModelStep, flow.steps, "high"), flow.name).toEqual({ effort: "xhigh", fast: true });
  }
}, TIMEOUT * 2);

test.skipIf(!tmuxAvailable())("a typed or changed /model effort is saved through Tab and Left on the Fast step", async () => {
  const flows: Array<{ name: string; typed: string; opened: (pane: string) => boolean; steps: PickStep[]; level: string }> = [
    {
      name: "typed level, Tab on Fast",
      typed: `${quickCommand} high `,
      opened: onQuickFastStep("high"),
      steps: [
        { key: "Down", until: onQuickFastStep("high") },
        { key: "Tab", until: (pane) => composerContains(pane, `${quickCommand} high fast`) },
      ],
      level: "high",
    },
    {
      name: "typed level, Left from Fast",
      typed: `${quickCommand} high `,
      opened: onQuickFastStep("high"),
      steps: [
        { key: "Left", until: onQuickEffortStep },
        { key: "Enter", until: onQuickFastStep("high") },
        { key: "Down", until: onQuickFastStep("high") },
      ],
      level: "high",
    },
    {
      name: "Tab on the effort step, Tab on Fast",
      typed: quickCommand,
      opened: onQuickModelStep,
      steps: [
        { key: "Enter", until: onQuickEffortStep },
        { key: "Tab", until: (pane) => composerContains(pane, `${quickCommand} high`) && !pane.includes("normal") },
        { key: "Space", until: onQuickFastStep("high") },
        { key: "Down", until: onQuickFastStep("high") },
        { key: "Tab", until: (pane) => composerContains(pane, `${quickCommand} high fast`) },
      ],
      level: "high",
    },
    {
      name: "Left from Fast, then a lower level",
      typed: quickCommand,
      opened: onQuickModelStep,
      steps: [
        { key: "Enter", until: onQuickEffortStep },
        { key: "Enter", until: onQuickFastStep("high") },
        { key: "Left", until: onQuickEffortStep },
        // Up moves from high to low; the Fast step that Enter opens shows it.
        { key: "Up", until: onQuickEffortStep },
        { key: "Enter", until: onQuickFastStep("low") },
        { key: "Down", until: onQuickFastStep("low") },
      ],
      level: "low",
    },
  ];
  for (const flow of flows) {
    // The person named or moved to a level, so that level is saved, not the older xhigh.
    expect(await pickQuick(flow.typed, flow.opened, flow.steps, flow.level), flow.name).toEqual({ effort: flow.level, fast: true });
  }
}, TIMEOUT * 3);

test.skipIf(!tmuxAvailable())("picking a model with /model starts its effort step on the level it runs at, and Enter keeps the saved effort", async () => {
  // acme/narrow lists only low and high, so the saved xhigh runs at high.
  const narrow = { ...catalog[0]!, id: "acme/narrow", released: 150, reasoning_options: [{ type: "effort", values: ["low", "high"] }] };
  const current = await launch({ settings: { effort: "xhigh" }, catalog: [...catalog, narrow] });
  const { session, gateway } = current;
  await session.waitForPane((pane) => /^auto · thinker · xhigh *$/m.test(pane), 5_000);
  await session.sendLiteral("/model acme/narrow");
  await session.waitForText("acme/narrow", 5_000);
  await session.sendKeys("Enter");
  // The effort step shows the levels and starts on high, not default.
  await session.waitForPane((pane) => pane.includes("default") && pane.includes("low") && pane.includes("high"), 5_000);
  await session.sendKeys("Enter");
  await session.waitForPane((pane) => /^auto · narrow · high *$/m.test(pane), 5_000);
  await session.waitForComposer(5_000);
  // The saved wish stays xhigh, for the models that offer it.
  expect(savedEffort(current)).toBe("xhigh");
  await session.sendText("question on narrow");
  await session.waitForPane(() => gateway.requests.some((request) => request.body.includes("question on narrow")), 10_000);
  await session.waitForComposer(10_000);
  const sent = gateway.requests.find((request) => request.body.includes("question on narrow"))!;
  expect(JSON.parse(sent.body).reasoning).toBe("high");
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("a saved effort the model does not list shows the level the model runs at, goes out with every message, and prints no notice", async () => {
  // The catalog lists low to xhigh for the model, like Gemini 4 Neon, and the
  // saved effort is max, as for a model that offers it.
  const current = await launch({ settings: { effort: "max" } });
  const { session, gateway } = current;
  await session.waitForPane((pane) => /^auto · thinker · xhigh *$/m.test(pane), 5_000);
  for (const prompt of ["first question", "second question"]) {
    await session.sendText(prompt);
    await session.waitForPane(() => gateway.requests.some((request) => request.body.includes(prompt)), 10_000);
    await session.waitForComposer(10_000);
  }
  const chat = gateway.requests.filter((request) => request.body.includes("question"));
  expect(chat).toHaveLength(2);
  expect(chat.map((request) => JSON.parse(request.body).reasoning)).toEqual(["xhigh", "xhigh"]);
  // The turn context names the level the requests use, not the saved one.
  for (const request of chat) {
    expect(request.body).toContain("effort: xhigh");
    expect(request.body).not.toContain("effort: max");
  }
  const scrollback = await session.captureFullScrollback();
  expect(scrollback).not.toContain("is not available for");
  // The saved wish stays max, for the models that offer it.
  expect(savedEffort(current)).toBe("max");
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("on a custom connection, an effort the model does not declare runs at the declared level it fits to, and no message prints a notice", async () => {
  const current = await launchCustom({ low: { reasoning_effort: "low" } }, { effort: "xhigh" });
  const { session, f } = current;
  try {
    for (const prompt of ["first question", "second question"]) {
      await session.sendText(prompt);
      await session.waitForPane(() => f.requests.some((request) => JSON.stringify(request.body ?? {}).includes(prompt)), 10_000);
      await session.waitForComposer(10_000);
    }
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).not.toContain("is not available for");
    expect(readFileSync(current.stderrPath, "utf8")).toBe("");
    // low is the highest declared level at or below xhigh.
    const chat = f.requests.filter((request) => request.path === "/v1/chat/completions");
    expect(chat).toHaveLength(2);
    expect(chat.map((request) => request.body.reasoning_effort)).toEqual(["low", "low"]);
  } finally {
    await session.kill();
    f.close();
  }
}, TIMEOUT);

// Other menus hold the composer as their query too: Help, Settings, the
// session list, the MCP list, the command skills menu, and the model picker.
// Under each, the composer text is only that query.

/// Waits for the catalog that Enter opens after "/help". The command menu
/// that typing "/help" opens shows its own "commands" title, so wait for the
/// catalog's own footer.
async function waitForHelpCatalog(session: TmuxSession): Promise<void> {
  await session.waitForPane((pane) => pane.includes("tab category"), 5_000);
}

test.skipIf(!tmuxAvailable())("in the /help menu, a pasted image path stays query text and the next prompt carries no image", async () => {
  const current = await launch();
  const { session, gateway } = current;
  const image = join(current.root, "workspace", "secret.png");
  writeFileSync(image, Buffer.from(ONE_PIXEL_PNG, "base64"));
  await session.sendText("/help");
  await waitForHelpCatalog(session);
  await bracketPaste(session, image);
  await session.waitForPane((pane) => pane.includes("secret.png") && !pane.includes("[Image 1]"), 5_000);
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !helpMenuShown(pane) && /^┃ *$/m.test(pane), 5_000);
  await session.sendText("hello");
  await session.waitForText("ANSWER", 10_000);
  await session.waitForComposer(10_000);
  const chats = gateway.requests.filter((request) => request.body.includes("\"prompt\""));
  expect(chats.some((request) => request.body.includes("hello"))).toBe(true);
  expect(chats.every((request) => userImages(request.body) === 0)).toBe(true);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("in the /help menu, Space after a model name switches no model", async () => {
  const current = await launch();
  const { session } = current;
  await session.sendText("/help");
  await waitForHelpCatalog(session);
  await session.sendLiteral(`/model ${PLAIN_MODEL}`);
  await session.waitForPane((pane) => pane.includes(`┃ /model ${PLAIN_MODEL}`), 5_000);
  await session.sendLiteral(" x");
  await session.waitForPane((pane) => pane.includes(`┃ /model ${PLAIN_MODEL} x`) && helpMenuShown(pane), 5_000);
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !helpMenuShown(pane), 5_000);
  const pane = await session.capturePane();
  expect(pane).not.toContain("Switched to");
  expect(pane).toMatch(/^auto · thinker/m);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("in the /help menu, a pasted $skill opens no skill list, so one Esc closes the menu", async () => {
  const current = await launch({
    prepare: (workspace) => {
      const dir = join(workspace, ".agents", "skills", "demo");
      mkdirSync(dir, { recursive: true });
      writeFileSync(join(dir, "SKILL.md"), "---\nname: demo\ndescription: A skill for the menu test\n---\n\nbody\n");
    },
  });
  const { session } = current;
  await session.sendText("/help");
  await waitForHelpCatalog(session);
  await bracketPaste(session, "$demo");
  await session.waitForPane((pane) => helpMenuShown(pane) && /^┃ \$demo$/m.test(pane), 5_000);
  await session.sendKeys("Escape");
  // No skill list waits under the menu to show once it closes.
  await session.waitForPane((pane) => !helpMenuShown(pane) && catalogMenuItemCount(pane.split("\n"), "Skills") === null && /^┃ *$/m.test(pane), 5_000);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("a failed prompt that fx gives back closes the open model list and stays in the composer", async () => {
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  let attempts = 0;
  const current = await launch({
    respond: (body) => {
      if (!body.includes("first question")) return fakeGatewayFinalText("ANSWER");
      attempts += 1;
      // A dropped stream, which fx resends, then a reply no retry can fix.
      if (attempts === 1) return held.then(() => new Response("", { headers: { "content-type": "text/event-stream" } }));
      return new Response(`data: ${"[".repeat(300)}${"]".repeat(300)}\n\n`, { headers: { "content-type": "text/event-stream" } });
    },
  });
  const { session } = current;
  await session.sendText("first question");
  await session.waitForText("Working", 10_000);
  await session.sendKeys("C-p");
  await session.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "Models") !== null, 5_000);
  await session.sendLiteral("pla");
  await session.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "Models") === 1 && /^┃ pla$/m.test(pane), 5_000);
  release();
  const restored = await session.waitForPane((pane) => lastComposerLine(pane) === "┃ first question" && catalogMenuItemCount(pane.split("\n"), "Models") === null, 20_000);
  expect(lastComposerLine(restored)).toBe("┃ first question");
  expect(attempts).toBe(2);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await session.sendKeys("C-u");
  await quit(current);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("B1881 E1: a failed prompt that fx gives back closes the open agents menu and stays in the composer", async () => {
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  let attempts = 0;
  const current = await launch({
    args: "--instances 2",
    respond: (body) => {
      if (!body.includes("first question")) return fakeGatewayFinalText("ANSWER");
      attempts += 1;
      // A dropped stream, which fx resends, then a reply no retry can fix.
      if (attempts === 1) return held.then(() => new Response("", { headers: { "content-type": "text/event-stream" } }));
      return new Response(`data: ${"[".repeat(300)}${"]".repeat(300)}\n\n`, { headers: { "content-type": "text/event-stream" } });
    },
  });
  const { session } = current;
  await session.sendText("first question");
  await session.waitForText("Working", 10_000);
  await session.sendHexBytes(["18"]);
  await session.waitForPane((pane) => menuShown(pane, "Agents", 2), 5_000);
  await session.sendLiteral("pro");
  await session.waitForPane((pane) => menuShown(pane, "Agents") && /^┃ pro$/m.test(pane), 5_000);
  release();
  const restored = await session.waitForPane((pane) => lastComposerLine(pane) === "┃ first question" && !menuShown(pane, "Agents"), 20_000);
  expect(lastComposerLine(restored)).toBe("┃ first question");
  expect(attempts).toBe(2);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await session.sendKeys("C-u");
  await quit(current);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("a failed prompt that fx gives back closes the open help menu instead of becoming its query", async () => {
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  let attempts = 0;
  const current = await launch({
    respond: (body) => {
      if (!body.includes("first question")) return fakeGatewayFinalText("ANSWER");
      attempts += 1;
      // A dropped stream, which fx resends, then a reply no retry can fix.
      if (attempts === 1) return held.then(() => new Response("", { headers: { "content-type": "text/event-stream" } }));
      return new Response(`data: ${"[".repeat(300)}${"]".repeat(300)}\n\n`, { headers: { "content-type": "text/event-stream" } });
    },
  });
  const { session } = current;
  await session.sendText("first question");
  await session.waitForText("Working", 10_000);
  await session.sendText("/help");
  await session.waitForPane((pane) => helpMenuShown(pane) && /^┃ *$/m.test(pane), 5_000);
  release();
  const restored = await session.waitForPane((pane) => lastComposerLine(pane) === "┃ first question" && !helpMenuShown(pane), 20_000);
  expect(lastComposerLine(restored)).toBe("┃ first question");
  expect(attempts).toBe(2);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await session.sendKeys("C-u");
  await quit(current);
  expect(readFileSync(current.trace, "utf8")).toContain("menu closed and its query cleared reason=prompt_given_back menu=help query_bytes=0");
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("in the agent list, Space after a model name switches no model", async () => {
  const current = await launch();
  const { session } = current;
  await session.sendText("/agents");
  await session.waitForPane((pane) => menuShown(pane, "Agents"), 5_000);
  await session.sendLiteral(`/model ${PLAIN_MODEL}`);
  await session.waitForPane((pane) => pane.includes(`┃ /model ${PLAIN_MODEL}`), 5_000);
  await session.sendLiteral(" x");
  await session.waitForPane((pane) => pane.includes(`┃ /model ${PLAIN_MODEL} x`) && menuShown(pane, "Agents"), 5_000);
  // The first Esc clears the search, the second closes the list.
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => menuShown(pane, "Agents") && /^┃ *$/m.test(pane), 5_000);
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !menuShown(pane, "Agents"), 5_000);
  const pane = await session.capturePane();
  expect(pane).not.toContain("Switched to");
  expect(pane).toMatch(/^auto · thinker/m);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("in the agent list, a typed $skill opens no skill list, so none shows once the list closes", async () => {
  const current = await launch({
    prepare: (workspace) => {
      const dir = join(workspace, ".agents", "skills", "demo");
      mkdirSync(dir, { recursive: true });
      writeFileSync(join(dir, "SKILL.md"), "---\nname: demo\ndescription: A skill for the menu test\n---\n\nbody\n");
    },
  });
  const { session } = current;
  await session.sendText("/agents");
  await session.waitForPane((pane) => menuShown(pane, "Agents"), 5_000);
  await session.sendLiteral("$demo");
  await session.waitForPane((pane) => menuShown(pane, "Agents") && /^┃ \$demo$/m.test(pane), 5_000);
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => menuShown(pane, "Agents") && /^┃ *$/m.test(pane), 5_000);
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !menuShown(pane, "Agents") && /^┃ *$/m.test(pane), 5_000);
  expect(catalogMenuItemCount((await session.capturePane()).split("\n"), "Skills")).toBeNull();
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("a failed prompt that fx gives back closes the open agent list instead of becoming its search", async () => {
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  let attempts = 0;
  const current = await launch({
    respond: (body) => {
      if (!body.includes("first question")) return fakeGatewayFinalText("ANSWER");
      attempts += 1;
      // A dropped stream, which fx resends, then a reply no retry can fix.
      if (attempts === 1) return held.then(() => new Response("", { headers: { "content-type": "text/event-stream" } }));
      return new Response(`data: ${"[".repeat(300)}${"]".repeat(300)}\n\n`, { headers: { "content-type": "text/event-stream" } });
    },
  });
  const { session } = current;
  await session.sendText("first question");
  await session.waitForText("Working", 10_000);
  await session.sendText("/agents");
  await session.waitForPane((pane) => menuShown(pane, "Agents") && /^┃ *$/m.test(pane), 5_000);
  release();
  const restored = await session.waitForPane((pane) => lastComposerLine(pane) === "┃ first question" && !menuShown(pane, "Agents"), 20_000);
  expect(lastComposerLine(restored)).toBe("┃ first question");
  expect(attempts).toBe(2);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await session.sendKeys("C-u");
  await quit(current);
}, TIMEOUT);

function outOfCredits(): Response {
  return new Response(JSON.stringify({
    error: { code: "credit_card_required", message: "Buy credits to use AI Gateway." },
  }), { status: 402, headers: { "content-type": "application/json" } });
}

/// Sends `prompt`, types `draft` while its turn runs, then lets the turn run
/// out of credits once `release` is called and picks the card's "Switch to
/// another model", which lends the composer to the model picker.
async function openCardModelPicker(session: TmuxSession, prompt: string, draft: string, release: () => void): Promise<void> {
  await session.sendText(prompt);
  await session.waitForText("Working", 10_000);
  await session.sendLiteral(draft);
  await session.waitForPane((pane) => pane.includes(`┃ ${draft}`), 5_000);
  release();
  const card = await session.waitForPane(
    (pane) => pane.includes("Out of credits. What should fx do?") && pane.includes("Switch to another model"),
    20_000,
  );
  const digit = card.split("\n").find((line) => line.includes("Switch to another model"))?.match(/([1-9])/)?.[1];
  expect(digit).toBeDefined();
  await session.sendKeys(digit!);
  await session.waitForPane((pane) => /^┃ \/model *$/m.test(pane), 10_000);
}

test.skipIf(!tmuxAvailable())("Ctrl+X over a card's model picker gives the draft back, so it is in the composer when the agent list closes", async () => {
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  const current = await launch({
    args: "--instances 2",
    respond: (body) => body.includes("quota question") ? held.then(outOfCredits) : fakeGatewayFinalText("ANSWER"),
  });
  const { session } = current;
  await openCardModelPicker(session, "quota question", "KEEP MY DRAFT", release);
  await session.sendKeys("C-x");
  // The list's search box starts empty and lists both instances.
  await session.waitForPane((pane) => menuShown(pane, "Agents", 2) && /^┃ *$/m.test(pane), 5_000);
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !menuShown(pane, "Agents") && /^┃ KEEP MY DRAFT$/m.test(pane), 5_000);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("Enter on a pasted /model <id> <effort> in a card's model picker switches the model and gives the draft back", async () => {
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  let attempts = 0;
  const current = await launch({
    respond: (body) => {
      if (!body.includes("quota question")) return fakeGatewayFinalText("ANSWER");
      attempts += 1;
      // The first attempt runs out of credits; the one the switch resends
      // is answered.
      return attempts === 1 ? held.then(outOfCredits) : fakeGatewayFinalText("ANSWER");
    },
  });
  const { session } = current;
  await openCardModelPicker(session, "quota question", "KEEP MY DRAFT", release);
  await session.pasteText(`${MODEL} high`);
  await session.waitForPane((pane) => pane.includes(`┃ /model ${MODEL} high`), 5_000);
  await session.sendKeys("Enter");
  await session.waitForPane((pane) => pane.includes(`Switched to ${MODEL}`) && /^┃ KEEP MY DRAFT$/m.test(pane), 10_000);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
}, TIMEOUT);

/// The skill whose row the `$s1` list shows. Only a row of the list holds
/// its name on its own; the composer's dim hint joins it to `run $`.
const DOLLAR_SKILL = "s1r-skill";

/// Whether `pane` shows the composer holding exactly `run $s1`, with or
/// without the hint that completes it.
function holdsDollarDraft(pane: string): boolean {
  const line = lastComposerLine(pane);
  return line === "┃ run $s1" || line === `┃ run $${DOLLAR_SKILL}`;
}

/// Whether `pane` shows the `$` list, the one with a row for `DOLLAR_SKILL`.
function showsDollarList(pane: string): boolean {
  return pane.split("\n").some((line) => line.trim() === DOLLAR_SKILL || line.trim().startsWith(`${DOLLAR_SKILL} `));
}

test.skipIf(!tmuxAvailable())("a card's model picker closed over a $ draft gives the draft back with its $ list, unless Esc hid the list first", async () => {
  let gate = Promise.resolve();
  let asked = 0;
  let reads = 0;
  const current = await launch({
    prepare: (workspace) => {
      const dir = join(workspace, ".agents", "skills", DOLLAR_SKILL);
      mkdirSync(dir, { recursive: true });
      writeFileSync(join(dir, "SKILL.md"), `---\nname: ${DOLLAR_SKILL}\ndescription: A skill for the menu test\n---\n\nbody\n`);
      writeFileSync(join(workspace, "notes.txt"), "notes\n");
    },
    respond: (body) => {
      if (!body.includes("quota question")) return fakeGatewayFinalText("ANSWER");
      // Each turn reads a file first, so it did work and keeps its prompt:
      // only the person's draft comes back from the picker.
      if (reads === asked) {
        reads += 1;
        return fakeGatewayToolCall(`quota_read_${reads}`, "read_file", { path: "notes.txt" });
      }
      asked += 1;
      return gate.then(outOfCredits);
    },
  });
  const { session } = current;
  const cases = [
    { close: "Escape", hideFirst: false },
    { close: "C-c", hideFirst: false },
    { close: "Escape", hideFirst: true },
  ];
  for (const [index, { close, hideFirst }] of cases.entries()) {
    let release!: () => void;
    gate = new Promise<void>((resolve) => { release = resolve; });
    await session.sendText(`quota question ${index}`);
    await session.waitForPane(() => asked === index + 1, 10_000);
    await session.sendLiteral("run $s1");
    await session.waitForPane((pane) => holdsDollarDraft(pane) && showsDollarList(pane), 5_000);
    if (hideFirst) {
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => holdsDollarDraft(pane) && !showsDollarList(pane), 5_000);
    }
    release();
    const card = await session.waitForPane((pane) => pane.includes("Out of credits. What should fx do?") && pane.includes("Switch to another model"), 20_000);
    const digit = card.split("\n").find((line) => line.includes("Switch to another model"))?.match(/([1-9])/)?.[1];
    expect(digit).toBeDefined();
    await session.sendKeys(digit!);
    await session.waitForPane((pane) => /^┃ \/model *$/m.test(pane), 10_000);
    await session.sendKeys(close);
    const back = await session.waitForPane((pane) => holdsDollarDraft(pane) && !/^┃ \/model/m.test(pane), 5_000);
    if (hideFirst) {
      // The list stays hidden until the next edit.
      expect({ close, hideFirst, listed: showsDollarList(back) }).toEqual({ close, hideFirst, listed: false });
      await session.sendLiteral("r");
      await session.waitForPane((pane) => /^┃ run \$s1r/.test(lastComposerLine(pane) ?? "") && showsDollarList(pane), 5_000);
    } else {
      const listed = await session.waitForPane((pane) => holdsDollarDraft(pane) && showsDollarList(pane), 5_000).then(() => true, () => false);
      const composer = lastComposerLine(await session.capturePane());
      expect({ close, hideFirst, listed, composer }).toEqual({ close, hideFirst, listed: true, composer: "┃ run $s1" });
    }
    await session.sendKeys("C-u");
    await session.waitForComposer(5_000);
  }
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
}, TIMEOUT);

/// The menus whose query box is the composer, each with the command that
/// opens it and what shows while it is open. `/effort` and `/usage` have
/// their own tests.
const COMPOSER_MENUS: { menu: string; open: string; shown: (pane: string) => boolean }[] = [
  { menu: "help", open: "/help", shown: (pane) => helpMenuShown(pane) },
  { menu: "settings", open: "/settings", shown: (pane) => pane.includes("←→ change") },
  { menu: "model", open: "/model", shown: (pane) => catalogMenuItemCount(pane.split("\n"), "Models") !== null },
  { menu: "skills", open: "/skills", shown: (pane) => catalogMenuItemCount(pane.split("\n"), "Skills") !== null },
  { menu: "sessions", open: "/resume", shown: (pane) => menuShown(pane, "Sessions") },
  { menu: "mcp", open: "/mcp", shown: (pane) => catalogMenuShown(pane, "MCP servers") },
];

/// A demo skill for `/skills`, and a project MCP server for `/mcp` that
/// waits for approval, so it never starts.
function prepareComposerMenus(workspace: string): void {
  const dir = join(workspace, ".agents", "skills", "demo");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "SKILL.md"), "---\nname: demo\ndescription: A skill for the menu test\n---\n\nbody\n");
  writeFileSync(join(workspace, ".mcp.json"), JSON.stringify({ mcpServers: { proj: { command: "node", args: ["proj.js"] } } }));
}

test.skipIf(!tmuxAvailable())("Ctrl+C closes each menu that borrows the composer and clears its query, and a later Ctrl+C still arms the exit", async () => {
  const current = await launch({ prepare: prepareComposerMenus });
  const { session } = current;
  // A saved turn gives /resume a session to list.
  await session.sendText("hello");
  await session.waitForText("ANSWER", 10_000);
  await session.waitForComposer(10_000);
  for (const { menu, open, shown } of COMPOSER_MENUS) {
    await session.sendText(open);
    await session.waitForPane(shown, 10_000);
    await session.sendLiteral("zq");
    await session.waitForPane((pane) => shown(pane) && /^┃ zq$/m.test(pane), 5_000);
    await session.sendKeys("C-c");
    try {
      await session.waitForPane((pane) => !shown(pane) && /^┃ *$/m.test(pane), 5_000);
    } catch (error) {
      throw new Error(`Ctrl+C left the ${menu} menu open:\n${await session.capturePane()}`, { cause: error });
    }
    expect(await session.capturePane()).not.toContain("press ctrl+c again to exit");
    expect(session.isAlive()).toBe(true);
  }
  // With no menu open, Ctrl+C arms the exit as before, and Ctrl+D on the
  // empty composer exits.
  await session.sendKeys("C-c");
  await session.waitForText("press ctrl+c again to exit", 5_000);
  await session.sendKeys("C-d");
  expect(await session.waitForSessionEnd(10_000)).toBe(true);
  current.gateway.stop();
  shell = null;
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  const trace = readFileSync(current.trace, "utf8");
  for (const { menu } of COMPOSER_MENUS) {
    expect(trace).toContain(`menu closed and its query cleared reason=ctrl_c menu=${menu} query_bytes=2`);
  }
  expect(trace).not.toContain("draft cleared reason=ctrl_c");
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("Ctrl+D on an empty query closes each menu that borrows the composer instead of exiting fx", async () => {
  const current = await launch({ prepare: prepareComposerMenus });
  const { session } = current;
  await session.sendText("hello");
  await session.waitForText("ANSWER", 10_000);
  await session.waitForComposer(10_000);
  for (const { menu, open, shown } of COMPOSER_MENUS) {
    await session.sendText(open);
    await session.waitForPane(shown, 10_000);
    await session.sendKeys("C-d");
    try {
      await session.waitForPane((pane) => !shown(pane) && /^┃ *$/m.test(pane), 5_000);
    } catch (error) {
      throw new Error(`Ctrl+D did not close the ${menu} menu (alive=${session.isAlive()}):\n${await session.capturePane()}`, { cause: error });
    }
    expect(session.isAlive()).toBe(true);
  }
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
  const trace = readFileSync(current.trace, "utf8");
  for (const { menu } of COMPOSER_MENUS) {
    expect(trace).toContain(`menu closed and its query cleared reason=ctrl_d menu=${menu} query_bytes=0`);
  }
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("Right on /provider codex opens no picker under /effort, /help, and the Ctrl+X agent list", async () => {
  {
    const current = await launch();
    const { session } = current;
    for (const { open, shown } of [
      { open: "/effort", shown: (pane: string) => pane.includes("↑↓ move") },
      { open: "/help", shown: (pane: string) => helpMenuShown(pane) },
    ]) {
      await session.sendText(open);
      await session.waitForPane(shown, 5_000);
      await session.sendLiteral("/provider codex");
      await session.waitForPane((pane) => shown(pane) && /^┃ \/provider codex$/m.test(pane), 5_000);
      await session.sendKeys("Right");
      await session.sendLiteral("!");
      const kept = await session.waitForPane(
        (pane) => shown(pane) && /^┃ \/provider codex!$/m.test(pane),
        5_000,
      );
      expect(kept).not.toContain("Switched");
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !shown(pane) && /^┃ *$/m.test(pane), 5_000);
    }
    expect(readFileSync(current.stderrPath, "utf8")).toBe("");
    await quit(current);
  }
  {
    const current = await launch({ args: "--instances 2" });
    const { session } = current;
    await session.sendHexBytes(["18"]);
    await session.waitForPane((pane) => menuShown(pane, "Agents", 2), 5_000);
    await session.sendLiteral("/provider codex");
    await session.waitForPane((pane) => menuShown(pane, "Agents") && /^┃ \/provider codex$/m.test(pane), 5_000);
    await session.sendKeys("Right");
    await session.sendLiteral("!");
    const kept = await session.waitForPane(
      (pane) => menuShown(pane, "Agents") && /^┃ \/provider codex!$/m.test(pane),
      5_000,
    );
    expect(kept).not.toContain("Switched");
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => menuShown(pane, "Agents") && /^┃ *$/m.test(pane), 5_000);
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !menuShown(pane, "Agents") && /^┃ *$/m.test(pane), 5_000);
    expect(readFileSync(current.stderrPath, "utf8")).toBe("");
    await quit(current);
  }
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("/mcp filter stays literal on inline slash text, Tab, and @file queries", async () => {
  const current = await launch({
    prepare: (workspace) => {
      prepareComposerMenus(workspace);
      writeFileSync(join(workspace, "mcp-filter-note.txt"), "hello\n");
    },
  });
  const { session } = current;
  const composerLine = (pane: string) => pane.split("\n").find((line) => line.startsWith("┃")) ?? "";
  await session.sendText("/mcp");
  await session.waitForPane((pane) => catalogMenuShown(pane, "MCP servers"), 10_000);
  await session.sendLiteral("explain /he");
  const typed = await session.waitForPane(
    (pane) => catalogMenuShown(pane, "MCP servers") && /^┃ explain \/he$/m.test(pane),
    5_000,
  );
  expect(composerLine(typed)).toBe("┃ explain /he");

  await session.sendKeys("Tab");
  await session.sendLiteral("!");
  const afterExplainTab = await session.waitForPane(
    (pane) => catalogMenuShown(pane, "MCP servers") && /^┃ explain \/he!$/m.test(pane),
    5_000,
  );
  expect(composerLine(afterExplainTab)).toBe("┃ explain /he!");

  await session.sendKeys("C-u");
  await session.waitForPane((pane) => catalogMenuShown(pane, "MCP servers") && /^┃ *$/m.test(pane), 5_000);
  await session.sendLiteral("/he");
  await session.waitForPane((pane) => catalogMenuShown(pane, "MCP servers") && /^┃ \/he$/m.test(pane), 5_000);
  await session.sendKeys("Tab");
  await session.sendLiteral("!");
  const afterSlashTab = await session.waitForPane(
    (pane) => catalogMenuShown(pane, "MCP servers") && /^┃ \/he!$/m.test(pane),
    5_000,
  );
  expect(composerLine(afterSlashTab)).toBe("┃ /he!");

  await session.sendKeys("C-u");
  await session.waitForPane((pane) => catalogMenuShown(pane, "MCP servers") && /^┃ *$/m.test(pane), 5_000);
  await session.sendLiteral("@mcp-filter");
  const afterAt = await session.waitForPane(
    (pane) => catalogMenuShown(pane, "MCP servers") && /^┃ @mcp-filter$/m.test(pane),
    5_000,
  );
  expect(afterAt).not.toContain("mcp-filter-note.txt");
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !catalogMenuShown(pane, "MCP servers") && /^┃ *$/m.test(pane), 5_000);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
  const trace = readFileSync(current.trace, "utf8");
  expect(trace).toContain("tab ignored reason=mcp_menu_active");
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("/help and /settings ignore Shift+Enter and Alt+Enter instead of adding newlines to the filter", async () => {
  const current = await launch();
  const { session } = current;
  const toHex = (seq: string) => Array.from(Buffer.from(seq), (b) => b.toString(16).padStart(2, "0"));
  const shiftEnter = toHex("\x1b[13;2u");
  const altEnter = toHex("\x1b\r");
  const cmdR = toHex("\x1b[114;9u");
  const ctrlP = toHex("\x10");
  const composerLines = (pane: string) => pane.split("\n").filter((line) => line.startsWith("┃"));

  for (const { menu, open, shown } of [
    { menu: "help", open: "/help", shown: (pane: string) => helpMenuShown(pane) },
    { menu: "settings", open: "/settings", shown: (pane: string) => pane.includes("←→ change") },
  ]) {
    await session.sendText(open);
    await session.waitForPane(shown, 5_000);
    await session.sendLiteral("abc");
    await session.waitForPane((pane) => shown(pane) && /^┃ abc$/m.test(pane), 5_000);
    await session.sendHexBytes(shiftEnter);
    await session.sendHexBytes(altEnter);
    await session.sendHexBytes(cmdR);
    await session.sendHexBytes(ctrlP);
    await session.sendLiteral("d");
    const after = await session.waitForPane(
      (pane) => shown(pane) && /^┃ .*d$/m.test(pane),
      5_000,
    );
    expect(composerLines(after), `menu=${menu}\n${after}`).toEqual(["┃ abcd"]);
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !shown(pane) && /^┃ *$/m.test(pane), 5_000);
  }

  await session.sendText("/effort");
  await waitForEffortMenu(current);
  await session.sendKeys("Tab");
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !menuShown(pane, "Effort") && /^┃ *$/m.test(pane), 5_000);

  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);
  const trace = readFileSync(current.trace, "utf8");
  expect(trace).toContain("insert_newline ignored reason=help_menu_active");
  expect(trace).toContain("insert_newline ignored reason=settings_menu_active");
  expect(trace).toContain("open_all_sessions ignored reason=help_menu_active");
  expect(trace).toContain("open_all_sessions ignored reason=settings_menu_active");
  expect(trace).toContain("open_model_catalog ignored reason=help_menu_active");
  expect(trace).toContain("open_model_catalog ignored reason=settings_menu_active");
  expect(trace).toContain("tab ignored reason=effort_menu_active");
}, TIMEOUT);

const CACHE_RESET_HINT = "(may reset prompt cache)";

function effortConfirmationLines(scrollback: string, level: string, model: string): string[] {
  const prefix = `Reasoning effort set to ${level} for ${model}`;
  return scrollback.split("\n").map((line) => line.trimEnd()).filter((line) => line.includes(prefix));
}

function hasAppendedCacheResetHint(line: string, level: string, model: string): boolean {
  const escapedModel = model.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return new RegExp(`Reasoning effort set to ${level} for ${escapedModel}\\.?\\s+\\(may reset prompt cache\\)`).test(line);
}

test.skipIf(!tmuxAvailable())("/effort appends a cache-reset hint after a completed turn on a model without effort updates, omitting it on same-level changes and keeping Ctrl+T off-transcript", async () => {
  const sonnet = "anthropic/claude-sonnet-4.5";
  const current = await launch({
    model: sonnet,
    catalog: [{ ...catalog[0]!, id: sonnet }, catalog[1]!],
    width: 200,
    height: 30,
  });
  const { session, gateway } = current;

  await session.sendText("/effort low");
  await session.waitForPane((pane) => pane.includes(`Reasoning effort set to low for ${sonnet}`) && /^┃ *$/m.test(pane), 5_000);
  await session.sendText("first question");
  await session.waitForReplyAndTurnEnd("ANSWER", 10_000);
  await session.waitForComposer(10_000);

  // Command change to a different effective level.
  await session.sendText("/effort high");
  await session.waitForPane((pane) => pane.includes(`Reasoning effort set to high for ${sonnet}`) && /^┃ *$/m.test(pane), 5_000);
  expect(savedEffort(current)).toBe("high");

  // Menu picker change to a different effective level.
  await session.sendText("/effort");
  await waitForEffortMenu(current, "high     current");
  await session.sendLiteral("x");
  await session.waitForPane((pane) => pane.includes("Effort 1") && /^┃ x$/m.test(pane), 5_000);
  await session.sendKeys("Enter");
  await session.waitForPane((pane) => pane.includes(`Reasoning effort set to xhigh for ${sonnet}`) && /^┃ *$/m.test(pane), 5_000);
  expect(savedEffort(current)).toBe("xhigh");

  // Running column picker change to a different effective level.
  const statusLine = (pane: string) =>
    pane.split("\n").map((line) => line.trimEnd()).findLast((line) => line.startsWith("auto · ")) ?? "";
  await session.sendLiteral("/eff");
  await session.sendKeys("Tab");
  await session.waitForPane((pane) => /^┃ \/effort$/m.test(pane) && /^\s+default\s*$/m.test(pane), 5_000);
  for (let step = 0; step < LEVELS.length; step++) {
    const before = statusLine(await session.capturePane());
    if (before === "auto · sonnet 4.5 · medium") break;
    await session.sendKeys("Down");
    await session.waitForPane((pane) => statusLine(pane) !== before, 5_000);
  }
  await session.waitForPane((pane) => statusLine(pane) === "auto · sonnet 4.5 · medium", 5_000);
  await session.sendKeys("Enter");
  await session.waitForPane((pane) => pane.includes(`Reasoning effort set to medium for ${sonnet}`) && /^┃ *$/m.test(pane), 5_000);
  expect(savedEffort(current)).toBe("medium");

  // Same-level command must omit the cache-reset hint while keeping the confirmation text.
  await session.sendText("/effort medium");
  await session.waitForPane(
    (pane) => count(pane, `Reasoning effort set to medium for ${sonnet}`) === 2 && /^┃ *$/m.test(pane),
    5_000,
  );
  expect(savedEffort(current)).toBe("medium");

  // Ctrl+T stays off-transcript and writes neither a confirmation nor the hint.
  const beforeCtrlT = await session.captureFullScrollback();
  await session.sendKeys("C-t");
  await session.waitForPane((pane) => statusLine(pane) === "auto · sonnet 4.5 · high" && savedEffort(current) === "high", 5_000);
  const afterCtrlT = await session.captureFullScrollback();

  expect(gateway.requests).toHaveLength(1);
  expect((JSON.parse(gateway.requests[0]!.body) as { reasoning?: string }).reasoning).toBe("low");
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
  await quit(current);

  const reasoningLines = (text: string) =>
    text.split("\n").map((line) => line.trimEnd()).filter((line) => line.includes("Reasoning effort") || line.includes(CACHE_RESET_HINT));
  expect(reasoningLines(afterCtrlT)).toEqual(reasoningLines(beforeCtrlT));

  const lowLines = effortConfirmationLines(afterCtrlT, "low", sonnet);
  const highLines = effortConfirmationLines(afterCtrlT, "high", sonnet);
  const xhighLines = effortConfirmationLines(afterCtrlT, "xhigh", sonnet);
  const mediumLines = effortConfirmationLines(afterCtrlT, "medium", sonnet);
  expect(lowLines).toHaveLength(1);
  expect(highLines).toHaveLength(1);
  expect(xhighLines).toHaveLength(1);
  expect(mediumLines).toHaveLength(2);

  expect(lowLines[0]).not.toContain(CACHE_RESET_HINT);
  expect(mediumLines[1]).not.toContain(CACHE_RESET_HINT);

  expect(
    {
      command: hasAppendedCacheResetHint(highLines[0]!, "high", sonnet),
      menu: hasAppendedCacheResetHint(xhighLines[0]!, "xhigh", sonnet),
      column: hasAppendedCacheResetHint(mediumLines[0]!, "medium", sonnet),
    },
    `expected "${CACHE_RESET_HINT}" appended on each post-turn /effort change:\n` +
      `  command: ${highLines[0]}\n  menu:    ${xhighLines[0]}\n  column:  ${mediumLines[0]}`,
  ).toEqual({ command: true, menu: true, column: true });
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("/effort omits the cache-reset hint on an empty session and on a GPT-6 model with effort updates", async () => {
  const sonnet = "anthropic/claude-sonnet-4.5";
  const empty = await launch({
    model: sonnet,
    catalog: [{ ...catalog[0]!, id: sonnet }, catalog[1]!],
    width: 200,
    height: 30,
  });
  await empty.session.sendText("/effort low");
  await empty.session.waitForPane((pane) => pane.includes(`Reasoning effort set to low for ${sonnet}`) && /^┃ *$/m.test(pane), 5_000);
  await empty.session.sendText("/effort high");
  await empty.session.waitForPane((pane) => pane.includes(`Reasoning effort set to high for ${sonnet}`) && /^┃ *$/m.test(pane), 5_000);
  await empty.session.sendText("/effort");
  await waitForEffortMenu(empty, "high     current");
  await empty.session.sendLiteral("m");
  await empty.session.waitForPane((pane) => pane.includes("Effort 1") && /^┃ m$/m.test(pane), 5_000);
  await empty.session.sendKeys("Enter");
  await empty.session.waitForPane((pane) => pane.includes(`Reasoning effort set to medium for ${sonnet}`) && /^┃ *$/m.test(pane), 5_000);
  expect(empty.gateway.requests).toHaveLength(0);
  expect(savedEffort(empty)).toBe("medium");
  const emptyScrollback = await empty.session.captureFullScrollback();
  expect(readFileSync(empty.stderrPath, "utf8")).toBe("");
  await quit(empty);

  for (const level of ["low", "high", "medium"]) {
    const lines = effortConfirmationLines(emptyScrollback, level, sonnet);
    expect(lines).toHaveLength(1);
    expect(lines[0]).not.toContain(CACHE_RESET_HINT);
  }
  expect(emptyScrollback).not.toContain(CACHE_RESET_HINT);

  const gpt6 = "openai/gpt-6.1-sol";
  const updating = await launch({
    model: gpt6,
    catalog: [{ ...catalog[0]!, id: gpt6 }, catalog[1]!],
    width: 200,
    height: 30,
    respond: (body) => fakeGatewayFinalText(body.includes("second question") ? "ANSWER-2" : "ANSWER-1"),
  });
  await updating.session.sendText("/effort low");
  await updating.session.waitForPane((pane) => pane.includes(`Reasoning effort set to low for ${gpt6}`) && /^┃ *$/m.test(pane), 5_000);
  await updating.session.sendText("first question");
  await updating.session.waitForReplyAndTurnEnd("ANSWER-1", 10_000);
  await updating.session.waitForComposer(10_000);

  await updating.session.sendText("/effort high");
  await updating.session.waitForPane((pane) => pane.includes(`Reasoning effort set to high for ${gpt6}`) && /^┃ *$/m.test(pane), 5_000);
  await updating.session.sendText("/effort");
  await waitForEffortMenu(updating, "high     current");
  await updating.session.sendLiteral("m");
  await updating.session.waitForPane((pane) => pane.includes("Effort 1") && /^┃ m$/m.test(pane), 5_000);
  await updating.session.sendKeys("Enter");
  await updating.session.waitForPane((pane) => pane.includes(`Reasoning effort set to medium for ${gpt6}`) && /^┃ *$/m.test(pane), 5_000);

  await updating.session.sendText("second question");
  await updating.session.waitForReplyAndTurnEnd("ANSWER-2", 10_000);
  await updating.session.waitForComposer(10_000);
  const updatingScrollback = await updating.session.captureFullScrollback();
  expect(readFileSync(updating.stderrPath, "utf8")).toBe("");
  await quit(updating);

  const req = (prompt: string) => updating.gateway.requests
    .filter((request) => request.body.includes(prompt))
    .map((request) => JSON.parse(request.body) as { prompt: unknown[]; reasoning?: string })[0]!;
  expect(req("first question").reasoning).toBe("low");
  expect(req("second question").reasoning).toBe("low");
  expect(req("second question").prompt).toContainEqual({
    role: "system",
    content: "",
    providerOptions: { openai: { reasoningEffortUpdate: "medium" } },
  });
  for (const level of ["low", "high", "medium"]) {
    const lines = effortConfirmationLines(updatingScrollback, level, gpt6);
    expect(lines).toHaveLength(1);
    expect(lines[0]).not.toContain(CACHE_RESET_HINT);
  }
  expect(updatingScrollback).not.toContain(CACHE_RESET_HINT);
}, TIMEOUT);
