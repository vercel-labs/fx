// Reusable event-driven stdio JSON-RPC client for `fx acp` in E2E tests.
import type { Subprocess } from "bun";
import { fxChildEnv } from "../evals/eval-helpers";
import { bunSpawnFx } from "./fx-spawn";

export interface AcpNotification {
  method: string;
  params: unknown;
}

export interface AcpSessionOptions {
  cwd?: string;
  fxHome?: string;
  env?: Record<string, string | undefined>;
  bin?: string;
  args?: readonly string[];
  keepCredentials?: boolean;
  timeoutMs?: number;
  onNotification?: (method: string, params: unknown) => void;
  onRequest?: (id: number | string, method: string, params: unknown) => void;
}

export interface AcpRequestOptions {
  timeoutMs?: number;
  signal?: AbortSignal;
}

export interface AcpCloseResult {
  stdout: string;
  stderr: string;
  exitCode: number;
}

export class AcpRpcError extends Error {
  readonly code: number;
  readonly data: unknown;
  constructor(method: string, err: { code: number; message: string; data?: unknown }) {
    super(`ACP ${method} failed (${err.code}): ${err.message}`);
    this.name = "AcpRpcError";
    this.code = err.code;
    this.data = err.data;
  }
}

type Pending = { method: string; resolve: (v: unknown) => void; reject: (e: Error) => void; cleanup: () => void };
type Waiter = { match: (n: AcpNotification) => boolean; resolve: (n: AcpNotification) => void; reject: (e: Error) => void; cleanup: () => void };

function toError(err: unknown, fallback = "aborted"): Error {
  return err instanceof Error ? err : new Error(String(err ?? fallback));
}

export class AcpSession {
  readonly proc: Subprocess<"pipe", "pipe", "pipe">;
  readonly notifications: AcpNotification[] = [];
  private nextId = 1;
  private buffer = "";
  private stdoutText = "";
  private stderrText = "";
  private closedError: Error | null = null;
  private readonly defaultTimeoutMs: number;
  private readonly pending = new Map<number, Pending>();
  private readonly waiters = new Set<Waiter>();
  private readonly onNotification?: (method: string, params: unknown) => void;
  private readonly onRequest?: (id: number | string, method: string, params: unknown) => void;
  private readonly finished: Promise<void>;

  constructor(options: AcpSessionOptions = {}) {
    this.defaultTimeoutMs = options.timeoutMs ?? 30_000;
    this.onNotification = options.onNotification;
    this.onRequest = options.onRequest;
    const extra: Record<string, string | undefined> = { FX_E2E_DISABLE_DOTENV: "1" };
    if (options.fxHome !== undefined) extra.FX_HOME = options.fxHome;
    const env = options.env === undefined
      ? fxChildEnv(extra, { keepCredentials: options.keepCredentials })
      : { ...options.env, ...extra };
    this.proc = bunSpawnFx(["acp", ...(options.args ?? [])], {
      bin: options.bin, cwd: options.cwd, env, stdin: "pipe", stdout: "pipe", stderr: "pipe",
    });
    const stderrDone = new Response(this.proc.stderr).text().then((t) => (this.stderrText = t));
    this.finished = Promise.all([this.pumpStdout(), stderrDone, this.proc.exited]).then(
      ([, stderr, code]) => this.failAll(new Error(stderr.trim() ? `fx acp exited (${code}): ${stderr.trim()}` : `fx acp exited (${code})`)),
      (err) => this.failAll(toError(err, "fx acp stream failed")),
    );
  }

  get stdout(): string { return this.stdoutText; }
  get stderr(): string { return this.stderrText; }
  get exited(): Promise<number> { return this.proc.exited; }

  initialize<T = unknown>(params: Record<string, unknown> = {}, opts?: AcpRequestOptions): Promise<T> {
    return this.request("initialize", { protocolVersion: 1, clientCapabilities: {}, ...params }, opts);
  }
  newSession<T = { sessionId: string } & Record<string, unknown>>(cwd: string, mcpServers: readonly unknown[] = [], opts?: AcpRequestOptions): Promise<T> {
    return this.request("session/new", { cwd, mcpServers }, opts);
  }
  loadSession<T = Record<string, unknown>>(sessionId: string, cwd: string, mcpServers: readonly unknown[] = [], opts?: AcpRequestOptions): Promise<T> {
    return this.request("session/load", { sessionId, cwd, mcpServers }, opts);
  }
  prompt<T = Record<string, unknown>>(sessionId: string, text: string, opts?: AcpRequestOptions): Promise<T> {
    return this.request("session/prompt", { sessionId, prompt: [{ type: "text", text }] }, opts);
  }
  setConfigOption<T = Record<string, unknown>>(sessionId: string, configId: string, value: string, opts?: AcpRequestOptions): Promise<T> {
    return this.request("session/set_config_option", { sessionId, configId, value }, opts);
  }
  cancel(sessionId: string): void { this.notify("session/cancel", { sessionId }); }
  notify(method: string, params: Record<string, unknown>): void { this.send({ jsonrpc: "2.0", method, params }); }
  respond(id: number | string, result: unknown): void { this.send({ jsonrpc: "2.0", id, result }); }

  request<T = unknown>(method: string, params: Record<string, unknown>, opts: AcpRequestOptions = {}): Promise<T> {
    if (this.closedError) return Promise.reject(this.closedError);
    if (opts.signal?.aborted) return Promise.reject(toError(opts.signal.reason));
    const id = this.nextId++;
    const timeoutMs = opts.timeoutMs ?? this.defaultTimeoutMs;
    return new Promise<T>((resolve, reject) => {
      const cleanup = this.armAbort(opts.signal, timeoutMs, `ACP ${method} timed out after ${timeoutMs} ms`, (err) => {
        if (this.pending.delete(id)) reject(err);
      });
      this.pending.set(id, { method, resolve: resolve as (v: unknown) => void, reject, cleanup });
      try {
        this.send({ jsonrpc: "2.0", id, method, params });
      } catch (err) {
        if (this.pending.delete(id)) { cleanup(); reject(toError(err, `failed to send ${method}`)); }
      }
    });
  }

  waitForNotification(match: (n: AcpNotification) => boolean, opts: AcpRequestOptions & { fromIndex?: number } = {}): Promise<AcpNotification> {
    for (let i = opts.fromIndex ?? 0; i < this.notifications.length; i += 1) {
      if (match(this.notifications[i]!)) return Promise.resolve(this.notifications[i]!);
    }
    if (this.closedError) return Promise.reject(this.closedError);
    if (opts.signal?.aborted) return Promise.reject(toError(opts.signal.reason));
    const timeoutMs = opts.timeoutMs ?? this.defaultTimeoutMs;
    return new Promise<AcpNotification>((resolve, reject) => {
      const waiter: Waiter = { match, resolve, reject, cleanup: () => {} };
      waiter.cleanup = this.armAbort(opts.signal, timeoutMs, `ACP notification timed out after ${timeoutMs} ms`, (err) => {
        if (this.waiters.delete(waiter)) reject(err);
      });
      this.waiters.add(waiter);
    });
  }

  async close(timeoutMs = 5_000): Promise<AcpCloseResult> {
    try { this.proc.stdin.end(); } catch { /* already closed */ }
    let timer: ReturnType<typeof setTimeout> | undefined;
    const exitedEarly = await Promise.race([
      this.proc.exited.then(() => true),
      new Promise<boolean>((r) => { timer = setTimeout(() => r(false), timeoutMs); }),
    ]);
    clearTimeout(timer);
    if (!exitedEarly) this.kill();
    const exitCode = await this.proc.exited;
    await this.finished;
    return { stdout: this.stdoutText, stderr: this.stderrText, exitCode };
  }

  kill(signal?: number | NodeJS.Signals): void {
    this.failAll(new Error(`fx acp killed${signal !== undefined ? ` (${signal})` : ""}`));
    try { this.proc.kill(signal); } catch { /* already exited */ }
  }

  private send(msg: object): void {
    this.proc.stdin.write(`${JSON.stringify(msg)}\n`);
    this.proc.stdin.flush();
  }

  private async pumpStdout(): Promise<void> {
    const decoder = new TextDecoder();
    for await (const chunk of this.proc.stdout) {
      const text = decoder.decode(chunk, { stream: true });
      this.stdoutText += text;
      this.buffer += text;
      for (let nl = this.buffer.indexOf("\n"); nl >= 0; nl = this.buffer.indexOf("\n")) {
        const line = this.buffer.slice(0, nl).trim();
        this.buffer = this.buffer.slice(nl + 1);
        if (line) this.handleLine(line);
      }
    }
    const tail = (this.buffer + decoder.decode()).trim();
    this.buffer = "";
    if (tail) this.handleLine(tail);
  }

  private handleLine(line: string): void {
    let msg: Record<string, unknown>;
    try { msg = JSON.parse(line) as Record<string, unknown>; } catch (err) {
      this.failAll(new Error(`invalid ACP JSON: ${line} (${err})`));
      return;
    }
    const hasMethod = typeof msg.method === "string";
    if (!hasMethod && typeof msg.id === "number") {
      const entry = this.pending.get(msg.id);
      if (!entry) return;
      this.pending.delete(msg.id);
      entry.cleanup();
      if (msg.error && typeof msg.error === "object") {
        entry.reject(new AcpRpcError(entry.method, msg.error as { code: number; message: string; data?: unknown }));
      } else {
        entry.resolve(msg.result);
      }
    } else if (hasMethod && msg.id !== undefined && msg.id !== null) {
      this.onRequest?.(msg.id as number | string, msg.method as string, msg.params);
    } else if (hasMethod) {
      const note: AcpNotification = { method: msg.method as string, params: msg.params };
      this.notifications.push(note);
      this.onNotification?.(note.method, note.params);
      for (const w of Array.from(this.waiters)) {
        if (w.match(note)) { this.waiters.delete(w); w.cleanup(); w.resolve(note); }
      }
    }
  }

  private armAbort(signal: AbortSignal | undefined, timeoutMs: number, timeoutMsg: string, onCancel: (e: Error) => void): () => void {
    const onAbort = () => { cleanup(); onCancel(toError(signal?.reason)); };
    const timer = timeoutMs > 0 && Number.isFinite(timeoutMs) ? setTimeout(() => { cleanup(); onCancel(new Error(timeoutMsg)); }, timeoutMs) : undefined;
    signal?.addEventListener("abort", onAbort, { once: true });
    const cleanup = () => { if (timer !== undefined) clearTimeout(timer); signal?.removeEventListener("abort", onAbort); };
    return cleanup;
  }

  private failAll(err: Error): void {
    if (this.closedError) return;
    this.closedError = err;
    for (const [id, entry] of this.pending) { this.pending.delete(id); entry.cleanup(); entry.reject(err); }
    for (const w of this.waiters) { this.waiters.delete(w); w.cleanup(); w.reject(err); }
  }
}
