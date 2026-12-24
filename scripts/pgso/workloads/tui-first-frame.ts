import { chmodSync, mkdirSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { FAKE_GATEWAY_MODEL, startFakeGateway } from "../../../tests/e2e/tmux-helpers";
import { fxChildEnv } from "../../../tests/evals/eval-helpers";
import {
  assert,
  assertEqual,
  assertIncludes,
  runFxWorkload,
  runWorkload,
  workloadEnv,
} from "./lib/harness";

const REPO_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..", "..", "..");
const FIRST_FRAME_SCRIPT = join(REPO_ROOT, "benchmarks", "first_frame.py");
const SESSION_FIXTURE_SCRIPT = join(REPO_ROOT, "benchmarks", "session_list_fixture.py");
const PICKER_PROBE_MODEL_ID = "synthetic-pgso/model-picker-catalog-probe";

// Direct PTY interaction script (no tmux): launches fx on a pseudo-terminal,
// answers terminal queries using benchmarks/first_frame.py's responder, opens
// the interactive /resume picker over populated sessions, filters and closes
// it, opens /model and closes it, then exits cleanly with Ctrl+D.
const PTY_PICKER_SCRIPT = `
import fcntl, os, select, signal, struct, subprocess, sys, termios, time
sys.path.insert(0, os.path.join(sys.argv[1], "benchmarks"))
import first_frame

binary, cwd = sys.argv[2], sys.argv[3]
env = dict(os.environ)
env.pop("TMUX", None)
env["TERM"] = "xterm-256color"
env.setdefault("TERM_PROGRAM", "ghostty")

master, slave = os.openpty()

def become_leader():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)

try:
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
    proc = subprocess.Popen(
        [binary],
        cwd=cwd,
        env=env,
        stdin=slave,
        stdout=slave,
        stderr=slave,
        preexec_fn=become_leader,
        close_fds=True,
    )
finally:
    os.close(slave)

seen = b""

def pump_until(marker: bytes | None, timeout_s: float) -> bool:
    global seen
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        if marker is not None and marker in seen:
            return True
        if proc.poll() is not None:
            return marker is None
        ready, _, _ = select.select([master], [], [], 0.02)
        if ready:
            try:
                data = os.read(master, 65536)
            except OSError:
                data = b""
            if data:
                seen = (seen + data)[-131072:]
                reply = first_frame.query_replies(data, True)
                if reply:
                    os.write(master, reply)
    return marker is not None and marker in seen

try:
    if not pump_until(b"Run /help", 15.0):
        raise SystemExit("fx did not render first frame before timeout")
    seen = b""
    os.write(master, b"/resume")
    pump_until(None, 0.05)
    os.write(master, b"\\r")
    if not pump_until(b"Benchmark session ", 10.0):
        raise SystemExit("interactive /resume picker did not list populated sessions")
    # Navigate and filter inside the /resume picker to exercise list filtering + rendering.
    for seq in (b"\\x1b[B", b"\\x1b[B", b"\\x1b[A", b"05"):
        os.write(master, seq)
        pump_until(None, 0.04)
    if not pump_until(b"Benchmark session 05", 5.0):
        raise SystemExit("interactive /resume filter did not match Benchmark session 05")

    # Dismiss /resume with bare Esc and wait past fx's Esc disambiguation timeout
    # until the picker closes and the main footer/composer redraws.
    seen = b""
    os.write(master, b"\\x1b")
    if not pump_until(b"Esc", 0.35):
        pass
    pump_until(None, 0.25)

    # Open /model menu and assert a catalog marker that only the model picker displays.
    seen = b""
    os.write(master, b"/model")
    pump_until(None, 0.08)
    os.write(master, b"\\r")
    model_marker = sys.argv[4].encode("utf-8")
    if not pump_until(model_marker, 10.0):
        raise SystemExit(
            f"interactive /model picker did not render {sys.argv[4]!r}; tail={seen[-400:]!r}"
        )
    os.write(master, b"\\x1b")
    pump_until(None, 0.35)

    # Clean exit via Ctrl+D so LLVM profile counters flush cleanly.
    os.write(master, b"\\x04")
    deadline = time.monotonic() + 10.0
    while proc.poll() is None and time.monotonic() < deadline:
        ready, _, _ = select.select([master], [], [], 0.02)
        if ready:
            try:
                data = os.read(master, 65536)
            except OSError:
                break
            if not data:
                break
    if proc.poll() is None:
        # On Linux, os.read(master) raises EIO as soon as the slave PTY closes
        # during exit_files() / teardown, before waitpid(WNOHANG) can reap the
        # exiting process (or while an instrumented binary flushes .profraw).
        remaining = max(0.0, deadline - time.monotonic())
        try:
            proc.wait(timeout=remaining)
        except subprocess.TimeoutExpired:
            first_frame.kill_process_group(proc)
            proc.wait()
            raise SystemExit("fx did not exit after Ctrl+D")
    if proc.returncode != 0:
        raise SystemExit(f"fx exited with code {proc.returncode}")
finally:
    first_frame.stop_process_group(proc)
    os.close(master)
`;

async function runPython(
  args: readonly string[],
  opts: { cwd: string; env: Record<string, string | undefined>; timeoutMs?: number },
): Promise<{ code: number; stdout: string; stderr: string }> {
  const proc = Bun.spawn(["python3", ...args], {
    cwd: opts.cwd,
    env: fxChildEnv(opts.env),
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe",
  });
  const timeoutMs = opts.timeoutMs ?? 60_000;
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    try {
      proc.kill("SIGKILL");
    } catch {
      // process already exited
    }
  }, timeoutMs);
  const [stdout, stderr, code] = await Promise.all([
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
    proc.exited,
  ]);
  clearTimeout(timer);
  if (timedOut) {
    throw new Error(`python3 timed out after ${timeoutMs}ms: ${args.slice(0, 3).join(" ")}`);
  }
  return { code, stdout, stderr };
}

function firstFrameEnvArgs(env: Record<string, string | undefined>): string[] {
  const args: string[] = [];
  for (const [key, value] of Object.entries(env)) {
    if (value !== undefined) {
      args.push("--env", `${key}=${value}`);
    }
  }
  if (process.env.LLVM_PROFILE_FILE) {
    args.push("--env", `LLVM_PROFILE_FILE=${process.env.LLVM_PROFILE_FILE}`);
  }
  return args;
}

await runWorkload("tui-first-frame", async (ctx) => {
  const gateway = ctx.trackGateway(
    "gateway",
    startFakeGateway("ok", {
      models: [
        { id: PICKER_PROBE_MODEL_ID, type: "language", tags: ["tool-use"], context_window: 200_000 },
        { id: "anthropic/claude-opus-4.7", type: "language", tags: ["tool-use"], context_window: 200_000 },
        { id: "openai/gpt-5.4", type: "language", tags: ["tool-use"], context_window: 200_000 },
        { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 128_000 },
      ],
    }),
  );
  const bareRoot = ctx.createRoot("tui-first-frame-bare");
  const popRoot = ctx.createRoot("tui-first-frame-pop", {
    effort: "high",
    model: "anthropic/claude-opus-4.7",
    permission_mode: "auto",
  });

  // 1. Populate 40 synthetic schema-v3 sessions + workspace settings + MCP config + skill
  //    so interactive launch, /resume picker, and populated CLI status/sessions train real paths.
  const fixture = await runPython(
    [
      SESSION_FIXTURE_SCRIPT,
      "--home",
      popRoot.home,
      "--workspace",
      popRoot.workspace,
      "--sessions",
      "40",
      "--log-size",
      "4096",
    ],
    { cwd: REPO_ROOT, env: workloadEnv(popRoot.home), timeoutMs: 30_000 },
  );
  assertEqual(fixture.code, 0, `session fixture failed: ${fixture.stderr}`);

  const popFxDir = join(popRoot.home, ".fx");
  writeFileSync(
    join(popFxDir, "settings.json"),
    JSON.stringify({
      auto_upgrade: false,
      effort: "high",
      model: "anthropic/claude-opus-4.7",
      permission_mode: "auto",
      workspaces: {
        [popRoot.workspace]: { effort: "medium", model: "openai/gpt-5.4" },
      },
    }) + "\n",
    { mode: 0o600 },
  );
  writeFileSync(
    join(popFxDir, "mcp.json"),
    JSON.stringify({
      mcpServers: {
        local_tool: { command: "echo", args: ["ok"] },
        remote_docs: { url: "http://127.0.0.1:9/mcp" },
      },
    }) + "\n",
    { mode: 0o600 },
  );
  writeFileSync(
    join(popRoot.workspace, ".fx.json"),
    JSON.stringify({ mcpServers: { workspace_tool: { command: "echo", args: ["ws"] } } }) + "\n",
    { mode: 0o600 },
  );
  const skillDir = join(popFxDir, "skills", "startup-probe-skill");
  mkdirSync(skillDir, { recursive: true, mode: 0o700 });
  writeFileSync(
    join(skillDir, "SKILL.md"),
    "---\nname: startup-probe-skill\ndescription: Synthetic skill for startup training.\n---\nBody.\n",
    { mode: 0o600 },
  );

  // Offline synthetic Google auth profile for populated `status --json` auth parsing.
  const googleRoot = ctx.createRoot("tui-first-frame-google");
  const googleFxDir = join(googleRoot.home, ".fx");
  chmodSync(googleFxDir, 0o700);
  writeFileSync(
    join(googleFxDir, "google-auth.json"),
    JSON.stringify({
      accounts: {
        "example-subject-01": {
          access_token: "example-access-token",
          access_token_expires_at_s: 4102444800,
          client_id: "example-client",
          dpop_private_key: "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE",
          email: "example@example.com",
          granted_scopes: ["openid"],
          refresh_token: "example-refresh-token",
          refresh_token_expires_at_s: 4102444800,
          subject: "example-subject-01",
        },
      },
      active_account_sub: "example-subject-01",
      schema_version: 1,
    }) + "\n",
    { mode: 0o600 },
  );

  // 2. Bare interactive TUI launches to first frame (matches benchmarks/first_frame.py --isolated-home,
  //    pointing gateway/model fetches at the local deterministic fake gateway on 127.0.0.1).
  const bareEnv = workloadEnv(bareRoot.home, gateway, {
    AI_GATEWAY_API_KEY: undefined,
    FX_MODEL: undefined,
  });
  const bareLaunch = await runPython(
    [
      FIRST_FRAME_SCRIPT,
      "--cwd",
      bareRoot.workspace,
      "--runs",
      "5",
      "--warmup",
      "0",
      "--window",
      "0.25",
      "--binary",
      ctx.bin,
      ...firstFrameEnvArgs(bareEnv),
    ],
    { cwd: REPO_ROOT, env: bareEnv, timeoutMs: 60_000 },
  );
  assertEqual(bareLaunch.code, 0, `bare first_frame failed (stderr: ${bareLaunch.stderr})`);

  // 3. Populated interactive TUI launches to first frame (sessions + settings + mcp + skills).
  const popEnv = workloadEnv(popRoot.home, gateway, {
    AI_GATEWAY_API_KEY: undefined,
    FX_MODEL: undefined,
  });
  const popLaunch = await runPython(
    [
      FIRST_FRAME_SCRIPT,
      "--cwd",
      popRoot.workspace,
      "--runs",
      "5",
      "--warmup",
      "0",
      "--window",
      "0.25",
      "--binary",
      ctx.bin,
      ...firstFrameEnvArgs(popEnv),
    ],
    { cwd: REPO_ROOT, env: popEnv, timeoutMs: 60_000 },
  );
  assertEqual(popLaunch.code, 0, `populated first_frame failed (stderr: ${popLaunch.stderr})`);

  // 4. Populated CLI startup paths (`status --json`, `status`, `sessions --json`, `config --json`,
  //    plus logged-in Google `status --json`).
  for (const [args, expect] of [
    [["status", "--json"], "permission_mode"],
    [["status"], "model="],
    [["sessions", "--json"], "benchmark-session-"],
    [["config", "--json"], "anthropic/claude-opus-4.7"],
  ] as const) {
    const out = await runFxWorkload(ctx.bin, args, {
      cwd: popRoot.workspace,
      env: popEnv,
      timeoutMs: 30_000,
    });
    assertEqual(out.code, 0, `populated fx ${args.join(" ")} failed (stderr: ${out.stderr})`);
    assertIncludes(out.stdout, expect, `populated fx ${args.join(" ")} output`);
  }

  const googleEnv = workloadEnv(googleRoot.home, undefined, {
    FX_HOME: googleFxDir,
    FX_PROVIDER: "google",
  });
  const googleStatus = await runFxWorkload(ctx.bin, ["status", "--json"], {
    cwd: popRoot.workspace,
    env: googleEnv,
    timeoutMs: 30_000,
  });
  assertEqual(googleStatus.code, 0, `google status --json failed (stderr: ${googleStatus.stderr})`);
  assert(googleStatus.stdout.trim().startsWith("{"), "google status --json returned JSON");

  // 5. Interactive PTY /resume picker (40 sessions) + /model picker without tmux.
  const picker = await runPython(
    ["-c", PTY_PICKER_SCRIPT, REPO_ROOT, ctx.bin, popRoot.workspace, PICKER_PROBE_MODEL_ID],
    { cwd: REPO_ROOT, env: popEnv, timeoutMs: 45_000 },
  );
  assertEqual(picker.code, 0, `PTY /resume + /model picker failed (stderr: ${picker.stderr})`);
});
