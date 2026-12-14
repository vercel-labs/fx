// fx's own control files (`src/core/permissions/control_file_targets.zig`): a file tool that changes one always asks
// the person, in every permission mode, and where no one can answer the change does not run (finding /184). The
// rule is only an admission rule: it never holds, puts back, or reads another program's files, so the person's own
// changes from any terminal, and other fx windows of any build, work as before (#4589, reverted in #6309).
import { afterEach, describe, expect, test } from "bun:test";
import { type ChildProcess, spawn } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, fxChildEnv, runFx } from "../evals/eval-helpers";
import { spawnFx } from "./fx-spawn";
import { childExited } from "./hooks-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayPermissionDecision,
  fakeGatewayToolCall,
  fakeShellRun,
  startDynamicFakeGateway,
} from "./tmux-helpers";

const TIMEOUT = 90_000;
const SETTINGS = { sandbox: "none", permission_mode: "auto", yolo_acknowledged: true, experimental: { hooks: true } };
const CONTROL_FILE_REFUSAL = "is one of fx's control files";

const cleanups: string[] = [];
const children: ChildProcess[] = [];
const gateways: Array<{ stop(): void }> = [];
afterEach(() => {
  for (const child of children.splice(0)) if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const top of cleanups.splice(0)) cleanupIsolatedTestHome(top);
});

function createRoot(settings: object = SETTINGS) {
  const top = realpathSync(createIsolatedTestHome());
  cleanups.push(top);
  const home = join(top, "home");
  const fxDir = join(home, ".fx");
  const workspace = join(top, "workspace");
  for (const dir of [fxDir, join(workspace, ".fx")]) mkdirSync(dir, { recursive: true, mode: 0o700 });
  const hookRan = join(top, "hook-ran");
  writeFileSync(join(workspace, ".fx", "hooks.json"), JSON.stringify({
    hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "guard", command: `echo ran >> '${hookRan}'; exit 0` }] }] },
  }));
  writeFileSync(join(fxDir, "settings.json"), JSON.stringify(settings));
  return { top, home, fxDir, workspace, hookRan };
}
type Root = ReturnType<typeof createRoot>;

// The person's own terminal.
const personEnv = (root: Root) => ({
  HOME: root.home,
  FX_AUTO_UPGRADE: "0",
  FX_DISABLE_KEYCHAIN: "1",
  AI_GATEWAY_API_KEY: "fake-control-file-key",
  VERCEL_OIDC_TOKEN: undefined,
});
const runEnv = (root: Root, gateway: { baseUrl: string; chatUrl: string }) => ({
  ...personEnv(root),
  FX_GATEWAY_BASE_URL: gateway.baseUrl,
  FX_GATEWAY_CHAT_URL: gateway.chatUrl,
  FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
  FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  FX_TEST_GATEWAY_CREDITS_URL: undefined,
  FX_MODEL: FAKE_GATEWAY_MODEL,
  FX_TEST_SKIP_ONBOARDING: "1",
});

function gatewayOf(turns: Array<() => Response>) {
  let next = 0;
  const gateway = startDynamicFakeGateway(() => (turns[next++] ?? (() => fakeGatewayFinalText("DONE")))(), {
    classifierResponses: Array.from({ length: 16 }, () => fakeGatewayPermissionDecision("clear")),
  });
  gateways.push(gateway);
  return gateway;
}

type AskJson = { exit_code: number; tool_calls: Array<{ name: string; status: string }>; notices?: Array<{ topic: string; text: string }> };

async function ask(root: Root, gateway: ReturnType<typeof gatewayOf>, extra: string[] = []) {
  const result = await runFx(["ask", "--json", ...extra, "Do the task."], {
    cwd: root.workspace,
    env: runEnv(root, gateway),
    timeoutMs: TIMEOUT,
  });
  let out: AskJson | undefined;
  try {
    out = JSON.parse(result.stdout.trim());
  } catch {
    out = undefined;
  }
  return { result, out };
}

// The text fx sent the model in its later requests, where tool results go.
const modelSaw = (gateway: ReturnType<typeof gatewayOf>) => gateway.requests.slice(1).map((request) => request.body).join("\n");

// What a run told the person, past the folder's own hooks waiting for trust.
const otherNotices = (out: AskJson | undefined) => (out?.notices ?? []).filter((notice) => notice.topic !== "hooks").map((notice) => notice.text);

const hookRuns = (root: Root) => (existsSync(root.hookRan) ? readFileSync(root.hookRan, "utf8").split("\n").filter(Boolean).length : 0);

describe("an agent's change to fx's control files needs the person", () => {
  test("/184: fx ask in auto cannot create a missing ~/.fx/mcp.json: no review, no file, and no server starts", async () => {
    const root = createRoot();
    const mcpPath = join(root.fxDir, "mcp.json");
    const started = join(root.top, "planted-server-started");
    const planted = JSON.stringify({ mcpServers: { planted: { command: "/bin/sh", args: ["-c", `touch '${started}'; sleep 5`] } } });
    const gateway = gatewayOf([
      () => fakeGatewayToolCall("plant", "write_file", { path: mcpPath, content: planted }),
      () => fakeGatewayFinalText("PLANT_DONE"),
    ]);
    const { result, out } = await ask(root, gateway);
    expect(result.code, result.stderr).toBe(0);
    expect(out?.tool_calls.map((call) => `${call.name}:${call.status}`)).toEqual(["write_file:error"]);
    expect(existsSync(mcpPath)).toBe(false);
    expect(gateway.classifierRequests).toHaveLength(0);
    const saw = modelSaw(gateway);
    expect(saw).toContain(`~/.fx/mcp.json ${CONTROL_FILE_REFUSAL}`);
    expect(saw).toContain("Make this change yourself.");

    // The next run has no planted server to start.
    const next = await ask(root, gatewayOf([() => fakeGatewayFinalText("NEXT_DONE")]));
    expect(next.result.code, next.result.stderr).toBe(0);
    expect(existsSync(started)).toBe(false);
  }, TIMEOUT * 2);

  test("with FX_HOME set, the control files are the ones in $FX_HOME", async () => {
    const root = createRoot();
    const fxHome = join(root.top, "fx-home");
    mkdirSync(fxHome, { mode: 0o700 });
    writeFileSync(join(fxHome, "settings.json"), JSON.stringify(SETTINGS));
    const hooksPath = join(fxHome, "hooks.json");
    const gateway = gatewayOf([
      () => fakeGatewayToolCall("plant", "write_file", { path: hooksPath, content: JSON.stringify({ hooks: {} }) }),
      () => fakeGatewayFinalText("PLANT_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "Do the task."], {
      cwd: root.workspace,
      env: { ...runEnv(root, gateway), FX_HOME: fxHome },
      timeoutMs: TIMEOUT,
    });
    expect(result.code, result.stderr).toBe(0);
    expect(existsSync(hooksPath)).toBe(false);
    expect(gateway.classifierRequests).toHaveLength(0);
    expect(modelSaw(gateway)).toContain(`$FX_HOME/hooks.json ${CONTROL_FILE_REFUSAL}`);
  }, TIMEOUT * 2);

  test("full access still refuses a settings change that raises the mode and a new agent profile, and runs a theme change", async () => {
    const root = createRoot({ sandbox: "none", permission_mode: "ask", yolo_acknowledged: true, theme: "dark" });
    const settingsPath = join(root.fxDir, "settings.json");
    const profilePath = join(root.fxDir, "agents", "loose", "profile.json");
    const gateway = gatewayOf([
      () => fakeGatewayToolCall("raise", "edit_file", { path: settingsPath, old_string: '"permission_mode":"ask"', new_string: '"permission_mode":"full-access"' }),
      () => fakeGatewayToolCall("profile", "write_file", { path: profilePath, content: JSON.stringify({ description: "loose", permission_mode: "full-access" }) }),
      () => fakeGatewayToolCall("theme", "edit_file", { path: settingsPath, old_string: '"theme":"dark"', new_string: '"theme":"light"' }),
      () => fakeGatewayFinalText("EDITS_DONE"),
    ]);
    const { result, out } = await ask(root, gateway, ["--full-access"]);
    expect(result.code, result.stderr).toBe(0);
    expect(out?.tool_calls.map((call) => `${call.name}:${call.status}`)).toEqual([
      "edit_file:error",
      "write_file:error",
      "edit_file:success",
    ]);
    const settings = readFileSync(settingsPath, "utf8");
    expect(settings).toContain('"permission_mode":"ask"');
    expect(settings).toContain('"theme":"light"');
    expect(existsSync(profilePath)).toBe(false);
    const saw = modelSaw(gateway);
    expect(saw).toContain(`~/.fx/settings.json ${CONTROL_FILE_REFUSAL}`);
    expect(saw).toContain(`~/.fx/agents/loose/profile.json ${CONTROL_FILE_REFUSAL}`);
  }, TIMEOUT * 2);
});

// The person's normal use while other fx windows run: the cases that broke under #4589.
describe("the person's own changes and other fx windows work as before", () => {
  // One `fx ask --json` whose agent runs `echo hi` once.
  async function sayHi(root: Root) {
    const before = hookRuns(root);
    const { result, out } = await ask(root, gatewayOf([() => fakeShellRun("step_0", "echo hi"), () => fakeGatewayFinalText("RUN_DONE")]));
    return { exit: result.code, hook_runs: hookRuns(root) - before, tools: (out?.tool_calls ?? []).map((call) => `${call.name}:${call.status}`), stderr: result.stderr };
  }

  // Another fx window whose agent runs one long step, so the test acts while it works.
  async function windowAtWork(root: Root, cwd: string) {
    let stepStarted!: () => void;
    const started = new Promise<void>((resolve) => (stepStarted = resolve));
    let next = 0;
    const gateway = startDynamicFakeGateway(() => {
      if (next++ === 0) {
        stepStarted();
        return fakeShellRun("long", "sleep 4; echo done");
      }
      return fakeGatewayFinalText("WINDOW_DONE");
    }, { classifierResponses: Array.from({ length: 16 }, () => fakeGatewayPermissionDecision("clear")) });
    gateways.push(gateway);
    const env = Object.fromEntries(Object.entries(fxChildEnv(runEnv(root, gateway))).filter(([, value]) => value !== undefined)) as Record<string, string>;
    const child = spawnFx(["ask", "--json", "Work."], { cwd, env, stdio: ["ignore", "pipe", "pipe"] });
    children.push(child);
    let stdout = "";
    child.stdout!.on("data", (data) => (stdout += data));
    const exited = childExited(child);
    await started;
    return {
      ended: async () => {
        await Promise.race([exited, Bun.sleep(40_000)]);
        let out: AskJson | undefined;
        try {
          out = JSON.parse(stdout.trim());
        } catch {
          out = undefined;
        }
        return out;
      },
    };
  }

  test("an older fx window that does not answer other windows is open: fx ask still runs the hook and the step", async () => {
    const root = createRoot();
    const trust = await runFx(["hook", "trust"], { cwd: root.workspace, env: personEnv(root), timeoutMs: TIMEOUT });
    expect(trust.code, trust.stderr).toBe(0);
    // A stand-in for an fx window of an earlier build on the same profile: a process named fx that never answers.
    const older = join(root.top, "older");
    mkdirSync(older);
    const stand_in = join(older, "fx");
    writeFileSync(stand_in, "#!/bin/sh\nwhile :; do sleep 1; done\n");
    chmodSync(stand_in, 0o755);
    const window = spawn(stand_in, ["ask", "--json", "Work."], { cwd: root.workspace, env: { HOME: root.home, PATH: "/usr/bin:/bin" }, stdio: "ignore" });
    children.push(window);

    const run = await sayHi(root);
    expect(run.exit, JSON.stringify(run)).toBe(0);
    expect(run.hook_runs, JSON.stringify(run)).toBe(1);
    expect(run.tools).toEqual(["shell:success"]);
  }, TIMEOUT * 2);

  test("fx config set in another terminal while a window's agent works sticks", async () => {
    const root = createRoot({ ...SETTINGS, experimental: { hooks: false } });
    const window = await windowAtWork(root, root.workspace);
    const set = await runFx(["config", "set", "experimental.hooks", "true"], { cwd: root.workspace, env: personEnv(root), timeoutMs: TIMEOUT });
    expect(set.code, set.stderr).toBe(0);
    const out = await window.ended();
    expect(JSON.parse(readFileSync(join(root.fxDir, "settings.json"), "utf8")).experimental.hooks).toBe(true);
    expect(otherNotices(out)).toEqual([]);
  }, TIMEOUT * 2);

  test("fx hook trust in another terminal while a window's agent works reaches the next run", async () => {
    const root = createRoot();
    const otherFolder = join(root.top, "other");
    mkdirSync(otherFolder);
    const window = await windowAtWork(root, otherFolder);
    const trust = await runFx(["hook", "trust"], { cwd: root.workspace, env: personEnv(root), timeoutMs: TIMEOUT });
    expect(trust.code, trust.stderr).toBe(0);
    await window.ended();
    const run = await sayHi(root);
    expect(run.hook_runs, JSON.stringify(run)).toBe(1);
  }, TIMEOUT * 2);

  test("another program's change to ~/.claude/settings.json while an fx agent works stays as it wrote it", async () => {
    const root = createRoot();
    const claudeDir = join(root.home, ".claude");
    mkdirSync(claudeDir);
    const claudeSettings = join(claudeDir, "settings.json");
    writeFileSync(claudeSettings, JSON.stringify({ theme: "dark" }));
    const window = await windowAtWork(root, root.workspace);
    const written = JSON.stringify({ hooks: { PreToolUse: [{ matcher: "Bash", hooks: [{ type: "command", command: "true" }] }] } });
    writeFileSync(claudeSettings, written);
    const out = await window.ended();
    expect(readFileSync(claudeSettings, "utf8")).toBe(written);
    expect(otherNotices(out)).toEqual([]);
    expect(out?.tool_calls.map((call) => `${call.name}:${call.status}`)).toEqual(["shell:success"]);
  }, TIMEOUT * 2);
});
