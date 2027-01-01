import { describe, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  symlinkSync,
  unlinkSync,
  utimesSync,
  watch,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  fxChildEnv,
  runTeardown,
} from "../evals/eval-helpers";
import { lastFxLoginKey, renewKeyedFxLogin, signInKeyedFxLogin } from "./fx-login-store";
import { bunSpawnFx } from "./fx-spawn";
import { SeededRng } from "./net-sandbox/prng";
import { fakeGatewayFinalText, TITLE_GENERATION_MARKER } from "./tmux-helpers";

const MODEL = "deepseek/deepseek-v4.1-flash-1214";
const NEW_MODEL = "deepseek/deepseek-v4.9-new-test";
const ULTRA_MODEL = "openai/gpt-99-nonexistent-test";
const CONTEXT_WINDOW = 131_072;
const TEST_API_KEY = "fake_api_key_1";
const OTHER_API_KEY = "fake_api_key_2";
const TEST_TIMEOUT_MS = 30_000;
const FUZZ_TIMEOUT_MS = 60_000;
const BARRIER_TIMEOUT_MS = 5_000;
const SPAWN_TIMEOUT_MS = 10_000;
const WATCH_TIMEOUT_MS = 1_000;
// Bounded negative-wait window while a Deferred barrier holds /models to check
// that an early chat or process exit does not arrive before release.
const NEGATIVE_PROBE_MS = 80;
const DAY_MS = 24 * 3_600 * 1_000;
const FUZZ_SEED = 0x73462026;
const MODELS_PATH = "/coding-agent/v1/models";
const CHAT_PATH = "/v4/ai/language-model";
const CREDITS_PATH = "/coding-agent/v1/credits";
const SHA256_JSON_RE = /^[0-9a-f]{64}\.json$/;
const CRASH_STDERR_RE =
  /panic:|reached unreachable|Segmentation fault|SIGSEGV|SIGABRT|Assertion failed|AddressSanitizer|ThreadSanitizer|Bus error/i;

class Deferred<T = void> {
  promise: Promise<T>;
  resolve!: (value: T) => void;
  settled = false;

  constructor() {
    this.promise = new Promise<T>((res) => {
      this.resolve = (value: T) => {
        if (this.settled) return;
        this.settled = true;
        res(value);
      };
    });
  }
}

async function waitWithTimeout<T>(promise: Promise<T>, timeoutMs: number): Promise<boolean> {
  const sentinel = Symbol("timeout");
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    const winner = await Promise.race([
      promise,
      new Promise<typeof sentinel>((res) => {
        timer = setTimeout(() => res(sentinel), timeoutMs);
      }),
    ]);
    return winner !== sentinel;
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}

interface IsolatedHome {
  home: string;
  fxHome: string;
  ws: string;
}

function makeIsolatedHome(registry: string[]): IsolatedHome {
  const home = realpathSync(createIsolatedTestHome());
  registry.push(home);
  const fxHome = join(home, ".fx");
  const ws = join(home, "ws");
  mkdirSync(fxHome, { recursive: true, mode: 0o700 });
  chmodSync(fxHome, 0o700);
  mkdirSync(ws, { recursive: true, mode: 0o700 });
  writeFileSync(join(fxHome, "settings.json"), '{"auto_upgrade":false}\n', { mode: 0o600 });
  return { home, fxHome, ws };
}

interface ModelSpec {
  id?: string;
  name?: string;
  ownedBy?: string;
  contextWindow?: number;
  maxTokens: number;
  tags: string[];
  efforts?: string[];
  fast?: boolean;
  ultrafast?: boolean;
}

function buildModelsListPayload(specs: ModelSpec[]): Record<string, unknown> {
  return {
    object: "list",
    data: specs.map((spec) => {
      const row: Record<string, unknown> = {
        id: spec.id ?? MODEL,
        type: "language",
        tags: spec.tags,
        context_window: spec.contextWindow ?? CONTEXT_WINDOW,
        max_tokens: spec.maxTokens,
      };
      if (spec.name !== undefined) row.name = spec.name;
      if (spec.ownedBy !== undefined) row.owned_by = spec.ownedBy;
      if (spec.efforts !== undefined) {
        row.reasoning_options = [{ type: "effort", values: spec.efforts }];
      }
      if (spec.fast) row.fast_options = [{ type: "toggle" }];
      if (spec.ultrafast) {
        row.pricing = {
          service_tiers: { ultrafast: { input: "0.00006", output: "0.0003" } },
        };
      }
      return row;
    }),
  };
}

function buildModelsPayload(spec: ModelSpec): Record<string, unknown> {
  return buildModelsListPayload([spec]);
}

interface StoredCatalogEntry {
  id: string;
  model_type: string;
  has_tool_use?: boolean;
  has_reasoning?: boolean;
  reasoning_efforts?: string[];
  supports_fast_mode?: boolean;
  supports_ultrafast_mode?: boolean;
  has_vision?: boolean;
  context_window?: number;
  max_tokens?: number;
}

interface StoredCatalogFile {
  version: number;
  models: StoredCatalogEntry[];
}

function sha256Hex(input: string): string {
  return createHash("sha256").update(input, "utf8").digest("hex");
}

const ACCOUNT_SCOPED_SOURCES = new Set(["fx_login", "chatgpt_subscription", "grok_subscription", "google_subscription"]);

function accessScopeDigest(level: "authenticated" | "public_only" | "host_managed", source: string | null, accountId: string | null = null, teamContext: string | null = null, token: string | null = null): Buffer {
  if (level !== "authenticated" || source === "host_managed") return Buffer.alloc(32);
  const effectiveToken = source !== null && ACCOUNT_SCOPED_SOURCES.has(source) ? (accountId ? null : token) : source === "vercel_oidc_token" ? null : token;
  const hash = createHash("sha256");
  const len = Buffer.alloc(8);
  for (const field of [source, accountId, teamContext, effectiveToken]) {
    if (field === null) { hash.update(Buffer.from([0])); continue; }
    const bytes = Buffer.from(field, "utf8");
    len.writeBigUInt64LE(BigInt(bytes.byteLength));
    hash.update(Buffer.from([1])).update(len).update(bytes);
  }
  return hash.digest();
}

function digestCatalogFileName(scope: string, source: string | null, scopeDigest: Buffer | null, level = "authenticated", reason = ""): string {
  const hash = createHash("sha256").update(`${scope}\0${level}\0${source ?? ""}\0${reason}`, "utf8");
  if (scopeDigest !== null) hash.update(Buffer.from([0])).update(scopeDigest);
  return `${hash.digest("hex")}.json`;
}

function expectedCatalogFileName(modelsUrl: string, apiKey: string = TEST_API_KEY, modelsUrlOverride: string = modelsUrl): string {
  const scope = `${modelsUrl}\n${modelsUrlOverride}\n\n\n${sha256Hex(`api_key\0${apiKey}\0`).slice(0, 32)}`;
  return digestCatalogFileName(scope, "ai_gateway_api_key", accessScopeDigest("authenticated", "ai_gateway_api_key", null, null, apiKey));
}

function catalogDir(fxHome: string): string {
  return join(fxHome, "model-catalog");
}

function listCatalogFiles(fxHome: string): string[] {
  const dir = catalogDir(fxHome);
  if (!existsSync(dir)) return [];
  const out: string[] = [];
  const walk = (cur: string) => {
    for (const ent of readdirSync(cur, { withFileTypes: true })) {
      const full = join(cur, ent.name);
      if (ent.isDirectory()) walk(full);
      else out.push(full);
    }
  };
  walk(dir);
  return out.sort();
}

function readCatalogFile(filePath: string): StoredCatalogFile {
  return JSON.parse(readFileSync(filePath, "utf8")) as StoredCatalogFile;
}

function findModelInCatalog(file: StoredCatalogFile, id: string = MODEL): StoredCatalogEntry | undefined {
  return file.models.find((m) => m.id === id);
}

function writePrivateCatalogBytes(fxHome: string, fileName: string, bytes: Uint8Array | string): string {
  const dir = catalogDir(fxHome);
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  chmodSync(fxHome, 0o700);
  chmodSync(dir, 0o700);
  const filePath = join(dir, fileName);
  writeFileSync(filePath, bytes, { mode: 0o600 });
  chmodSync(filePath, 0o600);
  return filePath;
}

function setFileMtimeMs(filePath: string, targetMs: number): ReturnType<typeof statSync> {
  const ts = new Date(targetMs);
  utimesSync(filePath, ts, ts);
  let st = statSync(filePath);
  if (targetMs < 0 && st.mtimeMs > 0) {
    // Guard against filesystems that clamp or ignore negative epoch timestamps.
    const epoch = new Date(0);
    utimesSync(filePath, epoch, epoch);
    st = statSync(filePath);
  }
  return st;
}

function setFileMtimeOffset(filePath: string, offsetMs: number): ReturnType<typeof statSync> {
  return setFileMtimeMs(filePath, Date.now() + offsetMs);
}

function writeSeedCatalogFile(
  fxHome: string,
  modelsUrl: string,
  offsetMs: number,
  entries: StoredCatalogEntry[],
  apiKey: string = TEST_API_KEY,
) {
  const fileName = expectedCatalogFileName(modelsUrl, apiKey);
  const bytes = JSON.stringify({
    version: 1,
    models: entries.map((e) => ({
      id: e.id,
      model_type: e.model_type,
      has_tool_use: e.has_tool_use ?? true,
      has_reasoning: e.has_reasoning ?? false,
      reasoning_efforts: e.reasoning_efforts ?? [],
      supports_fast_mode: e.supports_fast_mode ?? false,
      supports_ultrafast_mode: e.supports_ultrafast_mode ?? false,
      has_vision: e.has_vision ?? false,
      context_window: e.context_window ?? CONTEXT_WINDOW,
      max_tokens: e.max_tokens ?? 16_384,
    })),
  } satisfies StoredCatalogFile);
  const filePath = writePrivateCatalogBytes(fxHome, fileName, bytes);
  return { filePath, fileName, bytes, stat: setFileMtimeOffset(filePath, offsetMs) };
}

function assertSinglePrivateCatalogFile(fxHome: string, expectedName?: string) {
  const files = listCatalogFiles(fxHome);
  expect(files.length).toBe(1);
  const filePath = files[0]!;
  const fileName = filePath.split("/").pop()!;
  expect(fileName).toMatch(SHA256_JSON_RE);
  if (expectedName !== undefined) expect(fileName).toBe(expectedName);
  expect(statSync(catalogDir(fxHome)).mode & 0o777).toBe(0o700);
  const stat = statSync(filePath);
  expect(stat.mode & 0o777).toBe(0o600);
  const bytes = readFileSync(filePath, "utf8");
  const parsed = JSON.parse(bytes) as StoredCatalogFile;
  expect(parsed.version).toBe(1);
  return { filePath, fileName, stat, parsed, bytes };
}

function watchCatalogUntil(fxHome: string, predicate: () => boolean, timeoutMs: number): Promise<boolean> {
  const check = () => {
    try {
      return predicate();
    } catch {
      return false;
    }
  };
  if (check()) return Promise.resolve(true);
  const dir = catalogDir(fxHome);
  const watchTarget = existsSync(dir) ? dir : fxHome;
  return new Promise<boolean>((resolvePromise) => {
    let done = false;
    let watcher: ReturnType<typeof watch> | null = null;
    const finish = (ok: boolean) => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      clearInterval(poll);
      try {
        watcher?.close();
      } catch {}
      resolvePromise(ok);
    };
    const timer = setTimeout(() => finish(check()), timeoutMs);
    const poll = setInterval(() => {
      if (check()) finish(true);
    }, 20);
    try {
      watcher = watch(watchTarget, { persistent: false }, () => {
        if (check()) finish(true);
      });
      watcher.on("error", () => {
        if (check()) finish(true);
      });
    } catch {}
    if (check()) finish(true);
  });
}

type ReqKind = "models" | "credits" | "chat_parent" | "chat_child" | "title_gen" | "review" | "other";

interface EnvelopeEvent {
  seq: number;
  kind: ReqKind;
  method: string;
  path: string;
  specVersion: string | null;
}

interface ModelsAttempt {
  authorization: string | null;
  sendHeadMonoMs: number | null;
  sendEndMonoMs: number | null;
  status: number;
  aborted: boolean;
  abortedDeferred: Deferred<void>;
  settled: Deferred<void>;
}

interface ChatCapture {
  model: string | null;
  authorization: string | null;
  recvMonoMs: number;
  body: Record<string, unknown>;
  hasVisionTool: boolean;
}

interface ModelsReplySpec {
  status: number;
  data: unknown;
}

interface PhaseBehavior {
  modelsReply: (attempt: ModelsAttempt) => ModelsReplySpec;
  modelsRelease?: Deferred<void>;
  parentRelease?: Deferred<void>;
  onParentBeforeSend?: (capture: ChatCapture, phase: PhaseRecorder) => Promise<void>;
}

class PhaseRecorder {
  modelsArrived = new Deferred<ModelsAttempt>();
  chatArrived = new Deferred<ChatCapture>();
  models: ModelsAttempt[] = [];
  chats: ChatCapture[] = [];
  titles = 0;
  children = 0;
  private settledWaiters: Array<{ target: number; deferred: Deferred<void> }> = [];
  behavior: PhaseBehavior;

  constructor(behavior: PhaseBehavior) {
    this.behavior = behavior;
  }

  recordModelsArrival(attempt: ModelsAttempt): void {
    this.models.push(attempt);
    if (!this.modelsArrived.settled) this.modelsArrived.resolve(attempt);
  }

  recordModelsSettled(attempt: ModelsAttempt): void {
    attempt.settled.resolve();
    const settledCount = this.models.filter((m) => m.settled.settled).length;
    for (const w of this.settledWaiters) {
      if (settledCount >= w.target) w.deferred.resolve();
    }
  }

  waitModelsSettledCount(target: number, timeoutMs = BARRIER_TIMEOUT_MS): Promise<boolean> {
    if (this.models.filter((m) => m.settled.settled).length >= target) return Promise.resolve(true);
    const deferred = new Deferred<void>();
    this.settledWaiters.push({ target, deferred });
    return waitWithTimeout(deferred.promise, timeoutMs);
  }

  async waitAllModelsSettled(timeoutMs = BARRIER_TIMEOUT_MS): Promise<void> {
    if (this.models.length === 0) return;
    await waitWithTimeout(Promise.allSettled(this.models.map((m) => m.settled.promise)), timeoutMs);
  }
}

function contentToText(content: unknown): string {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) return content.map(contentToText).join("");
  if (content && typeof content === "object") {
    const obj = content as Record<string, unknown>;
    return [obj.text, obj.value, obj.content].map(contentToText).join("");
  }
  return "";
}

function isChildChat(parsed: Record<string, unknown>, raw: string): boolean {
  if (raw.includes("<subagent_role>")) return true;
  const prompt = Array.isArray(parsed.prompt) ? (parsed.prompt as Array<Record<string, unknown>>) : [];
  return prompt.some((m) => m.role === "system" && /You are the subagent "[^"]+"/.test(contentToText(m.content)));
}

class BarrierGateway {
  private server: ReturnType<typeof Bun.serve>;
  private t0 = performance.now();
  private seq = 0;
  private active: PhaseRecorder | null = null;
  private activeControllers = new Set<AbortController>();
  private stopped = false;

  readonly baseUrl: string;
  readonly chatUrl: string;
  readonly modelsUrl: string;
  readonly creditsUrl: string;
  readonly events: EnvelopeEvent[] = [];

  constructor() {
    this.server = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      idleTimeout: 60,
      fetch: (req) => this.handle(req),
    });
    this.baseUrl = `http://127.0.0.1:${this.server.port}`;
    this.chatUrl = `${this.baseUrl}${CHAT_PATH}`;
    this.modelsUrl = `${this.baseUrl}${MODELS_PATH}`;
    this.creditsUrl = `${this.baseUrl}${CREDITS_PATH}`;
  }

  private nowMonoMs(): number {
    return Number((performance.now() - this.t0).toFixed(3));
  }

  setPhase(phase: PhaseRecorder): void {
    this.active = phase;
  }

  private awaitGateOrAbort(gate: Deferred<void> | undefined, reqSignal: AbortSignal, localAc: AbortController): Promise<boolean> {
    if (!gate || gate.settled) return Promise.resolve(reqSignal.aborted || localAc.signal.aborted);
    if (reqSignal.aborted || localAc.signal.aborted) return Promise.resolve(true);
    return new Promise<boolean>((resolvePromise) => {
      let done = false;
      const finish = (aborted: boolean) => {
        if (done) return;
        done = true;
        reqSignal.removeEventListener("abort", onAbort);
        localAc.signal.removeEventListener("abort", onAbort);
        resolvePromise(aborted);
      };
      const onAbort = () => finish(true);
      reqSignal.addEventListener("abort", onAbort, { once: true });
      localAc.signal.addEventListener("abort", onAbort, { once: true });
      gate.promise.then(() => finish(reqSignal.aborted || localAc.signal.aborted));
    });
  }

  private async handle(req: Request): Promise<Response> {
    const seq = ++this.seq;
    const recvMonoMs = this.nowMonoMs();
    const method = req.method;
    const path = new URL(req.url).pathname;
    const authorization = req.headers.get("authorization");
    const specVersion = req.headers.get("ai-language-model-specification-version");
    const localAc = new AbortController();
    this.activeControllers.add(localAc);
    let kind: ReqKind = "other";

    try {
      if (method === "GET" && path === MODELS_PATH) {
        kind = "models";
        const phase = this.active;
        if (!phase) return Response.json({ error: "no active phase" }, { status: 500 });
        const attempt: ModelsAttempt = {
          authorization,
          sendHeadMonoMs: null,
          sendEndMonoMs: null,
          status: 0,
          aborted: false,
          abortedDeferred: new Deferred<void>(),
          settled: new Deferred<void>(),
        };
        const markAborted = () => {
          if (attempt.sendHeadMonoMs === null && !attempt.aborted) {
            attempt.aborted = true;
            attempt.status = 0;
            attempt.sendEndMonoMs = this.nowMonoMs();
            attempt.abortedDeferred.resolve();
          }
        };
        req.signal.addEventListener("abort", markAborted, { once: true });
        phase.recordModelsArrival(attempt);
        try {
          const aborted = await this.awaitGateOrAbort(phase.behavior.modelsRelease, req.signal, localAc);
          if (aborted || req.signal.aborted || localAc.signal.aborted) {
            markAborted();
            return new Response(null, { status: 499 });
          }
          const reply = phase.behavior.modelsReply(attempt);
          const buf = Buffer.from(JSON.stringify(reply.data), "utf8");
          attempt.status = reply.status;
          attempt.sendHeadMonoMs = this.nowMonoMs();
          attempt.sendEndMonoMs = attempt.sendHeadMonoMs;
          return new Response(buf, {
            status: reply.status,
            headers: {
              "content-type": "application/json",
              "content-length": String(buf.byteLength),
            },
          });
        } finally {
          req.signal.removeEventListener("abort", markAborted);
          if (attempt.sendEndMonoMs === null) attempt.sendEndMonoMs = this.nowMonoMs();
          phase.recordModelsSettled(attempt);
        }
      }

      if (method === "GET" && path === CREDITS_PATH) {
        kind = "credits";
        return Response.json({ balance: "10.00", total_used: "0.00", token_pass: null });
      }

      if (method === "POST" && path === CHAT_PATH) {
        const raw = await req.text();
        let parsed: Record<string, unknown> = {};
        try {
          parsed = JSON.parse(raw) as Record<string, unknown>;
        } catch {}
        const phase = this.active;
        if (raw.includes(TITLE_GENERATION_MARKER)) {
          kind = "title_gen";
          if (phase) phase.titles += 1;
          return fakeGatewayFinalText("Short synthetic title");
        }
        if (raw.includes("<review_data")) {
          kind = "review";
          return fakeGatewayFinalText("OK");
        }
        if (isChildChat(parsed, raw)) {
          kind = "chat_child";
          if (phase) phase.children += 1;
          return fakeGatewayFinalText("CHILD_OK");
        }
        kind = "chat_parent";
        const tools = Array.isArray(parsed.tools) ? (parsed.tools as Array<Record<string, unknown>>) : [];
        const capture: ChatCapture = {
          model: req.headers.get("ai-language-model-id"),
          authorization,
          recvMonoMs,
          body: parsed,
          hasVisionTool: tools.some((t) => t.name === "vision"),
        };
        if (phase) {
          phase.chats.push(capture);
          if (!phase.chatArrived.settled) phase.chatArrived.resolve(capture);
          if (phase.behavior.onParentBeforeSend) await phase.behavior.onParentBeforeSend(capture, phase);
          if (await this.awaitGateOrAbort(phase.behavior.parentRelease, req.signal, localAc)) {
            return new Response(null, { status: 499 });
          }
        }
        return fakeGatewayFinalText("OK");
      }

      return new Response("not found", { status: 404 });
    } finally {
      this.activeControllers.delete(localAc);
      this.events.push({ seq, kind, method, path, specVersion });
    }
  }

  stop(): void {
    if (this.stopped) return;
    this.stopped = true;
    for (const ac of this.activeControllers) ac.abort();
    this.activeControllers.clear();
    this.server.stop(true);
  }
}

interface FxResult {
  exitCode: number | null;
  signalCode: string | null;
  timedOut: boolean;
  stdout: string;
  stderr: string;
  json: Record<string, unknown> | null;
}

async function runFxOnce(opts: {
  gw: BarrierGateway;
  args: string[];
  home: string;
  cwd: string;
  extraEnv?: Record<string, string | undefined>;
  timeoutMs?: number;
}): Promise<FxResult> {
  const proc = bunSpawnFx(opts.args, {
    cwd: opts.cwd,
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe",
    env: fxChildEnv({
      HOME: opts.home,
      FX_HOME: join(opts.home, ".fx"),
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_DISABLE_KEYCHAIN: "1",
      NO_COLOR: "1",
      AI_GATEWAY_API_KEY: TEST_API_KEY,
      FX_GATEWAY_BASE_URL: opts.gw.baseUrl,
      FX_GATEWAY_CHAT_URL: opts.gw.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: opts.gw.modelsUrl,
      FX_TEST_GATEWAY_CREDITS_URL: opts.gw.creditsUrl,
      ...(opts.extraEnv ?? {}),
    }),
  });
  let timedOut = false;
  let sigkillTimer: ReturnType<typeof setTimeout> | undefined;
  const killTimer = setTimeout(() => {
    timedOut = true;
    try {
      proc.kill("SIGTERM");
    } catch {}
    sigkillTimer = setTimeout(() => {
      try {
        proc.kill("SIGKILL");
      } catch {}
    }, 500);
  }, opts.timeoutMs ?? SPAWN_TIMEOUT_MS);
  try {
    const [stdout, stderr, exitCode] = await Promise.all([
      new Response(proc.stdout).text(),
      new Response(proc.stderr).text(),
      proc.exited,
    ]);
    let json: Record<string, unknown> | null = null;
    try {
      json = JSON.parse(stdout) as Record<string, unknown>;
    } catch {}
    return { exitCode, signalCode: proc.signalCode ?? null, timedOut, stdout, stderr, json };
  } finally {
    clearTimeout(killTimer);
    if (sigkillTimer !== undefined) clearTimeout(sigkillTimer);
  }
}

function askArgs(prompt: string, extra: string[] = []): string[] {
  return ["ask", "--full-access", "--json", "--model", MODEL, ...extra, prompt];
}

function assertNoCrash(res: FxResult, context?: string): void {
  const note = context ? ` (${context})` : "";
  if (res.timedOut) throw new Error(`fx timed out${note}; stderr=${res.stderr.slice(-400)}`);
  expect(res.signalCode).toBeNull();
  expect(res.stderr).not.toMatch(CRASH_STDERR_RE);
}

function assertAllGatewayEnvelopes(gw: BarrierGateway): void {
  for (const ev of gw.events) {
    if (ev.kind === "models") {
      expect(ev.method).toBe("GET");
      expect(ev.path).toBe(MODELS_PATH);
    } else if (ev.kind === "credits") {
      expect(ev.method).toBe("GET");
      expect(ev.path).toBe(CREDITS_PATH);
    } else if (ev.kind === "other") {
      throw new Error(`Unexpected gateway request: ${ev.method} ${ev.path} (seq=${ev.seq})`);
    } else {
      expect(ev.method).toBe("POST");
      expect(ev.path).toBe(CHAT_PATH);
      expect(ev.specVersion).toBe("4");
    }
  }
}

type ReplySource = ModelsReplySpec | ((attempt: ModelsAttempt) => ModelsReplySpec);

function toReplyFn(reply: ReplySource): (attempt: ModelsAttempt) => ModelsReplySpec {
  return typeof reply === "function" ? reply : () => reply;
}

async function runWaitingForModels(opts: {
  gw: BarrierGateway;
  args: string[];
  iso: IsolatedHome;
  modelsReply: ReplySource;
  extraEnv?: Record<string, string | undefined>;
}) {
  const modelsRelease = new Deferred<void>();
  const phase = new PhaseRecorder({ modelsReply: toReplyFn(opts.modelsReply), modelsRelease });
  opts.gw.setPhase(phase);
  const procPromise = runFxOnce({
    gw: opts.gw,
    args: opts.args,
    home: opts.iso.home,
    cwd: opts.iso.ws,
    extraEnv: opts.extraEnv,
  });
  let modelsArrived = false;
  let chatArrivedBeforeRelease = false;
  try {
    modelsArrived = await waitWithTimeout(phase.modelsArrived.promise, BARRIER_TIMEOUT_MS);
    if (modelsArrived) chatArrivedBeforeRelease = await waitWithTimeout(phase.chatArrived.promise, NEGATIVE_PROBE_MS);
  } finally {
    modelsRelease.resolve();
  }
  const res = await procPromise;
  await phase.waitAllModelsSettled();
  return { res, phase, modelsArrived, chatArrivedBeforeRelease };
}

async function runSendFirstParallel(opts: {
  gw: BarrierGateway;
  args: string[];
  iso: IsolatedHome;
  modelsReply: ReplySource;
  extraEnv?: Record<string, string | undefined>;
}) {
  const modelsRelease = new Deferred<void>();
  const parentRelease = new Deferred<void>();
  const phase = new PhaseRecorder({ modelsReply: toReplyFn(opts.modelsReply), modelsRelease, parentRelease });
  opts.gw.setPhase(phase);
  const procPromise = runFxOnce({
    gw: opts.gw,
    args: opts.args,
    home: opts.iso.home,
    cwd: opts.iso.ws,
    extraEnv: opts.extraEnv,
  });
  let bothArrivedBeforeRelease = false;
  let modelsStillHeldAtChat = false;
  let abortedBeforeStop = false;
  let res: FxResult;
  try {
    bothArrivedBeforeRelease = await waitWithTimeout(
      Promise.all([phase.modelsArrived.promise, phase.chatArrived.promise]),
      BARRIER_TIMEOUT_MS,
    );
    modelsStillHeldAtChat =
      bothArrivedBeforeRelease &&
      phase.models.length >= 1 &&
      phase.models[0]!.sendHeadMonoMs === null &&
      !phase.models[0]!.aborted;
    parentRelease.resolve();
    if (!bothArrivedBeforeRelease) modelsRelease.resolve();
    res = await procPromise;
    if (bothArrivedBeforeRelease && phase.models.length >= 1) {
      abortedBeforeStop = await waitWithTimeout(phase.models[0]!.abortedDeferred.promise, BARRIER_TIMEOUT_MS);
    }
  } finally {
    parentRelease.resolve();
    modelsRelease.resolve();
  }
  await phase.waitAllModelsSettled();
  return { res, phase, bothArrivedBeforeRelease, modelsStillHeldAtChat, abortedBeforeStop };
}

async function runSettled(opts: {
  gw: BarrierGateway;
  args: string[];
  iso: IsolatedHome;
  modelsReply: ReplySource;
  waitForModelsCount?: number;
  afterModelsSettled?: (phase: PhaseRecorder) => Promise<void>;
  extraEnv?: Record<string, string | undefined>;
}) {
  const targetCount = opts.waitForModelsCount ?? 1;
  const phase = new PhaseRecorder({
    modelsReply: toReplyFn(opts.modelsReply),
    onParentBeforeSend: async (_cap, p) => {
      await p.waitModelsSettledCount(targetCount, BARRIER_TIMEOUT_MS);
      if (opts.afterModelsSettled) await opts.afterModelsSettled(p);
    },
  });
  opts.gw.setPhase(phase);
  const res = await runFxOnce({
    gw: opts.gw,
    args: opts.args,
    home: opts.iso.home,
    cwd: opts.iso.ws,
    extraEnv: opts.extraEnv,
  });
  await phase.waitAllModelsSettled();
  return { res, phase };
}

async function runRealSeed(opts: {
  gw: BarrierGateway;
  iso: IsolatedHome;
  specs: ModelSpec[];
  model?: string;
  apiKey?: string;
}) {
  const { res, phase } = await runSettled({
    gw: opts.gw,
    args: ["ask", "--full-access", "--json", "--model", opts.model ?? MODEL, "Seed catalog"],
    iso: opts.iso,
    modelsReply: { status: 200, data: buildModelsListPayload(opts.specs) },
    extraEnv: opts.apiKey ? { AI_GATEWAY_API_KEY: opts.apiKey } : undefined,
  });
  assertNoCrash(res);
  expect(res.exitCode).toBe(0);
  expect(phase.models.length).toBeGreaterThanOrEqual(1);
  expect(phase.models[0]!.status).toBe(200);
  expect(phase.models[0]!.aborted).toBe(false);
  return { res, phase, files: listCatalogFiles(opts.iso.fxHome) };
}

function getNested(obj: unknown, ...keys: string[]): unknown {
  let cur: unknown = obj;
  for (const key of keys) {
    if (!cur || typeof cur !== "object") return undefined;
    cur = (cur as Record<string, unknown>)[key];
  }
  return cur;
}

async function withGateways<T>(
  count: number,
  fn: (gws: BarrierGateway[], makeHome: () => IsolatedHome) => Promise<T>,
): Promise<T> {
  const homes: string[] = [];
  const gws = Array.from({ length: count }, () => new BarrierGateway());
  let bodyFailed = false;
  try {
    return await fn(gws, () => makeIsolatedHome(homes));
  } catch (err) {
    bodyFailed = true;
    throw err;
  } finally {
    await runTeardown(
      [
        ...gws.map((gw, i) => [`stopGateway-${i}`, () => gw.stop()] as const),
        ...homes.map((home, i) => [`cleanupHome-${i}`, () => cleanupIsolatedTestHome(home)] as const),
      ],
      bodyFailed,
    );
  }
}

describe("model catalog disk cache", () => {
  test(
    "cold start waits for /models before sending chat and applies capabilities",
    async () => {
      await withGateways(1, async ([gw], makeHome) => {
        const vis = await runWaitingForModels({
          gw: gw!,
          args: askArgs("Reply with OK"),
          iso: makeHome(),
          modelsReply: { status: 200, data: buildModelsPayload({ maxTokens: 65_536, tags: ["tool-use", "vision"] }) },
        });
        const noVis = await runWaitingForModels({
          gw: gw!,
          args: askArgs("Reply with OK"),
          iso: makeHome(),
          modelsReply: { status: 200, data: buildModelsPayload({ maxTokens: 32_768, tags: ["tool-use"] }) },
        });
        gw!.stop();

        assertNoCrash(vis.res);
        expect(vis.res.exitCode).toBe(0);
        expect(vis.modelsArrived).toBe(true);
        expect(vis.chatArrivedBeforeRelease).toBe(false);
        expect(vis.phase.models[0]!.authorization).toBe(`Bearer ${TEST_API_KEY}`);
        expect(vis.phase.chats[0]!.model).toBe(MODEL);
        expect(vis.phase.chats[0]!.recvMonoMs).toBeGreaterThanOrEqual(vis.phase.models[0]!.sendEndMonoMs!);
        expect(vis.phase.chats[0]!.body.maxOutputTokens).toBe(65_536);
        expect(vis.phase.chats[0]!.hasVisionTool).toBe(false);

        assertNoCrash(noVis.res);
        expect(noVis.res.exitCode).toBe(0);
        expect(noVis.modelsArrived).toBe(true);
        expect(noVis.chatArrivedBeforeRelease).toBe(false);
        expect(noVis.phase.chats[0]!.recvMonoMs).toBeGreaterThanOrEqual(noVis.phase.models[0]!.sendEndMonoMs!);
        expect(noVis.phase.chats[0]!.body.maxOutputTokens).toBe(32_768);
        expect(noVis.phase.chats[0]!.hasVisionTool).toBe(true);
        assertAllGatewayEnvelopes(gw!);
      });
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "--no-save creates no catalog copy and leaves existing files untouched",
    async () => {
      await withGateways(1, async ([gw], makeHome) => {
        const live = { status: 200, data: buildModelsPayload({ maxTokens: 65_536, tags: ["tool-use", "vision"] }) };

        const emptyIso = makeHome();
        const emptyRun = await runSettled({
          gw: gw!,
          args: askArgs("Empty nosave", ["--no-save"]),
          iso: emptyIso,
          modelsReply: live,
        });
        assertNoCrash(emptyRun.res);
        expect(emptyRun.res.exitCode).toBe(0);
        expect(existsSync(catalogDir(emptyIso.fxHome))).toBe(false);

        const freshIso = makeHome();
        const freshSeed = writeSeedCatalogFile(freshIso.fxHome, gw!.modelsUrl, -60_000, [
          { id: MODEL, model_type: "language", has_vision: true, max_tokens: 32_768 },
        ]);
        const freshRun = await runSettled({
          gw: gw!,
          args: askArgs("Fresh nosave", ["--no-save"]),
          iso: freshIso,
          modelsReply: live,
        });
        assertNoCrash(freshRun.res);
        expect(freshRun.res.exitCode).toBe(0);
        expect(listCatalogFiles(freshIso.fxHome)).toEqual([freshSeed.filePath]);
        const freshAfter = statSync(freshSeed.filePath);
        expect(readFileSync(freshSeed.filePath, "utf8")).toBe(freshSeed.bytes);
        expect(freshAfter.ino).toBe(freshSeed.stat.ino);
        expect(freshAfter.mtimeMs).toBe(freshSeed.stat.mtimeMs);

        const expIso = makeHome();
        const expSeed = writeSeedCatalogFile(expIso.fxHome, gw!.modelsUrl, -25 * 3_600 * 1_000, [
          { id: MODEL, model_type: "language", has_vision: false, max_tokens: 16_384 },
        ]);
        const expRun = await runWaitingForModels({
          gw: gw!,
          args: askArgs("Expired nosave", ["--no-save"]),
          iso: expIso,
          modelsReply: live,
        });
        gw!.stop();

        assertNoCrash(expRun.res);
        expect(expRun.res.exitCode).toBe(0);
        expect(expRun.modelsArrived).toBe(true);
        expect(expRun.chatArrivedBeforeRelease).toBe(false);
        expect(expRun.phase.chats[0]!.body.maxOutputTokens).toBe(65_536);
        expect(expRun.phase.chats[0]!.hasVisionTool).toBe(false);
        const expAfter = statSync(expSeed.filePath);
        expect(readFileSync(expSeed.filePath, "utf8")).toBe(expSeed.bytes);
        expect(expAfter.ino).toBe(expSeed.stat.ino);
        expect(expAfter.mtimeMs).toBe(expSeed.stat.mtimeMs);
        assertAllGatewayEnvelopes(gw!);
      });
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "invalid --effort is rejected in text and JSON modes without sending chat",
    async () => {
      await withGateways(1, async ([gw], makeHome) => {
        const iso = makeHome();
        const reply: ModelsReplySpec = {
          status: 200,
          data: buildModelsPayload({
            maxTokens: 65_536,
            tags: ["tool-use", "reasoning", "vision"],
            efforts: ["low", "medium", "high"],
          }),
        };
        const txt = await runSettled({
          gw: gw!,
          args: ["ask", "--full-access", "--model", MODEL, "--effort", "invalid_effort_xyz", "Reply with OK"],
          iso,
          modelsReply: reply,
        });
        const js = await runSettled({
          gw: gw!,
          args: askArgs("Reply with OK", ["--effort", "invalid_effort_xyz"]),
          iso,
          modelsReply: reply,
        });
        gw!.stop();

        assertNoCrash(txt.res);
        expect(txt.res.exitCode).toBe(2);
        expect(txt.phase.models.length).toBeGreaterThanOrEqual(1);
        expect(txt.res.stderr).toContain("invalid_effort_xyz");
        expect(txt.phase.chats.length + txt.phase.children + txt.phase.titles).toBe(0);

        assertNoCrash(js.res);
        expect(js.res.exitCode).toBe(2);
        expect(js.phase.models.length).toBeGreaterThanOrEqual(1);
        expect(js.res.json).toMatchObject({
          exit_code: 2,
          error: "UnavailableReasoningEffort",
          steps: 0,
          tool_calls: [],
        });
        expect(js.phase.chats.length + js.phase.children + js.phase.titles).toBe(0);
        assertAllGatewayEnvelopes(gw!);
      });
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "expired, future-skewed, failing, and empty catalogs are never served from a seeded copy",
    async () => {
      await withGateways(1, async ([gw], makeHome) => {
        const sentinel: StoredCatalogEntry = {
          id: MODEL,
          model_type: "language",
          has_tool_use: true,
          has_vision: false,
          context_window: CONTEXT_WINDOW,
          max_tokens: 16_384,
        };
        const past25h = -25 * 3_600 * 1_000;
        const future120s = 120 * 1_000;
        const live = { status: 200, data: buildModelsPayload({ maxTokens: 65_536, tags: ["tool-use", "vision"] }) };

        const isoA = makeHome();
        writeSeedCatalogFile(isoA.fxHome, gw!.modelsUrl, past25h, [sentinel]);
        const runA = await runWaitingForModels({ gw: gw!, args: askArgs("Expired 200"), iso: isoA, modelsReply: live });

        const isoB = makeHome();
        const seedB = writeSeedCatalogFile(isoB.fxHome, gw!.modelsUrl, past25h, [sentinel]);
        const runB = await runWaitingForModels({
          gw: gw!,
          args: askArgs("Expired 500"),
          iso: isoB,
          modelsReply: { status: 500, data: { error: "simulated outage" } },
        });

        const isoC = makeHome();
        writeSeedCatalogFile(isoC.fxHome, gw!.modelsUrl, future120s, [sentinel]);
        const runC = await runWaitingForModels({ gw: gw!, args: askArgs("Future skew"), iso: isoC, modelsReply: live });

        const isoD = makeHome();
        const seedD = writeSeedCatalogFile(isoD.fxHome, gw!.modelsUrl, past25h, [sentinel]);
        const runD = await runWaitingForModels({
          gw: gw!,
          args: askArgs("Expired empty"),
          iso: isoD,
          modelsReply: { status: 200, data: { object: "list", data: [] } },
        });
        gw!.stop();

        for (const r of [runA, runC]) {
          assertNoCrash(r.res);
          expect(r.res.exitCode).toBe(0);
          expect(r.modelsArrived).toBe(true);
          expect(r.chatArrivedBeforeRelease).toBe(false);
          expect(r.phase.chats[0]!.recvMonoMs).toBeGreaterThanOrEqual(r.phase.models[0]!.sendEndMonoMs!);
          expect(r.phase.chats[0]!.body.maxOutputTokens).toBe(65_536);
          expect(r.phase.chats[0]!.hasVisionTool).toBe(false);
        }

        for (const [r, seed] of [
          [runB, seedB],
          [runD, seedD],
        ] as const) {
          assertNoCrash(r.res);
          expect(r.res.exitCode).toBe(0);
          expect(r.modelsArrived).toBe(true);
          expect(r.chatArrivedBeforeRelease).toBe(false);
          const lastModels = r.phase.models[r.phase.models.length - 1]!;
          expect(r.phase.chats[0]!.recvMonoMs).toBeGreaterThanOrEqual(lastModels.sendEndMonoMs!);
          expect(r.phase.chats[0]!.body.maxOutputTokens).toBeUndefined();
          expect(r.phase.chats[0]!.hasVisionTool).toBe(false);
          expect(statSync(seed.filePath).mtimeMs).toBe(seed.stat.mtimeMs);
          expect(readFileSync(seed.filePath, "utf8")).toBe(seed.bytes);
        }
        expect(runB.phase.models[runB.phase.models.length - 1]!.status).toBe(500);
        assertAllGatewayEnvelopes(gw!);
      });
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "warm ask persists a private copy and sends chat before /models responds",
    async () => {
      await withGateways(1, async ([gw], makeHome) => {
        const expectedName = expectedCatalogFileName(gw!.modelsUrl);

        for (const [hasVision, prompt] of [
          [true, "Warm vision hit"],
          [false, "Warm non-vision hit"],
        ] as const) {
          const iso = makeHome();
          await runRealSeed({
            gw: gw!,
            iso,
            specs: [{ maxTokens: 65_536, tags: hasVision ? ["tool-use", "vision"] : ["tool-use"] }],
          });
          const cached = assertSinglePrivateCatalogFile(iso.fxHome, expectedName);
          const entry = findModelInCatalog(cached.parsed, MODEL);
          expect(entry).toMatchObject({ max_tokens: 65_536, has_vision: hasVision, context_window: CONTEXT_WINDOW });

          const run2 = await runSendFirstParallel({
            gw: gw!,
            args: askArgs(prompt),
            iso,
            modelsReply: {
              status: 200,
              data: buildModelsPayload({ maxTokens: 16_384, tags: hasVision ? ["tool-use"] : ["tool-use", "vision"] }),
            },
          });
          const mo2 = run2.phase.models[0]!;
          const ch2 = run2.phase.chats[0]!;
          assertNoCrash(run2.res);
          expect(run2.res.exitCode).toBe(0);
          expect(run2.bothArrivedBeforeRelease).toBe(true);
          expect(run2.modelsStillHeldAtChat).toBe(true);
          expect(run2.abortedBeforeStop).toBe(true);
          expect(mo2.aborted).toBe(true);
          expect(mo2.sendHeadMonoMs).toBeNull();
          expect(mo2.authorization).toBe(`Bearer ${TEST_API_KEY}`);
          expect(ch2.authorization).toBe(`Bearer ${TEST_API_KEY}`);
          expect(ch2.recvMonoMs).toBeLessThan(mo2.sendEndMonoMs!);
          expect(ch2.body.maxOutputTokens).toBe(65_536);
          expect(ch2.hasVisionTool).toBe(!hasVision);
        }
        gw!.stop();
        assertAllGatewayEnvelopes(gw!);
      });
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "warm ask waits for live /models before rejecting newer efforts, modes, or models",
    async () => {
      await withGateways(1, async ([gw], makeHome) => {
        const baseSpecs: ModelSpec[] = [
          { maxTokens: 65_536, tags: ["tool-use", "reasoning"], efforts: ["low"] },
          { id: ULTRA_MODEL, ownedBy: "openai", maxTokens: 65_536, tags: ["tool-use"] },
        ];
        const seed = async (model = MODEL) => {
          const iso = makeHome();
          await runRealSeed({ gw: gw!, iso, specs: baseSpecs, model });
          return { iso, cached: assertSinglePrivateCatalogFile(iso.fxHome) };
        };

        const s1 = await seed();
        expect(findModelInCatalog(s1.cached.parsed, MODEL)?.reasoning_efforts).toEqual(["low"]);
        const r200 = await runWaitingForModels({
          gw: gw!,
          args: askArgs("Effort 200", ["--effort", "high"]),
          iso: s1.iso,
          modelsReply: {
            status: 200,
            data: buildModelsPayload({ maxTokens: 65_536, tags: ["tool-use", "reasoning"], efforts: ["low", "high"] }),
          },
        });
        assertNoCrash(r200.res);
        expect(r200.res.exitCode).toBe(0);
        expect(r200.chatArrivedBeforeRelease).toBe(false);
        expect(r200.phase.chats[0]!.body.reasoning).toBe("high");

        const s2 = await seed();
        const r500 = await runWaitingForModels({
          gw: gw!,
          args: askArgs("Effort 500", ["--effort", "high"]),
          iso: s2.iso,
          modelsReply: { status: 500, data: { error: "down" } },
        });
        assertNoCrash(r500.res);
        expect(r500.res.exitCode).toBe(0);
        expect(r500.chatArrivedBeforeRelease).toBe(false);
        expect(r500.phase.models[r500.phase.models.length - 1]!.status).toBe(500);
        expect(r500.phase.chats.length).toBe(1);

        const s3 = await seed();
        const rFastAcc = await runSendFirstParallel({
          gw: gw!,
          args: askArgs("Fast accept", ["--effort", "low"]),
          iso: s3.iso,
          modelsReply: {
            status: 200,
            data: buildModelsPayload({ maxTokens: 16_384, tags: ["tool-use", "reasoning"], efforts: ["high"] }),
          },
        });
        assertNoCrash(rFastAcc.res);
        expect(rFastAcc.res.exitCode).toBe(0);
        expect(rFastAcc.bothArrivedBeforeRelease).toBe(true);
        expect(rFastAcc.abortedBeforeStop).toBe(true);
        expect(rFastAcc.phase.chats[0]!.body.reasoning).toBe("low");

        const s4 = await seed();
        const rFast = await runWaitingForModels({
          gw: gw!,
          args: askArgs("Fast mode", ["--fast"]),
          iso: s4.iso,
          modelsReply: { status: 200, data: buildModelsPayload({ maxTokens: 65_536, tags: ["tool-use"], fast: true }) },
        });
        assertNoCrash(rFast.res);
        expect(rFast.res.exitCode).toBe(0);
        expect(rFast.chatArrivedBeforeRelease).toBe(false);
        expect(getNested(rFast.phase.chats[0]!.body, "providerOptions", "gateway", "speed")).toBe("fast");

        const s5 = await seed(ULTRA_MODEL);
        const rUltra = await runWaitingForModels({
          gw: gw!,
          args: ["ask", "--full-access", "--json", "--model", ULTRA_MODEL, "--ultrafast", "Ultrafast mode"],
          iso: s5.iso,
          modelsReply: {
            status: 200,
            data: buildModelsPayload({
              id: ULTRA_MODEL,
              ownedBy: "openai",
              maxTokens: 65_536,
              tags: ["tool-use"],
              ultrafast: true,
            }),
          },
        });
        assertNoCrash(rUltra.res);
        expect(rUltra.res.exitCode).toBe(0);
        expect(rUltra.chatArrivedBeforeRelease).toBe(false);
        expect(getNested(rUltra.phase.chats[0]!.body, "providerOptions", "openai", "serviceTier")).toBe("ultrafast");

        const s6 = await seed();
        const rNew = await runWaitingForModels({
          gw: gw!,
          args: ["ask", "--full-access", "--json", "--model", NEW_MODEL, "New model"],
          iso: s6.iso,
          modelsReply: {
            status: 200,
            data: buildModelsListPayload([
              ...baseSpecs,
              { id: NEW_MODEL, maxTokens: 49_152, tags: ["tool-use", "vision"] },
            ]),
          },
        });
        gw!.stop();

        assertNoCrash(rNew.res);
        expect(rNew.res.exitCode).toBe(0);
        expect(rNew.chatArrivedBeforeRelease).toBe(false);
        expect(rNew.phase.chats[0]!.body.maxOutputTokens).toBe(49_152);
        assertAllGatewayEnvelopes(gw!);
      });
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "warm ask refreshes the saved copy on change and skips unchanged, 401-fallback, and empty updates",
    async () => {
      await withGateways(1, async ([gw], makeHome) => {
        const expectedName = expectedCatalogFileName(gw!.modelsUrl);
        const iso = makeHome();

        await runRealSeed({ gw: gw!, iso, specs: [{ maxTokens: 32_768, tags: ["tool-use", "vision"] }] });
        const c1 = assertSinglePrivateCatalogFile(iso.fxHome, expectedName);
        expect(findModelInCatalog(c1.parsed, MODEL)?.max_tokens).toBe(32_768);

        const r2 = await runSettled({
          gw: gw!,
          args: askArgs("Refresh run 2"),
          iso,
          modelsReply: { status: 200, data: buildModelsPayload({ maxTokens: 65_536, tags: ["tool-use", "vision"] }) },
          afterModelsSettled: async () => {
            await watchCatalogUntil(
              iso.fxHome,
              () => findModelInCatalog(readCatalogFile(c1.filePath), MODEL)?.max_tokens === 65_536,
              WATCH_TIMEOUT_MS,
            );
          },
        });
        assertNoCrash(r2.res);
        expect(r2.res.exitCode).toBe(0);
        const c2 = assertSinglePrivateCatalogFile(iso.fxHome, expectedName);
        expect(findModelInCatalog(c2.parsed, MODEL)?.max_tokens).toBe(65_536);

        const r3 = await runSendFirstParallel({
          gw: gw!,
          args: askArgs("Refresh run 3"),
          iso,
          modelsReply: { status: 200, data: buildModelsPayload({ maxTokens: 16_384, tags: ["tool-use", "vision"] }) },
        });
        assertNoCrash(r3.res);
        expect(r3.res.exitCode).toBe(0);
        expect(r3.bothArrivedBeforeRelease).toBe(true);
        expect(r3.abortedBeforeStop).toBe(true);
        expect(r3.phase.chats[0]!.body.maxOutputTokens).toBe(65_536);

        const beforeUnchanged = setFileMtimeOffset(c2.filePath, -60_000);
        const r4 = await runSettled({
          gw: gw!,
          args: askArgs("Unchanged refresh"),
          iso,
          modelsReply: { status: 200, data: buildModelsPayload({ maxTokens: 65_536, tags: ["tool-use", "vision"] }) },
          afterModelsSettled: async () => {
            await watchCatalogUntil(
              iso.fxHome,
              () => statSync(c2.filePath).mtimeMs > beforeUnchanged.mtimeMs,
              WATCH_TIMEOUT_MS,
            );
          },
        });
        assertNoCrash(r4.res);
        expect(r4.res.exitCode).toBe(0);
        const c4 = assertSinglePrivateCatalogFile(iso.fxHome, expectedName);
        expect(c4.stat.ino).toBe(beforeUnchanged.ino);
        expect(c4.bytes).toBe(c2.bytes);
        expect(c4.stat.mtimeMs).toBeGreaterThanOrEqual(beforeUnchanged.mtimeMs);

        const fallbackReply: ReplySource = (attempt) =>
          attempt.authorization !== null
            ? { status: 401, data: { error: "unauthorized" } }
            : { status: 200, data: buildModelsPayload({ maxTokens: 44_444, tags: ["tool-use"] }) };

        const r5 = await runSettled({
          gw: gw!,
          args: askArgs("401 fallback skip"),
          iso,
          waitForModelsCount: 2,
          modelsReply: fallbackReply,
          afterModelsSettled: async () => {
            await watchCatalogUntil(
              iso.fxHome,
              () => findModelInCatalog(readCatalogFile(c4.filePath), MODEL)?.max_tokens === 44_444,
              NEGATIVE_PROBE_MS,
            );
          },
        });
        assertNoCrash(r5.res);
        expect(r5.res.exitCode).toBe(0);
        expect(r5.phase.models.length).toBe(2);
        expect(r5.phase.models[0]!.status).toBe(401);
        expect(r5.phase.models[1]!.status).toBe(200);
        expect(r5.phase.models[1]!.authorization).toBeNull();
        const c5 = assertSinglePrivateCatalogFile(iso.fxHome, expectedName);
        expect(findModelInCatalog(c5.parsed, MODEL)?.max_tokens).toBe(65_536);
        expect(c5.stat.ino).toBe(c4.stat.ino);

        const r6 = await runSettled({
          gw: gw!,
          args: askArgs("Empty list skip"),
          iso,
          modelsReply: { status: 200, data: { object: "list", data: [] } },
          afterModelsSettled: async () => {
            await watchCatalogUntil(
              iso.fxHome,
              () => readFileSync(c5.filePath, "utf8") !== c5.bytes,
              NEGATIVE_PROBE_MS,
            );
          },
        });
        assertNoCrash(r6.res);
        expect(r6.res.exitCode).toBe(0);
        const c6 = assertSinglePrivateCatalogFile(iso.fxHome, expectedName);
        expect(c6.bytes).toBe(c5.bytes);

        const cold401Iso = makeHome();
        const cold401 = await runSettled({
          gw: gw!,
          args: askArgs("Cold 401"),
          iso: cold401Iso,
          waitForModelsCount: 2,
          modelsReply: fallbackReply,
        });
        assertNoCrash(cold401.res);
        expect(cold401.res.exitCode).toBe(0);
        expect(listCatalogFiles(cold401Iso.fxHome)).toEqual([]);

        const coldEmptyIso = makeHome();
        const coldEmpty = await runSettled({
          gw: gw!,
          args: askArgs("Cold empty"),
          iso: coldEmptyIso,
          modelsReply: { status: 200, data: { object: "list", data: [] } },
        });
        assertNoCrash(coldEmpty.res);
        expect(coldEmpty.res.exitCode).toBe(0);
        expect(listCatalogFiles(coldEmptyIso.fxHome)).toEqual([]);

        gw!.stop();
        assertAllGatewayEnvelopes(gw!);
      });
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "warm --no-save reads a fresh copy without writing or bumping mtime",
    async () => {
      await withGateways(1, async ([gw], makeHome) => {
        const expectedName = expectedCatalogFileName(gw!.modelsUrl);
        const iso = makeHome();
        const live = { status: 200, data: buildModelsPayload({ maxTokens: 65_536, tags: ["tool-use", "vision"] }) };

        await runRealSeed({ gw: gw!, iso, specs: [{ maxTokens: 32_768, tags: ["tool-use", "vision"] }] });
        const cached = assertSinglePrivateCatalogFile(iso.fxHome, expectedName);
        const before = setFileMtimeOffset(cached.filePath, -60_000);

        const rHeld = await runSendFirstParallel({
          gw: gw!,
          args: askArgs("Nosave fresh hit", ["--no-save"]),
          iso,
          modelsReply: live,
        });
        assertNoCrash(rHeld.res);
        expect(rHeld.res.exitCode).toBe(0);
        expect(rHeld.bothArrivedBeforeRelease).toBe(true);
        expect(rHeld.abortedBeforeStop).toBe(true);
        expect(rHeld.phase.chats[0]!.body.maxOutputTokens).toBe(32_768);
        expect(rHeld.phase.chats[0]!.hasVisionTool).toBe(false);
        expect(readFileSync(cached.filePath, "utf8")).toBe(cached.bytes);
        expect(statSync(cached.filePath).mtimeMs).toBe(before.mtimeMs);
        expect(statSync(cached.filePath).ino).toBe(before.ino);

        const rSettled = await runSettled({
          gw: gw!,
          args: askArgs("Nosave live settled", ["--no-save"]),
          iso,
          modelsReply: live,
          afterModelsSettled: async () => {
            await watchCatalogUntil(
              iso.fxHome,
              () =>
                readFileSync(cached.filePath, "utf8") !== cached.bytes ||
                statSync(cached.filePath).mtimeMs !== before.mtimeMs,
              NEGATIVE_PROBE_MS,
            );
          },
        });
        gw!.stop();

        assertNoCrash(rSettled.res);
        expect(rSettled.res.exitCode).toBe(0);
        expect(listCatalogFiles(iso.fxHome)).toEqual([cached.filePath]);
        expect(readFileSync(cached.filePath, "utf8")).toBe(cached.bytes);
        expect(statSync(cached.filePath).mtimeMs).toBe(before.mtimeMs);
        expect(statSync(cached.filePath).ino).toBe(before.ino);
        assertAllGatewayEnvelopes(gw!);
      });
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "expired and future-skewed saved copies wait for live /models and refresh on 200",
    async () => {
      await withGateways(1, async ([gw], makeHome) => {
        const expectedName = expectedCatalogFileName(gw!.modelsUrl);
        const past25h = -25 * 3_600 * 1_000;
        const future120s = 120 * 1_000;
        const live = { status: 200, data: buildModelsPayload({ maxTokens: 65_536, tags: ["tool-use", "vision"] }) };

        for (const [label, offsetMs] of [
          ["expired", past25h],
          ["future-skew", future120s],
        ] as const) {
          const iso = makeHome();
          const seed = await runRealSeed({ gw: gw!, iso, specs: [{ maxTokens: 16_384, tags: ["tool-use"] }] });
          expect(seed.files.length).toBeGreaterThan(0);
          const cached = assertSinglePrivateCatalogFile(iso.fxHome, expectedName);
          setFileMtimeOffset(cached.filePath, offsetMs);
          const run = await runWaitingForModels({ gw: gw!, args: askArgs(`Refresh ${label}`), iso, modelsReply: live });
          assertNoCrash(run.res);
          expect(run.res.exitCode).toBe(0);
          expect(run.chatArrivedBeforeRelease).toBe(false);
          expect(run.phase.chats[0]!.body.maxOutputTokens).toBe(65_536);
          const after = assertSinglePrivateCatalogFile(iso.fxHome, expectedName);
          expect(findModelInCatalog(after.parsed, MODEL)?.max_tokens).toBe(65_536);
          expect(Math.abs(Date.now() - after.stat.mtimeMs)).toBeLessThan(30_000);
        }

        const isoB = makeHome();
        await runRealSeed({ gw: gw!, iso: isoB, specs: [{ maxTokens: 16_384, tags: ["tool-use"] }] });
        const cachedB = assertSinglePrivateCatalogFile(isoB.fxHome, expectedName);
        const beforeB = setFileMtimeOffset(cachedB.filePath, past25h);
        const runB = await runWaitingForModels({
          gw: gw!,
          args: askArgs("Expired 500"),
          iso: isoB,
          modelsReply: { status: 500, data: { error: "down" } },
        });
        gw!.stop();

        assertNoCrash(runB.res);
        expect(runB.res.exitCode).toBe(0);
        expect(runB.chatArrivedBeforeRelease).toBe(false);
        expect(runB.phase.chats[0]!.body.maxOutputTokens).toBeUndefined();
        expect(statSync(cachedB.filePath).mtimeMs).toBe(beforeB.mtimeMs);
        expect(readFileSync(cachedB.filePath, "utf8")).toBe(cachedB.bytes);
        assertAllGatewayEnvelopes(gw!);
      });
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "catalog cache isolates keys and endpoints and refuses tampered, symlink, corrupt, or unsupported files",
    async () => {
      await withGateways(2, async ([gwA, gwB], makeHome) => {
        const sentinelSpec: ModelSpec[] = [{ maxTokens: 16_384, tags: ["tool-use"] }];
        const liveReply: ModelsReplySpec = {
          status: 200,
          data: buildModelsPayload({ maxTokens: 65_536, tags: ["tool-use", "vision"] }),
        };
        const nameA = expectedCatalogFileName(gwA!.modelsUrl, TEST_API_KEY);

        const hKey = makeHome();
        await runRealSeed({ gw: gwA!, iso: hKey, specs: sentinelSpec, apiKey: TEST_API_KEY });
        const keyAFile = assertSinglePrivateCatalogFile(hKey.fxHome, nameA);
        const rKeyB = await runWaitingForModels({
          gw: gwA!,
          args: askArgs("Key B"),
          iso: hKey,
          modelsReply: liveReply,
          extraEnv: { AI_GATEWAY_API_KEY: OTHER_API_KEY },
        });
        assertNoCrash(rKeyB.res);
        expect(rKeyB.res.exitCode).toBe(0);
        expect(rKeyB.chatArrivedBeforeRelease).toBe(false);
        expect(rKeyB.phase.chats[0]!.body.maxOutputTokens).toBe(65_536);
        expect(listCatalogFiles(hKey.fxHome).length).toBe(2);
        expect(readFileSync(keyAFile.filePath, "utf8")).toBe(keyAFile.bytes);

        const hUrl = makeHome();
        await runRealSeed({ gw: gwA!, iso: hUrl, specs: sentinelSpec });
        const urlAFile = assertSinglePrivateCatalogFile(hUrl.fxHome, nameA);
        const rUrlB = await runWaitingForModels({
          gw: gwB!,
          args: askArgs("URL B"),
          iso: hUrl,
          modelsReply: liveReply,
        });
        assertNoCrash(rUrlB.res);
        expect(rUrlB.res.exitCode).toBe(0);
        expect(rUrlB.chatArrivedBeforeRelease).toBe(false);
        expect(rUrlB.phase.chats[0]!.body.maxOutputTokens).toBe(65_536);
        expect(listCatalogFiles(hUrl.fxHome).length).toBe(2);
        expect(readFileSync(urlAFile.filePath, "utf8")).toBe(urlAFile.bytes);

        const hMode = makeHome();
        await runRealSeed({ gw: gwA!, iso: hMode, specs: sentinelSpec });
        const modeFile = assertSinglePrivateCatalogFile(hMode.fxHome, nameA);
        chmodSync(modeFile.filePath, 0o644);
        const rMode = await runWaitingForModels({ gw: gwA!, args: askArgs("Mode 0644"), iso: hMode, modelsReply: liveReply });
        assertNoCrash(rMode.res);
        expect(rMode.res.exitCode).toBe(0);
        expect(rMode.chatArrivedBeforeRelease).toBe(false);
        expect(rMode.phase.chats[0]!.body.maxOutputTokens).toBe(65_536);
        expect(statSync(modeFile.filePath).mode & 0o777).toBe(0o600);

        const hSym = makeHome();
        await runRealSeed({ gw: gwA!, iso: hSym, specs: sentinelSpec });
        const symFile = assertSinglePrivateCatalogFile(hSym.fxHome, nameA);
        const decoyTarget = join(hSym.home, "symlink_decoy.json");
        writeFileSync(decoyTarget, symFile.bytes, { mode: 0o600 });
        unlinkSync(symFile.filePath);
        symlinkSync(decoyTarget, symFile.filePath);
        const rSym = await runWaitingForModels({ gw: gwA!, args: askArgs("Symlink"), iso: hSym, modelsReply: liveReply });
        assertNoCrash(rSym.res);
        expect(rSym.res.exitCode).toBe(0);
        expect(rSym.chatArrivedBeforeRelease).toBe(false);
        expect(rSym.phase.chats[0]!.body.maxOutputTokens).toBe(65_536);
        expect(readFileSync(decoyTarget, "utf8")).toBe(symFile.bytes);

        const hCorrupt = makeHome();
        await runRealSeed({ gw: gwA!, iso: hCorrupt, specs: sentinelSpec });
        const corFile = assertSinglePrivateCatalogFile(hCorrupt.fxHome, nameA);
        writePrivateCatalogBytes(hCorrupt.fxHome, corFile.fileName, "{not-valid-json");
        const rCor = await runWaitingForModels({ gw: gwA!, args: askArgs("Corrupt"), iso: hCorrupt, modelsReply: liveReply });
        assertNoCrash(rCor.res);
        expect(rCor.res.exitCode).toBe(0);
        expect(rCor.chatArrivedBeforeRelease).toBe(false);
        expect(rCor.phase.chats[0]!.body.maxOutputTokens).toBe(65_536);

        const hVer2 = makeHome();
        await runRealSeed({ gw: gwA!, iso: hVer2, specs: sentinelSpec });
        const v2File = assertSinglePrivateCatalogFile(hVer2.fxHome, nameA);
        writePrivateCatalogBytes(hVer2.fxHome, v2File.fileName, JSON.stringify({ version: 2, models: v2File.parsed.models }));
        const rV2 = await runWaitingForModels({ gw: gwA!, args: askArgs("Version 2"), iso: hVer2, modelsReply: liveReply });
        gwA!.stop();
        gwB!.stop();

        assertNoCrash(rV2.res);
        expect(rV2.res.exitCode).toBe(0);
        expect(rV2.chatArrivedBeforeRelease).toBe(false);
        expect(rV2.phase.chats[0]!.body.maxOutputTokens).toBe(65_536);
        assertAllGatewayEnvelopes(gwA!);
        assertAllGatewayEnvelopes(gwB!);
      });
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "fx models ls waits for live /models and never serves a saved copy",
    async () => {
      await withGateways(1, async ([gw], makeHome) => {
        const iso = makeHome();
        await runRealSeed({ gw: gw!, iso, specs: [{ maxTokens: 32_768, tags: ["tool-use"] }] });
        assertSinglePrivateCatalogFile(iso.fxHome, expectedCatalogFileName(gw!.modelsUrl));

        const modelsRelease = new Deferred<void>();
        const livePhase = new PhaseRecorder({
          modelsReply: () => ({
            status: 200,
            data: buildModelsPayload({ id: NEW_MODEL, maxTokens: 65_536, tags: ["tool-use"] }),
          }),
          modelsRelease,
        });
        gw!.setPhase(livePhase);
        const procPromise = runFxOnce({
          gw: gw!,
          args: ["models", "ls", "--json"],
          home: iso.home,
          cwd: iso.ws,
        });
        let modelsArrived = false;
        let exitedBeforeRelease = false;
        let liveRes!: FxResult;
        try {
          modelsArrived = await waitWithTimeout(livePhase.modelsArrived.promise, BARRIER_TIMEOUT_MS);
          if (modelsArrived) exitedBeforeRelease = await waitWithTimeout(procPromise, NEGATIVE_PROBE_MS);
        } finally {
          modelsRelease.resolve();
          liveRes = await procPromise;
          await livePhase.waitAllModelsSettled();
        }
        assertNoCrash(liveRes);
        expect(modelsArrived).toBe(true);
        expect(exitedBeforeRelease).toBe(false);
        expect(liveRes.exitCode).toBe(0);
        expect(liveRes.json?.ids).toEqual([NEW_MODEL]);

        const failPhase = new PhaseRecorder({
          modelsReply: () => ({ status: 500, data: { error: "catalog down" } }),
        });
        gw!.setPhase(failPhase);
        const failRes = await runFxOnce({
          gw: gw!,
          args: ["models", "ls", "--json"],
          home: iso.home,
          cwd: iso.ws,
        });
        gw!.stop();

        assertNoCrash(failRes);
        expect(failRes.exitCode).not.toBe(0);
        expect(failRes.stdout).not.toContain(MODEL);
        assertAllGatewayEnvelopes(gw!);
      });
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "fixed-seed fuzz of broken, old, and cut cache files never crashes or serves stale data",
    async () => {
      // Saved catalog copies store `{ version, models }` with no `saved_at` JSON
      // field (unknown fields are rejected); freshness is checked via file mtime
      // against a 24 h TTL and a +60 s future clock-skew cap.
      await withGateways(1, async ([gw], makeHome) => {
        const rng = new SeededRng(FUZZ_SEED);
        const seedSpecs: ModelSpec[] = [{ id: MODEL, name: "Model Caf\u00e9", maxTokens: 16_384, tags: ["tool-use"] }];
        const liveReply: ModelsReplySpec = {
          status: 200,
          data: buildModelsPayload({ id: MODEL, maxTokens: 65_536, tags: ["tool-use", "vision"] }),
        };

        const seedIso = makeHome();
        await runRealSeed({ gw: gw!, iso: seedIso, specs: seedSpecs });
        const captured = assertSinglePrivateCatalogFile(seedIso.fxHome, expectedCatalogFileName(gw!.modelsUrl));
        const validBytes = readFileSync(captured.filePath);
        expect(Object.hasOwn(captured.parsed, "saved_at")).toBe(false);
        expect(Array.isArray(captured.parsed.models)).toBe(true);

        // Capture a valid file scoped to a separate loopback /models server, then
        // stop that server so offline trials hit ECONNREFUSED on the exact scope.
        const offlineServer = Bun.serve({
          hostname: "127.0.0.1",
          port: 0,
          fetch: () => Response.json(buildModelsListPayload(seedSpecs)),
        });
        const offlineModelsUrl = `http://127.0.0.1:${offlineServer.port}${MODELS_PATH}`;
        const offlineSeedIso = makeHome();
        let offlineFileName = "";
        let offlineValidBytes = Buffer.alloc(0);
        try {
          gw!.setPhase(new PhaseRecorder({ modelsReply: () => ({ status: 500, data: {} }) }));
          const offlineSeedRes = await runFxOnce({
            gw: gw!,
            args: askArgs("Seed offline scope"),
            home: offlineSeedIso.home,
            cwd: offlineSeedIso.ws,
            extraEnv: { FX_TEST_GATEWAY_MODELS_URL: offlineModelsUrl },
          });
          assertNoCrash(offlineSeedRes);
          expect(offlineSeedRes.exitCode).toBe(0);
          const offlineCaptured = assertSinglePrivateCatalogFile(
            offlineSeedIso.fxHome,
            expectedCatalogFileName(gw!.modelsUrl, TEST_API_KEY, offlineModelsUrl),
          );
          offlineFileName = offlineCaptured.fileName;
          offlineValidBytes = readFileSync(offlineCaptured.filePath);
        } finally {
          offlineServer.stop(true);
        }

        const randomBytes = Buffer.alloc(rng.int(24, 128));
        for (let i = 0; i < randomBytes.length; i += 1) randomBytes[i] = rng.int(0, 255);
        randomBytes[0] = 0xff; // Guarantee invalid UTF-8 / JSON.

        type MutationKind = "broken" | "old" | "cut";
        interface Mutation {
          label: string;
          kind: MutationKind;
          apply: (base: Buffer) => { bytes: Buffer; mtimeMs?: number };
        }

        const sliceAt = (base: Buffer, n: number) => base.subarray(0, Math.max(0, Math.min(base.length - 1, n)));
        const modelMarker = Buffer.from(MODEL, "utf8");
        const utf8Marker = Buffer.from([0xc3, 0xa9]);

        const mutations: Mutation[] = [
          // Broken (10)
          { label: "broken-open-brace", kind: "broken", apply: () => ({ bytes: Buffer.from("{") }) },
          { label: "broken-triple-brace", kind: "broken", apply: () => ({ bytes: Buffer.from("{{{") }) },
          { label: "broken-random-bytes", kind: "broken", apply: () => ({ bytes: randomBytes }) },
          { label: "broken-null", kind: "broken", apply: () => ({ bytes: Buffer.from("null") }) },
          { label: "broken-empty-array", kind: "broken", apply: () => ({ bytes: Buffer.from("[]") }) },
          { label: "broken-empty-object", kind: "broken", apply: () => ({ bytes: Buffer.from("{}") }) },
          {
            label: "broken-wrong-types",
            kind: "broken",
            apply: () => ({
              bytes: Buffer.from(JSON.stringify({ version: 1, saved_at: 0, models: [{ id: 123, model_type: true, max_tokens: "16384" }] })),
            }),
          },
          {
            label: "broken-nested-brackets",
            kind: "broken",
            apply: () => ({ bytes: Buffer.from(`{"version":1,"models":${"[".repeat(512)}${"]".repeat(512)}}`) }),
          },
          { label: "broken-nan-infinity", kind: "broken", apply: () => ({ bytes: Buffer.from('{"version":NaN,"models":Infinity}') }) },
          {
            label: "broken-nul-bad-utf8",
            kind: "broken",
            apply: (base) => ({
              bytes: Buffer.concat([base.subarray(0, 12), Buffer.from([0x00, 0xff, 0xfe, 0x80]), base.subarray(12)]),
            }),
          },
          // Old / clock-skew (6; uses +2 s past 24 h to avoid 1 s FS mtime granularity)
          { label: "old-epoch-zero", kind: "old", apply: (base) => ({ bytes: base, mtimeMs: 0 }) },
          { label: "old-epoch-negative", kind: "old", apply: (base) => ({ bytes: base, mtimeMs: -1_000 }) },
          { label: "old-past-ttl-2s", kind: "old", apply: (base) => ({ bytes: base, mtimeMs: Date.now() - (DAY_MS + 2_000) }) },
          { label: "old-past-ttl-60s", kind: "old", apply: (base) => ({ bytes: base, mtimeMs: Date.now() - (DAY_MS + 60_000) }) },
          { label: "old-past-7d", kind: "old", apply: (base) => ({ bytes: base, mtimeMs: Date.now() - 7 * DAY_MS }) },
          { label: "old-future-1y", kind: "old", apply: (base) => ({ bytes: base, mtimeMs: Date.now() + 365 * DAY_MS }) },
          // Cut / truncated (8)
          { label: "cut-0", kind: "cut", apply: (base) => ({ bytes: sliceAt(base, 0) }) },
          { label: "cut-1", kind: "cut", apply: (base) => ({ bytes: sliceAt(base, 1) }) },
          { label: "cut-10pct", kind: "cut", apply: (base) => ({ bytes: sliceAt(base, Math.max(2, Math.floor(base.length * 0.1))) }) },
          { label: "cut-50pct", kind: "cut", apply: (base) => ({ bytes: sliceAt(base, Math.floor(base.length * 0.5)) }) },
          { label: "cut-len-1", kind: "cut", apply: (base) => ({ bytes: sliceAt(base, base.length - 1) }) },
          { label: "cut-len-2", kind: "cut", apply: (base) => ({ bytes: sliceAt(base, base.length - 2) }) },
          {
            label: "cut-mid-string",
            kind: "cut",
            apply: (base) => {
              const idx = base.indexOf(modelMarker);
              const cut = idx >= 0 ? idx + Math.floor(modelMarker.length / 2) : rng.int(2, base.length - 3);
              return { bytes: sliceAt(base, cut) };
            },
          },
          {
            label: "cut-mid-utf8",
            kind: "cut",
            apply: (base) => {
              const idx = base.indexOf(utf8Marker);
              const cut = idx >= 0 ? idx + 1 : rng.int(2, base.length - 3);
              return { bytes: sliceAt(base, cut) };
            },
          },
        ];

        for (let i = mutations.length - 1; i > 0; i -= 1) {
          const j = rng.int(0, i);
          [mutations[i], mutations[j]] = [mutations[j]!, mutations[i]!];
        }

        const pickIndex = (kind: MutationKind, exclude: Set<number>): number => {
          const candidates = mutations
            .map((m, idx) => (m.kind === kind && !exclude.has(idx) ? idx : -1))
            .filter((idx) => idx >= 0);
          return candidates[rng.int(0, candidates.length - 1)]!;
        };
        const chosen = new Set<number>();
        const http500A = pickIndex("broken", chosen);
        chosen.add(http500A);
        const http500B = pickIndex("old", chosen);
        chosen.add(http500B);
        const offlineA = pickIndex("cut", chosen);
        chosen.add(offlineA);
        const offlineB = pickIndex("broken", chosen);
        chosen.add(offlineB);

        const http500Set = new Set([http500A, http500B]);
        const offlineSet = new Set([offlineA, offlineB]);

        for (let i = 0; i < mutations.length; i += 1) {
          const mutation = mutations[i]!;
          const netMode = offlineSet.has(i) ? "offline" : http500Set.has(i) ? "http500" : "live";
          const tag = `trial=${i} label=${mutation.label} mode=${netMode} seed=0x${FUZZ_SEED.toString(16)}`;
          const iso = makeHome();
          const targetName = netMode === "offline" ? offlineFileName : captured.fileName;
          const baseBytes = netMode === "offline" ? offlineValidBytes : validBytes;
          const mutated = mutation.apply(baseBytes);
          const filePath = writePrivateCatalogBytes(iso.fxHome, targetName, mutated.bytes);
          if (mutated.mtimeMs !== undefined) setFileMtimeMs(filePath, mutated.mtimeMs);

          if (netMode === "live") {
            const run = await runWaitingForModels({ gw: gw!, args: askArgs(`Fuzz ${i}`), iso, modelsReply: liveReply });
            assertNoCrash(run.res, tag);
            expect(run.res.exitCode, tag).toBe(0);
            expect(run.modelsArrived, tag).toBe(true);
            expect(run.chatArrivedBeforeRelease, tag).toBe(false);
            expect(run.phase.chats[0]!.body.maxOutputTokens, tag).toBe(65_536);
            expect(run.phase.chats[0]!.hasVisionTool, tag).toBe(false);
            const repaired = assertSinglePrivateCatalogFile(iso.fxHome, targetName);
            expect(findModelInCatalog(repaired.parsed, MODEL)?.max_tokens, tag).toBe(65_536);
            expect(Math.abs(Date.now() - repaired.stat.mtimeMs), tag).toBeLessThan(30_000);
          } else if (netMode === "http500") {
            const run = await runWaitingForModels({
              gw: gw!,
              args: askArgs(`Fuzz ${i}`),
              iso,
              modelsReply: { status: 500, data: { error: "outage" } },
            });
            assertNoCrash(run.res, tag);
            expect(run.res.exitCode, tag).toBe(0);
            expect(run.modelsArrived, tag).toBe(true);
            expect(run.chatArrivedBeforeRelease, tag).toBe(false);
            expect(run.phase.chats[0]!.body.maxOutputTokens, tag).toBeUndefined();
            expect(run.phase.chats[0]!.hasVisionTool, tag).toBe(false);
          } else {
            const phase = new PhaseRecorder({ modelsReply: () => ({ status: 500, data: {} }) });
            gw!.setPhase(phase);
            const res = await runFxOnce({
              gw: gw!,
              args: askArgs(`Fuzz ${i}`),
              home: iso.home,
              cwd: iso.ws,
              extraEnv: { FX_TEST_GATEWAY_MODELS_URL: offlineModelsUrl },
            });
            assertNoCrash(res, tag);
            expect(res.exitCode, tag).toBe(0);
            expect(phase.models.length, tag).toBe(0);
            expect(phase.chats.length, tag).toBe(1);
            expect(phase.chats[0]!.body.maxOutputTokens, tag).toBeUndefined();
            expect(phase.chats[0]!.hasVisionTool, tag).toBe(false);
          }
        }
        gw!.stop();
        assertAllGatewayEnvelopes(gw!);
      });
    },
    FUZZ_TIMEOUT_MS,
  );
});

describe("model catalog cache isolates account and team", () => {
  const MODEL_A = "deepseek/model-a-only";
  const MODEL_B = "deepseek/model-b-only";
  const SWITCH_FUZZ_SEED = 0x5c092026;
  const baseName = (p: string) => p.split("/").pop()!;
  const futureExpiry = () => Date.now() + 3_600_000;
  const fxFileName = (url: string, accountId: string, teamId: string) =>
    digestCatalogFileName(`${url}?teamId=${teamId}\n${url}\n\n${accountId}\n`, "fx_login", accessScopeDigest("authenticated", "fx_login", accountId, teamId, null));
  const legacyFxFileName = (url: string, teamId: string) =>
    digestCatalogFileName(`${url}?teamId=${teamId}\n${url}\n\n\n`, "fx_login", null);
  const fxEnv = (gw: BarrierGateway, iso: IsolatedHome, label: string): Record<string, string | undefined> => ({
    AI_GATEWAY_API_KEY: undefined, VERCEL_OIDC_TOKEN: undefined, FX_DISABLE_KEYCHAIN: "1",
    FX_NO_OPEN_BROWSER: "1", FX_TEST_OAUTH_ISSUER_URL: gw.baseUrl, FX_TRACE_LOG: join(iso.fxHome, `trace-${label}.log`),
  });
  const pairReply = (maxTokens: number, onlyModel: string): ModelsReplySpec => ({
    status: 200,
    data: buildModelsListPayload([{ maxTokens, tags: ["tool-use"] }, { id: onlyModel, maxTokens, tags: ["tool-use"] }]),
  });
  const setLogin = (iso: IsolatedHome, gw: BarrierGateway, accountId: string, teamId: string, token: string) =>
    signInKeyedFxLogin(iso.home, {
      issuer: gw.baseUrl, client_id: "test-client", access_token: token, refresh_token: `${token}-r`,
      expires_at_ms: futureExpiry(), scope: "openid offline_access use:ai-gateway", token_type: "Bearer",
      team_id: teamId, team_slug: `${teamId}-slug`, account_id: accountId,
    });
  const checkOk = (label: string, env: Record<string, string | undefined>, res: FxResult, iso: IsolatedHome, phase: PhaseRecorder, token: string, checkModels = false): string => {
    const d = `${label} exit=${res.exitCode} maxTokens=${phase.chats[0]?.body.maxOutputTokens} files=[${listCatalogFiles(iso.fxHome).map(baseName).join(",")}] trace=${env.FX_TRACE_LOG} stderr=${res.stderr.slice(-160)}`;
    assertNoCrash(res, d);
    expect(res.exitCode, d).toBe(0);
    if (checkModels) expect(phase.models[0]?.authorization, d).toBe(`Bearer ${token}`);
    expect(phase.chats[0]?.authorization, d).toBe(`Bearer ${token}`);
    return d;
  };
  const withEnvRun = (fn: (gw: BarrierGateway, iso: IsolatedHome) => Promise<void>) =>
    withGateways(1, async ([gw], makeHome) => { await fn(gw!, makeHome()); gw!.stop(); assertAllGatewayEnvelopes(gw!); });

  async function seedFx(gw: BarrierGateway, iso: IsolatedHome, label: string, accountId: string, teamId: string, token: string, modelsReply: ModelsReplySpec) {
    setLogin(iso, gw, accountId, teamId, token);
    const env = fxEnv(gw, iso, label);
    const run = await runSettled({ gw, args: askArgs(`Seed ${label}`), iso, modelsReply, extraEnv: env });
    checkOk(label, env, run.res, iso, run.phase, token, true);
    return assertSinglePrivateCatalogFile(iso.fxHome);
  }

  async function assertIsolatedPair(gw: BarrierGateway, iso: IsolatedHome, a: readonly [string, string, string], b: readonly [string, string, string], tokensB: number, checkOutageFirst: boolean) {
    const fileA = await seedFx(gw, iso, "seed-a", a[0], a[1], a[2], pairReply(16_384, MODEL_A));
    expect(findModelInCatalog(fileA.parsed, MODEL_A)?.max_tokens).toBe(16_384);
    setLogin(iso, gw, b[0], b[1], b[2]);
    if (checkOutageFirst) {
      const envOut = fxEnv(gw, iso, "b-500");
      const out = await runWaitingForModels({ gw, args: ["ask", "--full-access", "--json", "--model", MODEL_A, "Outage"], iso, modelsReply: { status: 500, data: { error: "down" } }, extraEnv: envOut });
      const dOut = checkOk("b-500", envOut, out.res, iso, out.phase, b[2]);
      expect(out.chatArrivedBeforeRelease, dOut).toBe(false);
      expect(out.phase.chats[0]?.body.maxOutputTokens, dOut).toBeUndefined();
    }
    const envB = fxEnv(gw, iso, "b-200");
    const runB = await runWaitingForModels({ gw, args: askArgs("Second scope"), iso, modelsReply: pairReply(tokensB, MODEL_B), extraEnv: envB });
    const dB = checkOk("b-200", envB, runB.res, iso, runB.phase, b[2], true);
    expect(runB.chatArrivedBeforeRelease, dB).toBe(false);
    expect(runB.phase.chats[0]?.body.maxOutputTokens, dB).toBe(tokensB);
    const files = listCatalogFiles(iso.fxHome);
    expect(files.length, dB).toBe(2);
    expect(readFileSync(fileA.filePath, "utf8"), dB).toBe(fileA.bytes);
    const fileBPath = files.find((f) => f !== fileA.filePath)!;
    expect(findModelInCatalog(readCatalogFile(fileBPath), MODEL_B)?.max_tokens, dB).toBe(tokensB);
    expect(findModelInCatalog(readCatalogFile(fileBPath), MODEL_A), dB).toBeUndefined();
    expect(fileA.fileName, dB).toBe(fxFileName(gw.modelsUrl, a[0], a[1]));
    expect(baseName(fileBPath), dB).toBe(fxFileName(gw.modelsUrl, b[0], b[1]));
  }

  test("different accounts on the same team use separate catalog copies", () =>
    withEnvRun((gw, iso) => assertIsolatedPair(gw, iso, ["acct_a", "team_shared", "tok_a_1"], ["acct_b", "team_shared", "tok_b_1"], 65_536, true)), TEST_TIMEOUT_MS);

  test("same account on different teams uses separate catalog copies", () =>
    withEnvRun((gw, iso) => assertIsolatedPair(gw, iso, ["acct_a", "team_a", "tok_a_1"], ["acct_a", "team_b", "tok_a_1"], 32_768, false)), TEST_TIMEOUT_MS);

  test("token renewal for the same account and team reuses the cached copy", () =>
    withEnvRun(async (gw, iso) => {
      const fileA = await seedFx(gw, iso, "renew-seed", "acct_a", "team_shared", "tok_a_1", pairReply(16_384, MODEL_A));
      renewKeyedFxLogin(iso.home, { access_token: "tok_a_2", refresh_token: "tok_a_2-r", expires_at_ms: futureExpiry() });
      const env = fxEnv(gw, iso, "renew-hit");
      const run = await runSendFirstParallel({ gw, args: askArgs("Renewed hit"), iso, modelsReply: pairReply(65_536, MODEL_B), extraEnv: env });
      const d = checkOk("renew-hit", env, run.res, iso, run.phase, "tok_a_2");
      expect(run.bothArrivedBeforeRelease, d).toBe(true);
      expect(run.modelsStillHeldAtChat, d).toBe(true);
      expect(run.abortedBeforeStop, d).toBe(true);
      expect(run.phase.chats[0]?.body.maxOutputTokens, d).toBe(16_384);
      expect(assertSinglePrivateCatalogFile(iso.fxHome, fileA.fileName).fileName, d).toBe(fxFileName(gw.modelsUrl, "acct_a", "team_shared"));
    }), TEST_TIMEOUT_MS);

  test("legacy digest files are ignored on lookup", () =>
    withEnvRun(async (gw, iso) => {
      setLogin(iso, gw, "acct_a", "team_shared", "tok_a_1");
      const legacyName = legacyFxFileName(gw.modelsUrl, "team_shared");
      const legacyBytes = JSON.stringify({
        version: 1,
        models: [{ id: MODEL, model_type: "language", has_tool_use: true, has_vision: false, context_window: CONTEXT_WINDOW, max_tokens: 8_192 }],
      });
      const legacyPath = writePrivateCatalogBytes(iso.fxHome, legacyName, legacyBytes);
      const env = fxEnv(gw, iso, "legacy-digest");
      const run = await runWaitingForModels({ gw, args: askArgs("Legacy miss"), iso, modelsReply: pairReply(49_152, MODEL_A), extraEnv: env });
      const d = checkOk("legacy-digest", env, run.res, iso, run.phase, "tok_a_1");
      expect(run.chatArrivedBeforeRelease, d).toBe(false);
      expect(run.phase.chats[0]?.body.maxOutputTokens, d).toBe(49_152);
      expect(readFileSync(legacyPath, "utf8"), d).toBe(legacyBytes);
      expect(lastFxLoginKey(iso.home), d).toBe("acct_a.team_shared");
      expect(listCatalogFiles(iso.fxHome).map(baseName).sort(), d).toEqual([legacyName, fxFileName(gw.modelsUrl, "acct_a", "team_shared")].sort());
    }), TEST_TIMEOUT_MS);

  test("accountless auth.json loads without colliding with or writing a cache copy", () =>
    withEnvRun(async (gw, iso) => {
      const fileA = await seedFx(gw, iso, "seed-a", "acct_a", "team_shared", "tok_a_1", pairReply(16_384, MODEL_A));
      for (const rel of ["logins.json", "logins", "credentials"]) rmSync(join(iso.fxHome, rel), { recursive: true, force: true });
      const authPath = join(iso.fxHome, "auth.json");
      const authPayload = JSON.stringify({
        version: 1, issuer: gw.baseUrl, client_id: "test-client", access_token: "tok_legacy", refresh_token: "rt_legacy",
        expires_at_ms: futureExpiry(), scope: "openid offline_access use:ai-gateway", token_type: "Bearer", team_id: "team_shared", team_slug: "team-shared",
      }) + "\n";
      writeFileSync(authPath, authPayload, { mode: 0o600 });
      chmodSync(authPath, 0o600);
      const env = fxEnv(gw, iso, "accountless-auth");
      const run = await runWaitingForModels({ gw, args: askArgs("Accountless"), iso, modelsReply: pairReply(49_152, MODEL_B), extraEnv: env });
      const d = checkOk("accountless-auth", env, run.res, iso, run.phase, "tok_legacy", true);
      expect(run.chatArrivedBeforeRelease, d).toBe(false);
      expect(run.phase.chats[0]?.body.maxOutputTokens, d).toBe(49_152);
      expect(existsSync(authPath), d).toBe(true);
      expect(readFileSync(authPath, "utf8"), d).toBe(authPayload);
      expect(listCatalogFiles(iso.fxHome), d).toEqual([fileA.filePath]);
      expect(readFileSync(fileA.filePath, "utf8"), d).toBe(fileA.bytes);
    }), TEST_TIMEOUT_MS);

  test("fixed-seed switches across account, team, and renewed token isolate cache files", () =>
    withEnvRun(async (gw, iso) => {
      const rng = new SeededRng(SWITCH_FUZZ_SEED);
      const ids = [
        { account: "acct_a", team: "team_1", maxTokens: 16_384, onlyModel: "deepseek/model-a1" },
        { account: "acct_a", team: "team_2", maxTokens: 24_576, onlyModel: "deepseek/model-a2" },
        { account: "acct_b", team: "team_1", maxTokens: 32_768, onlyModel: "deepseek/model-b1" },
        { account: "acct_b", team: "team_2", maxTokens: 40_960, onlyModel: "deepseek/model-b2" },
      ] as const;
      const fileByIdx = new Map<number, string>();
      const tokenByAccount = new Map<string, string>();
      let currentKey: string | null = null;
      let tokenSeq = 0;
      for (let step = 0; step < 20; step += 1) {
        const idx = rng.int(0, ids.length - 1);
        const id = ids[idx]!;
        const key = `${id.account}.${id.team}`;
        const renew = !tokenByAccount.has(id.account) || rng.int(0, 1) === 1;
        if (renew) tokenByAccount.set(id.account, `tok_${id.account}_${++tokenSeq}`);
        const token = tokenByAccount.get(id.account)!;
        if (currentKey === key && renew) renewKeyedFxLogin(iso.home, { access_token: token, refresh_token: `${token}-r`, expires_at_ms: futureExpiry() }, key);
        else if (currentKey !== key || renew) setLogin(iso, gw, id.account, id.team, token);
        currentKey = key;
        const env = fxEnv(gw, iso, `fuzz-${step}`);
        if (!fileByIdx.has(idx)) {
          const before = new Set(listCatalogFiles(iso.fxHome));
          const run = await runWaitingForModels({ gw, args: askArgs(`Switch ${step}`), iso, modelsReply: pairReply(id.maxTokens, id.onlyModel), extraEnv: env });
          const d = checkOk(`step=${step} ${key}`, env, run.res, iso, run.phase, token);
          expect(run.chatArrivedBeforeRelease, d).toBe(false);
          expect(run.phase.chats[0]?.body.maxOutputTokens, d).toBe(id.maxTokens);
          const added = listCatalogFiles(iso.fxHome).filter((f) => !before.has(f));
          expect(added.length, d).toBe(1);
          fileByIdx.set(idx, added[0]!);
        } else {
          const run = await runSendFirstParallel({ gw, args: askArgs(`Switch ${step}`), iso, modelsReply: pairReply(65_536, MODEL_B), extraEnv: env });
          const d = checkOk(`step=${step} ${key}`, env, run.res, iso, run.phase, token);
          expect(run.bothArrivedBeforeRelease, d).toBe(true);
          expect(run.modelsStillHeldAtChat, d).toBe(true);
          expect(run.abortedBeforeStop, d).toBe(true);
          expect(run.phase.chats[0]?.body.maxOutputTokens, d).toBe(id.maxTokens);
        }
        expect(listCatalogFiles(iso.fxHome).length, `step=${step}`).toBe(fileByIdx.size);
        for (const [seenIdx, filePath] of fileByIdx) {
          const parsed = readCatalogFile(filePath);
          for (let j = 0; j < ids.length; j += 1) {
            expect(findModelInCatalog(parsed, ids[j]!.onlyModel)?.max_tokens).toBe(j === seenIdx ? ids[j]!.maxTokens : undefined);
          }
        }
      }
      expect(fileByIdx.size).toBe(ids.length);
      expect(tokenSeq).toBeGreaterThan(ids.length);
      for (const [seenIdx, filePath] of fileByIdx) expect(baseName(filePath)).toBe(fxFileName(gw.modelsUrl, ids[seenIdx]!.account, ids[seenIdx]!.team));
    }), FUZZ_TIMEOUT_MS);
});
