import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { tryParseShellResult } from "./tool-result-json";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  watch,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  FX_BIN,
  fxChildEnv,
  runFx,
} from "../evals/eval-helpers";
import { bunSpawnFx } from "./fx-spawn";
import { loadsPreloadedLibraries } from "./preloaded-libraries";
import {
  crc32c,
  savedSessionIds,
  sessionDir,
  storeRoot,
} from "./saved-sessions";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewaySse,
  startDynamicFakeGateway,
} from "./tmux-helpers";

const TEST_TIMEOUT_MS = 30_000;
const FUZZ_TIMEOUT_MS = 120_000;
const FUZZ_SEED = 0x73402026;
const FUZZ_TRIALS = 14;
const SUPPORTS_INTERPOSER_PLATFORM =
  process.platform === "darwin" || process.platform === "linux";
const PRELOADS_LIBRARIES =
  SUPPORTS_INTERPOSER_PLATFORM && loadsPreloadedLibraries(FX_BIN);
const CRASH_STDERR_RE =
  /panic:|reached unreachable|Segmentation fault|SIGSEGV|SIGABRT|Assertion failed|AddressSanitizer|ThreadSanitizer|Bus error/i;

// Cross-platform fsync/fdatasync interposer that logs one JSON object per call
// to FX_TEST_FSYNC_LOG. F_FULLFSYNC is not used in src/ or Zig's std.Io here,
// so interposing fsync (and fdatasync) covers every session durability call.
const FSYNC_INTERPOSER_C = `#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#ifdef __APPLE__
extern int fdatasync(int);
#else
#include <dlfcn.h>
#endif

static _Atomic uint64_t g_seq = 0;
static char g_log_path[PATH_MAX];

static const char *fd_kind(int fd) {
    struct stat st;
    if (fstat(fd, &st) != 0) return "unknown";
    if (S_ISREG(st.st_mode)) return "reg";
    if (S_ISDIR(st.st_mode)) return "dir";
    return "other";
}

static size_t json_escape(char *dst, size_t cap, const char *src) {
    size_t out = 0;
    for (const unsigned char *p = (const unsigned char *)src; *p && out + 6 < cap; p++) {
        unsigned char c = *p;
        if (c == '"' || c == '\\\\') {
            dst[out++] = '\\\\';
            dst[out++] = (char)c;
        } else if (c == '\\n') {
            dst[out++] = '\\\\';
            dst[out++] = 'n';
        } else if (c == '\\r') {
            dst[out++] = '\\\\';
            dst[out++] = 'r';
        } else if (c == '\\t') {
            dst[out++] = '\\\\';
            dst[out++] = 't';
        } else if (c < 0x20) {
            out += (size_t)snprintf(dst + out, cap - out, "\\\\u%04x", c);
        } else {
            dst[out++] = (char)c;
        }
    }
    dst[out] = '\\0';
    return out;
}

static void record_sync(const char *op, int fd, int rc, int err) {
    if (g_log_path[0] == '\\0') return;
    char path_buf[PATH_MAX];
#ifdef __APPLE__
    if (fcntl(fd, F_GETPATH, path_buf) != 0) {
        snprintf(path_buf, sizeof(path_buf), "<unknown-fd-%d>", fd);
    }
#else
    char link_buf[64];
    snprintf(link_buf, sizeof(link_buf), "/proc/self/fd/%d", fd);
    ssize_t link_len = readlink(link_buf, path_buf, sizeof(path_buf) - 1);
    if (link_len < 0 || (size_t)link_len >= sizeof(path_buf) - 1) {
        snprintf(path_buf, sizeof(path_buf), "<unknown-fd-%d>", fd);
    } else {
        path_buf[link_len] = '\\0';
    }
#endif
    char esc_path[PATH_MAX * 2];
    json_escape(esc_path, sizeof(esc_path), path_buf);
    uint64_t seq = atomic_fetch_add_explicit(&g_seq, 1, memory_order_relaxed) + 1;
    const char *kind = fd_kind(fd);
    char line[PATH_MAX * 2 + 512];
    int n = snprintf(
        line,
        sizeof(line),
        "{\\"seq\\":%llu,\\"pid\\":%d,\\"op\\":\\"%s\\",\\"fd\\":%d,\\"rc\\":%d,\\"errno\\":%d,\\"kind\\":\\"%s\\",\\"path\\":\\"%s\\"}\\n",
        (unsigned long long)seq,
        (int)getpid(),
        op,
        fd,
        rc,
        err,
        kind,
        esc_path
    );
    if (n <= 0) return;
    size_t len = (size_t)n;
    if (len >= sizeof(line)) len = sizeof(line) - 1;
    int lfd = open(g_log_path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
    if (lfd >= 0) {
        ssize_t ignored = write(lfd, line, len);
        (void)ignored;
        close(lfd);
    }
}

static int real_fsync(int fd) {
#ifdef __APPLE__
    return fsync(fd);
#else
    int (*next)(int) = dlsym(RTLD_NEXT, "fsync");
    if (next) return next(fd);
    errno = ENOSYS;
    return -1;
#endif
}

static int real_fdatasync(int fd) {
#ifdef __APPLE__
    return fdatasync(fd);
#else
    int (*next)(int) = dlsym(RTLD_NEXT, "fdatasync");
    if (next) return next(fd);
    errno = ENOSYS;
    return -1;
#endif
}

static int wrapped_fsync(int fd) {
    int rc = real_fsync(fd);
    int saved_errno = errno;
    record_sync("fsync", fd, rc, rc == 0 ? 0 : saved_errno);
    errno = saved_errno;
    return rc;
}

static int wrapped_fdatasync(int fd) {
    int rc = real_fdatasync(fd);
    int saved_errno = errno;
    record_sync("fdatasync", fd, rc, rc == 0 ? 0 : saved_errno);
    errno = saved_errno;
    return rc;
}

__attribute__((constructor))
static void sync_counter_init(void) {
    const char *log_path = getenv("FX_TEST_FSYNC_LOG");
    if (log_path && log_path[0] != '\\0') {
        snprintf(g_log_path, sizeof(g_log_path), "%s", log_path);
    }
    const char *self_only = getenv("FX_TEST_FSYNC_SELF_ONLY");
    if (self_only && self_only[0] != '\\0' && self_only[0] != '0') {
#ifdef __APPLE__
        unsetenv("DYLD_INSERT_LIBRARIES");
#else
        unsetenv("LD_PRELOAD");
#endif
    }
}

#ifdef __APPLE__
__attribute__((used, section("__DATA,__interpose")))
static const struct {
    const void *replacement;
    const void *original;
} interpose_fsync_table[] = {
    { (const void *)wrapped_fsync, (const void *)fsync },
    { (const void *)wrapped_fdatasync, (const void *)fdatasync },
};
#else
int fsync(int fd) { return wrapped_fsync(fd); }
int fdatasync(int fd) { return wrapped_fdatasync(fd); }
#endif
`;

let interposerDir: string | null = null;
let interposerLib: string | null = null;

beforeAll(() => {
  if (!PRELOADS_LIBRARIES) return;
  interposerDir = mkdtempSync(join(tmpdir(), "fx-usage-sync-lib-"));
  const sourcePath = join(interposerDir, "count-fsync.c");
  const isDarwin = process.platform === "darwin";
  interposerLib = join(interposerDir, isDarwin ? "libcount-fsync.dylib" : "libcount-fsync.so");
  writeFileSync(sourcePath, FSYNC_INTERPOSER_C);
  const compileArgs = isDarwin
    ? ["cc", "-dynamiclib", "-O2", "-Wall", "-Wextra", sourcePath, "-o", interposerLib]
    : ["cc", "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", sourcePath, "-o", interposerLib, "-ldl"];
  const built = Bun.spawnSync(compileArgs, { stdout: "pipe", stderr: "pipe" });
  if (built.exitCode !== 0) {
    throw new Error(`failed to compile fsync interposer: ${built.stderr.toString("utf8")}`);
  }
});

afterAll(() => {
  if (interposerDir) {
    rmSync(interposerDir, { recursive: true, force: true });
    interposerDir = null;
    interposerLib = null;
  }
});

interface FsyncRecord {
  seq: number;
  pid: number;
  op: string;
  fd: number;
  rc: number;
  errno: number;
  kind: "reg" | "dir" | "other" | "unknown";
  path: string;
}

interface SessionLogLine {
  v: number;
  seq: number;
  ts: number;
  kind: string;
  key?: string;
  value?: unknown;
  turn?: number;
  type?: string;
  data?: Record<string, unknown>;
  crc: string;
}

interface UsageSpec {
  inputTotal?: number;
  noCache?: number;
  cacheRead?: number;
  cacheWrite?: number;
  outputTotal?: number;
  reasoning?: number;
}

interface ToolCallSpec {
  id: string;
  name: string;
  input: Record<string, unknown>;
}

type GatewayHandle = ReturnType<typeof startDynamicFakeGateway>;

function createFixture(settings?: Record<string, unknown>) {
  const home = createIsolatedTestHome();
  const fxHome = join(home, ".fx");
  const workspace = join(home, "ws");
  mkdirSync(fxHome, { recursive: true, mode: 0o700 });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(fxHome, "settings.json"),
    JSON.stringify({ auto_upgrade: false, ...(settings ?? {}) }) + "\n",
    { mode: 0o600 },
  );
  return { home, fxHome, workspace };
}

function gatewayEnv(
  home: string,
  gateway: GatewayHandle,
  fsyncPath?: string,
): Record<string, string | undefined> {
  const env: Record<string, string | undefined> = {
    HOME: home,
    FX_HOME: join(home, ".fx"),
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_DISABLE_KEYCHAIN: "1",
    NO_COLOR: "1",
    AI_GATEWAY_API_KEY: "fake-session-usage-sync-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
  };
  if (fsyncPath && interposerLib) {
    const preloadKey = process.platform === "darwin" ? "DYLD_INSERT_LIBRARIES" : "LD_PRELOAD";
    env[preloadKey] = interposerLib;
    env.FX_TEST_FSYNC_LOG = fsyncPath;
    env.FX_TEST_FSYNC_SELF_ONLY = "1";
  }
  return env;
}

function creditsHandler(url: URL): Response | null {
  if (url.pathname === "/coding-agent/v1/credits") {
    return Response.json({ balance: "10.00", total_used: "0.00", token_pass: null });
  }
  return null;
}

/**
 * Holds title-generation requests until gateway.stop() cancels pending replies,
 * keeping asynchronous title writes from racing session fsync counts.
 */
function heldTitleResponses(count = 32): Array<() => Promise<Response>> {
  return Array.from({ length: count }, () => () => new Promise<Response>(() => {}));
}

function finishEventWithUsage(
  reason: "stop" | "tool-calls",
  usage: UsageSpec,
  generationId?: string,
): Record<string, unknown> {
  const inputTokens: Record<string, number> = { total: usage.inputTotal ?? 10 };
  if (usage.noCache !== undefined) inputTokens.noCache = usage.noCache;
  if (usage.cacheRead !== undefined) inputTokens.cacheRead = usage.cacheRead;
  if (usage.cacheWrite !== undefined) inputTokens.cacheWrite = usage.cacheWrite;
  const outputTokens: Record<string, number> = { total: usage.outputTotal ?? 5 };
  if (usage.reasoning !== undefined) outputTokens.reasoning = usage.reasoning;
  const ev: Record<string, unknown> = {
    type: "finish",
    finishReason: { unified: reason, raw: reason },
    usage: { inputTokens, outputTokens },
  };
  if (generationId) {
    ev.providerMetadata = { gateway: { generationId } };
  }
  return ev;
}

function toolCallsEvents(calls: ToolCallSpec[], usage?: UsageSpec): object[] {
  return [
    ...calls.map((c) => ({ type: "tool-call", toolCallId: c.id, toolName: c.name, input: c.input })),
    finishEventWithUsage("tool-calls", usage ?? { inputTotal: 10, outputTotal: 10 }),
  ];
}

function finalTextEvents(text: string, usage?: UsageSpec): object[] {
  return [
    { type: "text-delta", id: "ans_1", delta: text },
    finishEventWithUsage("stop", usage ?? { inputTotal: 10, outputTotal: 5 }),
  ];
}

function toolCallsNoUsage(calls: ToolCallSpec[]): object[] {
  return [
    ...calls.map((c) => ({ type: "tool-call", toolCallId: c.id, toolName: c.name, input: c.input })),
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ];
}

function finalTextNoUsage(text: string): object[] {
  return [
    { type: "text-delta", id: "ans_1", delta: text },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  ];
}

function shellRun(id: string, command: string, opts: Record<string, unknown> = {}): ToolCallSpec {
  return {
    id,
    name: "shell",
    input: {
      action: "run",
      command,
      yield_time_ms: 30_000,
      ...opts,
    },
  };
}

function readJsonl<T>(filePath: string): T[] {
  if (!existsSync(filePath)) return [];
  const out: T[] = [];
  for (const line of readFileSync(filePath, "utf8").split("\n")) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    try {
      out.push(JSON.parse(trimmed) as T);
    } catch {}
  }
  return out;
}

function listSessionIds(home: string): string[] {
  if (!existsSync(storeRoot(home))) return [];
  return savedSessionIds(home).sort();
}

function readLogLines(home: string, sid: string): SessionLogLine[] {
  return readJsonl<SessionLogLine>(join(sessionDir(home, sid), "log.jsonl"));
}

function isSyncOp(op: string): boolean {
  return op === "fsync" || op === "fdatasync";
}

function countLogRegFsyncs(recs: FsyncRecord[], sid: string): number {
  const suffix = `/sessions/v2/${sid}/log.jsonl`;
  return recs.filter((f) => isSyncOp(f.op) && f.kind === "reg" && f.rc === 0 && f.path.endsWith(suffix)).length;
}

function countTmpLogRegFsyncs(recs: FsyncRecord[], sid: string): number {
  const suffix = `/sessions/v2/.tmp/${sid}/log.jsonl`;
  return recs.filter((f) => isSyncOp(f.op) && f.kind === "reg" && f.rc === 0 && f.path.endsWith(suffix)).length;
}

function assertCleanFsyncInterpose(recs: FsyncRecord[], pid: number): void {
  expect(recs.length).toBeGreaterThan(0);
  expect(recs.every((f) => f.rc === 0)).toBe(true);
  expect(recs.every((f) => f.pid === pid)).toBe(true);
}

function assertNoCrash(stderr: string, timedOut: boolean): void {
  expect(timedOut).toBe(false);
  expect(CRASH_STDERR_RE.test(stderr)).toBe(false);
}

function isDevChannel(lines: SessionLogLine[]): boolean {
  for (const l of lines) {
    if (l.kind === "item" && l.type === "runtime_context") {
      const msgs = l.data?.messages;
      if (Array.isArray(msgs)) {
        if (msgs.some((m) => typeof m === "string" && m.includes("fx_channel: dev"))) return true;
        if (msgs.some((m) => typeof m === "string" && m.includes("fx_channel: stable"))) return false;
      }
    }
  }
  throw new Error("expected fx_channel: dev or fx_channel: stable in runtime_context");
}

function getToolCall(json: Record<string, unknown> | null, callId: string): Record<string, unknown> | undefined {
  const arr = Array.isArray(json?.tool_calls) ? (json.tool_calls as Array<Record<string, unknown>>) : [];
  return arr.find((t) => t.call_id === callId);
}

function shellQuote(value: string): string {
  return `'${value.replaceAll("'", "'\\''")}'`;
}

/** Builds a clean shell probe that parses fsync.jsonl (and optional log.jsonl) as JSONL via Bun. */
function jsonlCountCommand(fsyncPath: string, logSuffix: string, logPath?: string): string {
  const script = [
    'const fs=require("node:fs");',
    'const readJ=(p)=>fs.existsSync(p)?fs.readFileSync(p,"utf8").split("\\n").filter(Boolean).flatMap(l=>{try{return[JSON.parse(l)]}catch{return[]}}):[];',
    'const fsyncs=readJ(process.argv[1]).filter(f=>(f.op==="fsync"||f.op==="fdatasync")&&f.kind==="reg"&&f.rc===0&&f.path.endsWith(process.argv[2])).length;',
    'const tr=process.argv[3]?readJ(process.argv[3]).filter(l=>l.kind==="item"&&l.type==="tool_running").length:-1;',
    'console.log(JSON.stringify({fsyncs,tr}));',
  ].join("");
  const args = [shellQuote(process.execPath), "-e", shellQuote(script), shellQuote(fsyncPath), shellQuote(logSuffix)];
  if (logPath) args.push(shellQuote(logPath));
  return args.join(" ");
}

function parseShellJsonlProbe(text: string): { fsyncs: number; tr: number } | null {
  const trimmed = text.trim();
  if (!trimmed) return null;
  try {
    const plain = tryParseShellResult(trimmed);
    const outer = plain ?? (JSON.parse(trimmed) as { output_delta?: string; fsyncs?: number; tr?: number });
    const inner = typeof outer.output_delta === "string"
      ? (JSON.parse(outer.output_delta.trim()) as { fsyncs?: number; tr?: number })
      : outer;
    if (typeof inner.fsyncs === "number" && typeof inner.tr === "number") {
      return { fsyncs: inner.fsyncs, tr: inner.tr };
    }
  } catch {}
  return null;
}

/** Event-driven fs.watch wait (no polling sleep) for a predicate over files inside targetPath's directory. */
function waitForDirCondition(targetPath: string, timeoutMs: number, pred: () => boolean): Promise<boolean> {
  if (pred()) return Promise.resolve(true);
  const dir = dirname(targetPath);
  mkdirSync(dir, { recursive: true });
  return new Promise<boolean>((resolvePromise) => {
    let done = false;
    let watcher: ReturnType<typeof watch> | null = null;
    const finish = (ok: boolean) => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      try {
        watcher?.close();
      } catch {}
      resolvePromise(ok);
    };
    const timer = setTimeout(() => finish(pred()), timeoutMs);
    try {
      watcher = watch(dir, () => {
        if (pred()) finish(true);
      });
      watcher.on("error", () => finish(pred()));
    } catch {}
    if (pred()) finish(true);
  });
}

function isSubagentRequest(body: string): boolean {
  if (body.includes("<subagent_role>")) return true;
  try {
    const parsed = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
    for (const msg of parsed.prompt ?? []) {
      if (msg.role !== "system") continue;
      if (JSON.stringify(msg.content).includes('You are the subagent "')) return true;
    }
  } catch {}
  return false;
}

interface FxAskResult {
  pid: number;
  exitCode: number | null;
  signalCode: string | null;
  timedOut: boolean;
  stdout: string;
  stderr: string;
  json: Record<string, unknown> | null;
  fsyncs: FsyncRecord[];
}

async function runFxAsk(opts: {
  args: string[];
  home: string;
  cwd: string;
  gateway: GatewayHandle;
  fsyncPath?: string;
  timeoutMs?: number;
}): Promise<FxAskResult> {
  if (opts.fsyncPath) rmSync(opts.fsyncPath, { force: true });
  const proc = bunSpawnFx(opts.args, {
    cwd: opts.cwd,
    env: fxChildEnv(gatewayEnv(opts.home, opts.gateway, opts.fsyncPath)),
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe",
  });
  let timedOut = false;
  let forceTimer: ReturnType<typeof setTimeout> | undefined;
  const killTimer = setTimeout(() => {
    timedOut = true;
    try { proc.kill("SIGTERM"); } catch {}
    forceTimer = setTimeout(() => {
      try { proc.kill("SIGKILL"); } catch {}
    }, 500);
  }, opts.timeoutMs ?? 20_000);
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
    return {
      pid: proc.pid,
      exitCode,
      signalCode: proc.signalCode ?? null,
      timedOut,
      stdout,
      stderr,
      json,
      fsyncs: opts.fsyncPath ? readJsonl<FsyncRecord>(opts.fsyncPath) : [],
    };
  } finally {
    clearTimeout(killTimer);
    if (forceTimer) clearTimeout(forceTimer);
    if (proc.exitCode === null) {
      try { proc.kill("SIGKILL"); } catch {}
      await proc.exited;
    }
  }
}

/** Minimal stdio JSON-RPC client for `fx acp` launched through bunSpawnFx. */
class MiniAcpClient {
  private buf = "";
  private dec = new TextDecoder();
  private reader: ReadableStreamDefaultReader<Uint8Array>;
  private stderrChunks: string[] = [];
  private stderrDone: Promise<void>;
  readonly pid: number;
  readonly fsyncPath: string;
  private closed = false;

  constructor(private proc: ReturnType<typeof bunSpawnFx<"pipe", "pipe", "pipe">>, fsyncPath: string) {
    this.pid = proc.pid;
    this.fsyncPath = fsyncPath;
    this.reader = proc.stdout.getReader();
    this.stderrDone = (async () => {
      const er = proc.stderr.getReader();
      const ed = new TextDecoder();
      while (true) {
        const { value, done } = await er.read();
        if (done) break;
        this.stderrChunks.push(ed.decode(value, { stream: true }));
      }
    })();
  }

  static start(opts: { home: string; cwd: string; gateway: GatewayHandle; fsyncPath: string }): MiniAcpClient {
    rmSync(opts.fsyncPath, { force: true });
    const proc = bunSpawnFx(["acp"], {
      cwd: opts.cwd,
      env: fxChildEnv(gatewayEnv(opts.home, opts.gateway, opts.fsyncPath)),
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
    });
    return new MiniAcpClient(proc, opts.fsyncPath);
  }

  private async readLine(timeoutMs = 15_000): Promise<Record<string, unknown>> {
    let timer: ReturnType<typeof setTimeout> | undefined;
    const deadline = new Promise<never>((_, rej) => {
      timer = setTimeout(() => rej(new Error(`ACP timeout; stderr=${this.stderr}`)), timeoutMs);
    });
    try {
      while (true) {
        const nl = this.buf.indexOf("\n");
        if (nl >= 0) {
          const line = this.buf.slice(0, nl).trim();
          this.buf = this.buf.slice(nl + 1);
          if (line) return JSON.parse(line) as Record<string, unknown>;
          continue;
        }
        const { value, done } = await Promise.race([this.reader.read(), deadline]);
        if (done) throw new Error(`ACP EOF; stderr=${this.stderr}`);
        this.buf += this.dec.decode(value, { stream: true });
      }
    } finally {
      if (timer) clearTimeout(timer);
    }
  }

  async request(id: number, method: string, params: object, timeoutMs = 15_000): Promise<Record<string, unknown>> {
    this.proc.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
    this.proc.stdin.flush();
    while (true) {
      const msg = await this.readLine(timeoutMs);
      if (msg.id === id) return msg;
    }
  }

  get stderr(): string {
    return this.stderrChunks.join("");
  }

  readFsyncs(): FsyncRecord[] {
    return readJsonl<FsyncRecord>(this.fsyncPath);
  }

  async close(): Promise<{ exitCode: number | null; stderr: string }> {
    if (!this.closed) {
      this.closed = true;
      try {
        this.proc.stdin.end();
      } catch {}
    }
    const timer = setTimeout(() => {
      try { this.proc.kill("SIGKILL"); } catch {}
    }, 3_000);
    try {
      const exitCode = await this.proc.exited;
      await this.stderrDone;
      return { exitCode, stderr: this.stderr };
    } finally {
      clearTimeout(timer);
    }
  }
}

async function runCompactAcpScenario(opts: { withUsage: boolean }) {
  const { home, workspace } = createFixture();
  writeFileSync(join(workspace, "notes.txt"), "ACP_MANUAL_COMPACT_FILE_LINE\n".repeat(3_500));
  const fsyncPath = join(home, "fsync.jsonl");
  let sid = "";
  let parentIdx = 0;
  let atTurn1Send0 = -1;
  let atTurn2Send0 = -1;
  let client: MiniAcpClient | null = null;
  const gateway = startDynamicFakeGateway(
    (body) => {
      const parsed = JSON.parse(body) as { tools?: unknown[]; toolChoice?: { type?: string } };
      if (Array.isArray(parsed.tools) && parsed.tools.length === 0 && parsed.toolChoice?.type === "none") {
        return fakeGatewaySse(
          opts.withUsage
            ? finalTextEvents("Condensed notes.", { inputTotal: 120, outputTotal: 35 })
            : finalTextNoUsage("Condensed notes."),
        );
      }
      const idx = parentIdx++;
      if (idx === 0) {
        if (sid && client) atTurn1Send0 = countLogRegFsyncs(client.readFsyncs(), sid);
        return fakeGatewaySse(toolCallsNoUsage([{ id: "cr", name: "read_file", input: { path: "notes.txt" } }]));
      }
      if (idx === 1) {
        return fakeGatewaySse(finalTextNoUsage("Read notes."));
      }
      if (sid && client) atTurn2Send0 = countLogRegFsyncs(client.readFsyncs(), sid);
      return fakeGatewaySse(finalTextNoUsage("Second reply."));
    },
    {
      models: [{
        id: FAKE_GATEWAY_MODEL,
        type: "language",
        tags: ["tool-use"],
        context_window: 128_000,
        max_tokens: 8_192,
      }],
      titleResponses: heldTitleResponses(),
      usage: creditsHandler,
    },
  );
  client = MiniAcpClient.start({ home, cwd: workspace, gateway, fsyncPath });
  try {
    const init = await client.request(1, "initialize", { protocolVersion: 1 });
    const created = await client.request(2, "session/new", { mcpServers: [] });
    sid = String((created.result as { sessionId?: string } | undefined)?.sessionId ?? "");
    const p1 = await client.request(3, "session/prompt", {
      sessionId: sid,
      prompt: [{ type: "text", text: "Read notes.txt." }],
    });
    const afterTurn1 = countLogRegFsyncs(client.readFsyncs(), sid);
    const p2 = await client.request(4, "session/prompt", {
      sessionId: sid,
      prompt: [{ type: "text", text: "Short follow-up." }],
    });
    const afterTurn2 = countLogRegFsyncs(client.readFsyncs(), sid);
    const linesBeforeCompact = readLogLines(home, sid);
    const compact = await client.request(5, "session/prompt", {
      sessionId: sid,
      prompt: [{ type: "text", text: "/compact" }],
    });
    const afterCompact = countLogRegFsyncs(client.readFsyncs(), sid);
    const closed = await client.close();
    const allFsyncs = client.readFsyncs();
    const afterClose = countLogRegFsyncs(allFsyncs, sid);
    const lines = readLogLines(home, sid);
    return {
      sid,
      pid: client.pid,
      initError: init.error,
      p1,
      p2,
      compact,
      atTurn1Send0,
      afterTurn1,
      atTurn2Send0,
      afterTurn2,
      afterCompact,
      deltaCompact: afterCompact - afterTurn2,
      afterClose,
      exitCode: closed.exitCode,
      stderr: closed.stderr,
      allFsyncs,
      linesBeforeCompact,
      lines,
    };
  } finally {
    await client.close();
    gateway.stop();
    cleanupIsolatedTestHome(home);
  }
}

function mulberry32(seed: number) {
  let state = seed >>> 0;
  const next = (): number => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 0x1_0000_0000;
  };
  const int = (maxExclusive: number): number => Math.floor(next() * maxExclusive);
  return { next, int };
}

function verifySealedLine(rawLine: string): SessionLogLine | null {
  const marker = ',"crc":"';
  const idx = rawLine.lastIndexOf(marker);
  if (idx < 0 || !rawLine.endsWith('"}')) return null;
  const crcHex = rawLine.slice(idx + marker.length, -2);
  if (crcHex.length !== 8) return null;
  const expected = crc32c(Buffer.from(rawLine.slice(0, idx), "utf8")).toString(16).padStart(8, "0");
  if (crcHex !== expected) return null;
  try {
    return JSON.parse(rawLine) as SessionLogLine;
  } catch {
    return null;
  }
}

function killPidFile(pidPath: string): void {
  if (!existsSync(pidPath)) return;
  try {
    const pid = Number(readFileSync(pidPath, "utf8").trim());
    if (Number.isInteger(pid) && pid > 1 && pid !== process.pid) {
      try { process.kill(pid, "SIGKILL"); } catch {}
    }
  } catch {}
}

describe("session usage durability and sync boundaries", () => {
  test(
    "multi-step saved fx ask records exact set.usage (with provider_usage and fsync) and resumes with usage intact",
    async () => {
      const { home, workspace } = createFixture({ experimental: { provider_usage: true } });
      writeFileSync(join(workspace, "u0.txt"), "usage-file-0\n");
      writeFileSync(join(workspace, "u1.txt"), "usage-file-1\n");
      const fsyncPath1 = PRELOADS_LIBRARIES ? join(home, "fsync-1.jsonl") : undefined;
      const fsyncPath2 = PRELOADS_LIBRARIES ? join(home, "fsync-2.jsonl") : undefined;

      const gen1 = "gen_01JC7P5XQ2M8VZ000000000001";
      const gen2 = "gen_01JC7P5XQ2M8VZ000000000002";
      const gen3 = "gen_01JC7P5XQ2M8VZ000000000003";
      const gen4 = "gen_01JC7P5XQ2M8VZ000000000004";

      let step1 = 0;
      const gw1 = startDynamicFakeGateway(
        () => {
          const idx = step1++;
          if (idx === 0) {
            return fakeGatewaySse([
              { type: "tool-call", toolCallId: "u_rf0", toolName: "read_file", input: { path: "u0.txt" } },
              finishEventWithUsage("tool-calls", { inputTotal: 111, outputTotal: 11, cacheRead: 7, cacheWrite: 2, reasoning: 4 }, gen1),
            ]);
          }
          if (idx === 1) {
            return fakeGatewaySse([
              { type: "tool-call", toolCallId: "u_rf1", toolName: "read_file", input: { path: "u1.txt" } },
              finishEventWithUsage("tool-calls", { inputTotal: 222, outputTotal: 22, cacheRead: 13, cacheWrite: 3, reasoning: 5 }, gen2),
            ]);
          }
          return fakeGatewaySse([
            { type: "text-delta", id: "ans_1", delta: "USAGE_TURN1_DONE" },
            finishEventWithUsage("stop", { inputTotal: 333, outputTotal: 33, cacheRead: 19, cacheWrite: 5, reasoning: 6 }, gen3),
          ]);
        },
        { titleResponses: heldTitleResponses(), usage: creditsHandler },
      );

      try {
        const r1 = await runFxAsk({
          args: ["ask", "--full-access", "--json", "--model", FAKE_GATEWAY_MODEL, "usage turn 1"],
          home,
          cwd: workspace,
          gateway: gw1,
          fsyncPath: fsyncPath1,
        });
        assertNoCrash(r1.stderr, r1.timedOut);
        expect(r1.exitCode).toBe(0);
        expect(r1.json?.final_output).toBe("USAGE_TURN1_DONE");
        expect(getToolCall(r1.json, "u_rf0")?.status).toBe("success");
        expect(getToolCall(r1.json, "u_rf1")?.status).toBe("success");

        const sids = listSessionIds(home);
        expect(sids.length).toBe(1);
        const sid = sids[0]!;
        if (PRELOADS_LIBRARIES) {
          assertCleanFsyncInterpose(r1.fsyncs, r1.pid);
          expect(countLogRegFsyncs(r1.fsyncs, sid)).toBeGreaterThan(0);
        }

        const lines1 = readLogLines(home, sid);
        const devBuild = isDevChannel(lines1);
        const usages1 = lines1
          .filter((l) => l.kind === "set" && l.key === "usage")
          .map((l) => l.value as Record<string, unknown>);
        expect(usages1.length).toBe(3);
        const stripProviders = (u: Record<string, unknown>) => ({
          input_tokens: u.input_tokens,
          output_tokens: u.output_tokens,
          cache_read_tokens: u.cache_read_tokens,
          cache_write_tokens: u.cache_write_tokens,
          reasoning_tokens: u.reasoning_tokens,
        });
        expect(usages1.map(stripProviders)).toEqual([
          { input_tokens: 111, output_tokens: 11, cache_read_tokens: 7, cache_write_tokens: 2, reasoning_tokens: 4 },
          { input_tokens: 333, output_tokens: 33, cache_read_tokens: 20, cache_write_tokens: 5, reasoning_tokens: 9 },
          { input_tokens: 666, output_tokens: 66, cache_read_tokens: 39, cache_write_tokens: 10, reasoning_tokens: 15 },
        ]);
        if (devBuild) {
          const open1 = (usages1[2]!.providers as { open?: Array<{ id?: string }> } | undefined)?.open ?? [];
          expect(open1.map((o) => o.id)).toEqual([gen1, gen2, gen3]);
        } else {
          expect(usages1[2]!.providers).toBeUndefined();
        }
        expect(r1.json?.usage).toEqual({
          input_tokens: 666,
          output_tokens: 66,
          cache_read_tokens: 39,
          cache_write_tokens: 10,
        });

        let resumedPromptBody = "";
        const gw2 = startDynamicFakeGateway(
          (body) => {
            resumedPromptBody = body;
            return fakeGatewaySse([
              { type: "text-delta", id: "ans_2", delta: "USAGE_TURN2_DONE" },
              finishEventWithUsage("stop", { inputTotal: 50, outputTotal: 8, cacheRead: 1, reasoning: 2 }, gen4),
            ]);
          },
          { titleResponses: heldTitleResponses(), usage: creditsHandler },
        );
        try {
          const r2 = await runFxAsk({
            args: ["ask", "--resume", sid, "--full-access", "--json", "--model", FAKE_GATEWAY_MODEL, "usage turn 2"],
            home,
            cwd: workspace,
            gateway: gw2,
            fsyncPath: fsyncPath2,
          });
          assertNoCrash(r2.stderr, r2.timedOut);
          expect(r2.exitCode).toBe(0);
          if (PRELOADS_LIBRARIES) {
            assertCleanFsyncInterpose(r2.fsyncs, r2.pid);
            expect(countLogRegFsyncs(r2.fsyncs, sid)).toBeGreaterThan(0);
          }
          expect(r2.json?.final_output).toBe("USAGE_TURN2_DONE");
          expect(resumedPromptBody).toContain("USAGE_TURN1_DONE");
          expect(r2.json?.usage).toEqual({
            input_tokens: 50,
            output_tokens: 8,
            cache_read_tokens: 1,
          });

          const lines2 = readLogLines(home, sid);
          const usages2 = lines2
            .filter((l) => l.kind === "set" && l.key === "usage")
            .map((l) => l.value as Record<string, unknown>);
          expect(usages2.length).toBe(4);
          expect(usages2.map(stripProviders)).toEqual([
            { input_tokens: 111, output_tokens: 11, cache_read_tokens: 7, cache_write_tokens: 2, reasoning_tokens: 4 },
            { input_tokens: 333, output_tokens: 33, cache_read_tokens: 20, cache_write_tokens: 5, reasoning_tokens: 9 },
            { input_tokens: 666, output_tokens: 66, cache_read_tokens: 39, cache_write_tokens: 10, reasoning_tokens: 15 },
            { input_tokens: 716, output_tokens: 74, cache_read_tokens: 40, cache_write_tokens: 10, reasoning_tokens: 17 },
          ]);
          if (devBuild) {
            const open2 = (usages2[3]!.providers as { open?: Array<{ id?: string }> } | undefined)?.open ?? [];
            expect(open2.map((o) => o.id)).toEqual([gen1, gen2, gen3, gen4]);
          } else {
            expect(usages2[3]!.providers).toBeUndefined();
          }

          const rSess = await runFx(["session", "--id", sid, "--json"], {
            cwd: workspace,
            env: gatewayEnv(home, gw2),
            timeoutMs: TEST_TIMEOUT_MS,
          });
          assertNoCrash(rSess.stderr, rSess.timedOut);
          expect(rSess.code).toBe(0);
          expect((JSON.parse(rSess.stdout) as { history_len?: number }).history_len).toBe(2);
        } finally {
          gw2.stop();
        }
      } finally {
        gw1.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TEST_TIMEOUT_MS,
  );

  test.skipIf(!PRELOADS_LIBRARIES)(
    "log.jsonl fsyncs fire before send, before tools (D124), on turn_committed, and on between-turn set.usage",
    async () => {
      // Subcase A: fx ask without usage frames so set.usage cannot mask syncBefore(.tools).
      const { home, workspace } = createFixture();
      const fsyncPath = join(home, "fsync.jsonl");
      let sid = "";
      let parentIdx = 0;
      let sAtSend0 = -1;
      let sAtSend1 = -1;
      let toolRunningAtSend0 = -1;
      const gw = startDynamicFakeGateway(
        () => {
          const idx = parentIdx++;
          if (idx === 0) {
            sid = listSessionIds(home)[0] ?? "";
            const logPath = join(sessionDir(home, sid), "log.jsonl");
            sAtSend0 = sid ? countLogRegFsyncs(readJsonl<FsyncRecord>(fsyncPath), sid) : -1;
            toolRunningAtSend0 = sid
              ? readLogLines(home, sid).filter((l) => l.kind === "item" && l.type === "tool_running").length
              : -1;
            const cmd = jsonlCountCommand(fsyncPath, `/sessions/v2/${sid}/log.jsonl`, logPath);
            return fakeGatewaySse(toolCallsNoUsage([shellRun("b_sh", cmd, { profile: "clean" })]));
          }
          sAtSend1 = sid ? countLogRegFsyncs(readJsonl<FsyncRecord>(fsyncPath), sid) : -1;
          return fakeGatewaySse(finalTextNoUsage("BOUNDARY_DONE"));
        },
        { titleResponses: heldTitleResponses(), usage: creditsHandler },
      );

      try {
        const res = await runFxAsk({
          args: ["ask", "--full-access", "--json", "--model", FAKE_GATEWAY_MODEL, "check sync boundaries"],
          home,
          cwd: workspace,
          gateway: gw,
          fsyncPath,
        });
        assertNoCrash(res.stderr, res.timedOut);
        expect(res.exitCode).toBe(0);
        assertCleanFsyncInterpose(res.fsyncs, res.pid);
        expect(sid.length).toBeGreaterThan(0);

        const lines = readLogLines(home, sid);
        expect(lines.filter((l) => l.kind === "set" && l.key === "usage").length).toBe(0);

        const tc = getToolCall(res.json, "b_sh");
        expect(tc?.status).toBe("success");
        const tcText = String((tc?.result as { text?: string } | undefined)?.text ?? "");
        const probe = parseShellJsonlProbe(tcText);
        expect(probe).not.toBeNull();
        const sDuringTool = probe!.fsyncs;
        const toolRunningDuringTool = probe!.tr;
        const sAtEnd = countLogRegFsyncs(res.fsyncs, sid);

        expect(lines.some((l) => l.kind === "turn_committed")).toBe(true);
        expect(lines.some((l) => l.kind === "closed")).toBe(true);
        expect(toolRunningAtSend0).toBe(0);
        expect(toolRunningDuringTool).toBe(1);
        expect(sAtSend0).toBe(1);
        expect(sDuringTool).toBe(2); // D124: syncBefore(.tools) alone (0 set.usage lines).
        expect(sAtSend1).toBe(3); // syncBefore(.send) after tool result.
        expect(sAtEnd).toBe(5); // turn_committed + closed.
      } finally {
        gw.stop();
        cleanupIsolatedTestHome(home);
      }

      // Subcase B: fx acp stays open after turn_committed and after /compact with usage.
      const acp = await runCompactAcpScenario({ withUsage: true });
      expect(acp.initError).toBeUndefined();
      expect((acp.p1.result as { stopReason?: string } | undefined)?.stopReason).toBe("end_turn");
      expect((acp.p2.result as { stopReason?: string } | undefined)?.stopReason).toBe("end_turn");
      expect((acp.compact.result as { stopReason?: string } | undefined)?.stopReason).toBe("end_turn");
      expect(acp.exitCode).toBe(0);
      assertCleanFsyncInterpose(acp.allFsyncs, acp.pid);
      // Turn 2 had no usage while ACP remained open, so afterTurn2 > atTurn2Send0 proves turn_committed synced.
      expect(acp.afterTurn2 - acp.atTurn2Send0).toBeGreaterThanOrEqual(1);
      // Between-turn set.usage from /compact (open_turn == null) must sync before close.
      expect(acp.deltaCompact).toBeGreaterThanOrEqual(1);
      expect(acp.afterClose).toBeGreaterThanOrEqual(acp.afterCompact + 1);
    },
    TEST_TIMEOUT_MS,
  );

  test.skipIf(!PRELOADS_LIBRARIES)(
    "5-step saved fx ask skips in-turn set.usage fsyncs (D126)",
    async () => {
      const { home, workspace } = createFixture();
      for (let i = 0; i < 5; i++) {
        writeFileSync(join(workspace, `f${i}.txt`), `step-${i}-payload\n`);
      }
      const fsyncPath = join(home, "fsync.jsonl");
      let sid = "";
      let parentIdx = 0;
      const snapsAtSend: number[] = [];
      const gw = startDynamicFakeGateway(
        () => {
          const idx = parentIdx++;
          if (!sid) sid = listSessionIds(home)[0] ?? "";
          snapsAtSend.push(sid ? countLogRegFsyncs(readJsonl<FsyncRecord>(fsyncPath), sid) : -1);
          if (idx < 5) {
            return fakeGatewaySse(
              toolCallsEvents(
                [{ id: `rf_${idx}`, name: "read_file", input: { path: `f${idx}.txt` } }],
                { inputTotal: 100 + idx * 10, outputTotal: 10 + idx },
              ),
            );
          }
          return fakeGatewaySse(finalTextEvents("FIVE_STEP_DONE", { inputTotal: 200, outputTotal: 25 }));
        },
        { titleResponses: heldTitleResponses(), usage: creditsHandler },
      );

      try {
        const res = await runFxAsk({
          args: ["ask", "--full-access", "--json", "--model", FAKE_GATEWAY_MODEL, "five step read"],
          home,
          cwd: workspace,
          gateway: gw,
          fsyncPath,
        });
        assertNoCrash(res.stderr, res.timedOut);
        expect(res.exitCode).toBe(0);
        assertCleanFsyncInterpose(res.fsyncs, res.pid);
        expect(res.json?.final_output).toBe("FIVE_STEP_DONE");
        expect(sid.length).toBeGreaterThan(0);

        const lines = readLogLines(home, sid);
        const committedIdx = lines.findIndex((l) => l.kind === "turn_committed");
        expect(committedIdx).toBeGreaterThan(0);
        const inTurnUsages = lines.slice(0, committedIdx).filter((l) => l.kind === "set" && l.key === "usage");
        const afterTurnUsages = lines.slice(committedIdx + 1).filter((l) => l.kind === "set" && l.key === "usage");
        expect(inTurnUsages.length).toBe(6);
        expect(afterTurnUsages.length).toBe(0);

        const tmpLogFsyncs = countTmpLogRegFsyncs(res.fsyncs, sid);
        const endLogFsyncs = countLogRegFsyncs(res.fsyncs, sid);
        expect(tmpLogFsyncs).toBe(1);
        expect(snapsAtSend.length).toBe(6);
        expect(snapsAtSend[0]).toBe(1);

        const stepDeltas = [1, 2, 3, 4, 5].map((i) => snapsAtSend[i]! - snapsAtSend[i - 1]!);
        const tailDelta = endLogFsyncs - snapsAtSend[5]!;

        // With in-turn set.usage unsynced (D126): snapsAtSend=[1,3,5,7,9,11],
        // stepDeltas=[2,2,2,2,2], tailDelta=2 (turn_committed + closed), endLogFsyncs=13.
        // Without D126, every in-turn set.usage adds one fsync (19 total, 3/step, tail=3).
        expect(endLogFsyncs).toBe(13);
        expect(stepDeltas).toEqual([2, 2, 2, 2, 2]);
        expect(tailDelta).toBe(2);
      } finally {
        gw.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TEST_TIMEOUT_MS,
  );

  test.skipIf(!PRELOADS_LIBRARIES)(
    "ACP /compact syncs compacted record and between-turn set.usage before close (D126)",
    async () => {
      const noUsage = await runCompactAcpScenario({ withUsage: false });
      const withUsage = await runCompactAcpScenario({ withUsage: true });

      for (const r of [noUsage, withUsage]) {
        expect(r.initError).toBeUndefined();
        expect((r.compact.result as { stopReason?: string } | undefined)?.stopReason).toBe("end_turn");
        expect(r.exitCode).toBe(0);
        assertCleanFsyncInterpose(r.allFsyncs, r.pid);
        expect(r.lines.filter((l) => l.kind === "compacted").length).toBe(1);
      }
      const noUsageAdded = noUsage.lines.slice(noUsage.linesBeforeCompact.length);
      const withUsageAdded = withUsage.lines.slice(withUsage.linesBeforeCompact.length);
      expect(noUsageAdded.filter((l) => l.kind === "set" && l.key === "usage").length).toBe(0);
      expect(withUsageAdded.filter((l) => l.kind === "set" && l.key === "usage").length).toBe(1);

      // compacted is synced directly and between-turn set.usage stays synced (D126).
      expect(noUsage.deltaCompact).toBeGreaterThanOrEqual(1);
      expect(withUsage.deltaCompact).toBeGreaterThanOrEqual(2);
    },
    TEST_TIMEOUT_MS,
  );

  test.skipIf(!PRELOADS_LIBRARIES)(
    "2-turn subagent fsyncs child log.jsonl on resumed turn send and mid-tool after recordUsage (D126)",
    async () => {
      const { home, workspace } = createFixture();
      const fsyncPath = join(home, "fsync.jsonl");

      let parentSid = "";
      let childSid = "";
      let parentIdx = 0;
      let childIdx = 0;
      let t1Send0 = -1;
      let t1Tmp = -1;
      let t1End = -1;
      let t1HasClosed = false;
      let t2Send0 = -1;
      let t2Send0LastKind = "";
      let t2Send1 = -1;

      const gw = startDynamicFakeGateway(
        async (body) => {
          if (isSubagentRequest(body)) {
            const cIdx = childIdx++;
            if (!childSid) childSid = listSessionIds(home).find((s) => s !== parentSid) ?? "";
            const recs = readJsonl<FsyncRecord>(fsyncPath);
            const childLines = childSid ? readLogLines(home, childSid) : [];
            if (cIdx === 0) {
              t1Send0 = childSid ? countLogRegFsyncs(recs, childSid) : -1;
              t1Tmp = childSid ? countTmpLogRegFsyncs(recs, childSid) : -1;
              return fakeGatewaySse(finalTextEvents("C_T1_DONE", { inputTotal: 10, outputTotal: 5 }));
            }
            if (cIdx === 1) {
              t2Send0 = childSid ? countLogRegFsyncs(recs, childSid) : -1;
              t2Send0LastKind = childLines.at(-1)?.kind ?? "";
              const cmd = jsonlCountCommand(fsyncPath, `/sessions/v2/${childSid}/log.jsonl`);
              return fakeGatewaySse(
                toolCallsEvents([shellRun("c_sh", cmd, { profile: "clean" })], { inputTotal: 20, outputTotal: 6 }),
              );
            }
            t2Send1 = childSid ? countLogRegFsyncs(recs, childSid) : -1;
            return fakeGatewaySse(finalTextEvents("C_T2_DONE", { inputTotal: 30, outputTotal: 7 }));
          }

          const pIdx = parentIdx++;
          if (pIdx === 0) {
            parentSid = listSessionIds(home)[0] ?? "";
            return fakeGatewaySse(
              toolCallsEvents([{ id: "m1", name: "subagent", input: { action: "message", agent: "worker1", message: "turn 1" } }]),
            );
          }
          if (pIdx === 1) {
            return fakeGatewaySse(toolCallsEvents([{ id: "w1", name: "subagent", input: { action: "wait" } }]));
          }
          if (pIdx === 2) {
            if (!childSid) childSid = listSessionIds(home).find((s) => s !== parentSid) ?? "";
            if (childSid) {
              const childLog = join(sessionDir(home, childSid), "log.jsonl");
              t1HasClosed = await waitForDirCondition(childLog, 2_000, () =>
                readLogLines(home, childSid).some((l) => l.kind === "closed"),
              );
              await waitForDirCondition(fsyncPath, 2_000, () => countLogRegFsyncs(readJsonl<FsyncRecord>(fsyncPath), childSid) >= 2);
              t1End = countLogRegFsyncs(readJsonl<FsyncRecord>(fsyncPath), childSid);
            }
            return fakeGatewaySse(
              toolCallsEvents([{ id: "m2", name: "subagent", input: { action: "message", agent: "worker1", message: "turn 2" } }]),
            );
          }
          if (pIdx === 3) {
            return fakeGatewaySse(toolCallsEvents([{ id: "w2", name: "subagent", input: { action: "wait" } }]));
          }
          return fakeGatewaySse(finalTextEvents("PARENT_ALL_DONE"));
        },
        { titleResponses: heldTitleResponses(), usage: creditsHandler },
      );

      try {
        const res = await runFxAsk({
          args: ["ask", "--full-access", "--json", "--model", FAKE_GATEWAY_MODEL, "spawn worker1 twice"],
          home,
          cwd: workspace,
          gateway: gw,
          fsyncPath,
        });
        assertNoCrash(res.stderr, res.timedOut);
        expect(res.exitCode).toBe(0);
        assertCleanFsyncInterpose(res.fsyncs, res.pid);

        const subagents = res.json?.subagents as Array<{ name: string; id: string }> | undefined;
        expect(subagents?.length).toBe(1);
        expect(subagents![0]!.id).toBe(childSid);

        const finalChildLines = readLogLines(home, childSid);
        expect(finalChildLines.filter((l) => l.kind === "turn_committed").length).toBe(2);
        const shTr = finalChildLines.find((l) => l.kind === "item" && l.type === "tool_result" && l.data?.call_id === "c_sh");
        const midProbe = parseShellJsonlProbe(String(shTr?.data?.preview ?? ""));
        expect(midProbe).not.toBeNull();
        const t2Mid = midProbe!.fsyncs;

        const endChildFsyncs = countLogRegFsyncs(res.fsyncs, childSid);
        const endChildTmpFsyncs = countTmpLogRegFsyncs(res.fsyncs, childSid);
        const t2Send0Delta = t2Send0 - t1End;
        const t2MidDelta = t2Mid - t2Send0;

        // Turn 1 publish() already synced the initial batch in .tmp, so t1Send0=0.
        expect(t1Tmp).toBe(1);
        expect(endChildTmpFsyncs).toBe(1);
        expect(t1Send0).toBe(0);
        expect(t1HasClosed).toBe(true);
        expect(t2Send0LastKind).toBe("turn_started");

        // With subagent sync_session_log wired and in-turn set.usage unsynced (D126):
        // t1End=2 (turn_committed + closed), t2Send0=4 (delta=2: openResume + syncBefore(.send)),
        // t2Mid=5 (delta=1: syncBefore(.tools) flushing step-0 set.usage), endChildFsyncs <= 7.
        expect(t2Send0Delta).toBeGreaterThanOrEqual(2);
        expect(t2MidDelta).toBeGreaterThanOrEqual(1);
        expect(t1End).toBeLessThanOrEqual(2);
        expect(endChildFsyncs).toBeLessThanOrEqual(7);
        expect(endChildFsyncs).toBeGreaterThanOrEqual(t2Send1 + 2);
      } finally {
        gw.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TEST_TIMEOUT_MS,
  );

  // NOTE: Process-level SIGKILL/SIGTERM tests cannot simulate a kernel panic or
  // sudden power loss discarding unsynced OS page-cache bytes; tail truncation
  // of unsynced log writes is covered by the in-process Zig session tests.
  test(
    "fixed-seed crash-kill fuzz preserves all committed chat messages across random kill points",
    async () => {
      type KillPhase =
        | "request_arrived"
        | "mid_sse_before_usage"
        | "after_usage_chunk"
        | "mid_tool_call"
        | "after_step2_request";
      const allPhases: KillPhase[] = [
        "request_arrived",
        "mid_sse_before_usage",
        "after_usage_chunk",
        "mid_tool_call",
        "after_step2_request",
      ];
      const rng = mulberry32(FUZZ_SEED);
      // Shuffle all 5 phases into the first 5 trials so every kill point is exercised deterministically.
      const shuffledInitial = [...allPhases];
      for (let i = shuffledInitial.length - 1; i > 0; i--) {
        const j = rng.int(i + 1);
        [shuffledInitial[i], shuffledInitial[j]] = [shuffledInitial[j]!, shuffledInitial[i]!];
      }

      for (let trial = 0; trial < FUZZ_TRIALS; trial++) {
        const committedTurns = 1 + rng.int(3); // 1..3
        const phase: KillPhase = trial < shuffledInitial.length
          ? shuffledInitial[trial]!
          : allPhases[rng.int(allPhases.length)]!;
        const signal: "SIGKILL" | "SIGTERM" =
          trial === 1 ? "SIGTERM" : (rng.next() < 0.3 ? "SIGTERM" : "SIGKILL");
        const jitterMs = phase === "after_usage_chunk" ? 5 + rng.int(36) : rng.int(41);

        const { home, workspace } = createFixture();
        writeFileSync(join(workspace, "fuzz.txt"), `fuzz-trial-${trial}\n`);
        const toolPidPath = join(home, "tool.pid");
        const holdToolCmd =
          `printf '%s\\n' "$$" > ${shellQuote(`${toolPidPath}.tmp`)} && ` +
          `mv ${shellQuote(`${toolPidPath}.tmp`)} ${shellQuote(toolPidPath)} && exec sleep 5`;

        let mode: "commit" | "kill" | "resume" = "commit";
        let pendingReplies: Array<() => Response | Promise<Response>> = [];
        let turnReachedGateway = false;
        let killStep = 0;
        let resumedRequestBody = "";
        let killScheduled = false;
        let procExited = false;
        let activeProc: ReturnType<typeof bunSpawnFx<"ignore", "pipe", "pipe">> | null = null;
        let killTimer: ReturnType<typeof setTimeout> | undefined;
        let safetyTimer: ReturnType<typeof setTimeout> | undefined;
        const openControllers: Array<ReadableStreamDefaultController<Uint8Array>> = [];

        const scheduleKill = () => {
          if (killScheduled) return;
          killScheduled = true;
          const fire = () => {
            if (!procExited && activeProc && activeProc.exitCode === null) {
              try { activeProc.kill(signal); } catch {}
            }
          };
          if (jitterMs === 0) {
            queueMicrotask(fire);
          } else {
            killTimer = setTimeout(fire, jitterMs);
          }
        };

        const gateway = startDynamicFakeGateway(
          (body) => {
            if (mode === "commit") {
              const next = pendingReplies.shift();
              if (!next) return new Response("unexpected commit request", { status: 500 });
              return next();
            }
            if (mode === "resume") {
              resumedRequestBody = body;
              return fakeGatewaySse(finalTextEvents(`RESUMED_${trial}`, { inputTotal: 25, outputTotal: 6 }));
            }

            // mode === "kill"
            turnReachedGateway = true;
            const step = killStep++;
            if (phase === "request_arrived") {
              scheduleKill();
              return new Promise<Response>(() => {});
            }
            if (phase === "mid_sse_before_usage") {
              const encoder = new TextEncoder();
              const stream = new ReadableStream<Uint8Array>({
                start(controller) {
                  openControllers.push(controller);
                  controller.enqueue(
                    encoder.encode(`data: ${JSON.stringify({ type: "text-delta", id: "p1", delta: `PARTIAL_${trial}` })}\n\n`),
                  );
                  scheduleKill();
                },
              });
              return new Response(stream, { headers: { "content-type": "text/event-stream" } });
            }
            if (phase === "after_usage_chunk") {
              if (step === 0) {
                scheduleKill();
                return fakeGatewaySse(
                  toolCallsEvents(
                    [shellRun(`k_sh_${trial}`, holdToolCmd, { profile: "clean" })],
                    { inputTotal: 40 + trial, outputTotal: 9 },
                  ),
                );
              }
              return new Promise<Response>(() => {});
            }
            if (phase === "mid_tool_call") {
              if (step === 0) {
                return fakeGatewaySse(
                  toolCallsEvents(
                    [shellRun(`k_sh_${trial}`, holdToolCmd, { profile: "clean" })],
                    { inputTotal: 50 + trial, outputTotal: 11 },
                  ),
                );
              }
              return new Promise<Response>(() => {});
            }
            // phase === "after_step2_request"
            if (step === 0) {
              return fakeGatewaySse(
                toolCallsEvents(
                  [{ id: `k_rf_${trial}`, name: "read_file", input: { path: "fuzz.txt" } }],
                  { inputTotal: 60 + trial, outputTotal: 12 },
                ),
              );
            }
            scheduleKill();
            return new Promise<Response>(() => {});
          },
          { titleResponses: heldTitleResponses(32), usage: creditsHandler },
        );

        try {
          // 1. Complete k committed turns (1..3) with unique markers.
          let sid = "";
          for (let t = 1; t <= committedTurns; t++) {
            const useTool = rng.next() < 0.5;
            pendingReplies = [];
            if (useTool) {
              pendingReplies.push(() =>
                fakeGatewaySse(
                  toolCallsEvents(
                    [{ id: `rf_${trial}_${t}`, name: "read_file", input: { path: "fuzz.txt" } }],
                    { inputTotal: 10 * t, outputTotal: 3 * t },
                  ),
                ),
              );
            }
            pendingReplies.push(() =>
              fakeGatewaySse(finalTextEvents(`ASST_${trial}_${t}`, { inputTotal: 15 * t, outputTotal: 4 * t })),
            );
            const args = sid
              ? ["ask", "--resume", sid, "--full-access", "--json", "--model", FAKE_GATEWAY_MODEL, `USER_${trial}_${t}`]
              : ["ask", "--full-access", "--json", "--model", FAKE_GATEWAY_MODEL, `USER_${trial}_${t}`];
            const res = await runFxAsk({ args, home, cwd: workspace, gateway, timeoutMs: 15_000 });
            assertNoCrash(res.stderr, res.timedOut);
            expect(res.exitCode).toBe(0);
            expect(res.json?.final_output).toBe(`ASST_${trial}_${t}`);
            if (!sid) {
              const sids = listSessionIds(home);
              expect(sids.length).toBe(1);
              sid = sids[0]!;
            }
          }

          // 2. Launch turn k+1 and terminate it at the PRNG-selected phase + jitter.
          mode = "kill";
          const killPrompt = `USER_${trial}_${committedTurns + 1}`;
          activeProc = bunSpawnFx(
            ["ask", "--resume", sid, "--full-access", "--json", "--model", FAKE_GATEWAY_MODEL, killPrompt],
            {
              cwd: workspace,
              env: fxChildEnv(gatewayEnv(home, gateway)),
              stdin: "ignore",
              stdout: "pipe",
              stderr: "pipe",
            },
          );
          let killTimedOut = false;
          safetyTimer = setTimeout(() => {
            killTimedOut = true;
            if (activeProc && activeProc.exitCode === null) {
              try { activeProc.kill("SIGKILL"); } catch {}
            }
          }, 15_000);

          const stdoutPromise = new Response(activeProc.stdout).text();
          const stderrPromise = new Response(activeProc.stderr).text();

          if (phase === "mid_tool_call") {
            const sawTool = await waitForDirCondition(toolPidPath, 10_000, () => existsSync(toolPidPath));
            scheduleKill();
            expect(sawTool).toBe(true);
          }

          const exitCode = await activeProc.exited;
          procExited = true;
          clearTimeout(safetyTimer);
          safetyTimer = undefined;
          if (killTimer) {
            clearTimeout(killTimer);
            killTimer = undefined;
          }
          killPidFile(toolPidPath);
          await Promise.all([stdoutPromise, stderrPromise]);
          const signalCode = activeProc.signalCode ?? null;
          activeProc = null;

          expect(killTimedOut).toBe(false);
          expect(turnReachedGateway).toBe(true);
          expect(killScheduled).toBe(true);
          expect(exitCode !== null || signalCode !== null).toBe(true);

          // 3. Inspect raw log.jsonl: committed prefix is intact, sealed, and contiguous;
          // at most the final line after the committed prefix may be torn by a mid-write kill.
          const rawLog = readFileSync(join(sessionDir(home, sid), "log.jsonl"), "utf8");
          const splitLines = rawLog.split("\n");
          const trailing = splitLines.pop() ?? "";
          const parsedPrefix: SessionLogLine[] = [];
          let committedSeen = 0;
          let kCommitIdx = -1;
          for (let i = 0; i < splitLines.length; i++) {
            const rawLine = splitLines[i]!;
            const isFinalLine = i === splitLines.length - 1 && trailing.length === 0;
            const parsed = verifySealedLine(rawLine);
            if (!parsed) {
              expect(isFinalLine).toBe(true);
              expect(kCommitIdx).toBeGreaterThanOrEqual(0);
              break;
            }
            expect(parsed.seq).toBe(i + 1);
            parsedPrefix.push(parsed);
            if (parsed.kind === "turn_committed") {
              committedSeen += 1;
              if (committedSeen === committedTurns) kCommitIdx = i;
            }
          }
          expect(kCommitIdx).toBeGreaterThanOrEqual(0);

          const committedSlice = parsedPrefix.slice(0, kCommitIdx + 1);
          const committedUsers = new Set(
            committedSlice
              .filter((l) => l.kind === "item" && l.type === "user" && typeof l.data?.text === "string")
              .map((l) => String(l.data!.text)),
          );
          const committedAssistants = new Set(
            committedSlice
              .filter((l) => l.kind === "item" && l.type === "assistant" && typeof l.data?.text === "string")
              .map((l) => String(l.data!.text)),
          );
          for (let t = 1; t <= committedTurns; t++) {
            expect(committedUsers.has(`USER_${trial}_${t}`)).toBe(true);
            expect(committedAssistants.has(`ASST_${trial}_${t}`)).toBe(true);
          }

          const allUsers = new Set(
            parsedPrefix
              .filter((l) => l.kind === "item" && l.type === "user" && typeof l.data?.text === "string")
              .map((l) => String(l.data!.text)),
          );
          expect(allUsers.has(killPrompt)).toBe(true);

          // 4. Inspect saved session via `fx session --id <sid> --tail 100 --json`.
          // SessionDetailSnapshot emits only `history` (no open-turn field), and read-only
          // replay omits an un-ended open turn until a writable resume repairs it with
          // `turn_interrupted` (D1). The open turn's prompt is already verified in log.jsonl
          // above and is checked again on the `fx ask --resume` wire body below.
          const shown = await runFx(["session", "--id", sid, "--tail", "100", "--json"], {
            cwd: workspace,
            env: {
              HOME: home,
              FX_HOME: join(home, ".fx"),
              FX_SOUND: "0",
              FX_AUTO_UPGRADE: "0",
              FX_DISABLE_KEYCHAIN: "1",
            },
            timeoutMs: 15_000,
          });
          assertNoCrash(shown.stderr, shown.timedOut);
          expect(shown.code).toBe(0);
          const detail = JSON.parse(shown.stdout) as {
            history: Array<{ kind?: string; user?: { text?: string }; assistant?: string }>;
          };
          const killTurnEnded = parsedPrefix
            .slice(kCommitIdx + 1)
            .some((l) => l.kind === "turn_committed" || l.kind === "turn_interrupted");
          expect(detail.history.length).toBeGreaterThanOrEqual(committedTurns);
          expect(detail.history.length).toBe(committedTurns + (killTurnEnded ? 1 : 0));
          for (let t = 1; t <= committedTurns; t++) {
            expect(detail.history[t - 1]).toMatchObject({
              kind: "assistant",
              assistant: `ASST_${trial}_${t}`,
            });
            expect(detail.history[t - 1]?.user?.text).toBe(`USER_${trial}_${t}`);
          }
          if (killTurnEnded) {
            expect(detail.history[committedTurns]?.user?.text).toBe(killPrompt);
          }

          // 5. Resume with a follow-up turn and confirm zero missing messages on the wire.
          mode = "resume";
          const followup = `FOLLOWUP_${trial}`;
          const resumed = await runFxAsk({
            args: ["ask", "--resume", sid, "--full-access", "--json", "--model", FAKE_GATEWAY_MODEL, followup],
            home,
            cwd: workspace,
            gateway,
            timeoutMs: 15_000,
          });
          assertNoCrash(resumed.stderr, resumed.timedOut);
          expect(resumed.exitCode).toBe(0);
          expect(resumed.json?.final_output).toBe(`RESUMED_${trial}`);
          for (let t = 1; t <= committedTurns; t++) {
            expect(resumedRequestBody).toContain(`USER_${trial}_${t}`);
            expect(resumedRequestBody).toContain(`ASST_${trial}_${t}`);
          }
          expect(resumedRequestBody).toContain(killPrompt);
          expect(resumedRequestBody).toContain(followup);
        } finally {
          if (killTimer) clearTimeout(killTimer);
          if (safetyTimer) clearTimeout(safetyTimer);
          for (const controller of openControllers) {
            try { controller.close(); } catch {}
          }
          if (activeProc && activeProc.exitCode === null) {
            try { activeProc.kill("SIGKILL"); } catch {}
            await activeProc.exited;
          }
          killPidFile(toolPidPath);
          gateway.stop();
          cleanupIsolatedTestHome(home);
        }
      }
    },
    FUZZ_TIMEOUT_MS,
  );
});
