import { expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  rmSync,
  statSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { platform, tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { waitForCondition, waitForPath } from "./fixtures/shared-helpers";
import { logLines, rootSessionIds, savedSessionIds, sessionDir, storeRoot, writeListedSessions } from "./saved-sessions";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewaySse,
  hasEmptyComposer,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
  shellQuote,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
const REAL_TITLE = "RESUME_REAL_SESSION_FIRST_PROMPT";
const FOREIGN_TITLE = "RESUME_FOREIGN_NEWEST";
const FINAL_MARKER = "RESUME_REAL_SESSION_HISTORY_DONE";

type Config = {
  label: string;
  catalogEntries: number;
  chatBatches: number;
  chatLinesPerBatch: number;
  toolsPerBatch: number;
  cycles: number;
  profileSeconds?: number;
  retainArtifacts?: boolean;
};

type Metrics = {
  coldProcessOpenMs?: number;
  coldCatalogLoadMs?: number;
  open: number[];
  scope: number[];
  page: number[];
  resize: number[];
  close: number[];
  resume: number[];
  rssKib: number[];
  threads: number[];
  fileDescriptors: number[];
};

type Paths = {
  root: string;
  home: string;
  workspace: string;
  foreignWorkspace: string;
  stderr: string;
  trace: string;
  metrics: string;
  profile: string;
};

type IndexedSummary = {
  id: string;
  created_at_ms: number;
  updated_at_ms: number;
  workspace_root: string | null;
  origin_workspace_root?: string | null;
  conversation_language: string;
  history_len: number;
  has_managed_children?: boolean;
  display_metadata_present?: boolean;
  title?: string | null;
  preview?: string | null;
};

function pad(value: number, width = 6): string {
  return String(value).padStart(width, "0");
}

function stripAnsi(text: string): string {
  return text.replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "");
}

function percentile(values: number[], fraction: number): number {
  if (values.length === 0) return 0;
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.ceil(sorted.length * fraction) - 1)]!;
}

function summarize(values: number[]) {
  const result: Record<string, number> = {
    count: values.length,
    p50Ms: Number(percentile(values, 0.5).toFixed(3)),
    p95Ms: Number(percentile(values, 0.95).toFixed(3)),
    maxMs: Number(Math.max(0, ...values).toFixed(3)),
  };
  if (values.length >= 100) {
    result.p99Ms = Number(percentile(values, 0.99).toFixed(3));
  }
  return result;
}

function makePaths(label: string): Paths {
  const tempRoot = platform() === "darwin" ? "/private/tmp" : tmpdir();
  const root = realpathSync(mkdtempSync(join(tempRoot, `fx-r-${label}-`)));
  return {
    root,
    home: join(root, "home"),
    workspace: join(root, "workspace"),
    foreignWorkspace: join(root, "foreign-workspace"),
    stderr: join(root, "stderr.log"),
    trace: join(root, "resume-trace.log"),
    metrics: join(root, "resume-metrics.json"),
    profile: join(root, "resume.sample.txt"),
  };
}

function gatewayEnv(home: string, gateway: ReturnType<typeof startFakeGateway>) {
  return {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-resume-brutal-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    NO_COLOR: "1",
  };
}

function prepareFilesystem(paths: Paths, config: Config): void {
  mkdirSync(join(paths.home, ".fx"), { recursive: true });
  mkdirSync(paths.workspace);
  mkdirSync(paths.foreignWorkspace);
  writeFileSync(paths.stderr, "");
  writeFileSync(paths.trace, "");
  writeFileSync(
    join(paths.home, ".fx", "settings.json"),
    JSON.stringify({
      sandbox: "none",
      permission_mode: "auto",
      permission: {},
      max_agent_steps: config.chatBatches + 12,
      max_tool_result_bytes: 2 * 1024 * 1024,
    }),
  );
  const toolLines = Array.from(
    { length: 800 },
    (_, index) =>
      `RESUME_TOOL_PAYLOAD_${pad(index)} ${"wide-tool-output-".repeat(8)} ` +
      `${index % 3 === 0 ? "界" : index % 3 === 1 ? "e\u0301" : "👩‍💻"}`,
  );
  writeFileSync(
    join(paths.workspace, "resume-tool-payload.txt"),
    `${toolLines.join("\n")}\n`,
  );
}

function historyBatch(batch: number, config: Config): Response {
  const lines = Array.from(
    { length: config.chatLinesPerBatch },
    (_, line) => {
      const global = batch * config.chatLinesPerBatch + line;
      const marker = `RESUME_CHAT_${pad(global)}`;
      switch (global % 6) {
        case 0:
          return `${marker} real conversation prose ${"wrap-".repeat(10)}界`;
        case 1:
          return `${marker} \`\`\`zig const value_${global} = ${global}; \`\`\``;
        case 2:
          return `${marker} | row | status | ✅ |`;
        case 3:
          return `${marker} {"nested":{"ok":true,"n":${global}}}`;
        case 4:
          return `${marker} - [x] completed real-world task`;
        default:
          return `${marker} multilingual مرحبا 日本語 e\u0301 👩‍💻`;
      }
    },
  ).join("\n");
  const events: object[] = [{
    type: "text-delta",
    id: `resume-answer-${batch}`,
    delta: `${lines}\n`,
  }];
  for (let tool = 0; tool < config.toolsPerBatch; tool += 1) {
    events.push({
      type: "tool-call",
      toolCallId: `resume-tool-${batch}-${tool}`,
      toolName: "read_file",
      input: {
        path: "resume-tool-payload.txt",
        start_line: (tool * 73) % 600,
        line_count: 200,
      },
    });
  }
  events.push({
    type: "finish",
    finishReason: { unified: "tool-calls", raw: "tool-calls" },
  });
  return fakeGatewaySse(events);
}

async function seedRealSession(paths: Paths, config: Config): Promise<IndexedSummary> {
  let nextBatch = 0;
  let finalSent = false;
  const gateway = startDynamicFakeGateway((body) => {
    const request = JSON.parse(body);
    if (request.toolChoice?.type === "none" && request.tools?.length === 0) {
      return fakeGatewayFinalText(
        "The session is building a large, heterogeneous transcript and reading bounded ranges from resume-tool-payload.txt. Continue the same task without repeating completed reads.",
      );
    }
    if (nextBatch < config.chatBatches) {
      return historyBatch(nextBatch++, config);
    }
    if (!finalSent) {
      finalSent = true;
      return fakeGatewayFinalText(FINAL_MARKER);
    }
    return new Response("unexpected request", { status: 500 });
  });
  let session: TmuxSession | null = null;
  try {
    session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: realpathSync(paths.workspace),
      env: {
        ...gatewayEnv(paths.home, gateway),
        FX_TRACE_LOG: paths.trace,
        FX_TRACE_SCOPES: "prompt,session,context_compaction,worker",
      },
      stderrPath: paths.stderr,
      width: 104,
      height: 30,
      minimumHistoryLines: Math.max(
        20_000,
        config.chatBatches * config.chatLinesPerBatch * 2,
      ),
    });
    await session.waitForComposer(TIMEOUT);
    // The whole prompt, so the title fx derives from it is REAL_TITLE.
    await session.sendText(REAL_TITLE);
    await session.waitForPane((pane) =>
      stripAnsi(pane).includes(FINAL_MARKER) && hasEmptyComposer(pane),
    TIMEOUT * 20);
    await session.waitForPane(() => existsSync(storeRoot(paths.home)) && savedSessionIds(paths.home).some((id) => {
      const path = join(sessionDir(paths.home, id), "log.jsonl");
      return existsSync(path) && readFileSync(path, "utf8").includes('"kind":"turn_committed"');
    }), TIMEOUT);
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT * 2)).toBe(true);
  } finally {
    if (session) await session.kill();
    gateway.stop();
  }
  expect(readFileSync(paths.stderr, "utf8")).toBe("");

  // The real session's summary as the listing shows it, from its log; its
  // title, derived from the first prompt, is REAL_TITLE.
  const sessionIds = rootSessionIds(paths.home);
  expect(sessionIds).toHaveLength(1);
  const lines = logLines(paths.home, sessionIds[0]!) as any[];
  const created = lines.find((line) => line.kind === "session_created");
  return {
    id: sessionIds[0]!,
    created_at_ms: lines[0].ts,
    // The listing's time is the newest message, not a turn line, a tool line or `closed` (D110).
    updated_at_ms: lines.findLast((line) => line.kind === "item" && ["user", "assistant", "steering"].includes(line.type)).ts,
    workspace_root: created.workspace,
    origin_workspace_root: created.workspace,
    conversation_language: "en",
    title: REAL_TITLE,
    history_len: lines.filter((line) => line.kind === "turn_committed" || line.kind === "turn_interrupted").length,
    display_metadata_present: true,
    preview: `${REAL_TITLE}\n50K chat and large tools`,
  };
}

function installLargeCatalog(
  paths: Paths,
  config: Config,
  real: IndexedSummary,
): void {
  const sessionsRoot = join(paths.home, ".fx", "sessions");
  const base = Math.max(Date.now(), real.updated_at_ms + config.catalogEntries + 10);
  const entries: IndexedSummary[] = [{
    id: "resume-foreign-newest",
    created_at_ms: base,
    updated_at_ms: base,
    workspace_root: realpathSync(paths.foreignWorkspace),
    conversation_language: "ja",
    history_len: 50_000,
    display_metadata_present: true,
    title: FOREIGN_TITLE,
  }];
  for (let index = 2; index < config.catalogEntries; index += 1) {
    const foreign = index % 4 === 0;
    const timestamp = real.updated_at_ms - index;
    entries.push({
      id: `resume-stress-${pad(index)}`,
      created_at_ms: timestamp,
      updated_at_ms: timestamp,
      workspace_root: foreign
        ? realpathSync(paths.foreignWorkspace)
        : realpathSync(paths.workspace),
      conversation_language: index % 5 === 0 ? "ar" : index % 3 === 0 ? "ja" : "en",
      history_len: 1 + (index % 50_000),
      display_metadata_present: true,
      title: index % 101 === 0 ? `S${pad(index)} 界` : `S${pad(index)}`,
    });
  }
  for (const entry of entries) {
    const sessionDir = join(sessionsRoot, entry.id);
    mkdirSync(sessionDir);
    chmodSync(sessionDir, 0o700);
    writeFileSync(
      join(sessionDir, "session.json"),
      JSON.stringify({
        schema_version: 4,
        id: entry.id,
        origin_workspace_root: entry.workspace_root,
        workspace_root: entry.workspace_root,
        created_at_ms: entry.created_at_ms,
        updated_at_ms: entry.updated_at_ms,
        conversation_language: entry.conversation_language,
        provider: "gateway",
        model: FAKE_GATEWAY_MODEL,
        effort: "auto",
        fast_mode: false,
        title: entry.title ?? null,
        subagent_child: false,
      }),
    );
    const eventTimestamp = entry.updated_at_ms;
    const eventsPath = join(sessionDir, "events.jsonl");
    writeFileSync(
      eventsPath,
      [
        JSON.stringify({
          schema_version: 1,
          seq: 1,
          timestamp_ms: eventTimestamp,
          event: { user: { text: "catalog fixture", images: [], work_id: null } },
        }),
        JSON.stringify({
          schema_version: 1,
          seq: 2,
          timestamp_ms: eventTimestamp,
          event: { assistant: { text: "catalog fixture ready" } },
        }),
        JSON.stringify({
          schema_version: 1,
          seq: 3,
          timestamp_ms: eventTimestamp,
          event: { turn_completed: {} },
        }),
        "",
      ].join("\n"),
    );
    chmodSync(join(sessionDir, "session.json"), 0o600);
    chmodSync(eventsPath, 0o600);
    const modified = new Date(entry.updated_at_ms);
    utimesSync(eventsPath, modified, modified);
  }
  expect(real.history_len).toBeGreaterThan(0);
}

function menuCount(text: string): number {
  const match = stripAnsi(text).match(/Sessions (\d+)/);
  return match ? Number(match[1]) : 0;
}

async function waitForMenu(
  session: TmuxSession,
  marker: string,
  scope: "Current workspace" | "All workspaces",
): Promise<string> {
  const visibleMarker = marker.slice(0, 15);
  return session.waitForPane((pane) => {
    const plain = stripAnsi(pane);
    return plain.includes(visibleMarker) && plain.includes(`[${scope}]`) && menuCount(plain) > 0;
  }, TIMEOUT * 4);
}

/// Waits until `text` is in the pane's scrollback. A resumed history fills
/// scrollback behind the live view a slice a frame, after the live view shows.
async function waitForScrollback(session: TmuxSession, text: string, timeout: number): Promise<void> {
  const deadline = Date.now() + timeout;
  while (!(await session.captureFullScrollback()).includes(text)) {
    if (Date.now() > deadline) throw new Error(`Timed out waiting for ${text} in scrollback`);
    await Bun.sleep(50);
  }
}

async function time(
  values: number[],
  action: () => Promise<void>,
  visible: () => Promise<unknown>,
): Promise<void> {
  const started = performance.now();
  await action();
  await visible();
  values.push(performance.now() - started);
}

function processStats(pid: number): { rssKib: number; threads: number; fileDescriptors: number } {
  const rssKib = Number(execFileSync("ps", ["-o", "rss=", "-p", String(pid)], {
    encoding: "utf8",
    timeout: 10_000,
  }).trim());
  const threads = platform() === "darwin"
    ? execFileSync("ps", ["-M", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 })
      .trim().split("\n").length - 1
    : readdirSync(`/proc/${pid}/task`).length;
  const fileDescriptors = platform() === "darwin"
    ? execFileSync("/usr/sbin/lsof", ["-p", String(pid)], { encoding: "utf8", timeout: 10_000 })
      .trim().split("\n").length - 1
    : readdirSync(`/proc/${pid}/fd`).length;
  return { rssKib, threads, fileDescriptors };
}

async function loadNextPage(session: TmuxSession, metrics: Metrics): Promise<void> {
  const before = menuCount(await session.capturePane());
  await time(
    metrics.page,
    () => session.sendKeys(
      Array.from({ length: before + 1 }, () => "Down").join(" "),
    ),
    () => session.waitForPane((pane) => menuCount(pane) > before, TIMEOUT * 4),
  );
}

function parseColdCatalogTrace(tracePath: string, totalSessions: number): {
  reused: number;
  read: number;
  skippedInvalid: number;
  elapsedUs: number;
} {
  const trace = readFileSync(tracePath, "utf8");
  const cacheMatch = trace.match(/session catalog cache reused=(\d+) read=(\d+) skipped_invalid=(\d+)/);
  const loadedMatch = trace.match(
    new RegExp(`session picker catalog loaded sessions=${totalSessions} elapsed_us=(\\d+)`),
  );
  if (!cacheMatch || !loadedMatch) {
    throw new Error(
      `Expected cold catalog trace lines for ${totalSessions} sessions in ${tracePath}; got:\n${trace}`,
    );
  }
  return {
    reused: Number(cacheMatch[1]),
    read: Number(cacheMatch[2]),
    skippedInvalid: Number(cacheMatch[3]),
    elapsedUs: Number(loadedMatch[1]),
  };
}

async function thrash(
  session: TmuxSession,
  config: Config,
  metrics: Metrics,
  paths: Paths,
  coldStarted: number,
  afterColdOpen: () => number,
): Promise<void> {
  const sizes = [
    [60, 12],
    [160, 44],
    [80, 24],
    [112, 32],
  ] as const;
  let pid: number | undefined;
  for (let cycle = 0; cycle < config.cycles; cycle += 1) {
    await time(
      metrics.open,
      () => session.sendText("/resume"),
      () => waitForMenu(session, REAL_TITLE, "Current workspace"),
    );
    if (cycle === 0) {
      metrics.coldProcessOpenMs = performance.now() - coldStarted;
      // End-to-end wall-clock alarm includes TmuxSession.create subprocesses;
      // fx's own 2_000 ms cold catalog load budget is asserted from paths.trace below.
      expect(metrics.coldProcessOpenMs).toBeLessThan(10_000);
      expect(metrics.open[0]).toBeLessThan(2_000);
      pid = afterColdOpen();
    }
    await time(
      metrics.scope,
      () => session.sendKeys("Tab"),
      () => waitForMenu(session, FOREIGN_TITLE, "All workspaces"),
    );
    if (cycle === 0) {
      expect(metrics.scope[0]).toBeLessThan(2_000);
      // Switching to All workspaces shows a v1 session, so the full catalog has landed.
      const catalog = parseColdCatalogTrace(paths.trace, config.catalogEntries);
      metrics.coldCatalogLoadMs = catalog.elapsedUs / 1_000;
      expect(catalog.reused).toBe(config.catalogEntries - 1);
      expect(catalog.read).toBe(0);
      expect(catalog.skippedInvalid).toBe(0);
      expect(metrics.coldCatalogLoadMs).toBeLessThan(2_000);
    }
    await time(
      metrics.scope,
      () => session.sendKeys("Tab"),
      () => waitForMenu(session, REAL_TITLE, "Current workspace"),
    );
    if (cycle % 4 === 0) await loadNextPage(session, metrics);

    const [width, height] = sizes[cycle % sizes.length]!;
    await time(
      metrics.resize,
      () => session.resizeWindow(width, height),
      () => session.waitForPane((pane) => stripAnsi(pane).includes("[Current workspace]"), TIMEOUT),
    );
    await time(
      metrics.close,
      () => session.sendKeys("Escape"),
      () => session.waitForPane((pane) => {
        const plain = stripAnsi(pane);
        return hasEmptyComposer(plain) &&
          !plain.includes("[Current workspace]") &&
          !plain.includes("[All workspaces]");
      }, TIMEOUT),
    );
    expect(session.paneStatus().dead).toBe(false);
    const stats = processStats(pid!);
    metrics.rssKib.push(stats.rssKib);
    metrics.threads.push(stats.threads);
    metrics.fileDescriptors.push(stats.fileDescriptors);
  }
}

async function runStress(config: Config): Promise<Paths> {
  const paths = makePaths(config.label);
  prepareFilesystem(paths, config);
  const real = await seedRealSession(paths, config);
  installLargeCatalog(paths, config, real);
  writeFileSync(paths.stderr, "");

  const gateway = startFakeGateway([]);
  const metrics: Metrics = {
    open: [],
    scope: [],
    page: [],
    resize: [],
    close: [],
    resume: [],
    rssKib: [],
    threads: [],
    fileDescriptors: [],
  };
  let session: TmuxSession | null = null;
  let profiler: ReturnType<typeof Bun.spawn> | null = null;
  let passed = false;
  let cacheBuildMs = 0;
  try {
    // v1's listing cache: without it the listing reads every v1 session.
    const cachePath = join(paths.home, ".fx", "sessions", ".resume-catalog");
    rmSync(cachePath, { force: true });
    const buildStarted = performance.now();
    session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: realpathSync(paths.workspace),
      env: { ...gatewayEnv(paths.home, gateway), FX_TRACE_LOG: paths.trace, FX_TRACE_SCOPES: "core,session" },
      stderrPath: paths.stderr, width: 112, height: 32, minimumHistoryLines: 50_000,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/resume");
    await waitForMenu(session, REAL_TITLE, "Current workspace");
    cacheBuildMs = performance.now() - buildStarted;
    // The listing writes the rows it verified, so this cold one builds the
    // cache the next listing answers from. It lands while the menu is open.
    const cacheDeadline = performance.now() + TIMEOUT * 4;
    while (!existsSync(cachePath) && performance.now() < cacheDeadline) {
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
    expect(existsSync(cachePath)).toBe(true);
    expect(statSync(cachePath).size).toBeGreaterThan(0);
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => {
      const plain = stripAnsi(pane);
      return hasEmptyComposer(plain) && !plain.includes("[Current workspace]");
    }, TIMEOUT);
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT * 2)).toBe(true);
    await session.kill();
    session = null;
    expect(readFileSync(paths.stderr, "utf8")).toBe("");
    writeFileSync(paths.stderr, "");
    writeFileSync(paths.trace, "");
    const coldStarted = performance.now();
    session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: realpathSync(paths.workspace),
      env: {
        ...gatewayEnv(paths.home, gateway),
        FX_TRACE_LOG: paths.trace,
        FX_TRACE_SCOPES: "core,session",
      },
      stderrPath: paths.stderr,
      width: 112,
      height: 32,
      startupWaitMs: 0,
      minimumHistoryLines: Math.max(
        50_000,
        config.chatBatches * config.chatLinesPerBatch * 2,
      ),
    });
    await session.waitForComposer(TIMEOUT * 4);

    await thrash(session, config, metrics, paths, coldStarted, () => {
      const pid = session!.processPid();
      const initial = processStats(pid);
      metrics.rssKib.push(initial.rssKib);
      metrics.threads.push(initial.threads);
      metrics.fileDescriptors.push(initial.fileDescriptors);

      if (config.profileSeconds !== undefined) {
        profiler = Bun.spawn([
          "/usr/bin/sample",
          String(pid),
          String(config.profileSeconds),
          "1",
          "-mayDie",
          "-file",
          paths.profile,
        ], { stdout: "pipe", stderr: "pipe" });
      }
      return pid;
    });

    await session.sendText("/resume");
    await waitForMenu(session, REAL_TITLE, "Current workspace");
    await time(
      metrics.resume,
      () => session!.sendKeys("Enter"),
      () => session!.waitForText(FINAL_MARKER, TIMEOUT * 20),
    );
    // The live view shows first; the history then fills scrollback behind it,
    // oldest row first, so the last chat row lands after the first.
    const lastChatMarker = `RESUME_CHAT_${pad(config.chatBatches * config.chatLinesPerBatch - 1)}`;
    await waitForScrollback(session, "RESUME_CHAT_000000", TIMEOUT * 4);
    await waitForScrollback(session, lastChatMarker, TIMEOUT * 4);
    expect(await session.captureFullScrollback()).toContain("RESUME_CHAT_000000");
    expect(await session.captureFullScrollback()).toContain(lastChatMarker);
    expect(await session.captureFullScrollback()).toContain("resume-tool-payload.txt");

    if (profiler) await profiler.exited;
    expect(readFileSync(paths.stderr, "utf8")).toBe("");
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT * 2)).toBe(true);

    const report = {
      config,
      catalogEntries: readdirSync(join(paths.home, ".fx", "sessions"), {
        withFileTypes: true,
      }).filter((entry) => entry.isDirectory()).length,
      transitions: {
        open: summarize(metrics.open),
        scope: summarize(metrics.scope),
        page: summarize(metrics.page),
        resize: summarize(metrics.resize),
        close: summarize(metrics.close),
        resume: summarize(metrics.resume),
      },
      cacheBuildMs: Number(cacheBuildMs.toFixed(3)),
      coldProcessOpenMs: Number(metrics.coldProcessOpenMs!.toFixed(3)),
      coldCatalogLoadMs: Number(metrics.coldCatalogLoadMs!.toFixed(3)),
      firstOpenMs: Number(metrics.open[0]!.toFixed(3)),
      firstScopeSwitchMs: Number(metrics.scope[0]!.toFixed(3)),
      samples: metrics,
      resources: {
        startRssKib: metrics.rssKib[0],
        endRssKib: metrics.rssKib.at(-1),
        peakRssKib: Math.max(...metrics.rssKib),
        growthRssKib: metrics.rssKib.at(-1)! - metrics.rssKib[0]!,
        startThreads: metrics.threads[0],
        peakThreads: Math.max(...metrics.threads),
        endThreads: metrics.threads.at(-1),
        startFileDescriptors: metrics.fileDescriptors[0],
        peakFileDescriptors: Math.max(...metrics.fileDescriptors),
        endFileDescriptors: metrics.fileDescriptors.at(-1),
      },
    };
    writeFileSync(paths.metrics, `${JSON.stringify(report, null, 2)}\n`);

    // These are local regression alarms, not product-level latency contracts.
    expect(report.transitions.open.p95Ms).toBeLessThan(2_000);
    expect(report.transitions.scope.p95Ms).toBeLessThan(2_000);
    expect(report.transitions.page.p95Ms).toBeLessThan(5_000);
    expect(report.transitions.close.p95Ms).toBeLessThan(2_000);
    expect(report.resources.growthRssKib).toBeLessThan(256 * 1024);
    expect(report.resources.peakThreads - report.resources.startThreads).toBeLessThan(8);
    expect(
      report.resources.peakFileDescriptors - report.resources.startFileDescriptors,
    ).toBeLessThan(16);
    if (config.profileSeconds !== undefined) {
      expect(existsSync(paths.profile)).toBe(true);
      const sample = readFileSync(paths.profile, "utf8");
      expect(sample).toContain("Analysis of sampling");
      expect(sample).not.toContain("Failed to sample process");
    }

    passed = true;
    return paths;
  } finally {
    if (!passed) {
      writeFileSync(paths.metrics, `${JSON.stringify({ config, cacheBuildMs, samples: metrics }, null, 2)}\n`);
    }
    if (profiler) {
      try {
        profiler.kill();
      } catch {}
    }
    if (session) await session.kill();
    gateway.stop();
    if (config.retainArtifacts || config.profileSeconds !== undefined || !passed) {
      console.error(`retained resume stress artifacts at ${paths.root}`);
    } else {
      rmSync(paths.root, { recursive: true, force: true });
    }
  }
}

test.skipIf(!tmuxAvailable())(
  "/resume survives repeated real-chat, tool, scope, pagination, resize, and reopen thrashing",
  async () => {
    await runStress({
      label: "ci-soak",
      catalogEntries: 2_000,
      chatBatches: 2,
      chatLinesPerBatch: 500,
      toolsPerBatch: 4,
      cycles: 12,
    });
  },
  300_000,
);

test.skipIf(!tmuxAvailable() || process.env.FX_RESUME_BRUTAL !== "1")(
  "/resume sustains one hundred mixed interaction cycles without resource drift",
  async () => {
    await runStress({
      label: "extended-soak",
      catalogEntries: 10_000,
      chatBatches: 8,
      chatLinesPerBatch: 500,
      toolsPerBatch: 4,
      cycles: 100,
      retainArtifacts: true,
    });
  },
  900_000,
);

test.skipIf(
  !tmuxAvailable() ||
    process.env.FX_RESUME_PROFILE !== "1" ||
    platform() !== "darwin" ||
    !existsSync("/usr/bin/sample"),
)(
  "/resume native profiler captures sustained menu thrashing",
  async () => {
    const paths = await runStress({
      label: "profile",
      catalogEntries: 10_000,
      chatBatches: 6,
      chatLinesPerBatch: 500,
      toolsPerBatch: 4,
      cycles: 40,
      profileSeconds: 15,
      retainArtifacts: true,
    });
    console.error(`RESUME_PROFILE_METRICS=${paths.metrics}`);
    console.error(`RESUME_PROFILE_SAMPLE=${paths.profile}`);
  },
  900_000,
);

test.skipIf(!tmuxAvailable() || process.env.FX_RESUME_50K !== "1")(
  "/resume survives a fifty-thousand-entry catalog and real fifty-thousand-line tool-heavy session",
  async () => {
    const profileSeconds = process.env.FX_RESUME_PROFILE === "1" &&
        platform() === "darwin" &&
        existsSync("/usr/bin/sample")
      ? 30
      : undefined;
    const paths = await runStress({
      label: "real-50k",
      catalogEntries: 50_000,
      chatBatches: 50,
      chatLinesPerBatch: 1_000,
      toolsPerBatch: 4,
      cycles: 120,
      profileSeconds,
      retainArtifacts: true,
    });
    console.error(`RESUME_50K_METRICS=${paths.metrics}`);
    if (profileSeconds !== undefined) {
      console.error(`RESUME_50K_SAMPLE=${paths.profile}`);
    }
  },
  1_800_000,
);

const LARGE_CATALOG_TRACE_SCOPES = "loop,core,session,frame_schedule,frame_commit,frame_plan";
// The 20-seed fuzz test only reads loop, session, frame_schedule, and
// frame_commit; omitting core and frame_plan avoids extra synchronous trace
// file open/lock/write syscalls inside commit_us.
const FUZZ_CATALOG_TRACE_SCOPES = "loop,session,frame_schedule,frame_commit";
const MAX_COMPOSITION_US = 15_000;

type SlowPassSample = {
  workUs: number;
  commitUs: number;
  compUs: number;
  frames: number;
  line: string;
};

type FrameAttemptSample = {
  durMs: number;
  outcome: string;
  reasons: string;
};

function readTraceFile(tracePath: string): string {
  return existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
}

function countWireFrames(tracePath: string): number {
  let count = 0;
  for (const line of readTraceFile(tracePath).split("\n")) {
    if (line.includes("[frame_commit] wire_frame")) count += 1;
  }
  return count;
}

function countAttemptEnds(tracePath: string, reason?: string): number {
  let count = 0;
  for (const line of readTraceFile(tracePath).split("\n")) {
    if (!line.includes("[frame_schedule] attempt_end")) continue;
    if (reason && !line.includes(`reasons=${reason}`)) continue;
    count += 1;
  }
  return count;
}

async function waitForTraceContains(tracePath: string, needle: string, timeoutMs = TIMEOUT): Promise<void> {
  const matched = await waitForCondition(() => readTraceFile(tracePath).includes(needle), timeoutMs, 20);
  if (!matched) {
    const tail = readTraceFile(tracePath).split("\n").slice(-20).join("\n");
    throw new Error(`Timed out waiting for trace text "${needle}" in ${tracePath}\nTail:\n${tail}`);
  }
}

async function waitForNextWireFrame(tracePath: string, previous: number, timeoutMs = TIMEOUT): Promise<number> {
  const matched = await waitForCondition(() => countWireFrames(tracePath) > previous, timeoutMs, 10);
  if (!matched) {
    throw new Error(`Timed out waiting for wire_frame count > ${previous} in ${tracePath}`);
  }
  return countWireFrames(tracePath);
}

function parseResumeFrameTrace(slice: string): {
  slowPasses: SlowPassSample[];
  attempts: FrameAttemptSample[];
} {
  const slowPasses: SlowPassSample[] = [];
  const attempts: FrameAttemptSample[] = [];
  let pendingBegin: { ms: number; reasons: string } | null = null;
  for (const line of slice.split("\n")) {
    if (line.includes("[loop] slow_pass")) {
      const field = (name: string): number => {
        const match = line.match(new RegExp(`\\b${name}=(\\d+)`));
        return match ? Number(match[1]) : 0;
      };
      const commitUs = field("commit_us");
      const compUs = commitUs - field("prepare_us") - field("validate_us") - field("write_us");
      slowPasses.push({ workUs: field("work_us"), commitUs, compUs, frames: field("frames"), line });
    }
    const schedule = line.match(/^(\d+)\s+\[frame_schedule\]\s+(attempt_begin|attempt_end)\s+(.*)$/);
    if (!schedule) continue;
    const timestampMs = Number(schedule[1]);
    const kind = schedule[2];
    const body = schedule[3]!;
    if (kind === "attempt_begin") {
      pendingBegin = { ms: timestampMs, reasons: body.match(/reasons=(\S+)/)?.[1] ?? "" };
    } else if (kind === "attempt_end" && pendingBegin) {
      attempts.push({
        durMs: timestampMs - pendingBegin.ms,
        outcome: body.match(/outcome=(\S+)/)?.[1] ?? "",
        reasons: body.match(/reasons=(\S+)/)?.[1] ?? pendingBegin.reasons,
      });
      pendingBegin = null;
    }
  }
  return { slowPasses, attempts };
}

function trimmedPaneLines(pane: string): string[] {
  return stripAnsi(pane)
    .split("\n")
    .map((line) => line.trimEnd())
    .filter((line) => line.length > 0);
}

function hasExactTwoDividers(pane: string, cols: number): boolean {
  const divider = "─".repeat(cols);
  let count = 0;
  for (const line of stripAnsi(pane).split("\n")) {
    if (line.trimEnd() === divider) count += 1;
  }
  return count === 2;
}

async function resizeAndWait(
  session: TmuxSession,
  tracePath: string,
  cols: number,
  rows: number,
): Promise<number> {
  const prevFrames = countWireFrames(tracePath);
  await session.resizeWindow(cols, rows, 0);
  await session.waitForPane(
    (pane) => countWireFrames(tracePath) > prevFrames && hasExactTwoDividers(pane, cols),
    TIMEOUT,
  );
  return countWireFrames(tracePath);
}

function extractAgeToken(lines: string[]): string {
  for (const line of lines) {
    const match = line.match(/^\s+session 19\s+wsA · (\S+) · 1 turn$/);
    if (match) return match[1]!;
  }
  throw new Error(`Could not locate session 19 age token in pane:\n${lines.join("\n")}`);
}

function expectedBottomTwentyRows(age: string): string[] {
  const rows: string[] = [];
  for (let i = 19; i >= 0; i -= 1) {
    const label = `session ${i}`;
    // Off-screen "session 999" (width 11) sets the shared title column width,
    // followed by a 4-column gap before the workspace metadata cluster.
    const padSpaces = " ".repeat(11 - label.length + 4);
    const workspace = i === 0 ? "wsB" : "wsA";
    rows.push(`  ${label}${padSpaces}${workspace} · ${age} · 1 turn`);
  }
  return rows;
}

function makeSeededRng(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4_294_967_296;
  };
}

function createLargeCatalogFixture(label: string, count: number) {
  const tempRoot = platform() === "darwin" ? "/private/tmp" : tmpdir();
  const root = realpathSync(mkdtempSync(join(tempRoot, `fx-r-${label}-`)));
  const home = join(root, "home");
  const wsA = join(root, "wsA");
  const wsB = join(root, "wsB");
  const stderr = join(root, "stderr.log");
  const trace = join(root, "trace.log");
  const held = join(root, "held");
  const release = join(root, "release");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(wsA);
  mkdirSync(wsB);
  writeFileSync(stderr, "");
  writeFileSync(trace, "");
  writeListedSessions(home, count, (i) => (i === 0 ? wsB : wsA), "session ");
  return { root, home, wsA, wsB, stderr, trace, held, release };
}

test.skipIf(!tmuxAvailable())(
  "/resume keeps frame composition fast and preserves row layout across a large loaded catalog",
  async () => {
    const count = 1_000;
    const fixture = createLargeCatalogFixture("large-nav", count);
    const gateway = startFakeGateway([]);
    let session: TmuxSession | null = null;
    try {
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume l00000000000`,
        cwd: fixture.wsA,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-resume-large-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_TEST_SESSION_OPEN_HELD: fixture.held,
          FX_TEST_SESSION_OPEN_RELEASE: fixture.release,
          FX_TRACE_LOG: fixture.trace,
          FX_TRACE_SCOPES: LARGE_CATALOG_TRACE_SCOPES,
          FX_UI_OBSERVE_DIR: undefined,
        },
        stderrPath: fixture.stderr,
        width: 120,
        height: 40,
        startupWaitMs: 0,
      });

      await session.waitForPane(
        (pane) => stripAnsi(pane).includes(`Sessions ${count}`) && stripAnsi(pane).includes("Restart fx there?"),
        TIMEOUT * 2,
      );
      await waitForTraceContains(fixture.trace, "event=launch_pick", TIMEOUT);

      const startupTrace = readTraceFile(fixture.trace);
      expect(startupTrace).toContain(`session picker catalog shown sessions=${count}`);
      expect(startupTrace).toContain("event=launch_folder_question session=l00000000000");
      expect(startupTrace).toContain("event=launch_pick step=open_row session=l00000000000");
      expect(startupTrace).toContain("[frame_plan] footer_layout");

      const initialLines = trimmedPaneLines(await session.capturePane());
      const age = extractAgeToken(initialLines);
      const expectedRows = expectedBottomTwentyRows(age);
      const wideDivider = "─".repeat(120);
      expect(initialLines).toEqual([
        "┃",
        wideDivider,
        `Sessions ${count}  Current workspace  [All workspaces]`,
        `  This session works in ${fixture.wsB}. Restart fx there?`,
        ...expectedRows,
        wideDivider,
        "enter restart there     n open here     esc back",
      ]);

      const navStartOffset = readTraceFile(fixture.trace).length;

      // Move off the foreign session l00000000000 onto local l00000000001.
      let frames = countWireFrames(fixture.trace);
      await session.sendKeys("Up");
      frames = await waitForNextWireFrame(fixture.trace, frames);
      await session.waitForPane((pane) => !stripAnsi(pane).includes("Restart fx there?"), TIMEOUT);

      const afterUpLines = trimmedPaneLines(await session.capturePane());
      expect(afterUpLines).toEqual([
        "┃",
        wideDivider,
        `Sessions ${count}  Current workspace  [All workspaces]`,
        ...expectedRows,
        wideDivider,
        "↑↓ navigate     tab scope     enter resume     esc close",
      ]);

      for (let step = 0; step < 8; step += 1) {
        const key = step < 4 ? "Up" : "Down";
        const prev = countWireFrames(fixture.trace);
        await session.sendKeys(key);
        frames = await waitForNextWireFrame(fixture.trace, prev);
      }

      // Open l00000000001 while held to exercise the Opening… blink loop.
      const animBefore = countAttemptEnds(fixture.trace, "animation");
      await session.sendKeys("Enter");
      await waitForPath(`${fixture.held}.1`, TIMEOUT, 10);
      await session.waitForPane((pane) => stripAnsi(pane).includes("Opening…"), TIMEOUT);
      const openingLines = trimmedPaneLines(await session.capturePane());
      const openingRow = openingLines.find((line) => line.startsWith("  session 1 "));
      expect(openingRow).toBeDefined();
      expect(openingRow!).toMatch(/^  session 1      (?:• |  )Opening…$/);

      const animDone = await waitForCondition(
        () => countAttemptEnds(fixture.trace, "animation") >= animBefore + 5,
        TIMEOUT,
        10,
      );
      expect(animDone).toBe(true);

      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !stripAnsi(pane).includes("Opening…"), TIMEOUT);
      writeFileSync(fixture.release, "");

      await resizeAndWait(session, fixture.trace, 40, 24);
      const narrowLines = trimmedPaneLines(await session.capturePane());
      expect(narrowLines[2]).toBe(`Sessions ${count}  [All workspaces]`);
      expect(narrowLines[narrowLines.length - 1]).toBe("↑↓ move  tab scope  enter  esc");

      const traceSlice = readTraceFile(fixture.trace).slice(navStartOffset);
      const { slowPasses, attempts } = parseResumeFrameTrace(traceSlice);
      const committedAttempts = attempts.filter((entry) => entry.outcome === "committed");
      expect(committedAttempts.length).toBeGreaterThanOrEqual(14);
      const attemptDurs = committedAttempts.map((entry) => entry.durMs);
      const p50Ms = percentile(attemptDurs, 0.5);
      const p80Ms = percentile(attemptDurs, 0.8);

      // Ignore 0-frame passes (debug_trace appendLineToFile does synchronous
      // open/flock/write/close inside commit_us and can stall on shared VFS).
      // Sustained O(R * N^2) stalls every frame (17/17 on unpatched baseline,
      // p50 ~64 ms), whereas an isolated host I/O stall leaves p50/p80 low.
      const slowComposition = slowPasses.filter((entry) => entry.frames > 0 && entry.compUs >= MAX_COMPOSITION_US);
      const maxCompUs = slowComposition.reduce((best, entry) => Math.max(best, entry.compUs), 0);
      const maxAllowedSpikes = Math.max(2, Math.floor(committedAttempts.length * 0.25));

      expect(readFileSync(fixture.stderr, "utf8")).toBe("");
      expect(
        p50Ms,
        `Median committed frame attempt was ${p50Ms} ms (limit < 15 ms, p80=${p80Ms} ms) in ${fixture.trace}`,
      ).toBeLessThan(15);
      expect(
        p80Ms,
        `p80 committed frame attempt was ${p80Ms} ms (limit < 25 ms, p50=${p50Ms} ms) in ${fixture.trace}`,
      ).toBeLessThan(25);
      expect(
        slowComposition.length,
        `Found ${slowComposition.length}/${committedAttempts.length} slow_pass composition frames (max comp_us=${maxCompUs}, p50=${p50Ms}ms, p80=${p80Ms}ms, allowed <= ${maxAllowedSpikes}) in ${fixture.trace}; first: ${slowComposition[0]?.line ?? "none"}`,
      ).toBeLessThanOrEqual(maxAllowedSpikes);
    } finally {
      if (session) await session.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  },
  120_000,
);

test.skipIf(!tmuxAvailable())(
  "outside fuzz (20 fixed seeds): resume menu stays fast and matches output",
  async () => {
    const count = 1_000;
    const fixture = createLargeCatalogFixture("fuzz", count);
    const gateway = startFakeGateway([]);
    const sizes: ReadonlyArray<readonly [number, number]> = [
      [120, 40],
      [80, 30],
      [48, 24],
      [100, 36],
      [112, 48],
    ];
    const queryChars = ["s", "e", "n", "1", "0", "z", " "];
    let session: TmuxSession | null = null;
    try {
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume l00000000000`,
        cwd: fixture.wsA,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "fake-resume-fuzz-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_TRACE_LOG: fixture.trace,
          FX_TRACE_SCOPES: FUZZ_CATALOG_TRACE_SCOPES,
          FX_UI_OBSERVE_DIR: undefined,
        },
        stderrPath: fixture.stderr,
        width: 120,
        height: 40,
        startupWaitMs: 0,
      });

      await session.waitForPane(
        (pane) => stripAnsi(pane).includes(`Sessions ${count}`) && stripAnsi(pane).includes("Restart fx there?"),
        TIMEOUT * 2,
      );
      let frames = countWireFrames(fixture.trace);
      await session.sendKeys("Up");
      frames = await waitForNextWireFrame(fixture.trace, frames);
      await session.waitForPane((pane) => !stripAnsi(pane).includes("Restart fx there?"), TIMEOUT);

      const fuzzStartOffset = readTraceFile(fixture.trace).length;
      let emptyPhaseEndOffset = fuzzStartOffset;
      let currentCols = 120;
      let currentQuery = "";
      let seedsCompleted = 0;

      for (let seed = 20261500; seed <= 20261519; seed += 1) {
        const rand = makeSeededRng(seed);
        const allowQueryEdits = seed >= 20261510;
        const steps = allowQueryEdits ? 4 : 3;

        for (let step = 0; step < steps; step += 1) {
          const paneBefore = stripAnsi(await session.capturePane());
          const visibleSessionRows = paneBefore
            .split("\n")
            .filter((line) => /^\s+session\s+\d+\b/.test(line)).length;
          const hasLoadMore = paneBefore.includes("Load more");
          const canMove = visibleSessionRows + (hasLoadMore ? 1 : 0) >= 2;
          const roll = rand();

          if (!allowQueryEdits) {
            if (roll < 0.78) {
              const prev = countWireFrames(fixture.trace);
              await session.sendKeys(rand() < 0.5 ? "Up" : "Down");
              frames = await waitForNextWireFrame(fixture.trace, prev);
            } else {
              const choices = sizes.filter(([cols]) => cols !== currentCols);
              const [nextCols, nextRows] = choices[Math.floor(rand() * choices.length)]!;
              currentCols = nextCols;
              frames = await resizeAndWait(session, fixture.trace, nextCols, nextRows);
            }
            continue;
          }

          if (roll < 0.35 && canMove) {
            const prev = countWireFrames(fixture.trace);
            const prevAttempts = countAttemptEnds(fixture.trace);
            const key = rand() < 0.5 ? "Up" : "Down";
            await session.sendKeys(key);
            const advanced = await waitForCondition(
              () => countWireFrames(fixture.trace) > prev || countAttemptEnds(fixture.trace) > prevAttempts,
              10_000,
              10,
            );
            expect(
              advanced,
              `seed=${seed} step=${step} key=${key} query=${JSON.stringify(currentQuery)} cols=${currentCols} rows=${visibleSessionRows} stalled\n${paneBefore}`,
            ).toBe(true);
            frames = countWireFrames(fixture.trace);
          } else if (roll < 0.65 && currentQuery.length < 5) {
            const ch = queryChars[Math.floor(rand() * queryChars.length)]!;
            currentQuery += ch;
            const prev = countWireFrames(fixture.trace);
            await session.sendLiteral(ch);
            frames = await waitForNextWireFrame(fixture.trace, prev);
            await session.waitForPane(
              (pane) =>
                stripAnsi(pane).includes("Sessions ") &&
                !stripAnsi(pane).includes("Loading sessions…") &&
                hasExactTwoDividers(pane, currentCols),
              TIMEOUT,
            );
          } else if (roll < 0.85 && currentQuery.length > 0) {
            currentQuery = currentQuery.slice(0, -1);
            const prev = countWireFrames(fixture.trace);
            await session.sendKeys("BSpace");
            frames = await waitForNextWireFrame(fixture.trace, prev);
            await session.waitForPane(
              (pane) =>
                stripAnsi(pane).includes("Sessions ") &&
                !stripAnsi(pane).includes("Loading sessions…") &&
                hasExactTwoDividers(pane, currentCols),
              TIMEOUT,
            );
          } else {
            const choices = sizes.filter(([cols]) => cols !== currentCols);
            const [nextCols, nextRows] = choices[Math.floor(rand() * choices.length)]!;
            currentCols = nextCols;
            frames = await resizeAndWait(session, fixture.trace, nextCols, nextRows);
          }
        }

        const lines = trimmedPaneLines(await session.capturePane());
        const header = lines.find((line) => line.startsWith("Sessions "));
        expect(header, `Missing Sessions header after seed ${seed}`).toBeDefined();
        const countMatch = header!.match(/^Sessions\s+(\d+)\b/);
        expect(countMatch, `Malformed header "${header}" after seed ${seed}`).not.toBeNull();
        const shownCount = Number(countMatch![1]);
        expect(shownCount).toBeGreaterThanOrEqual(0);
        expect(shownCount).toBeLessThanOrEqual(count);
        expect(header!.includes("[All workspaces]") || header!.includes("[Current workspace]")).toBe(true);

        const visibleIndices: number[] = [];
        for (const line of lines) {
          const rowMatch = line.match(/^\s+session\s+(\d+)\s+/);
          if (rowMatch) visibleIndices.push(Number(rowMatch[1]));
        }
        for (let i = 1; i < visibleIndices.length; i += 1) {
          expect(visibleIndices[i]!, `Out-of-order rows after seed ${seed}: ${visibleIndices.join(",")}`).toBeLessThan(
            visibleIndices[i - 1]!,
          );
        }
        if (!allowQueryEdits) {
          // Keep all 1,000 sessions loaded throughout the empty-query phase.
          expect(shownCount).toBe(count);
          expect(visibleIndices.length).toBeGreaterThan(0);
        } else if (shownCount === 0) {
          const joined = lines.join("\n");
          expect(joined.includes("No sessions found.") || joined.includes("Loading sessions…")).toBe(true);
        } else {
          expect(visibleIndices.length).toBeGreaterThan(0);
        }
        seedsCompleted += 1;
        if (seed === 20261509) emptyPhaseEndOffset = readTraceFile(fixture.trace).length;
      }

      expect(seedsCompleted).toBe(20);
      expect(frames).toBeGreaterThan(0);
      expect(readFileSync(fixture.stderr, "utf8")).toBe("");

      const fullTrace = readTraceFile(fixture.trace);
      expect(fullTrace).not.toContain("attempt_restore outcome=error");
      const emptyPhase = parseResumeFrameTrace(fullTrace.slice(fuzzStartOffset, emptyPhaseEndOffset));
      const emptyDurs = emptyPhase.attempts.filter((entry) => entry.outcome === "committed").map((entry) => entry.durMs);
      const emptyP50Ms = percentile(emptyDurs, 0.5);
      const emptyP80Ms = percentile(emptyDurs, 0.8);
      const emptySlow = emptyPhase.slowPasses.filter((entry) => entry.frames > 0 && entry.compUs >= MAX_COMPOSITION_US);
      const emptyAllowed = Math.max(2, Math.floor(emptyDurs.length * 0.25));

      const allPhase = parseResumeFrameTrace(fullTrace.slice(fuzzStartOffset));
      const allDurs = allPhase.attempts.filter((entry) => entry.outcome === "committed").map((entry) => entry.durMs);
      const allP50Ms = percentile(allDurs, 0.5);
      const allP90Ms = percentile(allDurs, 0.9);
      const allSlow = allPhase.slowPasses.filter((entry) => entry.frames > 0 && entry.compUs >= MAX_COMPOSITION_US);
      const maxCompUs = allSlow.reduce((best, entry) => Math.max(best, entry.compUs), 0);
      const allAllowed = Math.max(3, Math.floor(allDurs.length * 0.15));

      expect(emptyDurs.length).toBeGreaterThanOrEqual(20);
      expect(
        emptyP50Ms,
        `Empty-query 1000-session fuzz p50 was ${emptyP50Ms} ms (limit < 15 ms, p80=${emptyP80Ms} ms) in ${fixture.trace}`,
      ).toBeLessThan(15);
      expect(
        emptyP80Ms,
        `Empty-query 1000-session fuzz p80 was ${emptyP80Ms} ms (limit < 25 ms, p50=${emptyP50Ms} ms) in ${fixture.trace}`,
      ).toBeLessThan(25);
      expect(
        emptySlow.length,
        `Found ${emptySlow.length}/${emptyDurs.length} slow_pass frames during 1000-session fuzz phase (allowed <= ${emptyAllowed}) in ${fixture.trace}; first: ${emptySlow[0]?.line ?? "none"}`,
      ).toBeLessThanOrEqual(emptyAllowed);
      expect(
        allP50Ms,
        `Full 20-seed fuzz p50 was ${allP50Ms} ms (limit < 15 ms, p90=${allP90Ms} ms) in ${fixture.trace}`,
      ).toBeLessThan(15);
      expect(
        allP90Ms,
        `Full 20-seed fuzz p90 was ${allP90Ms} ms (limit < 25 ms, p50=${allP50Ms} ms) in ${fixture.trace}`,
      ).toBeLessThan(25);
      expect(
        allSlow.length,
        `Found ${allSlow.length}/${allDurs.length} slow_pass composition frames across 20 fuzz seeds (max comp_us=${maxCompUs}, p50=${allP50Ms}ms, p90=${allP90Ms}ms, allowed <= ${allAllowed}) in ${fixture.trace}; first: ${allSlow[0]?.line ?? "none"}`,
      ).toBeLessThanOrEqual(allAllowed);
    } finally {
      if (session) await session.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  },
  180_000,
);
