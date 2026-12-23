import { existsSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { FX_BIN, fxChildEnv, runTeardown } from "../../../../tests/evals/eval-helpers";
import { bunSpawnFx } from "../../../../tests/e2e/fx-spawn";
import { FAKE_GATEWAY_MODEL, shellQuote } from "../../../../tests/e2e/tmux-helpers";

export type GatewayLike = {
  baseUrl: string;
  chatUrl: string;
  stop: () => void;
};

export type WorkloadRoot = {
  root: string;
  home: string;
  workspace: string;
};

export type FxRunOutcome = {
  code: number;
  stdout: string;
  stderr: string;
};

export type CleanupStep = readonly [label: string, fn: () => void | Promise<void>];

export class WorkloadContext {
  readonly bin: string;
  private readonly cleanups: CleanupStep[] = [];

  constructor(bin: string) {
    this.bin = bin;
  }

  defer(label: string, fn: () => void | Promise<void>): void {
    this.cleanups.push([label, fn]);
  }

  createRoot(prefix: string, settings: Record<string, unknown> = {}): WorkloadRoot {
    // Keep roots under /tmp so Unix sockets (such as the MCP owner socket) stay under sun_path limits.
    const root = realpathSync(mkdtempSync(join("/tmp", `fx-pgso-${prefix}-`)));
    this.defer(`rm(${prefix})`, () => rmSync(root, { recursive: true, force: true }));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    mkdirSync(workspace, { recursive: true, mode: 0o700 });
    writeFileSync(
      join(home, ".fx", "settings.json"),
      JSON.stringify({ auto_upgrade: false, ...settings }) + "\n",
      { mode: 0o600 },
    );
    return { root, home, workspace };
  }

  trackGateway<T extends GatewayLike>(label: string, gateway: T): T {
    this.defer(`stop(${label})`, () => gateway.stop());
    return gateway;
  }

  async teardown(bodyFailed: boolean): Promise<void> {
    const steps = this.cleanups.splice(0).reverse();
    await runTeardown(steps, bodyFailed);
  }
}

export function resolveBinary(argv: readonly string[] = process.argv): string {
  const bin = argv[2] && argv[2].length > 0 ? argv[2] : FX_BIN;
  if (!existsSync(bin)) {
    throw new Error(`fx binary not found: ${bin}`);
  }
  return bin;
}

const LOOPBACK_REFUSED_GATEWAY_BASE = "http://127.0.0.1:9";
const NO_PROXY_LOOPBACK = "127.0.0.1,localhost,::1";

let activeNoNetworkProxyUrl: string | undefined;

export type NoNetworkGuard = {
  proxyUrl: string;
  attempts: readonly string[];
  assertNoAttempts: () => void;
  stop: () => void;
};

export function startNoNetworkGuard(): NoNetworkGuard {
  const attempts: string[] = [];
  const server = Bun.listen({
    hostname: "127.0.0.1",
    port: 0,
    socket: {
      open(socket) {
        (socket as unknown as { _seen?: boolean })._seen = false;
      },
      data(socket, data) {
        const state = socket as unknown as { _seen?: boolean };
        if (!state._seen) {
          state._seen = true;
          const firstLine = Buffer.from(data).toString("utf8").split(/\r?\n/, 1)[0]?.trim() || "(empty)";
          attempts.push(firstLine);
        }
        socket.write("HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n");
        socket.end();
      },
      error() {},
      close() {},
    },
  });
  return {
    proxyUrl: `http://127.0.0.1:${server.port}`,
    attempts,
    assertNoAttempts() {
      if (attempts.length > 0) {
        const preview = attempts.slice(0, 5).join("; ");
        throw new Error(
          `PGSO workload attempted ${attempts.length} non-loopback network connection(s): ${preview}`,
        );
      }
    },
    stop() {
      server.stop(true);
    },
  };
}

export function workloadEnv(
  home: string,
  gateway?: Pick<GatewayLike, "baseUrl" | "chatUrl">,
  extra: Record<string, string | undefined> = {},
): Record<string, string | undefined> {
  const proxyEnv = activeNoNetworkProxyUrl
    ? {
        HTTP_PROXY: activeNoNetworkProxyUrl,
        HTTPS_PROXY: activeNoNetworkProxyUrl,
        ALL_PROXY: activeNoNetworkProxyUrl,
        http_proxy: activeNoNetworkProxyUrl,
        https_proxy: activeNoNetworkProxyUrl,
        all_proxy: activeNoNetworkProxyUrl,
        NO_PROXY: NO_PROXY_LOOPBACK,
        no_proxy: NO_PROXY_LOOPBACK,
      }
    : {};
  return {
    HOME: home,
    FX_DISABLE_KEYCHAIN: "1",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_E2E_DISABLE_DOTENV: "1",
    VERCEL_OIDC_TOKEN: undefined,
    ...proxyEnv,
    ...(gateway
      ? {
          AI_GATEWAY_API_KEY: "synthetic-pgso-workload-key",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: FAKE_GATEWAY_MODEL,
        }
      : {
          AI_GATEWAY_API_KEY: undefined,
          FX_GATEWAY_BASE_URL: LOOPBACK_REFUSED_GATEWAY_BASE,
          FX_GATEWAY_CHAT_URL: `${LOOPBACK_REFUSED_GATEWAY_BASE}/coding-agent/v1/chat/completions`,
          FX_TEST_GATEWAY_CHAT_URL: `${LOOPBACK_REFUSED_GATEWAY_BASE}/coding-agent/v1/chat/completions`,
          FX_TEST_GATEWAY_MODELS_URL: `${LOOPBACK_REFUSED_GATEWAY_BASE}/coding-agent/v1/models`,
        }),
    ...extra,
  };
}

export function tmuxFxCommand(bin: string, args: readonly string[] = []): string {
  return [shellQuote(bin), ...args.map(shellQuote)].join(" ");
}

export async function runFxWorkload(
  bin: string,
  args: readonly string[],
  opts: {
    cwd: string;
    env: Record<string, string | undefined>;
    stdinText?: string;
    timeoutMs?: number;
  },
): Promise<FxRunOutcome> {
  const timeoutMs = opts.timeoutMs ?? 60_000;
  const stdin =
    opts.stdinText === undefined
      ? "ignore"
      : new TextEncoder().encode(opts.stdinText);
  // Build child env via fxChildEnv so LLVM_PROFILE_FILE is always inherited from process.env.
  const proc = bunSpawnFx(args, {
    bin,
    cwd: opts.cwd,
    env: fxChildEnv({ NO_COLOR: "1", ...opts.env }),
    stdin,
    stdout: "pipe",
    stderr: "pipe",
  });
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    proc.kill("SIGKILL");
  }, timeoutMs);
  try {
    const [code, stdout, stderr] = await Promise.all([
      proc.exited,
      new Response(proc.stdout).text(),
      new Response(proc.stderr).text(),
    ]);
    if (timedOut) {
      throw new Error(
        `fx ${args.join(" ")} timed out after ${timeoutMs}ms\nstdout:\n${stdout}\nstderr:\n${stderr}`,
      );
    }
    return { code, stdout, stderr };
  } finally {
    clearTimeout(timer);
  }
}

export function assert(condition: unknown, message: string): asserts condition {
  if (!condition) {
    throw new Error(`workload assertion failed: ${message}`);
  }
}

export function assertEqual<T>(actual: T, expected: T, label: string): void {
  if (actual !== expected) {
    throw new Error(
      `workload assertion failed (${label}): expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`,
    );
  }
}

export function assertIncludes(haystack: string, needle: string, label: string): void {
  if (!haystack.includes(needle)) {
    throw new Error(
      `workload assertion failed (${label}): expected output to contain ${JSON.stringify(needle)}, got:\n${haystack.slice(0, 1000)}`,
    );
  }
}

export async function runWorkload(
  name: string,
  fn: (ctx: WorkloadContext) => Promise<void>,
): Promise<void> {
  const started = Date.now();
  const ctx = new WorkloadContext(resolveBinary());
  const guard = startNoNetworkGuard();
  ctx.defer("stop(no-network-guard)", () => guard.stop());
  const prevProxy = activeNoNetworkProxyUrl;
  activeNoNetworkProxyUrl = guard.proxyUrl;
  let failed = false;
  try {
    await fn(ctx);
    guard.assertNoAttempts();
  } catch (error) {
    failed = true;
    throw error;
  } finally {
    activeNoNetworkProxyUrl = prevProxy;
    await ctx.teardown(failed);
  }
  const elapsedMs = Date.now() - started;
  console.log(`[pgso-workload] ${name}: ok (${elapsedMs}ms)`);
}
