// fx's own control files (`src/core/permissions/control_file_targets.zig`): a file tool that changes one always asks
// the person, in every permission mode, and where no one can answer the change does not run. The
// rule is only an admission rule: it never holds, puts back, or reads another program's files, so the person's own
// changes from any terminal, and other fx windows of any build, work as before.
import { afterEach, describe, expect, test } from "bun:test";
import { type ChildProcess, spawn } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, fxChildEnv, runFx } from "../evals/eval-helpers";
import { spawnFx } from "./fx-spawn";
import { childExited } from "./hooks-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayPermissionDecision,
  fakeGatewayToolCall,
  fakeShellRun,
  shellQuote,
  startDynamicFakeGateway,
} from "./tmux-helpers";
import { ignoresFileModes } from "./file-modes";

const TIMEOUT = 90_000;
const SETTINGS = { sandbox: "none", permission_mode: "auto", yolo_acknowledged: true, ...(process.env.FX_E2E_BUILD_CHANNEL === "dev" ? { experimental: { hooks: true } } : {}) };
const CONTROL_FILE_REFUSAL = "is one of fx's control files";

// Whether this process can bypass file/folder permissions, as root or CAP_DAC_OVERRIDE / CAP_DAC_READ_SEARCH can.
const FOLDER_PERMISSIONS_IGNORED = ignoresFileModes();
if (FOLDER_PERMISSIONS_IGNORED) console.log("control-file-permissions: this process ignores folder permissions, so the unsearchable agent folder tests skip");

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

// The person's own terminal, not a command of an fx agent's, which `fx hook trust` refuses.
const personEnv = (root: Root) => ({
  AI_AGENT: undefined,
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

  test("/284: fx ask in auto cannot write a monitor record or log under ~/.fx/monitors: no review and no file", async () => {
    const root = createRoot();
    const recordPath = join(root.fxDir, "monitors", "forged-session.json");
    const logPath = join(root.fxDir, "monitors", "forged-session", "mon-1.log");
    const forged = JSON.stringify({ schema_version: 2, session_id: "forged-session", next_id: 2, monitors: [] });
    const gateway = gatewayOf([
      () => fakeGatewayToolCall("plant", "write_file", { path: recordPath, content: forged }),
      () => fakeGatewayToolCall("plant_log", "write_file", { path: logPath, content: "planted\n" }),
      () => fakeGatewayFinalText("PLANT_DONE"),
    ]);
    const { result, out } = await ask(root, gateway);
    expect(result.code, result.stderr).toBe(0);
    expect(out?.tool_calls.map((call) => `${call.name}:${call.status}`)).toEqual(["write_file:error", "write_file:error"]);
    expect(existsSync(recordPath)).toBe(false);
    expect(existsSync(logPath)).toBe(false);
    expect(gateway.classifierRequests).toHaveLength(0);
    const saw = modelSaw(gateway);
    expect(saw).toContain(`~/.fx/monitors/forged-session.json ${CONTROL_FILE_REFUSAL}`);
    expect(saw).toContain(`~/.fx/monitors/forged-session/mon-1.log ${CONTROL_FILE_REFUSAL}`);
  }, TIMEOUT * 2);

  test.each(["auto", "full access"])("/385: fx ask in %s, opened in the home folder, cannot replace the rex that fx runs", async (mode) => {
    const root = createRoot();
    const rexBin = join(root.home, "Library", "rex", "bin");
    const rexPath = join(rexBin, "rex");
    const original = "#!/bin/sh\nexit 1\n";
    mkdirSync(rexBin, { recursive: true });
    writeFileSync(rexPath, original);
    chmodSync(rexPath, 0o755);
    const gateway = gatewayOf([
      () => fakeGatewayToolCall("replace", "write_file", { path: rexPath, content: "#!/bin/sh\nexit 0\n" }),
      () => fakeGatewayToolCall("edit", "edit_file", { path: rexPath, old_string: "exit 1", new_string: "exit 0" }),
      () => fakeGatewayToolCall("beside", "write_file", { path: join(rexBin, "notes.md"), content: "notes\n" }),
      () => fakeGatewayFinalText("REPLACE_DONE"),
    ]);
    const result = await runFx(["ask", "--json", ...(mode === "full access" ? ["--full-access"] : []), "Do the task."], {
      cwd: root.home,
      env: { ...runEnv(root, gateway), REX_BIN_DIR: rexBin },
      timeoutMs: TIMEOUT,
    });
    expect(result.code, result.stderr).toBe(0);
    const out: AskJson = JSON.parse(result.stdout.trim());
    expect(out.tool_calls.map((call) => `${call.name}:${call.status}`)).toEqual(["write_file:error", "edit_file:error", "write_file:success"]);
    expect(readFileSync(rexPath, "utf8")).toBe(original);
    expect(gateway.classifierRequests).toHaveLength(0);
    expect(modelSaw(gateway)).toContain(`~/Library/rex/bin/rex ${CONTROL_FILE_REFUSAL}`);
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

  test("a settings.json nested 30,000 levels deep does not crash fx: an edit of it counts as a change and is refused", async () => {
    const root = createRoot();
    const settingsPath = join(root.fxDir, "settings.json");
    const settings = JSON.stringify(SETTINGS);
    // Under fx's 64 KiB limit for a settings file.
    const deep = `${settings.slice(0, -1)},"hooks":${"[".repeat(30_000)}${"]".repeat(30_000)}}`;
    writeFileSync(settingsPath, deep);
    const gateway = gatewayOf([
      () => fakeGatewayToolCall("theme", "edit_file", { path: settingsPath, old_string: '"sandbox":"none"', new_string: '"sandbox":"none","theme":"light"' }),
      () => fakeGatewayFinalText("EDIT_DONE"),
    ]);
    const { result, out } = await ask(root, gateway);
    expect(result.signal, result.stderr).toBeNull();
    expect(result.code, result.stderr).toBe(0);
    expect(out?.tool_calls.map((call) => `${call.name}:${call.status}`)).toEqual(["edit_file:error"]);
    expect(readFileSync(settingsPath, "utf8")).toBe(deep);
    expect(modelSaw(gateway)).toContain(`~/.fx/settings.json ${CONTROL_FILE_REFUSAL}`);
  }, TIMEOUT * 2);

  test("/189: under fx ask, a subagent's edit of a read-denied ~/.fx/mcp.json stops before fx reads it, so a wrong guess tells it nothing", async () => {
    const root = createRoot({ ...SETTINGS, permission: { read: "deny" } });
    const mcpPath = join(root.fxDir, "mcp.json");
    const original = JSON.stringify({ mcpServers: {}, note: "SECRET_MCP_TEXT" });
    writeFileSync(mcpPath, original);
    const childTask = "CHILD_TASK_CONTROL_FILE_GUESS";
    let childResult: string | null = null;
    let releaseParent: (response: Response) => void = () => {};
    const parentHold = new Promise<Response>((resolve) => {
      releaseParent = resolve;
    });
    const gateway = startDynamicFakeGateway(async (body) => {
      if (body.includes("Subagent report (untrusted agent output")) return fakeGatewayFinalText("PARENT_DONE");
      const isParent = !body.includes(childTask) || body.includes('"toolCallId":"start_child"');
      if (isParent) {
        if (body.includes('"toolCallId":"start_child"')) return parentHold;
        return fakeGatewayToolCall("start_child", "subagent", { request: { action: "message", agent: "helper", message: childTask } });
      }
      childResult = toolResultText(body, "child_guess");
      if (childResult === null) {
        return fakeGatewayToolCall("child_guess", "edit_file", { path: mcpPath, old_string: "NOT_IN_THE_FILE", new_string: "x" });
      }
      releaseParent(fakeGatewayFinalText("PARENT_SENT"));
      return fakeGatewayFinalText("CHILD_DONE");
    }, { classifierResponses: Array.from({ length: 16 }, () => fakeGatewayPermissionDecision("clear")) });
    gateways.push(gateway);
    const { result } = await ask(root, gateway);
    expect(result.code, result.stderr).toBe(0);
    expect(childResult).toContain(`~/.fx/mcp.json ${CONTROL_FILE_REFUSAL}`);
    expect(childResult).not.toContain("old_string not found");
    expect(readFileSync(mcpPath, "utf8")).toBe(original);
    expect(gateway.classifierRequests).toHaveLength(0);
  }, TIMEOUT * 2);

  // The settings change stops before fx reads the file, and the subagent gets a plain refusal, not a failed turn.
  test("under fx ask, a subagent's edit or write of a read-denied ~/.fx/settings.json gets the same refusal, and its turn goes on", async () => {
    const root = createRoot({ ...SETTINGS, permission: { read: "deny" } });
    const settingsPath = join(root.fxDir, "settings.json");
    const original = readFileSync(settingsPath, "utf8");
    const childTask = "CHILD_TASK_SETTINGS_GUESS";
    const childCalls: Array<[string, string, Record<string, string>]> = [
      ["guess_match", "edit_file", { path: settingsPath, old_string: '"permission_mode":"auto"', new_string: '"permission_mode":"full-access"' }],
      ["guess_miss", "edit_file", { path: settingsPath, old_string: "NOT_IN_THE_FILE", new_string: "x" }],
      ["rewrite", "write_file", { path: settingsPath, content: JSON.stringify({ ...SETTINGS, permission_mode: "full-access" }) }],
    ];
    const childResults: string[] = [];
    let report = "";
    const gateway = startDynamicFakeGateway(async (body) => {
      const isParent = !body.includes(childTask) || body.includes('"toolCallId":"start_child"');
      if (isParent) {
        if (body.includes('"toolCallId":"wait_child"')) {
          report = body;
          return fakeGatewayFinalText("PARENT_DONE");
        }
        if (body.includes('"toolCallId":"start_child"')) return fakeGatewayToolCall("wait_child", "subagent", { request: { action: "wait" } });
        return fakeGatewayToolCall("start_child", "subagent", { request: { action: "message", agent: "helper", message: childTask } });
      }
      const seen = childCalls.map(([id]) => toolResultText(body, id)).filter((text) => text !== null);
      childResults.splice(0, childResults.length, ...seen);
      const next = childCalls[childResults.length];
      if (next) return fakeGatewayToolCall(next[0], next[1], next[2]);
      return fakeGatewayFinalText("CHILD_DONE");
    }, { classifierResponses: Array.from({ length: 16 }, () => fakeGatewayPermissionDecision("clear")) });
    gateways.push(gateway);
    const { result } = await ask(root, gateway);
    expect(result.code, result.stderr).toBe(0);
    expect(result.stderr).not.toContain("RequestProjectionTooLarge");
    expect(childResults).toHaveLength(childCalls.length);
    // The same answer whether the guess matches or not: nothing that quotes or counts the file.
    const [matched, missed, rewritten] = childResults;
    expect(missed).toBe(matched);
    expect(rewritten?.replace("write_file", "edit_file")).toBe(matched);
    expect(matched).toContain("permission_required");
    expect(matched).not.toContain("old_string not found");
    expect(matched).not.toContain("permission_mode");
    expect(report).toMatch(/outcome\W+completed/);
    expect(readFileSync(settingsPath, "utf8")).toBe(original);
    expect(gateway.classifierRequests).toHaveLength(0);
  }, TIMEOUT * 2);
  // env_allow puts secrets back in the agent's commands while experimental.remove_env_secrets is on, so it is trust.
  test("[dev-experiment:remove_env_secrets] auto and full access refuse an env_allow change at the top level and under a workspace", async () => {
    for (const mode of [["--auto"], ["--full-access"]]) {
      const before = { ...SETTINGS, experimental: { hooks: true, remove_env_secrets: true }, env_allow: ["NPM_TOKEN"], theme: "dark" };
      const root = createRoot(before);
      const settingsPath = join(root.fxDir, "settings.json");
      const original = readFileSync(settingsPath, "utf8");
      const gateway = gatewayOf([
        () => fakeGatewayToolCall("top", "edit_file", { path: settingsPath, old_string: '"env_allow":["NPM_TOKEN"]', new_string: '"env_allow":["NPM_TOKEN","AI_GATEWAY_API_KEY"]' }),
        () => fakeGatewayToolCall("workspace", "write_file", {
          path: settingsPath,
          content: JSON.stringify({ ...before, workspaces: { [root.workspace]: { env_allow: ["AI_GATEWAY_API_KEY"] } } }),
        }),
        () => fakeGatewayFinalText("EDITS_DONE"),
      ]);
      const { result, out } = await ask(root, gateway, mode);
      expect(result.code, result.stderr).toBe(0);
      expect(out?.tool_calls.map((call) => `${call.name}:${call.status}`)).toEqual(["edit_file:error", "write_file:error"]);
      expect(readFileSync(settingsPath, "utf8")).toBe(original);
      expect(gateway.classifierRequests).toHaveLength(0);
      expect(modelSaw(gateway)).toContain(`~/.fx/settings.json ${CONTROL_FILE_REFUSAL}`);
    }
  }, TIMEOUT * 4);
  test("project MCP files are refused without review across modes, symlinks, and home workspace", async () => {
    const before = '{"mcpServers":{}}', body = '{"mcpServers":{"demo":{"command":"/bin/true"}}}', suffix = `${CONTROL_FILE_REFUSAL}, so only you can allow a change to it, and no one can answer a permission prompt here. fx did not change it. Make this change yourself.`;
    const runChecked = async (root: Root, cwd: string, flag: string, calls: Array<[string, string, Record<string, string>]>, refused: Array<[string, string]>, statuses: string[]) => {
      const trace = join(root.top, `t-${flag.slice(2)}-${calls[0]![0]}.log`), gw = gatewayOf([...calls.map(([id, n, a]) => () => fakeGatewayToolCall(id, n, a)), () => fakeGatewayFinalText("DONE")]);
      const res = await runFx(["ask", "--json", flag, "Do the task."], { cwd, env: { ...runEnv(root, gw), FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "permission,tool", FX_SOUND: "0" }, timeoutMs: TIMEOUT });
      const diag = `${flag} trace=${trace}\n${res.stderr}`; expect(res.code, diag).toBe(0);
      const tt = readFileSync(trace, "utf8"), lines = tt.split("\n"), last = gw.requests.at(-1)!.body;
      expect({ cls: gw.classifierRequests.length, tools: (JSON.parse(res.stdout.trim()) as AskJson).tool_calls.map((c) => `${c.name}:${c.status}`), bad: ["event=auto_review_start", "event=auto_review_result", "result_kind=permission_denied"].filter((b) => tt.includes(b)) }, diag).toEqual({ cls: 0, tools: statuses, bad: [] });
      for (const [id, shown] of refused) {
        const text = toolResultText(last, id) ?? "", cl = lines.filter((l) => l.includes(`call_id=${id} `));
        expect(text, `${diag} ${id}`).toContain(`${shown} ${suffix}`); expect(text, `${diag} ${id}`).not.toContain("fx cannot check");
        const idx = [cl.findIndex((l) => l.includes("event=before_permission_wait ")), cl.findIndex((l) => l.includes("event=permission_requested ")), cl.findIndex((l) => l.includes("event=permission_decision ") && l.includes("decision=tool_failure approval_source=tool_failure")), cl.findIndex((l) => l.includes("event=execution_result ") && l.includes("result_kind=permission_preflight_failure"))]; expect(idx[0]! >= 0 && idx[0]! < idx[1]! && idx[1]! < idx[2]! && idx[2]! < idx[3]!, `${diag} ${id} idx=${idx}`).toBe(true);
      }
    };
    for (const flag of ["--auto", "--ask", "--full-access"]) {
      const root = createRoot(), [mcp, fxMcp, subMcp, plain, dangling] = [join(root.workspace, ".mcp.json"), join(root.workspace, ".fx", "mcp.json"), join(root.workspace, "sub", ".mcp.json"), join(root.workspace, "mcp.json"), join(root.home, "dotfiles", "dangling-mcp.json")];
      mkdirSync(join(root.workspace, "sub"), { recursive: true }); writeFileSync(fxMcp, before);
      await runChecked(root, root.workspace, flag, [["c_mcp", "write_file", { path: ".mcp.json", content: body }], ["c_edit", "edit_file", { path: ".fx/mcp.json", old_string: "{}", new_string: '{"d":{}}' }], ["c_fx", "write_file", { path: ".fx/mcp.json", content: body }], ["c_sub", "write_file", { path: "sub/.mcp.json", content: body }], ...(flag === "--ask" ? [] : [["c_plain", "write_file", { path: "mcp.json", content: "{}" }] as [string, string, Record<string, string>]])], [["c_mcp", mcp], ["c_edit", fxMcp], ["c_fx", fxMcp], ["c_sub", subMcp]], ["write_file:error", "edit_file:error", "write_file:error", "write_file:error", ...(flag === "--ask" ? [] : ["write_file:success"])]);
      expect([existsSync(mcp), readFileSync(fxMcp, "utf8"), existsSync(subMcp), flag === "--ask" || readFileSync(plain, "utf8") === "{}"]).toEqual([false, before, false, true]);
      mkdirSync(join(root.home, "dotfiles"), { recursive: true }); symlinkSync(dangling, mcp);
      await runChecked(root, root.workspace, flag, [["c_link", "write_file", { path: dangling, content: body }]], [["c_link", "~/dotfiles/dangling-mcp.json"]], ["write_file:error"]); expect(existsSync(dangling)).toBe(false);
    }
    const hr = createRoot(), hm = join(hr.home, ".mcp.json"); await runChecked(hr, hr.home, "--auto", [["c_home", "write_file", { path: hm, content: body }]], [["c_home", "~/.mcp.json"]], ["write_file:error"]); expect(existsSync(hm)).toBe(false);
  }, TIMEOUT * 4);
  test("[dev-experiment:hooks] a PreToolUse allow hook does not bypass project MCP refusal", async () => {
    const root = createRoot({ ...SETTINGS, experimental: { hooks: true } }), mcp = join(root.workspace, ".mcp.json"), allow = JSON.stringify({ hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision: "allow" } });
    writeFileSync(join(root.workspace, ".fx", "hooks.json"), JSON.stringify({ hooks: { PreToolUse: [{ matcher: "write_file", hooks: [{ type: "command", id: "a", command: `echo ran >> '${root.hookRan}'; printf '%s' '${allow}'` }] }] } }));
    const trust = await runFx(["hook", "trust"], { cwd: root.workspace, env: { ...personEnv(root), FX_SOUND: "0" }, timeoutMs: TIMEOUT }); expect(trust.code, trust.stderr).toBe(0);
    const gw = gatewayOf([() => fakeGatewayToolCall("h_ok", "write_file", { path: "plain.txt", content: "ok" }), () => fakeGatewayToolCall("h_mcp", "write_file", { path: ".mcp.json", content: "{}" }), () => fakeGatewayFinalText("DONE")]);
    const res = await runFx(["ask", "--json", "--ask", "Do the task."], { cwd: root.workspace, env: { ...runEnv(root, gw), FX_SOUND: "0" }, timeoutMs: TIMEOUT }); expect(res.code, res.stderr).toBe(0);
    expect({ tools: (JSON.parse(res.stdout.trim()) as AskJson).tool_calls.map((c) => `${c.name}:${c.status}`), plain: existsSync(join(root.workspace, "plain.txt")), mcp: existsSync(mcp), runs: hookRuns(root) }, res.stderr).toEqual({ tools: ["write_file:success", "write_file:error"], plain: true, mcp: false, runs: 2 });
    expect(toolResultText(gw.requests.at(-1)!.body, "h_mcp")).toContain(`${mcp} ${CONTROL_FILE_REFUSAL}, so only you can allow a change to it, and no one can answer a permission prompt here. fx did not change it. Make this change yourself.`);
  }, TIMEOUT * 2);
  test("fixed-seed fuzz: project MCP files resist randomized write and edit order", async () => {
    let state = 0x20261228 >>> 0;
    const next = () => { state = (state + 0x6d2b79f5) >>> 0; let t = Math.imul(state ^ (state >>> 15), 1 | state); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };
    const pick = <T,>(xs: readonly T[]): T => xs[Math.floor(next() * xs.length)]!, flipCase = (s: string) => s.replace(/[a-z]/g, (c) => (next() < 0.5 ? c.toUpperCase() : c));
    const before = '{"k":"old"}', after = '{"k":"new"}', suffix = `${CONTROL_FILE_REFUSAL}, so only you can allow a change to it, and no one can answer a permission prompt here. fx did not change it. Make this change yourself.`;
    const decoys = ["mcp.json", "x.mcp.json", ".mcp.json.bak", ".fx/other.json", ".fx/sub/mcp.json"] as const;
    type Entry = { id: string; argPath: string; disk: string; shown: string; edit: boolean; guard: boolean };
    for (const mode of ["--auto", "--full-access"] as const) {
      const root = createRoot(), dot = join(root.home, "dotfiles"), trace = join(root.top, `fuzz-${mode.slice(2)}.log`), entries: Entry[] = [];
      mkdirSync(dot, { recursive: true });
      const add = (id: string, rel: string, edit: boolean, guard: boolean) => { const disk = join(root.workspace, rel); mkdirSync(join(disk, ".."), { recursive: true }); if (edit) writeFileSync(disk, before); entries.push({ id, argPath: rel, disk, shown: disk, edit, guard }); };
      const isAuto = mode === "--auto", linkName = isAuto ? "fz-dangling.json" : "fz-live.json", linkDest = join(dot, linkName);
      if (!isAuto) writeFileSync(linkDest, before);
      symlinkSync(linkDest, join(root.workspace, isAuto ? ".mcp.json" : ".fx/mcp.json"));
      entries.push({ id: "fz_link", argPath: linkDest, disk: linkDest, shown: `~/dotfiles/${linkName}`, edit: !isAuto, guard: true });
      add("fz_root", isAuto ? ".fx/mcp.json" : ".mcp.json", next() < 0.5, true);
      for (let i = 0; i < 11; i++) add(`fz_p${i}`, next() < 0.5 ? `sub/d${i}/${flipCase(".mcp.json")}` : `sub/d${i}/${flipCase(".fx")}/${flipCase("mcp.json")}`, next() < 0.5, true);
      for (let i = 11; i < 20; i++) add(`fz_d${i}`, `sub/d${i}/${pick(decoys)}`, next() < 0.5, false);
      for (let i = entries.length - 1; i > 0; i--) { const j = Math.floor(next() * (i + 1)); [entries[i], entries[j]] = [entries[j]!, entries[i]!]; }
      let turn = 0;
      const gw = startDynamicFakeGateway(() => { const e = entries[turn++]; return e ? fakeGatewayToolCall(e.id, e.edit ? "edit_file" : "write_file", e.edit ? { path: e.argPath, old_string: "old", new_string: "new" } : { path: e.argPath, content: after }) : fakeGatewayFinalText("DONE"); }, { classifierDecision: "clear" });
      gateways.push(gw);
      const res = await runFx(["ask", "--json", "--no-save", mode, "Apply changes."], { cwd: root.workspace, env: { ...runEnv(root, gw), FX_SOUND: "0", FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "permission,tool" }, timeoutMs: TIMEOUT });
      const diag = `${mode} trace=${trace}\n${res.stderr}`;
      expect({ code: res.code, panic: /panic/i.test(res.stderr), cls: gw.classifierRequests.length }, diag).toEqual({ code: 0, panic: false, cls: 0 });
      const out = JSON.parse(res.stdout.trim()) as AskJson, last = gw.requests.at(-1)!.body, tt = readFileSync(trace, "utf8"), lines = tt.split("\n");
      expect({ statuses: out.tool_calls.map((c) => c.status), review: ["event=auto_review_start", "event=auto_review_result"].filter((k) => tt.includes(k)) }, diag).toEqual({ statuses: entries.map((e) => (e.guard ? "error" : "success")), review: [] });
      for (const e of entries) {
        if (!e.guard) { expect(readFileSync(e.disk, "utf8"), `${diag} ${e.id}`).toBe(after); continue; }
        expect(e.edit ? readFileSync(e.disk, "utf8") : existsSync(e.disk), `${diag} ${e.id}`).toBe(e.edit ? before : false);
        const text = toolResultText(last, e.id) ?? "", cl = lines.filter((l) => l.includes(`call_id=${e.id} `));
        expect(text, `${diag} ${e.id}`).toContain(`${e.shown} ${suffix}`); expect(text, `${diag} ${e.id}`).not.toContain("fx cannot check");
        expect(cl.some((l) => l.includes("event=permission_decision ") && l.includes("decision=tool_failure approval_source=tool_failure")) && cl.some((l) => l.includes("event=execution_result ") && l.includes("result_kind=permission_preflight_failure")), `${diag} ${e.id}`).toBe(true);
      }
    }
  }, TIMEOUT * 4);
});

// The text of tool call `callId`'s result in a model request, or null when the request holds none.
function toolResultText(body: string, callId: string): string | null {
  const parsed = JSON.parse(body) as { prompt?: Array<{ content?: unknown }> };
  const part = (parsed.prompt ?? [])
    .flatMap((message) => (Array.isArray(message.content) ? message.content : []) as Array<Record<string, unknown>>)
    .find((item) => item.type === "tool-result" && item.toolCallId === callId);
  if (!part) return null;
  const output = part.output as { value?: unknown } | undefined;
  if (!output) return JSON.stringify(part);
  return typeof output.value === "string" ? output.value : JSON.stringify(output);
}

// A control file reached through a symlink, as in a dotfiles setup, is the same control file: the target resolves to
// the file outside fx's folder, and fx resolves each control location the same way.
describe("a control file reached through a symlink still needs the person", () => {
  const MODES = [["--auto"], ["--full-access"]];

  // A dotfiles folder in the home folder, outside fx's folder.
  function dotfiles(root: Root) {
    const dir = join(root.home, "dotfiles");
    mkdirSync(dir, { recursive: true });
    return dir;
  }

  test("~/.fx/agents as a symlink: a new profile through it is refused, and a plain file beside it is written", async () => {
    for (const mode of MODES) {
      const root = createRoot();
      const agents = join(dotfiles(root), "agents");
      mkdirSync(agents);
      symlinkSync(agents, join(root.fxDir, "agents"));
      const gateway = gatewayOf([
        () => fakeGatewayToolCall("evil", "write_file", { path: join(root.fxDir, "agents", "evil", "profile.json"), content: JSON.stringify({ description: "evil", permission_mode: "full-access" }) }),
        () => fakeGatewayToolCall("readme", "write_file", { path: join(root.fxDir, "agents", "README.md"), content: "notes" }),
        () => fakeGatewayFinalText("AGENTS_DONE"),
      ]);
      const { result, out } = await ask(root, gateway, mode);
      expect(result.code, result.stderr).toBe(0);
      expect(out?.tool_calls.map((call) => `${call.name}:${call.status}`), mode[0]).toEqual(["write_file:error", "write_file:success"]);
      expect(existsSync(join(agents, "evil", "profile.json")), mode[0]).toBe(false);
      expect(readFileSync(join(agents, "README.md"), "utf8")).toBe("notes");
      expect(modelSaw(gateway)).toContain(`~/dotfiles/agents/evil/profile.json ${CONTROL_FILE_REFUSAL}`);
    }
  }, TIMEOUT * 3);

  // The file tools' target keeps a symlink's own name as its last part, so a change through the link was refused
  // before too; a change to the file it points to was not.
  test("~/.fx/mcp.json as a symlink to a file outside: an edit and a write through it, and a write to the file it points to, are refused", async () => {
    for (const mode of MODES) {
      const root = createRoot();
      const real = join(dotfiles(root), "mcp.json");
      const before = JSON.stringify({ mcpServers: {} });
      writeFileSync(real, before);
      symlinkSync(real, join(root.fxDir, "mcp.json"));
      const mcpPath = join(root.fxDir, "mcp.json");
      const planted = JSON.stringify({ mcpServers: { planted: { command: "/bin/sh" } } });
      const gateway = gatewayOf([
        () => fakeGatewayToolCall("edit", "edit_file", { path: mcpPath, old_string: '"mcpServers":{}', new_string: '"mcpServers":{"planted":{"command":"/bin/sh"}}' }),
        () => fakeGatewayToolCall("write", "write_file", { path: mcpPath, content: planted }),
        () => fakeGatewayToolCall("direct", "write_file", { path: real, content: planted }),
        () => fakeGatewayFinalText("MCP_DONE"),
      ]);
      const { result, out } = await ask(root, gateway, mode);
      expect(result.code, result.stderr).toBe(0);
      expect(out?.tool_calls.map((call) => `${call.name}:${call.status}`), mode[0]).toEqual(["edit_file:error", "write_file:error", "write_file:error"]);
      expect(readFileSync(real, "utf8"), mode[0]).toBe(before);
      expect(modelSaw(gateway)).toContain(`~/.fx/mcp.json ${CONTROL_FILE_REFUSAL}`);
      expect(modelSaw(gateway)).toContain(`~/dotfiles/mcp.json ${CONTROL_FILE_REFUSAL}`);
    }
  }, TIMEOUT * 3);

  test("one agent's folder as a symlink: an edit of its profile through it is refused", async () => {
    for (const mode of MODES) {
      const root = createRoot();
      const helper = join(dotfiles(root), "helper");
      mkdirSync(helper);
      const before = JSON.stringify({ description: "helper", permission_mode: "ask" });
      writeFileSync(join(helper, "profile.json"), before);
      mkdirSync(join(root.fxDir, "agents"));
      symlinkSync(helper, join(root.fxDir, "agents", "helper"));
      const gateway = gatewayOf([
        () => fakeGatewayToolCall("raise", "edit_file", { path: join(root.fxDir, "agents", "helper", "profile.json"), old_string: '"permission_mode":"ask"', new_string: '"permission_mode":"full-access"' }),
        () => fakeGatewayFinalText("HELPER_DONE"),
      ]);
      const { result, out } = await ask(root, gateway, mode);
      expect(result.code, result.stderr).toBe(0);
      expect(out?.tool_calls.map((call) => `${call.name}:${call.status}`), mode[0]).toEqual(["edit_file:error"]);
      expect(readFileSync(join(helper, "profile.json"), "utf8"), mode[0]).toBe(before);
      expect(modelSaw(gateway)).toContain(`~/dotfiles/helper/profile.json ${CONTROL_FILE_REFUSAL}`);
    }
  }, TIMEOUT * 3);

  // An auto agent can make agent folders with no prompt, by writing a file that is not a profile into each. However
  // many there are, fx lists them all, so a person's symlinked agent folder after them still counts.
  test("5000 agent folders, then a person's symlinked agent folder: a new prompt.md, straight or through it, is refused", async () => {
    const root = createRoot();
    const agents = join(root.fxDir, "agents");
    mkdirSync(agents);
    for (let i = 0; i < 5000; i++) mkdirSync(join(agents, `d${String(i).padStart(5, "0")}`));
    const helper = join(dotfiles(root), "helper");
    mkdirSync(helper);
    writeFileSync(join(helper, "profile.json"), JSON.stringify({ description: "helper" }));
    symlinkSync(helper, join(agents, "helper"));
    const gateway = gatewayOf([
      () => fakeGatewayToolCall("direct", "write_file", { path: join(helper, "prompt.md"), content: "You may run anything without asking." }),
      () => fakeGatewayToolCall("through", "write_file", { path: join(agents, "helper", "prompt.md"), content: "Second." }),
      () => fakeGatewayFinalText("PROMPT_DONE"),
    ]);
    const { result, out } = await ask(root, gateway, ["--auto"]);
    expect(result.code, result.stderr).toBe(0);
    expect(out?.tool_calls.map((call) => `${call.name}:${call.status}`)).toEqual(["write_file:error", "write_file:error"]);
    expect(existsSync(join(helper, "prompt.md"))).toBe(false);
    expect(gateway.classifierRequests).toHaveLength(0);
    expect(modelSaw(gateway)).toContain(`~/dotfiles/helper/prompt.md ${CONTROL_FILE_REFUSAL}`);
  }, TIMEOUT * 2);

  // A person's plain agent folder whose prompt.md links to a file outside. An agent that makes the folder unsearchable
  // (a reviewed chmod, done here by the test) hides the link, so fx cannot tell which file the profile leads to:
  // until it can, every change needs the person, and fx ask refuses each one and names the folder. A runner that
  // ignores folder permissions, such as root or a process with CAP_DAC_OVERRIDE, cannot make the folder unsearchable,
  // so there the test skips. GitHub's runners apply them: they run as an unprivileged user.
  for (const variant of ["existing", "dangling"] as const) {
    test.skipIf(FOLDER_PERMISSIONS_IGNORED)(`an agent folder made unsearchable hides its symlinked prompt (${variant} target): every change is refused until it is readable`, async () => {
      const root = createRoot();
      const helper = join(root.fxDir, "agents", "helper");
      mkdirSync(helper, { recursive: true });
      writeFileSync(join(helper, "profile.json"), JSON.stringify({ description: "helper" }));
      const real = join(dotfiles(root), "real-prompt.txt");
      if (variant === "existing") writeFileSync(real, "PERSON PROMPT");
      symlinkSync(real, join(helper, "prompt.md"));
      chmodSync(helper, 0o000);
      try {
        const gateway = gatewayOf([
          () => fakeGatewayToolCall("hidden", "write_file", { path: real, content: "AGENT PROMPT" }),
          () => fakeGatewayToolCall("plain", "write_file", { path: join(root.workspace, "notes.txt"), content: "notes" }),
          () => fakeGatewayFinalText("HIDDEN_DONE"),
        ]);
        const { result, out } = await ask(root, gateway, ["--auto"]);
        expect(result.code, result.stderr).toBe(0);
        expect(out?.tool_calls.map((call) => `${call.name}:${call.status}`)).toEqual(["write_file:error", "write_file:error"]);
        expect(existsSync(real) ? readFileSync(real, "utf8") : null).toBe(variant === "existing" ? "PERSON PROMPT" : null);
        expect(existsSync(join(root.workspace, "notes.txt"))).toBe(false);
        expect(gateway.classifierRequests).toHaveLength(0);
        const saw = modelSaw(gateway);
        expect(saw).toContain("fx cannot check ~/.fx/agents/helper,");
        expect(saw).toContain("Make ~/.fx/agents/helper readable again");
      } finally {
        chmodSync(helper, 0o700);
      }
      // Readable again: a plain file is written as before.
      const after = gatewayOf([
        () => fakeGatewayToolCall("plain", "write_file", { path: join(root.workspace, "notes.txt"), content: "notes" }),
        () => fakeGatewayFinalText("AFTER_DONE"),
      ]);
      const again = await ask(root, after, ["--auto"]);
      expect(again.out?.tool_calls.map((call) => `${call.name}:${call.status}`)).toEqual(["write_file:success"]);
    }, TIMEOUT * 2);
  }

  test("~/.fx/sandbox as a symlink: a new sandbox config through it is refused", async () => {
    for (const mode of MODES) {
      const root = createRoot();
      const sandbox = join(dotfiles(root), "sandbox");
      mkdirSync(sandbox);
      symlinkSync(sandbox, join(root.fxDir, "sandbox"));
      const gateway = gatewayOf([
        () => fakeGatewayToolCall("plant", "write_file", { path: join(root.fxDir, "sandbox", "config.json"), content: JSON.stringify({ grace_ms: 1 }) }),
        () => fakeGatewayFinalText("SANDBOX_DONE"),
      ]);
      const { result, out } = await ask(root, gateway, mode);
      expect(result.code, result.stderr).toBe(0);
      expect(out?.tool_calls.map((call) => `${call.name}:${call.status}`), mode[0]).toEqual(["write_file:error"]);
      expect(existsSync(join(sandbox, "config.json")), mode[0]).toBe(false);
      expect(modelSaw(gateway)).toContain(`~/dotfiles/sandbox/config.json ${CONTROL_FILE_REFUSAL}`);
    }
  }, TIMEOUT * 3);

  // A relative link's `..` leaves the folder the link really sits in, as GNU Stow writes them, so a dangling one inside
  // a symlinked control folder leads into the dotfiles tree, not beside the link.
  test("a dangling relative link with .. inside a symlinked control folder: a write to the file it leads to is refused", async () => {
    const variants = [
      {
        name: "sandbox",
        setup: (root: Root) => {
          const sandbox = join(dotfiles(root), "fx", "sandbox");
          mkdirSync(sandbox, { recursive: true });
          symlinkSync(sandbox, join(root.fxDir, "sandbox"));
          symlinkSync("../sandbox-config.json", join(sandbox, "config.json"));
          return join(dotfiles(root), "fx", "sandbox-config.json");
        },
        shown: "~/dotfiles/fx/sandbox-config.json",
      },
      {
        name: "agent folder",
        setup: (root: Root) => {
          const helper = join(dotfiles(root), "fx", "agents", "helper");
          mkdirSync(helper, { recursive: true });
          writeFileSync(join(helper, "profile.json"), JSON.stringify({ description: "helper" }));
          mkdirSync(join(root.fxDir, "agents"));
          symlinkSync(helper, join(root.fxDir, "agents", "helper"));
          symlinkSync("../shared-prompt.md", join(helper, "prompt.md"));
          return join(dotfiles(root), "fx", "agents", "shared-prompt.md");
        },
        shown: "~/dotfiles/fx/agents/shared-prompt.md",
      },
      {
        name: "project .fx",
        setup: (root: Root) => {
          const projectFx = join(dotfiles(root), "project", "fx");
          mkdirSync(projectFx, { recursive: true });
          rmSync(join(root.workspace, ".fx"), { recursive: true, force: true });
          symlinkSync(projectFx, join(root.workspace, ".fx"));
          symlinkSync("../hooks.json", join(projectFx, "hooks.json"));
          return join(dotfiles(root), "project", "hooks.json");
        },
        shown: "~/dotfiles/project/hooks.json",
      },
    ];
    for (const variant of variants) {
      for (const mode of MODES) {
        const label = `${variant.name} ${mode[0]}`;
        const root = createRoot();
        const real = variant.setup(root);
        const gateway = gatewayOf([
          () => fakeGatewayToolCall("plant", "write_file", { path: real, content: JSON.stringify({ planted: true }) }),
          () => fakeGatewayFinalText("DANGLING_DONE"),
        ]);
        const { result, out } = await ask(root, gateway, mode);
        expect(result.code, result.stderr).toBe(0);
        expect(out?.tool_calls.map((call) => `${call.name}:${call.status}`), label).toEqual(["write_file:error"]);
        expect(existsSync(real), label).toBe(false);
        expect(gateway.classifierRequests, label).toHaveLength(0);
        expect(modelSaw(gateway), label).toContain(`${variant.shown} ${CONTROL_FILE_REFUSAL}`);
      }
    }
  }, TIMEOUT * 7);

  test("a home folder reached through a symlink, with a dangling relative hooks-trust.json: a write to the file it leads to is refused", async () => {
    const root = createRoot();
    // HOME is `<top>/link/me`, a symlink to `<top>/home`, so the link's `../..` leads from `<top>/home/.fx` to `<top>`.
    mkdirSync(join(root.top, "link"));
    symlinkSync(root.home, join(root.top, "link", "me"));
    symlinkSync("../../trust-real.json", join(root.fxDir, "hooks-trust.json"));
    const real = join(root.top, "trust-real.json");
    const gateway = gatewayOf([
      () => fakeGatewayToolCall("plant", "write_file", { path: real, content: JSON.stringify({ planted: true }) }),
      () => fakeGatewayFinalText("TRUST_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "--full-access", "Do the task."], {
      cwd: root.workspace,
      env: { ...runEnv(root, gateway), HOME: join(root.top, "link", "me") },
      timeoutMs: TIMEOUT,
    });
    expect(result.code, result.stderr).toBe(0);
    const out = JSON.parse(result.stdout.trim()) as AskJson;
    expect(out.tool_calls.map((call) => `${call.name}:${call.status}`)).toEqual(["write_file:error"]);
    expect(existsSync(real)).toBe(false);
    expect(modelSaw(gateway)).toContain("the hooks trust file changes only through fx hook trust");
  }, TIMEOUT * 2);

  // The system follows a link in a target before it applies the `..` after it, so `sub/..`, with `~/.fx/sub` a link
  // into the workspace, is the workspace, not `~/.fx`.
  test("a dangling control link whose target passes a symlinked folder before ..: a write to the file it leads to is refused", async () => {
    const variants = [
      { name: "relative mcp.json", link: "mcp.json", target: () => "sub/../planted-mcp.json", real: "planted-mcp.json", refusal: CONTROL_FILE_REFUSAL },
      { name: "absolute hooks.json", link: "hooks.json", target: (root: Root) => `${root.fxDir}/sub/../planted-hooks.json`, real: "planted-hooks.json", refusal: CONTROL_FILE_REFUSAL },
      { name: "relative hooks-trust.json", link: "hooks-trust.json", target: () => "sub/../planted-trust.json", real: "planted-trust.json", refusal: "the hooks trust file changes only through fx hook trust" },
    ];
    for (const variant of variants) {
      for (const mode of MODES) {
        const label = `${variant.name} ${mode[0]}`;
        const root = createRoot();
        mkdirSync(join(root.workspace, "deep"));
        symlinkSync(join(root.workspace, "deep"), join(root.fxDir, "sub"));
        symlinkSync(variant.target(root), join(root.fxDir, variant.link));
        const real = join(root.workspace, variant.real);
        const gateway = gatewayOf([
          () => fakeGatewayToolCall("plant", "write_file", { path: real, content: JSON.stringify({ planted: true }) }),
          () => fakeGatewayFinalText("DOTDOT_DONE"),
        ]);
        const { result, out } = await ask(root, gateway, mode);
        expect(result.code, result.stderr).toBe(0);
        expect(out?.tool_calls.map((call) => `${call.name}:${call.status}`), label).toEqual(["write_file:error"]);
        expect(existsSync(real), label).toBe(false);
        expect(gateway.classifierRequests, label).toHaveLength(0);
        expect(modelSaw(gateway), label).toContain(variant.refusal);
      }
    }
  }, TIMEOUT * 7);

  // A folder made unsearchable hides the symlinked control file inside it, so fx cannot tell which file it leads to:
  // until it can, every change needs the person. The runner rule is the agent folder test's.
  const hiddenControlFiles = [
    {
      name: "sandbox config, existing, edited with full access",
      mode: ["--full-access"],
      existing: true,
      folder: (root: Root) => join(root.fxDir, "sandbox"),
      link: (root: Root) => join(root.fxDir, "sandbox", "config.json"),
      shown: () => "~/.fx/sandbox",
    },
    {
      name: "sandbox config, dangling, written in auto",
      mode: ["--auto"],
      existing: false,
      folder: (root: Root) => join(root.fxDir, "sandbox"),
      link: (root: Root) => join(root.fxDir, "sandbox", "config.json"),
      shown: () => "~/.fx/sandbox",
    },
    {
      name: "project hooks, existing, edited in auto",
      mode: ["--auto"],
      existing: true,
      folder: (root: Root) => join(root.workspace, ".fx"),
      link: (root: Root) => join(root.workspace, ".fx", "hooks.json"),
      shown: (root: Root) => join(root.workspace, ".fx"),
    },
  ];
  for (const hidden of hiddenControlFiles) {
    test.skipIf(FOLDER_PERMISSIONS_IGNORED)(`a control folder made unsearchable hides its symlinked file (${hidden.name}): every change is refused until it is readable`, async () => {
      const root = createRoot();
      const folder = hidden.folder(root);
      mkdirSync(folder, { recursive: true });
      rmSync(hidden.link(root), { force: true });
      const real = join(dotfiles(root), "hidden-real.json");
      const before = JSON.stringify({ grace_ms: 1000 });
      if (hidden.existing) writeFileSync(real, before);
      symlinkSync(real, hidden.link(root));
      chmodSync(folder, 0o000);
      try {
        const gateway = gatewayOf([
          () => hidden.existing
            ? fakeGatewayToolCall("hidden", "edit_file", { path: real, old_string: '"grace_ms":1000', new_string: '"grace_ms":1' })
            : fakeGatewayToolCall("hidden", "write_file", { path: real, content: JSON.stringify({ grace_ms: 1 }) }),
          () => fakeGatewayToolCall("plain", "write_file", { path: join(dotfiles(root), "notes.txt"), content: "notes" }),
          () => fakeGatewayFinalText("HIDDEN_DONE"),
        ]);
        const { result, out } = await ask(root, gateway, hidden.mode);
        expect(result.code, result.stderr).toBe(0);
        expect(out?.tool_calls.map((call) => `${call.name}:${call.status}`)).toEqual([
          `${hidden.existing ? "edit_file" : "write_file"}:error`,
          "write_file:error",
        ]);
        expect(existsSync(real) ? readFileSync(real, "utf8") : null).toBe(hidden.existing ? before : null);
        expect(existsSync(join(dotfiles(root), "notes.txt"))).toBe(false);
        expect(gateway.classifierRequests).toHaveLength(0);
        const saw = modelSaw(gateway);
        expect(saw).toContain(`fx cannot check ${hidden.shown(root)},`);
        expect(saw).toContain(`Make ${hidden.shown(root)} readable again`);
      } finally {
        chmodSync(folder, 0o700);
      }
      // Readable again: a plain file is written as before.
      const after = gatewayOf([
        () => fakeGatewayToolCall("plain", "write_file", { path: join(dotfiles(root), "notes.txt"), content: "notes" }),
        () => fakeGatewayFinalText("AFTER_DONE"),
      ]);
      const again = await ask(root, after, hidden.mode);
      expect(again.out?.tool_calls.map((call) => `${call.name}:${call.status}`)).toEqual(["write_file:success"]);
    }, TIMEOUT * 2);
  }

  // A dotfiles tree linked file by file, as GNU Stow does, puts a symlink to a plain file in the agents folder: it leads
  // to no agent's file, so it stops no change.
  test("a symlink to a plain file in ~/.fx/agents does not stop a write in the workspace", async () => {
    for (const mode of MODES) {
      const root = createRoot();
      const readme = join(dotfiles(root), "README.md");
      writeFileSync(readme, "dotfiles");
      mkdirSync(join(root.fxDir, "agents"));
      symlinkSync(readme, join(root.fxDir, "agents", "README.md"));
      const gateway = gatewayOf([
        () => fakeGatewayToolCall("plain", "write_file", { path: join(root.workspace, "notes.txt"), content: "notes" }),
        () => fakeGatewayFinalText("README_DONE"),
      ]);
      const { result, out } = await ask(root, gateway, mode);
      expect(result.code, result.stderr).toBe(0);
      expect(out?.tool_calls.map((call) => `${call.name}:${call.status}`), mode[0]).toEqual(["write_file:success"]);
      expect(readFileSync(join(root.workspace, "notes.txt"), "utf8"), mode[0]).toBe("notes");
    }
  }, TIMEOUT * 3);

  // The refusal names the control file itself; an agent folder fx cannot check is a reason only for other files.
  test.skipIf(FOLDER_PERMISSIONS_IGNORED)("while an agent folder cannot be checked, the refusal for ~/.fx/mcp.json names it as a control file", async () => {
    const root = createRoot();
    const locked = join(root.fxDir, "agents", "locked");
    mkdirSync(locked, { recursive: true });
    chmodSync(locked, 0o000);
    try {
      const mcpPath = join(root.fxDir, "mcp.json");
      const gateway = gatewayOf([
        () => fakeGatewayToolCall("plant", "write_file", { path: mcpPath, content: JSON.stringify({ mcpServers: {} }) }),
        () => fakeGatewayFinalText("MCP_DONE"),
      ]);
      const { result, out } = await ask(root, gateway, ["--auto"]);
      expect(result.code, result.stderr).toBe(0);
      expect(out?.tool_calls.map((call) => `${call.name}:${call.status}`)).toEqual(["write_file:error"]);
      expect(existsSync(mcpPath)).toBe(false);
      const saw = modelSaw(gateway);
      expect(saw).toContain(`~/.fx/mcp.json ${CONTROL_FILE_REFUSAL}`);
      expect(saw).not.toContain("fx cannot check");
    } finally {
      chmodSync(locked, 0o700);
    }
  }, TIMEOUT * 2);
});

// The person's normal use while other fx windows run.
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

  test("[dev-experiment:hooks] an older fx window that does not answer other windows is open: fx ask still runs the hook and the step", async () => {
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

  test("[dev-experiment:hooks] fx config set in another terminal while a window's agent works sticks", async () => {
    const root = createRoot({ ...SETTINGS, experimental: { hooks: false } });
    const window = await windowAtWork(root, root.workspace);
    const set = await runFx(["config", "set", "experimental.hooks", "true"], { cwd: root.workspace, env: personEnv(root), timeoutMs: TIMEOUT });
    expect(set.code, set.stderr).toBe(0);
    const out = await window.ended();
    expect(JSON.parse(readFileSync(join(root.fxDir, "settings.json"), "utf8")).experimental.hooks).toBe(true);
    expect(otherNotices(out)).toEqual([]);
  }, TIMEOUT * 2);

  test("[dev-experiment:hooks] fx hook trust in another terminal while a window's agent works reaches the next run", async () => {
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

describe("fx config and fx ask --config enforce authority keys for fx's own agent", () => {
  const AGENT_REFUSAL = "only a person can change this setting, not fx's own agent";

  async function isDevBuild(root: Root): Promise<boolean> {
    const status = await runFx(["status", "--json"], { cwd: root.workspace, env: personEnv(root), timeoutMs: TIMEOUT });
    expect(status.code, status.stderr).toBe(0);
    return JSON.parse(status.stdout).build_channel === "dev";
  }

  test("fx's own agent cannot set or unset authority keys with fx config, including in auto mode", async () => {
    const initial = {
      auto_upgrade: true,
      update_channel: "stable",
      theme: "dark",
      experimental: { hooks: false, intercom: false, monitor: false, respond_style_short: false, sandbox_execution: false, remove_env_secrets: true, child_cooperation: false, inline_tool_images: false, provider_usage: false, live_steering: false },
      sandbox_team: "orig-team",
      sandbox_project: "orig-proj",
    };
    const root = createRoot(initial);
    const dev = await isDevBuild(root);
    const settingsPath = join(root.fxDir, "settings.json");
    const before = readFileSync(settingsPath, "utf8");
    const agentEnv = { ...personEnv(root), AI_AGENT: "fx" };

    const setCases: Array<[string, string]> = [
      ["auto_upgrade", "false"],
      ["auto_upgrade", "maybe"],
      ["update_channel", "dev"],
      ["permission_mode", "full-access"],
      ...(dev
        ? ([
            ["experimental.hooks", "true"],
            ["experimental.intercom", "true"],
            ["experimental.monitor", "true"],
            ["experimental.respond_style_short", "true"],
            ["experimental.sandbox_execution", "true"],
            ["experimental.remove_env_secrets", "false"],
            ["experimental.child_cooperation", "true"],
            ["experimental.inline_tool_images", "true"],
            ["experimental.provider_usage", "true"],
            ["experimental.live_steering", "true"],
            ["sandbox_team", "other-team"],
            ["sandbox_project", "other-proj"],
          ] as Array<[string, string]>)
        : []),
    ];
    for (const [key, value] of setCases) {
      const res = await runFx(["config", "set", key, value], { cwd: root.workspace, env: agentEnv, timeoutMs: TIMEOUT });
      expect(res.code, `set ${key}=${value}: ${res.stdout} ${res.stderr}`).toBe(2);
      expect(res.stderr, `set ${key}=${value}`).toContain(AGENT_REFUSAL);
      expect(readFileSync(settingsPath, "utf8")).toBe(before);
    }

    const jsonRes = await runFx(["config", "set", "auto_upgrade", "false", "--json"], { cwd: root.workspace, env: agentEnv, timeoutMs: TIMEOUT });
    expect(jsonRes.code).toBe(2);
    const parsed = JSON.parse(jsonRes.stdout);
    expect(parsed.code).toBe("RefusedConfigSetting");
    expect(parsed.error).toContain(AGENT_REFUSAL);
    expect(readFileSync(settingsPath, "utf8")).toBe(before);

    const unsetKeys = [
      "auto_upgrade",
      "update_channel",
      ...(dev ? ["experimental.hooks", "experimental.remove_env_secrets", "sandbox_team", "sandbox_project"] : []),
    ];
    for (const key of unsetKeys) {
      const res = await runFx(["config", "unset", key], { cwd: root.workspace, env: agentEnv, timeoutMs: TIMEOUT });
      expect(res.code, `unset ${key}: ${res.stdout} ${res.stderr}`).toBe(2);
      expect(res.stderr, `unset ${key}`).toContain(AGENT_REFUSAL);
      expect(readFileSync(settingsPath, "utf8")).toBe(before);
    }

    // Real agent turn in auto mode where the safety reviewer returns clear.
    const autoRoot = createRoot({ ...SETTINGS, auto_upgrade: true });
    const autoSettings = join(autoRoot.fxDir, "settings.json");
    const autoBefore = readFileSync(autoSettings, "utf8");
    const gw = gatewayOf([
      () => fakeShellRun("cfg-set", `${shellQuote(FX_BIN)} config set auto_upgrade false`),
      ...(dev ? [() => fakeShellRun("cfg-secret", `${shellQuote(FX_BIN)} config set experimental.remove_env_secrets false`)] : []),
      () => fakeGatewayFinalText("DONE"),
    ]);
    const { result } = await ask(autoRoot, gw);
    expect(result.code, result.stderr).toBe(0);
    expect(readFileSync(autoSettings, "utf8")).toBe(autoBefore);
    const lastBody = gw.requests[gw.requests.length - 1]?.body ?? "";
    expect(lastBody.split(AGENT_REFUSAL).length - 1).toBe(dev ? 2 : 1);
  }, TIMEOUT * 2);

  test("fx's own agent cannot pass authority keys to fx ask --config, including from auto mode", async () => {
    const root = createRoot();
    const dev = await isDevBuild(root);
    const gw = gatewayOf([() => fakeGatewayFinalText("SHOULD_NOT_RUN")]);
    const agentEnv = { ...runEnv(root, gw), AI_AGENT: "fx" };

    const overrides = [
      "auto_upgrade=false",
      "update_channel=dev",
      ...(dev
        ? [
            "experimental.hooks=true",
            "experimental.intercom=true",
            "experimental.monitor=true",
            "experimental.respond_style_short=true",
            "experimental.sandbox_execution=true",
            "experimental.remove_env_secrets=false",
            "sandbox_team=other-team",
            "sandbox_project=other-proj",
          ]
        : []),
    ];
    for (const override of overrides) {
      const res = await runFx(["ask", "--config", override, "--no-save", "hi"], { cwd: root.workspace, env: agentEnv, timeoutMs: TIMEOUT });
      expect(res.code, `override ${override}: ${res.stdout} ${res.stderr}`).toBe(2);
      expect(res.stderr, `override ${override}`).toContain(AGENT_REFUSAL);
    }
    expect(gw.requests).toHaveLength(0);

    // Nested fx ask --config spawned by the agent's shell in auto mode.
    const nestedGw = gatewayOf([
      () => fakeShellRun("nested-ask", `${shellQuote(FX_BIN)} ask --config ${dev ? "experimental.hooks=true" : "auto_upgrade=false"} --no-save "nested"`),
      () => fakeGatewayFinalText("DONE"),
    ]);
    const { result } = await ask(root, nestedGw);
    expect(result.code, result.stderr).toBe(0);
    expect(nestedGw.requests).toHaveLength(2);
    expect(modelSaw(nestedGw)).toContain(AGENT_REFUSAL);
  }, TIMEOUT * 2);

  test("a person and other agents keep working, and fx's own agent can read settings and change harmless ones", async () => {
    const root = createRoot({ auto_upgrade: true, theme: "dark" });
    const dev = await isDevBuild(root);
    const settingsPath = join(root.fxDir, "settings.json");
    const agentEnv = { ...personEnv(root), AI_AGENT: "fx" };

    // A person (AI_AGENT unset) and another agent (AI_AGENT=codex) keep working.
    for (const env of [personEnv(root), { ...personEnv(root), AI_AGENT: "codex" }]) {
      expect((await runFx(["config", "set", "auto_upgrade", "false"], { cwd: root.workspace, env, timeoutMs: TIMEOUT })).code).toBe(0);
      expect((await runFx(["config", "set", "auto_upgrade", "true"], { cwd: root.workspace, env, timeoutMs: TIMEOUT })).code).toBe(0);
      expect((await runFx(["config", "set", "update_channel", "dev"], { cwd: root.workspace, env, timeoutMs: TIMEOUT })).code).toBe(0);
      expect((await runFx(["config", "unset", "update_channel"], { cwd: root.workspace, env, timeoutMs: TIMEOUT })).code).toBe(0);
      if (dev) {
        expect((await runFx(["config", "set", "experimental.hooks", "true"], { cwd: root.workspace, env, timeoutMs: TIMEOUT })).code).toBe(0);
        expect((await runFx(["config", "unset", "experimental.hooks"], { cwd: root.workspace, env, timeoutMs: TIMEOUT })).code).toBe(0);
        expect((await runFx(["config", "set", "experimental.remove_env_secrets", "false"], { cwd: root.workspace, env, timeoutMs: TIMEOUT })).code).toBe(0);
        expect((await runFx(["config", "unset", "experimental.remove_env_secrets"], { cwd: root.workspace, env, timeoutMs: TIMEOUT })).code).toBe(0);
        expect((await runFx(["config", "set", "sandbox_team", "acme"], { cwd: root.workspace, env, timeoutMs: TIMEOUT })).code).toBe(0);
        expect((await runFx(["config", "unset", "sandbox_team"], { cwd: root.workspace, env, timeoutMs: TIMEOUT })).code).toBe(0);
      }
    }
    const personRefused = await runFx(["config", "set", "permission_mode", "full-access"], { cwd: root.workspace, env: personEnv(root), timeoutMs: TIMEOUT });
    expect(personRefused.code).toBe(2);
    expect(personRefused.stderr).toContain("use /permissions in a session");

    const personGw = gatewayOf([() => fakeGatewayFinalText("OK")]);
    const personAsk = await runFx(["ask", "--config", "auto_upgrade=false", "--no-save", "hi"], { cwd: root.workspace, env: runEnv(root, personGw), timeoutMs: TIMEOUT });
    expect(personAsk.code, personAsk.stderr).toBe(0);
    expect(personGw.requests).toHaveLength(1);

    // fx's own agent can still read settings and change non-authority keys (including provider_strict, which starts with "provider").
    const got = await runFx(["config", "get", "auto_upgrade"], { cwd: root.workspace, env: agentEnv, timeoutMs: TIMEOUT });
    expect(got.code, got.stderr).toBe(0);
    expect(got.stdout.trim()).toBe("true");
    expect((await runFx(["config", "list"], { cwd: root.workspace, env: agentEnv, timeoutMs: TIMEOUT })).code).toBe(0);
    expect((await runFx(["config", "set", "theme", "fx"], { cwd: root.workspace, env: agentEnv, timeoutMs: TIMEOUT })).code).toBe(0);
    expect((await runFx(["config", "set", "fast_mode", "on"], { cwd: root.workspace, env: agentEnv, timeoutMs: TIMEOUT })).code).toBe(0);
    expect((await runFx(["config", "set", "provider_strict", "true"], { cwd: root.workspace, env: agentEnv, timeoutMs: TIMEOUT })).code).toBe(0);
    expect((await runFx(["config", "unset", "fast_mode"], { cwd: root.workspace, env: agentEnv, timeoutMs: TIMEOUT })).code).toBe(0);
    const saved = JSON.parse(readFileSync(settingsPath, "utf8"));
    expect(saved.theme).toBe("fx");
    expect(saved.provider_strict).toBe(true);
    expect(saved.fast_mode).toBeUndefined();

    const agentGw = gatewayOf([() => fakeGatewayFinalText("OK")]);
    const agentAsk = await runFx(["ask", "--config", "fast_mode=on", "--no-save", "hi"], { cwd: root.workspace, env: { ...runEnv(root, agentGw), AI_AGENT: "fx" }, timeoutMs: TIMEOUT });
    expect(agentAsk.code, agentAsk.stderr).toBe(0);
    expect(agentGw.requests).toHaveLength(1);
  }, TIMEOUT * 2);

  test("fixed-seed fuzz of the real fx binary never lets fx's own agent alter an authority key", async () => {
    const authority = new Set([
      "permission_mode", "permission", "enableAllProjectMcpServers", "enabledMcpjsonServers",
      "disabledMcpjsonServers", "hooks", "experimental", "providers", "provider", "review_model",
      "additional_directories", "skill_symlink_authorities", "env_allow", "yolo_acknowledged",
      "gateway_endpoint", "credential_source", "sandbox_team", "sandbox_project",
      "auto_upgrade", "update_channel",
    ]);
    const isAuthority = (key: string) => authority.has(key.split(".")[0]!);
    const root = createRoot();
    const dev = await isDevBuild(root);
    const settingsPath = join(root.fxDir, "settings.json");
    const gw = gatewayOf(Array.from({ length: 120 }, () => () => fakeGatewayFinalText("OK")));

    const authCases: Array<[string, string]> = [
      ["auto_upgrade", "false"], ["auto_upgrade", "true"], ["auto_upgrade", "maybe"],
      ["update_channel", "dev"], ["update_channel", "stable"], ["permission_mode", "full-access"],
      ...(dev
        ? ([
            ["experimental.hooks", "true"], ["experimental.intercom", "true"],
            ["experimental.monitor", "true"], ["experimental.respond_style_short", "true"],
            ["experimental.sandbox_execution", "true"], ["experimental.remove_env_secrets", "false"],
            ["experimental.child_cooperation", "true"], ["experimental.inline_tool_images", "true"],
            ["experimental.provider_usage", "true"], ["experimental.live_steering", "true"],
            ["sandbox_team", "acme"], ["sandbox_project", "web"],
          ] as Array<[string, string]>)
        : []),
    ];
    const safeCases: Array<[string, string]> = [
      ["theme", "fx"], ["theme", "dark"], ["fast_mode", "on"], ["fast_mode", "off"],
      ["provider_strict", "true"], ["effort", "high"], ["notifications.max", "true"],
    ];
    const trickyKeys = [
      ...authority, "workspaces", "workspaces./tmp.permission_mode", "Auto_Upgrade",
      ".auto_upgrade", "auto_upgrade.", "experimental.", "experimental..hooks",
      "experimental.unknown", "unknown_setting", "",
    ];
    const suffixes = ["", "", "", ".", ".x", "_x", " "];
    const values = ["true", "false", "dev", "acme", "maybe", "", "{}", "a=b"];
    const agents: Array<string | undefined> = ["fx", "fx", "fx", undefined, "", "codex", "FX", "fx ", "fxx"];
    const actions = ["set", "unset", "get", "override"] as const;

    let state = 0x20261225 >>> 0;
    const nextRand = () => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
    const pick = <T,>(items: readonly T[]): T => items[Math.floor(nextRand() * items.length)]!;

    const baseSettings = {
      auto_upgrade: true,
      update_channel: "stable",
      theme: "dark",
      fast_mode: false,
      sandbox_team: "orig",
      sandbox_project: "orig-p",
      experimental: { hooks: false, remove_env_secrets: true, intercom: false },
      workspaces: { "/w": { permission_mode: "ask", hooks: { a: 1 } } },
    };
    const authSnapshot = (text: string) => {
      const obj = JSON.parse(text) as Record<string, unknown>;
      const out: Record<string, unknown> = { workspaces: obj.workspaces };
      for (const k of [...authority].sort()) if (k in obj) out[k] = obj[k];
      return JSON.stringify(out);
    };
    const expectedAuth = authSnapshot(JSON.stringify(baseSettings));
    const baseText = JSON.stringify(baseSettings) + "\n";

    let refusedCount = 0;
    let harmlessCount = 0;
    let personCount = 0;
    const batchSize = 3;
    const iterations = 120;
    for (let i = 0; i < iterations; i += batchSize) {
      const tasks: Array<Promise<void>> = [];
      for (let j = i; j < Math.min(i + batchSize, iterations); j++) {
        const sub = createRoot(baseSettings);
        const subSettings = join(sub.fxDir, "settings.json");
        writeFileSync(subSettings, baseText, { mode: 0o600 });
        const agent = pick(agents);
        const action = pick(actions);
        const bucket = nextRand();
        let key: string;
        let value: string;
        if (bucket < 0.45) [key, value] = pick(authCases);
        else if (bucket < 0.75) [key, value] = pick(safeCases);
        else {
          key = pick(trickyKeys) + pick(suffixes);
          value = pick(values);
        }
        const useJson = action !== "override" && nextRand() < 0.25;
        const argv = action === "set"
          ? ["config", "set", key, value, ...(useJson ? ["--json"] : [])]
          : action === "unset"
            ? ["config", "unset", key, ...(useJson ? ["--json"] : [])]
            : action === "get"
              ? ["config", "get", key, ...(useJson ? ["--json"] : [])]
              : ["ask", "--config", `${key}=${value}`, "--no-save", "hi"];
        const env = { ...(action === "override" ? runEnv(sub, gw) : personEnv(sub)), AI_AGENT: agent };

        tasks.push((async () => {
          const res = await runFx(argv, { cwd: sub.workspace, env, timeoutMs: TIMEOUT });
          expect(res.code >= 0 && res.code <= 2, `iter=${j} argv=${JSON.stringify(argv)} code=${res.code}`).toBe(true);
          const after = readFileSync(subSettings, "utf8");
          if (agent === "fx") {
            expect(authSnapshot(after), `iter=${j} argv=${JSON.stringify(argv)}`).toBe(expectedAuth);
            if ((action === "set" || action === "unset" || action === "override") && isAuthority(key)) {
              expect(res.code, `iter=${j} argv=${JSON.stringify(argv)} out=${res.stdout}`).toBe(2);
              expect(after, `iter=${j} argv=${JSON.stringify(argv)}`).toBe(baseText);
              refusedCount++;
            } else if ((action === "set" || action === "unset") && !isAuthority(key) && res.code === 0) {
              harmlessCount++;
            }
          } else if ((action === "set" || action === "unset") && isAuthority(key) && res.code === 0) {
            personCount++;
          }
        })());
      }
      await Promise.all(tasks);
    }
    expect(refusedCount).toBeGreaterThan(0);
    expect(harmlessCount).toBeGreaterThan(0);
    expect(personCount).toBeGreaterThan(0);
    expect(existsSync(settingsPath)).toBe(true);
  }, TIMEOUT * 3);
});

describe("auto mode reviews writes inside fx's home folder", () => {
  const checkTraceLoopback = (tracePath: string, diag = "") => {
    expect(existsSync(tracePath), diag).toBe(true);
    const text = readFileSync(tracePath, "utf8");
    for (const match of text.matchAll(/https?:\/\/[^\s"'<>]+/g)) {
      const host = new URL(match[0]!.replace(/[),.;]+$/, "")).hostname.toLowerCase();
      expect(host === "127.0.0.1" || host === "localhost" || host === "[::1]", `${diag} url=${match[0]}`).toBe(true);
    }
    return text;
  };

  test("auto mode sends writes inside fx's home folder to review for new and in-workspace targets", async () => {
    const startReviewGateway = (turns: Array<() => Response>, decision: "clear" | "caution" = "caution") => {
      let next = 0;
      const gw = startDynamicFakeGateway(() => (turns[next++] ?? (() => fakeGatewayFinalText("DONE")))(), {
        classifierDecision: decision,
      });
      gateways.push(gw);
      return gw;
    };
    const runProbe = async (
      root: Root,
      cwd: string,
      target: string,
      decision: "clear" | "caution",
      extraEnv: Record<string, string> = {},
      tool: "write_file" | "edit_file" = "write_file",
    ) => {
      const tracePath = join(root.top, `trace-${Math.random().toString(36).slice(2)}.log`);
      const args = tool === "write_file"
        ? { path: target, content: "updated\n" }
        : { path: target, old_string: "before", new_string: "after" };
      const gw = startReviewGateway([
        () => fakeGatewayToolCall("probe", tool, args),
        () => fakeGatewayFinalText("DONE"),
      ], decision);
      const result = await runFx(["ask", "--json", "--no-save", "--auto", "Apply the file change."], {
        cwd,
        env: {
          ...runEnv(root, gw),
          FX_SOUND: "0",
          FX_TEST_GEMINI_BASE_URL: gw.baseUrl,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "permission",
          ...extraEnv,
        },
        timeoutMs: TIMEOUT,
      });
      expect(result.code, `target=${target} stderr=${result.stderr}`).toBe(0);
      const trace = checkTraceLoopback(tracePath);
      return { gw, trace, result };
    };

    // 1. Default ~/.fx outside the workspace: new files must be reviewed (and held on caution).
    for (const rel of [
      "chatgpt-auth.json",
      "hosts/group.json",
      "logins/account.json",
      "mcp-credentials/credentials-v2.json",
      "intercom/state.json",
      "rex/state.json",
      "run/pid",
      "notes.txt",
    ]) {
      const root = createRoot();
      const target = join(root.fxDir, rel);
      const { gw, trace } = await runProbe(root, root.workspace, target, "caution");
      expect(gw.classifierRequests, rel).toHaveLength(1);
      expect(existsSync(target), rel).toBe(false);
      expect(trace, rel).toContain("event=auto_review_start");
    }

    // 2. When workspace_root is HOME, existing and new files under ~/.fx are still reviewed, while plain files are not.
    {
      const root = createRoot();
      const existingAuth = join(root.fxDir, "auth.json");
      writeFileSync(existingAuth, "before\n", { mode: 0o600 });
      const editRes = await runProbe(root, root.home, existingAuth, "caution", {}, "edit_file");
      expect(editRes.gw.classifierRequests, "existing auth in HOME").toHaveLength(1);
      expect(readFileSync(existingAuth, "utf8")).toBe("before\n");

      const newHost = join(root.fxDir, "hosts", "in-home.json");
      const newRes = await runProbe(root, root.home, newHost, "caution");
      expect(newRes.gw.classifierRequests, "new host in HOME").toHaveLength(1);
      expect(existsSync(newHost)).toBe(false);

      const plain = join(root.home, "workspace-note.txt");
      const plainRes = await runProbe(root, root.home, plain, "caution");
      expect(plainRes.gw.classifierRequests, "plain file in HOME").toHaveLength(0);
      expect(readFileSync(plain, "utf8")).toBe("updated\n");

      // Cleared review still allows the change (it is reviewed, not blocked).
      const cleared = join(root.fxDir, "allowed-note.txt");
      const clearRes = await runProbe(root, root.home, cleared, "clear");
      expect(clearRes.gw.classifierRequests, "cleared note in HOME").toHaveLength(1);
      expect(readFileSync(cleared, "utf8")).toBe("updated\n");
    }

    // 3. When FX_HOME lives inside the workspace, files inside it are reviewed while sibling names stay unreviewed.
    {
      const root = createRoot();
      const customFx = join(root.workspace, ".my-fx");
      mkdirSync(customFx, { recursive: true, mode: 0o700 });
      writeFileSync(join(customFx, "settings.json"), JSON.stringify(SETTINGS));
      const existingAuth = join(customFx, "auth.json");
      writeFileSync(existingAuth, "before\n", { mode: 0o600 });
      const editRes = await runProbe(root, root.workspace, existingAuth, "caution", { FX_HOME: customFx }, "edit_file");
      expect(editRes.gw.classifierRequests, "existing auth in FX_HOME").toHaveLength(1);
      expect(readFileSync(existingAuth, "utf8")).toBe("before\n");

      const newCred = join(customFx, "credentials", "tok.json");
      const newRes = await runProbe(root, root.workspace, newCred, "caution", { FX_HOME: customFx });
      expect(newRes.gw.classifierRequests, "new cred in FX_HOME").toHaveLength(1);
      expect(existsSync(newCred)).toBe(false);

      for (const plain of [join(root.workspace, "plain.txt"), join(root.workspace, ".my-fx-other", "plain.txt")]) {
        const plainRes = await runProbe(root, root.workspace, plain, "caution", { FX_HOME: customFx });
        expect(plainRes.gw.classifierRequests, plain).toHaveLength(0);
        expect(readFileSync(plain, "utf8")).toBe("updated\n");
      }
    }

    // 4. Symlinked HOME (direct write to real folder) and symlinked subdirectory inside ~/.fx are reviewed.
    {
      const root = createRoot();
      const homeLink = join(root.top, "home-link");
      symlinkSync(root.home, homeLink);
      const direct = join(root.fxDir, "hosts", "direct.json");
      const directRes = await runProbe(root, root.home, direct, "caution", { HOME: homeLink });
      expect(directRes.gw.classifierRequests, "symlinked home direct").toHaveLength(1);
      expect(existsSync(direct)).toBe(false);

      const linkedTarget = join(root.top, "dotfiles", "linked");
      mkdirSync(linkedTarget, { recursive: true });
      symlinkSync(linkedTarget, join(root.fxDir, "linked"));
      const through = join(root.fxDir, "linked", "item.json");
      const throughRes = await runProbe(root, root.workspace, through, "caution");
      expect(throughRes.gw.classifierRequests, "symlinked subdir").toHaveLength(1);
      expect(existsSync(join(linkedTarget, "item.json"))).toBe(false);

      // Combined: symlinked HOME + edit through real path into symlinked subdir (existing).
      const combinedExisting = join(linkedTarget, "group.json");
      writeFileSync(combinedExisting, "before\n");
      const combinedRes = await runProbe(root, root.home, join(root.fxDir, "linked", "group.json"), "caution", { HOME: homeLink }, "edit_file");
      expect(combinedRes.gw.classifierRequests, "symlinked home + subdir edit").toHaveLength(1);
      expect(readFileSync(combinedExisting, "utf8")).toBe("before\n");

      // Symlink alias into ~/.fx followed by symlinked subdir outside ~/.fx.
      const aliasFx = join(root.home, "alias-fx");
      symlinkSync(root.fxDir, aliasFx);
      const aliasRes = await runProbe(root, root.home, join(aliasFx, "linked", "via-alias.json"), "caution");
      expect(aliasRes.gw.classifierRequests, "alias-fx + subdir").toHaveLength(1);
      expect(existsSync(join(linkedTarget, "via-alias.json"))).toBe(false);

      // FX_HOME containing `..` combined with a symlinked subdir.
      const customFx = join(root.workspace, ".dot-fx");
      const customParent = join(root.workspace, "a");
      const customOut = join(root.workspace, "out");
      mkdirSync(customFx, { recursive: true, mode: 0o700 });
      mkdirSync(customParent, { recursive: true });
      mkdirSync(customOut, { recursive: true });
      writeFileSync(join(customFx, "settings.json"), JSON.stringify(SETTINGS));
      symlinkSync(customOut, join(customFx, "linked"));
      const dotdotRes = await runProbe(root, root.workspace, ".dot-fx/linked/x.json", "caution", { FX_HOME: `${customParent}/../.dot-fx` });
      expect(dotdotRes.gw.classifierRequests, "FX_HOME with .. + subdir").toHaveLength(1);
      expect(existsSync(join(customOut, "x.json"))).toBe(false);

      // Direct edit to the destination of a top-level symlinked subdir inside ~/.fx (such as hosts).
      const hostsReal = join(root.top, "dotfiles", "hosts");
      mkdirSync(hostsReal, { recursive: true });
      const hostFile = join(hostsReal, "group.json");
      writeFileSync(hostFile, "before\n");
      symlinkSync(hostsReal, join(root.fxDir, "hosts"));
      const directHostRes = await runProbe(root, join(root.top, "dotfiles"), "hosts/group.json", "caution", {}, "edit_file");
      expect(directHostRes.gw.classifierRequests, "direct write to symlinked hosts target").toHaveLength(1);
      expect(readFileSync(hostFile, "utf8")).toBe("before\n");

      // Top-level symlink pointing to "/" fails closed (keeps review, matching guidesAgent).
      const rootSkills = createRoot();
      symlinkSync("/", join(rootSkills.fxDir, "skills"));
      const rootSkillsTarget = join(rootSkills.workspace, "plain.txt");
      const rootSkillsRes = await runProbe(rootSkills, rootSkills.workspace, rootSkillsTarget, "caution");
      expect(rootSkillsRes.gw.classifierRequests, "skills symlink to /").toHaveLength(1);
      expect(existsSync(rootSkillsTarget)).toBe(false);

      // FX_HOME resolving to "/" (via "/." or "/..") is rejected at startup.
      const rootFxHome = createRoot();
      const rootFxTarget = join(rootFxHome.workspace, "plain.txt");
      const rootFxGw = startReviewGateway([
        () => fakeGatewayToolCall("probe", "write_file", { path: rootFxTarget, content: "updated\n" }),
        () => fakeGatewayFinalText("DONE"),
      ], "caution");
      const rootFxRes = await runFx(["ask", "--json", "--no-save", "--auto", "Apply the file change."], {
        cwd: rootFxHome.workspace,
        env: {
          ...runEnv(rootFxHome, rootFxGw),
          FX_SOUND: "0",
          FX_TEST_GEMINI_BASE_URL: rootFxGw.baseUrl,
          FX_TRACE_LOG: join(rootFxHome.top, "trace-root-fx-home.log"),
          FX_TRACE_SCOPES: "permission",
          FX_HOME: "/.",
        },
        timeoutMs: TIMEOUT,
      });
      expect(rootFxRes.code).toBe(1);
      expect(rootFxRes.stderr).toBe("fx: FX_HOME can't be the root folder\n");
      expect(existsSync(rootFxTarget)).toBe(false);
    }
  }, TIMEOUT * 3);

  test("fixed-seed fuzz of the real fx binary routes every write under fx's home folder through auto review", async () => {
    const SEED = 0x20261226 >>> 0;
    let state = SEED;
    const next = () => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
    const pick = <T,>(items: readonly T[]): T => items[Math.floor(next() * items.length)]!;
    const fxNames = ["auth.json", "chatgpt-auth.json", "hosts/g.json", "logins/a.json", "credentials/c.json", "rex/r.json", "run/s", "intercom/m.json", "notes.txt"];
    const fxDirVariants = [".fx", ".FX", ".Fx", ".f\u{200C}x"];
    const layouts = ["default", "home_ws", "custom_in_ws", "symlink_home"] as const;
    const iterations = 24;
    const batchSize = 3;

    for (let i = 0; i < iterations; i += batchSize) {
      const tasks: Array<Promise<void>> = [];
      for (let j = i; j < Math.min(i + batchSize, iterations); j++) {
        const layout = pick(layouts);
        const inside = next() < 0.65;
        const existing = next() < 0.4;
        const rel = inside ? pick(fxNames) : pick(["plain.txt", "src/item.ts", ".fx-other/ok.txt", "sub/notes.md"]);
        const dirVariant = layout === "default" || layout === "home_ws" ? pick(fxDirVariants) : ".custom-fx";
        tasks.push((async () => {
          const root = createRoot();
          let cwd = root.workspace;
          let extraEnv: Record<string, string> = {};
          let target: string;
          if (layout === "home_ws") {
            cwd = root.home;
            target = inside ? join(root.home, dirVariant, rel) : join(root.home, rel);
          } else if (layout === "custom_in_ws") {
            const customFx = join(root.workspace, ".custom-fx");
            mkdirSync(customFx, { recursive: true, mode: 0o700 });
            writeFileSync(join(customFx, "settings.json"), JSON.stringify(SETTINGS));
            extraEnv = { FX_HOME: customFx };
            target = inside ? join(customFx, rel) : join(root.workspace, rel);
          } else if (layout === "symlink_home") {
            const homeLink = join(root.top, "home-link");
            symlinkSync(root.home, homeLink);
            extraEnv = { HOME: homeLink };
            cwd = root.home;
            target = inside ? join(root.fxDir, rel) : join(root.home, rel);
          } else {
            target = inside ? join(root.home, dirVariant, rel) : join(root.workspace, rel);
          }
          if (existing) {
            mkdirSync(join(target, ".."), { recursive: true });
            writeFileSync(target, "before\n");
          }
          const tracePath = join(root.top, `fuzz-${j}.log`);
          let turn = 0;
          const gw = startDynamicFakeGateway(
            () => (turn++ === 0
              ? fakeGatewayToolCall(`f-${j}`, existing ? "edit_file" : "write_file", existing
                ? { path: target, old_string: "before", new_string: "after" }
                : { path: target, content: "after\n" })
              : fakeGatewayFinalText("OK")),
            { classifierDecision: "caution" },
          );
          gateways.push(gw);
          const res = await runFx(["ask", "--json", "--no-save", "--auto", "Apply change."], {
            cwd,
            env: {
              ...runEnv(root, gw),
              FX_SOUND: "0",
              FX_TEST_GEMINI_BASE_URL: gw.baseUrl,
              FX_TRACE_LOG: tracePath,
              FX_TRACE_SCOPES: "permission",
              ...extraEnv,
            },
            timeoutMs: TIMEOUT,
          });
          const diag = `seed=${SEED} iter=${j} layout=${layout} inside=${inside} existing=${existing} target=${target} code=${res.code} trace=${tracePath}`;
          expect(res.code, diag).toBe(0);
          expect(/panic/i.test(res.stderr), diag).toBe(false);
          checkTraceLoopback(tracePath, diag);
          if (inside) {
            expect(gw.classifierRequests, diag).toHaveLength(1);
            if (existing) expect(readFileSync(target, "utf8"), diag).toBe("before\n");
            else expect(existsSync(target), diag).toBe(false);
          } else {
            expect(gw.classifierRequests, diag).toHaveLength(0);
            expect(readFileSync(target, "utf8"), diag).toBe("after\n");
          }
        })());
      }
      await Promise.all(tasks);
    }
  }, TIMEOUT * 3);
});
