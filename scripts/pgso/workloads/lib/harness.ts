import { createHash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { join, relative } from "node:path";
import { FX_BIN, fxChildEnv, runTeardown } from "../../../../tests/evals/eval-helpers";
import { bunSpawnFx } from "../../../../tests/e2e/fx-spawn";
import { FAKE_GATEWAY_MODEL, shellQuote } from "../../../../tests/e2e/tmux-helpers";

type DiffRootSnapshot = {
  prefix: string;
  root_path: string;
  settings: string | null;
  sessions: Array<{ id: string; files: Record<string, string> }>;
  workspace_files: Record<string, { size: number; sha256: string; text?: string }>;
};

type DiffInvocation = {
  args: readonly string[];
  code: number;
  stdout: string;
  stderr: string;
};

class DiffRecorder {
  readonly invocations: DiffInvocation[] = [];
  readonly events: Array<Record<string, unknown>> = [];
  readonly roots: DiffRootSnapshot[] = [];
  error: string | null = null;

  constructor(readonly name: string, readonly outPath: string) {}

  snapshotRoot(prefix: string, root: WorkloadRoot): void {
    const settingsPath = join(root.home, ".fx", "settings.json");
    const settings = existsSync(settingsPath) ? readFileSync(settingsPath, "utf8") : null;

    const sessions: Array<{ id: string; files: Record<string, string> }> = [];
    const sessionsV2 = join(root.home, ".fx", "sessions", "v2");
    if (existsSync(sessionsV2)) {
      const dirs = readdirSync(sessionsV2)
        .map((id) => {
          const full = join(sessionsV2, id);
          let mtimeMs = 0;
          try {
            const st = statSync(full);
            if (!st.isDirectory()) return null;
            mtimeMs = st.mtimeMs;
          } catch {
            return null;
          }
          return { id, full, mtimeMs };
        })
        .filter((x): x is { id: string; full: string; mtimeMs: number } => x !== null)
        .sort((a, b) => a.mtimeMs - b.mtimeMs || a.id.localeCompare(b.id));
      for (const entry of dirs) {
        const files: Record<string, string> = {};
        for (const fname of readdirSync(entry.full).sort()) {
          if (!fname.endsWith(".jsonl") && !fname.endsWith(".json")) continue;
          const fpath = join(entry.full, fname);
          try {
            if (statSync(fpath).isFile()) {
              files[fname] = readFileSync(fpath, "utf8");
            }
          } catch {
            // Skip unreadable transient lock/temp files.
          }
        }
        sessions.push({ id: entry.id, files });
      }
    }

    const workspaceFiles: Record<string, { size: number; sha256: string; text?: string }> = {};
    const walk = (dir: string) => {
      for (const entry of readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
        if (entry.name === ".git" || entry.name === "node_modules") continue;
        const full = join(dir, entry.name);
        if (entry.isDirectory()) {
          walk(full);
        } else if (entry.isFile()) {
          const buf = readFileSync(full);
          const rel = relative(root.workspace, full);
          const sha256 = createHash("sha256").update(buf).digest("hex");
          const rec: { size: number; sha256: string; text?: string } = { size: buf.length, sha256 };
          if (buf.length <= 4096) {
            rec.text = buf.toString("utf8");
          }
          workspaceFiles[rel] = rec;
        }
      }
    };
    if (existsSync(root.workspace)) {
      walk(root.workspace);
    }

    this.roots.push({
      prefix,
      root_path: root.root,
      settings,
      sessions,
      workspace_files: workspaceFiles,
    });
  }

  flush(): void {
    const payload = {
      schema_version: 1,
      workload: this.name,
      error: this.error,
      invocations: this.invocations,
      events: this.events,
      roots: this.roots,
    };
    writeFileSync(this.outPath, JSON.stringify(payload, null, 2) + "\n", "utf8");
  }
}

let activeRecorder: DiffRecorder | null = null;

export function recordWorkloadEvent(event: Record<string, unknown>): void {
  activeRecorder?.events.push(event);
}

export function recordTuiExit(label: string, code: number | null): void {
  recordWorkloadEvent({ kind: "tui_exit", label, code });
}

export async function recordTuiPane(
  workload: string,
  label: string,
  session: { capturePane: () => Promise<string> },
): Promise<void> {
  if (activeRecorder === null) return;
  let prev = await session.capturePane();
  const deadline = Date.now() + 3_000;
  while (Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, 100));
    const next = await session.capturePane();
    if (next === prev) {
      recordWorkloadEvent({ kind: "tui_pane", workload, label, pane: next });
      return;
    }
    prev = next;
  }
  recordWorkloadEvent({ kind: "tui_pane", workload, label, pane: prev });
}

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
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const workloadRoot: WorkloadRoot = { root, home, workspace };
    this.defer(`rm(${prefix})`, () => rmSync(root, { recursive: true, force: true }));
    if (activeRecorder !== null) {
      const recorder = activeRecorder;
      this.defer(`snapshot(${prefix})`, () => recorder.snapshotRoot(prefix, workloadRoot));
    }
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    mkdirSync(workspace, { recursive: true, mode: 0o700 });
    writeFileSync(
      join(home, ".fx", "settings.json"),
      JSON.stringify({ auto_upgrade: false, ...settings }) + "\n",
      { mode: 0o600 },
    );
    return workloadRoot;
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

export function workloadEnv(
  home: string,
  gateway?: Pick<GatewayLike, "baseUrl" | "chatUrl">,
  extra: Record<string, string | undefined> = {},
): Record<string, string | undefined> {
  return {
    HOME: home,
    FX_DISABLE_KEYCHAIN: "1",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_E2E_DISABLE_DOTENV: "1",
    VERCEL_OIDC_TOKEN: undefined,
    ...(gateway
      ? {
          AI_GATEWAY_API_KEY: "synthetic-pgso-workload-key",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: FAKE_GATEWAY_MODEL,
        }
      : { AI_GATEWAY_API_KEY: undefined }),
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
    const outcome = { code, stdout, stderr };
    activeRecorder?.invocations.push({ args: [...args], ...outcome });
    return outcome;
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
  const diffOut = process.env.FX_PGSO_DIFF_OUT;
  const recorder = diffOut ? new DiffRecorder(name, diffOut) : null;
  activeRecorder = recorder;
  const ctx = new WorkloadContext(resolveBinary());
  let failed = false;
  try {
    await fn(ctx);
  } catch (error) {
    failed = true;
    if (recorder) {
      recorder.error = error instanceof Error ? error.message : String(error);
    }
    throw error;
  } finally {
    try {
      await ctx.teardown(failed);
    } finally {
      if (recorder) {
        recorder.flush();
      }
      activeRecorder = null;
    }
  }
  const elapsedMs = Date.now() - started;
  console.log(`[pgso-workload] ${name}: ok (${elapsedMs}ms)`);
}
