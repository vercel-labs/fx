import { afterEach, describe, expect, test } from "bun:test";
import { spawn as nodeSpawn, type ChildProcess } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, readFileSync, realpathSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, fxChildEnv, plainEnv, runFx } from "../evals/eval-helpers";
import { processGroupAlive } from "./process-alive";
import { childExited, makeFifo, pidWritten, untilChange, untilWritersGone } from "./hooks-helpers";
import { spawnFx } from "./fx-spawn";

// `fx hook`, run against the built binary. Each test has its own HOME, with a profile folder and a
// workspace inside it. The person runs the commands unless a test sets AI_AGENT=fx, so AI_AGENT is
// removed from the inherited environment.

const GUARD_HOOKS = {
  hooks: {
    PreToolUse: [
      {
        matcher: "shell",
        hooks: [{ type: "command", command: "echo 'no rm' >&2; exit 2", id: "guard" }],
      },
    ],
  },
};

const SHELL_INPUT = JSON.stringify({ tool_name: "shell", tool_input: { command: "rm -rf x" } });

let cleanup: string | null = null;

afterEach(() => {
  if (cleanup) cleanupIsolatedTestHome(cleanup);
  cleanup = null;
});

type Root = {
  workspace: string;
  trustFile: string;
  env: Record<string, string | undefined>;
};

function createRoot(hooks: unknown = GUARD_HOOKS): Root {
  const home = realpathSync(createIsolatedTestHome());
  cleanup = home;
  // fx refuses a profile that is the home folder itself, so the profile sits one level below HOME.
  const profile = join(home, "profile");
  const workspace = join(home, "workspace");
  mkdirSync(profile, { recursive: true, mode: 0o700 });
  mkdirSync(join(workspace, ".fx"), { recursive: true });
  writeFileSync(join(profile, "settings.json"), "{}");
  writeFileSync(join(workspace, ".fx", "hooks.json"), JSON.stringify(hooks));
  return {
    workspace,
    trustFile: join(profile, "hooks-trust.json"),
    env: {
      FX_HOME: profile,
      HOME: home,
      FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0",
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      AI_AGENT: undefined,
    },
  };
}

function hook(root: Root, args: string[], env: Record<string, string | undefined> = {}) {
  return runFx(args, { cwd: root.workspace, env: { ...root.env, ...env }, timeoutMs: 20_000 });
}

// The words fx gives an error, read from error_words.zig, the one list that holds them, so a change of words there does
// not break the tests that check a whole message.
function errorWords(name: string): string {
  const source = readFileSync(join(import.meta.dir, "..", "..", "src", "core", "shared", "error_words.zig"), "utf8");
  const found = source.match(new RegExp(`\\.name = "${name}", \\.words = "([^"]*)"`));
  if (!found) throw new Error(`error_words.zig has no words for ${name}`);
  return found[1];
}

// Runs each of `cases` as text and as JSON, and checks the whole message of a failed save of the servers' trust.
// `notice` is what fx prints first, before the command runs.
async function expectMcpTrustNotSaved(root: Root, why: string, commands: string[], notice = "") {
  const words: Record<string, { kind: string; words: string }> = {
    trust: { kind: "hook_trust", words: `trusted the hooks, but could not trust the servers in .mcp.json: ${why}` },
    untrust: { kind: "hook_untrust", words: `took back the hooks' trust, but could not take back the servers in .mcp.json: ${why}` },
  };
  const results = [];
  for (const command of commands) {
    const text = await hook(root, ["hook", command]);
    const json = await hook(root, ["hook", command, "--json"]);
    results.push({ command, code: text.code, stderr: text.stderr, jsonCode: json.code, json: JSON.parse(json.stdout) });
  }
  expect(results).toEqual(
    commands.map((command) => ({
      command,
      code: 1,
      stderr: `${notice}${words[command].words}\n`,
      jsonCode: 1,
      json: { kind: words[command].kind, error: words[command].words, code: "McpTrustNotSaved" },
    })),
  );
}

function testArgs(...extra: string[]): string[] {
  return ["hook", "test", "PreToolUse", "--match", "shell", "--input", SHELL_INPUT, ...extra];
}

// Starts fx with the test's profile and workspace, without waiting for it, so a test can signal fx while it runs.
// `ignoreInt` starts fx through `sh`, which ignores SIGINT before it runs fx, as a shell does for a background job.
function startFx(root: Root, args: string[], options: { ignoreInt?: boolean } = {}): ChildProcess {
  const env = fxChildEnv({ ...root.env, NO_COLOR: "1" });
  if (options.ignoreInt) {
    return nodeSpawn("/bin/sh", ["-c", 'trap "" INT; exec "$0" "$@"', FX_BIN, ...args], {
      cwd: root.workspace,
      env: plainEnv(env),
      stdio: ["ignore", "pipe", "pipe"],
    });
  }
  return spawnFx(args, { cwd: root.workspace, env, stdio: ["ignore", "pipe", "pipe"] });
}

// The number of lines in a file, or 0 while the file does not exist.
function lineCount(path: string): number {
  return existsSync(path) ? readFileSync(path, "utf8").split("\n").filter((line) => line.length > 0).length : 0;
}

const statusRow = (id: string, status: string) => new RegExp(`^${id}\\s+PreToolUse\\s+shell\\s+${status}\\s`, "m");

// The trust file as JSON, or null while it does not exist.
function readTrust(root: Root): any {
  return existsSync(root.trustFile) ? JSON.parse(readFileSync(root.trustFile, "utf8")) : null;
}

describe("fx hook", () => {
  test("list shows the waiting hook and the trust hint, in text and in JSON", async () => {
    const root = createRoot();

    const text = await hook(root, ["hook", "list"]);
    expect(text.code).toBe(0);
    expect(text.stdout).toMatch(statusRow("guard", "waits for trust"));
    expect(text.stdout).toContain("1 hook: 0 running, 1 waiting for trust. Run fx hook trust to trust them.");

    const listed = await hook(root, ["hook", "list", "--json"]);
    expect(listed.code).toBe(0);
    const doc = JSON.parse(listed.stdout);
    expect(doc.kind).toBe("hook_list");
    expect(doc.hooks).toEqual([
      expect.objectContaining({
        id: "guard",
        event: "PreToolUse",
        matcher: "shell",
        status: "waiting",
        command: "echo 'no rm' >&2; exit 2",
      }),
    ]);
    expect(doc.problems).toEqual([]);

    const alias = await hook(root, ["hooks", "ls", "--json"]);
    expect(alias.code).toBe(0);
    expect(alias.stdout).toBe(listed.stdout);
  });

  test("list says a matcher that names capability_search or mcp_select_tool never runs for it, in text and in JSON", async () => {
    // SessionStart's matcher tests the session's source, not a tool name, so it gets no such problem.
    const root = createRoot({ hooks: {
      PreToolUse: [{ matcher: "capability_search|mcp_select_tool|shell", hooks: [{ type: "command", command: "true", id: "old_names" }] }],
      SessionStart: [{ matcher: "capability_search", hooks: [{ type: "command", command: "true", id: "non_tool" }] }],
    } });
    const message = (name: string) => `Hook old_names matches ${name}, which is never a tool's name, so that name never makes it run. Match toolbox, which hooks match for every search and open.`;
    const text = await hook(root, ["hook", "list"]);
    expect(text.code).toBe(0);
    expect(text.stdout).toContain(`hooks.json: ${message("capability_search")}\n`);
    expect(text.stdout).toContain(`hooks.json: ${message("mcp_select_tool")}\n`);
    const listed = JSON.parse((await hook(root, ["hook", "list", "--json"])).stdout);
    expect(listed.problems.map((problem: { message: string }) => problem.message)).toEqual([message("capability_search"), message("mcp_select_tool")]);
  });

  test("show gives one hook with its named files, and an unknown id fails", async () => {
    const root = createRoot();

    const shown = await hook(root, ["hook", "show", "guard", "--json"]);
    expect(shown.code).toBe(0);
    const doc = JSON.parse(shown.stdout);
    expect(doc.kind).toBe("hook_show");
    expect(doc.hook).toEqual(
      expect.objectContaining({ id: "guard", status: "waiting", type: "command", timeout_seconds: 60 }),
    );
    expect(doc.hook.named_files).toEqual([]);
    expect(doc.hook.named_files_dropped).toBe(0);

    const missing = await hook(root, ["hook", "show", "nope", "--json"]);
    expect(missing.code).toBe(1);
    expect(JSON.parse(missing.stdout)).toMatchObject({ kind: "hook_show", code: "UnknownHook" });

    const missingText = await hook(root, ["hook", "show", "nope"]);
    expect(missingText.code).toBe(1);
    expect(missingText.stdout + missingText.stderr).toContain('No hook with id "nope" for this workspace.');
  });

  test("trust trusts the folder and prints each hook it turned on, and the trust file is private", async () => {
    const root = createRoot();

    const trusted = await hook(root, ["hook", "trust"]);
    expect(trusted.code).toBe(0);
    expect(trusted.stdout).toContain(`Trusted this folder: ${root.workspace}`);
    expect(trusted.stdout).toContain(".fx/hooks.json");
    expect(trusted.stdout).toContain("guard  PreToolUse shell: echo 'no rm' >&2; exit 2");

    const listed = await hook(root, ["hook", "list"]);
    expect(listed.stdout).toMatch(statusRow("guard", "runs"));
    expect(listed.stdout).toContain("1 hook: 1 running, 0 waiting for trust.");
    expect(statSync(root.trustFile).mode & 0o777).toBe(0o600);
    const saved = readTrust(root);
    expect(saved.version).toBe(1);
    expect(saved.folders).toEqual([root.workspace]);
    expect(saved.approved).toEqual([
      { path: join(root.workspace, ".fx", "hooks.json"), hooks_sha256: expect.stringMatching(/^[0-9a-f]{64}$/) },
    ]);

    const again = await hook(root, ["hook", "trust", "--json"]);
    expect(again.code).toBe(0);
    expect(JSON.parse(again.stdout)).toMatchObject({ kind: "hook_trust", trusted: [], folder: root.workspace, files: [] });
  });

  test("trust takes no hook id and no --all: one step trusts the folder", async () => {
    const root = createRoot();

    const byId = await hook(root, ["hook", "trust", "guard"]);
    expect(byId.code).toBe(2);
    expect(byId.stderr).toContain("trust takes no hook ID: it trusts every hook in this folder");

    const all = await hook(root, ["hook", "trust", "--all"]);
    expect(all.code).toBe(2);
    expect(existsSync(root.trustFile)).toBe(false);
  });

  test("an edit to the hook file stops its hooks until trust again, and a changed script does not", async () => {
    const root = createRoot({
      hooks: {
        PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "guard", command: "sh guard.sh" }] }],
      },
    });
    writeFileSync(join(root.workspace, "guard.sh"), "exit 0\n");
    expect((await hook(root, ["hook", "trust"])).code).toBe(0);
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "runs"));

    // The folder's trust covers the scripts its hooks run, so a changed script runs without asking again.
    writeFileSync(join(root.workspace, "guard.sh"), "exit 2\n");
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "runs"));

    writeFileSync(
      join(root.workspace, ".fx", "hooks.json"),
      JSON.stringify({
        hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "guard", command: "sh other.sh" }] }] },
      }),
    );
    const text = await hook(root, ["hook", "list"]);
    expect(text.code).toBe(0);
    expect(text.stdout).toMatch(statusRow("guard", "changed"));
    expect(text.stdout).toContain("1 hook: 0 running, 0 waiting for trust, 1 changed. Run fx hook trust to trust them.");

    const listed = await hook(root, ["hook", "list", "--json"]);
    expect(listed.code).toBe(0);
    expect(JSON.parse(listed.stdout).hooks).toEqual([expect.objectContaining({ id: "guard", status: "changed" })]);

    expect((await hook(root, ["hook", "trust"])).code).toBe(0);
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "runs"));
  });

  test("an edit elsewhere in a settings file that holds hooks does not stop them", async () => {
    const root = createRoot({ $schema: "a", ...GUARD_HOOKS });
    expect((await hook(root, ["hook", "trust"])).code).toBe(0);
    writeFileSync(join(root.workspace, ".fx", "hooks.json"), JSON.stringify({ $schema: "b", ...GUARD_HOOKS }, null, 2));
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "runs"));
  });

  test("untrust removes the folder's trust, so its hooks wait again", async () => {
    const root = createRoot();
    expect((await hook(root, ["hook", "trust"])).code).toBe(0);

    const untrusted = await hook(root, ["hook", "untrust"]);
    expect(untrusted.code).toBe(0);
    expect(untrusted.stdout).toContain(`Removed the trust of this folder: ${root.workspace}.`);
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "waits for trust"));
    const saved = readTrust(root);
    expect(saved.folders).toEqual([]);
    expect(saved.approved).toEqual([]);

    const again = await hook(root, ["hook", "untrust", "--json"]);
    expect(again.code).toBe(0);
    expect(JSON.parse(again.stdout)).toMatchObject({ kind: "hook_untrust", folder: root.workspace, removed: false });
  });

  test("untrust after a plain trust takes back the .mcp.json servers, and the settings file stays valid", async () => {
    const root = createRoot();
    const settingsFile = join(root.env.FX_HOME!, "settings.json");
    const settings = () => JSON.parse(readFileSync(settingsFile, "utf8"));
    writeFileSync(join(root.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { docs: { command: "true" } } }));

    // No per-server choice first: after trust the folder's entry holds the flag and pinned hashes.
    expect((await hook(root, ["hook", "trust"])).code).toBe(0);
    expect(settings().workspaces?.[root.workspace]).toEqual({ enableAllProjectMcpServers: true, enabledMcpjsonServerHashes: { docs: expect.stringMatching(/^[0-9a-f]{64}$/) } });

    const untrusted = await hook(root, ["hook", "untrust"]);
    expect(untrusted.stderr).toBe("");
    expect(untrusted.code).toBe(0);
    expect(untrusted.stdout).toContain("Removed the trust of this folder: its hooks and the servers in .mcp.json.");
    expect(settings().workspaces?.[root.workspace]).toBeUndefined();

    // The file still reads as settings: the hook list and the MCP list work, and docs waits for approval again.
    const list = await hook(root, ["hook", "list"]);
    expect(list.code).toBe(0);
    expect(list.stdout).toMatch(statusRow("guard", "waits for trust"));
    const mcp = await hook(root, ["mcp", "list"]);
    expect(mcp.code).toBe(0);
    expect(mcp.stdout).toMatch(/docs.*waiting for approval/);
    expect((await hook(root, ["hook", "trust"])).code).toBe(0);
    expect(settings().workspaces?.[root.workspace]).toEqual({ enableAllProjectMcpServers: true, enabledMcpjsonServerHashes: { docs: expect.stringMatching(/^[0-9a-f]{64}$/) } });
  });

  test("untrust also takes back the .mcp.json servers that trust turned on, and keeps each server's own choice", async () => {
    const root = createRoot();
    const settingsFile = join(root.env.FX_HOME!, "settings.json");
    const folderSettings = () => JSON.parse(readFileSync(settingsFile, "utf8")).workspaces?.[root.workspace] ?? {};
    writeFileSync(
      join(root.workspace, ".mcp.json"),
      JSON.stringify({ mcpServers: { docs: { command: "true" }, other: { command: "true" } } }),
    );
    // The person turned one server off by itself before; that choice is theirs and stays.
    writeFileSync(settingsFile, JSON.stringify({ workspaces: { [root.workspace]: { disabledMcpjsonServers: ["other"] } } }));

    const trusted = await hook(root, ["hook", "trust"]);
    expect(trusted.code).toBe(0);
    expect(trusted.stdout).toContain("Trusted the servers in .mcp.json.");
    expect(folderSettings().enableAllProjectMcpServers).toBe(true);

    const untrusted = await hook(root, ["hook", "untrust"]);
    expect(untrusted.code).toBe(0);
    expect(untrusted.stdout).toContain("Removed the trust of this folder: its hooks and the servers in .mcp.json.");
    expect(folderSettings().enableAllProjectMcpServers ?? false).toBe(false);
    expect(folderSettings().disabledMcpjsonServers).toEqual(["other"]);
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "waits for trust"));

    // Trusted again and taken back as JSON: the result says the servers were taken back too.
    expect((await hook(root, ["hook", "trust"])).code).toBe(0);
    const json = await hook(root, ["hook", "untrust", "--json"]);
    expect(json.code).toBe(0);
    expect(JSON.parse(json.stdout)).toMatchObject({ kind: "hook_untrust", folder: root.workspace, removed: true, mcp: true });
    expect(folderSettings().enableAllProjectMcpServers ?? false).toBe(false);
  });

  test("hook trust pins MCP hashes, untrust keeps solo pins, and symlink .mcp.json is refused", async () => {
    const root = createRoot(), sf = join(root.env.FX_HOME!, "settings.json"), ws = () => JSON.parse(readFileSync(sf, "utf8")).workspaces?.[root.workspace] ?? {};
    let sym: Root | null = null;
    try {
      writeFileSync(join(root.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { docs: { command: "true" }, solo: { command: "true" } } }));
      expect((await hook(root, ["mcp", "approve", "solo"])).code).toBe(0);
      const soloHash = ws().enabledMcpjsonServerHashes?.solo; expect(soloHash).toMatch(/^[0-9a-f]{64}$/);
      expect((await hook(root, ["hook", "trust"])).code).toBe(0); expect(ws().enabledMcpjsonServerHashes?.docs).toMatch(/^[0-9a-f]{64}$/);
      writeFileSync(join(root.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { docs: { command: "true", args: ["x"] }, solo: { command: "true" } } }));
      const edited = await hook(root, ["mcp", "list"]);
      expect(edited.stdout).toMatch(/docs.*waiting for approval/); expect(edited.stderr).toContain('The MCP server "docs" has changed since you approved it.');
      expect((await hook(root, ["hook", "untrust"])).code).toBe(0); expect(ws().enabledMcpjsonServerHashes).toEqual({ solo: soloHash });
      sym = createRoot();
      const target = join(dirname(sym.workspace), "target.mcp.json");
      writeFileSync(target, JSON.stringify({ mcpServers: { docs: { command: "true" } } })); symlinkSync(target, join(sym.workspace, ".mcp.json"));
      const res = await hook(sym, ["hook", "trust"]), symWs = JSON.parse(readFileSync(join(sym.env.FX_HOME!, "settings.json"), "utf8")).workspaces?.[sym.workspace];
      expect(res.code).toBe(1); expect(res.stderr).toContain("could not read .mcp.json");
      expect(symWs?.enableAllProjectMcpServers).toBeUndefined(); expect(symWs?.enabledMcpjsonServerHashes).toBeUndefined(); expect(res.stdout).not.toContain("Trusted the servers");
    } finally {
      cleanupIsolatedTestHome(dirname(root.workspace));
      if (sym) cleanupIsolatedTestHome(dirname(sym.workspace));
      cleanup = null;
    }
  });

  test("a hook file of the person's own stops when it changes, and its approval holds in every folder", async () => {
    const root = createRoot({ hooks: {} });
    const profileHooks = join(root.env.FX_HOME!, "hooks.json");
    writeFileSync(profileHooks, JSON.stringify(GUARD_HOOKS));
    chmodSync(profileHooks, 0o600);
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "waits for trust"));
    expect((await hook(root, ["hook", "trust"])).code).toBe(0);
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "runs"));

    // Another folder that no one trusted still runs the person's own approved hooks.
    const other = join(root.workspace, "..", "other");
    mkdirSync(other, { recursive: true });
    const elsewhere = await runFx(["hook", "list"], { cwd: other, env: root.env, timeoutMs: 20_000 });
    expect(elsewhere.stdout).toMatch(statusRow("guard", "runs"));

    writeFileSync(profileHooks, JSON.stringify({ hooks: { Stop: [{ hooks: [{ type: "command", command: "true", id: "guard" }] }] } }));
    const listed = JSON.parse((await hook(root, ["hook", "list", "--json"])).stdout);
    expect(listed.hooks).toEqual([expect.objectContaining({ id: "guard", status: "changed" })]);
  });

  test("an old trust file with per-hook entries loads, keeps its disabled hooks, and keeps the old entries on save", async () => {
    const root = createRoot();
    const oldEntry = { digest: "ab".repeat(32), label: "PreToolUse hook guard", identity: "" };
    writeFileSync(
      root.trustFile,
      JSON.stringify({ version: 1, trusted: [oldEntry], disabled: [{ workspace: root.workspace, id: "guard" }] }),
    );
    chmodSync(root.trustFile, 0o600);

    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "disabled"));
    expect((await hook(root, ["hook", "trust"])).code).toBe(0);
    const saved = readTrust(root);
    expect(saved.trusted).toEqual([oldEntry]);
    expect(saved.disabled).toEqual([{ workspace: root.workspace, id: "guard" }]);
    expect(saved.folders).toEqual([root.workspace]);
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "disabled"));
  });

  test("renaming or removing a disabled hook's id makes its file changed, so the hook does not come back by the rename", async () => {
    const root = createRoot();
    const hooksFile = join(root.workspace, ".fx", "hooks.json");
    expect((await hook(root, ["hook", "trust"])).code).toBe(0);
    expect((await hook(root, ["hook", "disable", "guard"])).code).toBe(0);
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "disabled"));

    // Only the id changes: the disabled entry no longer names the hook, so the file's approval must not hold.
    const renamed = structuredClone(GUARD_HOOKS);
    renamed.hooks.PreToolUse[0].hooks[0].id = "guard2";
    writeFileSync(hooksFile, JSON.stringify(renamed));
    const list = await hook(root, ["hook", "list", "--json"]);
    expect(list.code).toBe(0);
    expect(JSON.parse(list.stdout).hooks).toEqual([expect.objectContaining({ id: "guard2", status: "changed" })]);
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard2", "changed"));

    // With no id at all, the hook takes its default id, and the file still reads as changed.
    const unnamed = structuredClone(GUARD_HOOKS) as { hooks: { PreToolUse: Array<{ hooks: Array<Record<string, unknown>> }> } };
    delete unnamed.hooks.PreToolUse[0].hooks[0].id;
    writeFileSync(hooksFile, JSON.stringify(unnamed));
    expect(JSON.parse((await hook(root, ["hook", "list", "--json"])).stdout).hooks).toEqual([
      expect.objectContaining({ status: "changed" }),
    ]);

    // The person trusts the folder again, and the listing names the hook by its new id.
    writeFileSync(hooksFile, JSON.stringify(renamed));
    const trusted = await hook(root, ["hook", "trust", "--json"]);
    expect(trusted.code).toBe(0);
    expect(JSON.parse(trusted.stdout).trusted).toEqual(["guard2"]);
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard2", "runs"));
  });

  test("trust names each hook by its id, so a renamed hook shows its new id", async () => {
    const root = createRoot();
    expect((await hook(root, ["hook", "trust"])).code).toBe(0);
    const renamed = structuredClone(GUARD_HOOKS);
    renamed.hooks.PreToolUse[0].hooks[0].id = "guard2";
    writeFileSync(join(root.workspace, ".fx", "hooks.json"), JSON.stringify(renamed));

    const trusted = await hook(root, ["hook", "trust"]);
    expect(trusted.code).toBe(0);
    expect(trusted.stdout).toContain("    guard2  PreToolUse shell: echo 'no rm' >&2; exit 2\n");
    expect(trusted.stdout).not.toMatch(/^ {4}guard {2}/m);
  });

  test("fx's own agent cannot enable a hook the person disabled, and the person still can", async () => {
    const root = createRoot();
    expect((await hook(root, ["hook", "trust"])).code).toBe(0);
    expect((await hook(root, ["hook", "disable", "guard"])).code).toBe(0);
    const before = readFileSync(root.trustFile, "utf8");

    const refused = await hook(root, ["hook", "enable", "guard"], { AI_AGENT: "fx" });
    expect(refused.code).toBe(1);
    expect(refused.stderr).toContain("fx hook enable needs a person, so it does not run inside fx's own agent.");
    expect(readFileSync(root.trustFile, "utf8")).toBe(before);
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "disabled"));

    const enabled = await hook(root, ["hook", "enable", "guard"]);
    expect(enabled.code).toBe(0);
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "runs"));
  });

  test("disable stops the hook, and enable lets it run again", async () => {
    const root = createRoot();
    expect((await hook(root, ["hook", "trust"])).code).toBe(0);

    const disabled = await hook(root, ["hook", "disable", "guard", "--json"]);
    expect(disabled.code).toBe(0);
    expect(JSON.parse(disabled.stdout)).toMatchObject({ kind: "hook_state", id: "guard", disabled: true });
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "disabled"));

    const enabled = await hook(root, ["hook", "enable", "guard", "--json"]);
    expect(enabled.code).toBe(0);
    expect(JSON.parse(enabled.stdout)).toMatchObject({ kind: "hook_state", id: "guard", disabled: false });
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "runs"));
  });

  test("fx's own agent cannot trust, untrust, or disable, and the trust file stays untouched", async () => {
    const root = createRoot();
    const agent = { AI_AGENT: "fx" };

    for (const words of [["hook", "trust"], ["hook", "untrust"], ["hook", "disable", "guard"]]) {
      const refused = await hook(root, [...words, "--json"], agent);
      expect(refused.code).toBe(1);
      expect(JSON.parse(refused.stdout)).toMatchObject({ code: "TrustNeedsPerson" });
      expect(existsSync(root.trustFile)).toBe(false);
    }
    const text = await hook(root, ["hook", "trust"], agent);
    expect(text.code).toBe(1);
    expect(text.stderr).toContain("fx hook trust needs a person, so it does not run inside fx's own agent.");
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "waits for trust"));

    // A folder the person trusted stays trusted when the agent asks to untrust it.
    expect((await hook(root, ["hook", "trust"])).code).toBe(0);
    expect((await hook(root, ["hook", "untrust"], agent)).code).toBe(1);
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "runs"));
    expect(readFileSync(root.trustFile, "utf8")).not.toContain('"by"');
  });

  test("fx's own agent runs only trusted hooks in fx hook test, and counts the waiting ones it skips", async () => {
    const root = createRoot();

    const agent = await hook(root, testArgs("--json"), { AI_AGENT: "fx" });
    expect(agent.code).toBe(0);
    expect(JSON.parse(agent.stdout)).toMatchObject({ kind: "hook_test", ran: 0, skipped_waiting: 1 });

    const agentText = await hook(root, testArgs(), { AI_AGENT: "fx" });
    expect(agentText.code).toBe(0);
    expect(agentText.stdout).toContain("Skipped 1 waiting hook: fx's own agent runs only trusted hooks.");

    // A person's run still runs the waiting hook, so nothing is skipped.
    const person = await hook(root, testArgs("--json"));
    expect(person.code).toBe(0);
    expect(JSON.parse(person.stdout)).toMatchObject({ ran: 1, decision: "deny", skipped_waiting: 0 });

    // Once a person trusts the folder, fx's own agent runs its hook too.
    const trusted = await hook(root, ["hook", "trust"]);
    expect(trusted.code).toBe(0);
    const agentTrusted = await hook(root, testArgs("--json"), { AI_AGENT: "fx" });
    expect(agentTrusted.code).toBe(0);
    expect(JSON.parse(agentTrusted.stdout)).toMatchObject({ ran: 1, decision: "deny", skipped_waiting: 0 });
  });

  test("test runs the matching hook and shows its deny, and an unmatched value runs nothing", async () => {
    const root = createRoot();

    const denied = await hook(root, testArgs("--json"));
    expect(denied.code).toBe(0);
    expect(JSON.parse(denied.stdout)).toMatchObject({
      kind: "hook_test",
      event: "PreToolUse",
      ran: 1,
      decision: "deny",
      reason: "no rm",
      decided_by: "guard",
    });

    const unmatched = await hook(root, ["hook", "test", "PreToolUse", "--match", "read_file", "--json"]);
    expect(unmatched.code).toBe(0);
    expect(JSON.parse(unmatched.stdout)).toMatchObject({ kind: "hook_test", ran: 0 });

    const unknown = await hook(root, ["hook", "test", "TurnEnd"]);
    expect(unknown.code).toBe(2);
    const message = unknown.stdout + unknown.stderr;
    expect(message).toContain('unknown event "TurnEnd"');
    expect(message.split("The events are:")[1] ?? "").not.toContain("TurnEnd");
  });

  test("test refuses an --input nested past the stringify limit, and accepts 256 levels", async () => {
    const root = createRoot();

    // The value nests 257 levels, past the 256 fx can stringify, so the whole input nests 258.
    const tooDeep = `{"tool_input":${"[".repeat(257)}${"]".repeat(257)}}`;
    const refused = await hook(root, ["hook", "test", "PreToolUse", "--match", "shell", "--input", tooDeep]);
    expect(refused.code).toBe(2);
    expect(refused.stdout + refused.stderr).toContain("fx hook test: --input nests too deeply");

    const refusedJson = await hook(root, ["hook", "test", "PreToolUse", "--match", "shell", "--input", tooDeep, "--json"]);
    expect(refusedJson.code).toBe(2);
    expect(JSON.parse(refusedJson.stdout)).toMatchObject({ kind: "hook_test", code: "HookInputTooDeep" });
    expect(refusedJson.stdout).toContain("--input nests too deeply");

    // The whole input is one object, so 255 arrays inside it nest 256 levels, which fx accepts.
    const atLimit = `{"tool_input":${"[".repeat(255)}${"]".repeat(255)}}`;
    const accepted = await hook(root, ["hook", "test", "PreToolUse", "--match", "shell", "--input", atLimit, "--json"]);
    expect(accepted.code).toBe(0);
    expect(JSON.parse(accepted.stdout)).toMatchObject({ kind: "hook_test", event: "PreToolUse" });
  });

  test("log shows the runs, and --limit keeps only the newest", async () => {
    const root = createRoot();
    for (let run = 0; run < 2; run++) {
      expect((await hook(root, testArgs("--json"))).code).toBe(0);
    }

    const log = await hook(root, ["hook", "log", "--json"]);
    expect(log.code).toBe(0);
    const doc = JSON.parse(log.stdout);
    expect(doc.kind).toBe("hook_log");
    expect(doc.entries).toHaveLength(2);
    for (const entry of doc.entries) {
      expect(entry).toMatchObject({ event: "PreToolUse", ran: 1, decision: "deny", decided_by: "guard" });
    }

    const limited = JSON.parse((await hook(root, ["hook", "log", "--limit", "1", "--json"])).stdout);
    expect(limited.entries).toHaveLength(1);
  });

  test("log and disable say what is wrong with a file in words, and the JSON code keeps the error's name", async () => {
    const root = createRoot();
    const profile = dirname(root.trustFile);
    mkdirSync(join(profile, "logs", "hooks.jsonl"), { recursive: true });
    const log = await hook(root, ["hook", "log"]);
    expect([log.code, log.stderr]).toEqual([1, "could not read the run log: the path names a folder, not a file\n"]);
    const logJson = await hook(root, ["hook", "log", "--json"]);
    expect(logJson.code).toBe(1);
    expect(JSON.parse(logJson.stdout)).toEqual({
      kind: "hook_log",
      error: "could not read the run log: the path names a folder, not a file",
      code: "ReadFailed",
    });

    // A folder where the trust file's lock belongs. The trust file itself does not exist yet, so the words name the
    // lock, the path that is wrong.
    mkdirSync(`${root.trustFile}.lock`);
    expect(existsSync(root.trustFile)).toBe(false);
    const lockWords = `could not lock the trust file with ${root.trustFile}.lock: ${errorWords("DurablePathUnsafe")}`;
    const disabled = await hook(root, ["hook", "disable", "guard"]);
    expect([disabled.code, disabled.stderr]).toEqual([1, `${lockWords}\n`]);
    const disabledJson = await hook(root, ["hook", "disable", "guard", "--json"]);
    expect(disabledJson.code).toBe(1);
    expect(JSON.parse(disabledJson.stdout)).toEqual({ kind: "hook_state", error: lockWords, code: "DurablePathUnsafe" });
  });

  // fx keeps the trust of the servers in .mcp.json in the profile's settings, never in .mcp.json, which is a regular file
  // in each of these tests. So the words name the path of the settings save that failed.
  test("trust and untrust name the settings file when it is what they cannot save", async () => {
    const root = createRoot();
    writeFileSync(join(root.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { docs: { command: "true" } } }));
    const settingsFile = join(root.env.FX_HOME!, "settings.json");
    rmSync(settingsFile, { force: true });
    mkdirSync(settingsFile);
    // Each run starts with fx's own notice that it ignores the settings file.
    const notice = "fx: $FX_HOME/settings.json is ignored: it is not a regular file\n";
    await expectMcpTrustNotSaved(root, `could not save ${settingsFile}: ${errorWords("DurablePathUnsafe")}`, ["trust", "untrust"], notice);
  });

  test("trust and untrust name the settings save's lock when it is what fails, and settings.json is a normal file", async () => {
    const root = createRoot();
    writeFileSync(join(root.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { docs: { command: "true" } } }));
    const lock = join(root.env.FX_HOME!, "settings.lock");
    mkdirSync(lock);
    const why = `could not lock ${lock} to save the settings: ${errorWords("DurablePathUnsafe")}`;
    await expectMcpTrustNotSaved(root, why, ["trust", "untrust"]);
    expect(readFileSync(join(root.env.FX_HOME!, "settings.json"), "utf8")).toBe("{}");

    // A link to nothing there is refused the same way.
    rmSync(lock, { recursive: true });
    symlinkSync(join(root.env.FX_HOME!, "nowhere"), lock);
    await expectMcpTrustNotSaved(root, why, ["trust"]);
  });

  test("trust names fx's folder when the folder is what it cannot save in", async () => {
    // No hook files, so the servers' trust is the only save. fx does not save its settings through a link to its folder.
    const root = createRoot({ hooks: {} });
    writeFileSync(join(root.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { docs: { command: "true" } } }));
    const link = join(dirname(root.env.FX_HOME!), "profile-link");
    symlinkSync(root.env.FX_HOME!, link);
    root.env.FX_HOME = link;
    const notice = "fx: $FX_HOME/settings.json is ignored: it is not a regular file\n";
    await expectMcpTrustNotSaved(root, `could not save the settings in ${link}: ${errorWords("DurablePathUnsafe")}`, ["trust"], notice);
  });

  test("fx hook test runs a hook whose file changed after trust, and fx's own agent does not", async () => {
    const root = createRoot({
      hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "guard", command: "exit 0" }] }] },
    });
    expect((await hook(root, ["hook", "trust"])).code).toBe(0);

    // The hook file changes after the person trusted the folder. A person's test needs no trust, so the hook runs.
    writeFileSync(
      join(root.workspace, ".fx", "hooks.json"),
      JSON.stringify({
        hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "guard", command: "echo changed >&2; exit 0" }] }] },
      }),
    );
    const tested = await hook(root, ["hook", "test", "PreToolUse", "--match", "shell", "--json"]);
    expect(tested.code).toBe(0);
    expect(JSON.parse(tested.stdout)).toMatchObject({ kind: "hook_test", ran: 1, decision: "proceed" });

    const agent = await hook(root, ["hook", "test", "PreToolUse", "--match", "shell", "--json"], { AI_AGENT: "fx" });
    expect(agent.code).toBe(0);
    expect(JSON.parse(agent.stdout)).toMatchObject({ kind: "hook_test", ran: 0 });
  });

  test("a Stop hook that asks for another reply shows decision continue, in fx hook test and in the log", async () => {
    const root = createRoot({
      hooks: {
        Stop: [{ hooks: [{ type: "command", command: "echo 'run the tests' >&2; exit 2", id: "tests" }] }],
      },
    });
    expect((await hook(root, ["hook", "trust"])).code).toBe(0);
    const stopInput = JSON.stringify({ last_assistant_message: "Done." });

    const text = await hook(root, ["hook", "test", "Stop", "--input", stopInput]);
    expect(text.code).toBe(0);
    expect(text.stdout).toContain("decision: continue");
    expect(text.stdout).not.toContain("decision: proceed");

    const asJson = await hook(root, ["hook", "test", "Stop", "--input", stopInput, "--json"]);
    expect(JSON.parse(asJson.stdout)).toMatchObject({ kind: "hook_test", decision: "continue" });

    const log = await hook(root, ["hook", "log"]);
    expect(log.code).toBe(0);
    expect(log.stdout).toMatch(/Stop\s+-\s+1\s+continue\s/);
  });

  test("a trust file that others can write stops every hook", async () => {
    const root = createRoot();
    expect((await hook(root, ["hook", "trust"])).code).toBe(0);
    chmodSync(root.trustFile, 0o664);

    const listed = await hook(root, ["hook", "list", "--json"]);
    expect(listed.code).toBe(0);
    const doc = JSON.parse(listed.stdout);
    expect(doc.trust_refused).toBe(true);
    expect(doc.problems.length).toBeGreaterThan(0);

    const ran = JSON.parse((await hook(root, testArgs("--json"))).stdout);
    expect(ran).toMatchObject({ ran: 0, trust_refused: true });

    const trust = await hook(root, ["hook", "trust", "--json"]);
    expect(trust.code).toBe(1);
    expect(JSON.parse(trust.stdout)).toMatchObject({ code: "TrustFileRefused" });
  });

  test("a hook file with an unknown event is reported as a problem", async () => {
    const root = createRoot({ hooks: { Nope: [{ hooks: [{ type: "command", command: "true" }] }] } });

    const listed = await hook(root, ["hook", "list", "--json"]);
    expect(listed.code).toBe(0);
    const doc = JSON.parse(listed.stdout);
    expect(doc.hooks).toEqual([]);
    expect(doc.problems).toHaveLength(1);
    expect(doc.problems[0]).toMatchObject({ where: "hooks.Nope", message: 'unknown event "Nope"' });
    expect(doc.problems[0].file.endsWith(join(".fx", "hooks.json"))).toBe(true);

    const text = await hook(root, ["hook", "list"]);
    expect(text.stdout).toContain('unknown event "Nope"');
  });

  test("fx hook --help lists every subcommand", async () => {
    const root = createRoot();

    const help = await hook(root, ["hook", "--help"]);
    expect(help.code).toBe(0);
    const lines = help.stdout.split("\n");
    const subcommands: Array<[string, string]> = [
      ["list", "List the hooks for this workspace and whether each runs"],
      ["show ID", "Show one hook: its event, matcher, command, file, and trust"],
      ["trust", "Trust this folder's hooks and your own new or changed hook files, after a list of each hook"],
      ["untrust", "Remove this folder's trust, so its hooks and the servers in .mcp.json wait for trust again"],
      ["enable ID", "Let a disabled hook run again in this workspace"],
      ["disable ID", "Stop a hook from running in this workspace"],
      ["test EVENT", "Run the matching hooks for an event on a sample input, trusted or not, and show what they answered; the hook commands really run"],
      ["log", "Show the most recent hook runs: the event, how many hooks ran, and what they decided"],
    ];
    for (const [usage, description] of subcommands) {
      expect(lines.some((line) => line.includes(usage) && line.includes(description))).toBe(true);
    }
    expect(help.stdout).toContain("A folder's trust covers the scripts its hooks run: a changed script runs without asking again.");

    const alias = await hook(root, ["hooks", "--help"]);
    expect(alias.code).toBe(0);
    expect(alias.stdout).toBe(help.stdout);
  });

  test("a hook file that is not valid JSON is a problem, and the other files still load", async () => {
    const root = createRoot();
    writeFileSync(
      profileFile(root, "hooks.json"),
      JSON.stringify({ hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "p1", command: "true" }] }] } }),
    );
    writeFileSync(join(root.workspace, ".fx", "hooks.json"), "{not json");

    const listed = await hook(root, ["hook", "list", "--json"]);
    expect(listed.code).toBe(0);
    const doc = JSON.parse(listed.stdout);
    expect(doc.hooks.map((entry: { id: string }) => entry.id)).toEqual(["p1"]);
    expect(doc.problems).toHaveLength(1);
    expect(doc.problems[0].file.endsWith(join(".fx", "hooks.json"))).toBe(true);
    expect(doc.problems[0].message).toBe("not valid JSON: syntax error");
  });

  test("a hook file that is a loop of links is a problem said in words, in text and JSON", async () => {
    const root = createRoot();
    const file = join(root.workspace, ".fx", "hooks.json");
    rmSync(file);
    symlinkSync("hooks.json", file);

    const listed = await hook(root, ["hook", "list", "--json"]);
    expect(listed.code).toBe(0);
    const doc = JSON.parse(listed.stdout);
    expect(doc.problems).toHaveLength(1);
    expect(doc.problems[0].file.endsWith(join(".fx", "hooks.json"))).toBe(true);
    expect(doc.problems[0].message).toBe("could not read this file: the path loops through links");
    const text = await hook(root, ["hook", "list"]);
    expect(text.stdout).toContain(".fx/hooks.json: could not read this file: the path loops through links");
    expect(text.stdout + text.stderr).not.toContain("SymLinkLoop");
  });

  test("a hook whose program does not exist says why in words, in its notice and its block reason", async () => {
    const root = createRoot({
      hooks: {
        PreToolUse: [
          {
            matcher: "shell",
            hooks: [{ type: "command", id: "missingbin", command: ["/nonexistent/fx-hook-bin"], on_failure: "block" }],
          },
        ],
      },
    });
    expect((await hook(root, ["hook", "trust"])).code).toBe(0);

    const ran = await hook(root, testArgs("--json"));
    expect(ran.code).toBe(0);
    const doc = JSON.parse(ran.stdout);
    const started = "could not start: /nonexistent/fx-hook-bin: the file was not found";
    expect(doc).toMatchObject({ kind: "hook_test", ran: 1, decision: "deny", decided_by: "missingbin" });
    expect(doc.reason).toBe(`missingbin failed and is set to block on failure: ${started}`);
    const text = await hook(root, testArgs());
    expect(text.stdout).toContain(started);
    expect(text.stdout + text.stderr).not.toContain("FileNotFound");
  });

  test("an id used twice is skipped in the later file", async () => {
    const root = createRoot({
      hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "dup", command: "echo project >&2; exit 2" }] }] },
    });
    const profileHooks = profileFile(root, "hooks.json");
    writeFileSync(
      profileHooks,
      JSON.stringify({
        hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "dup", command: "echo profile >&2; exit 2" }] }] },
      }),
    );

    const listed = await hook(root, ["hook", "list", "--json"]);
    expect(listed.code).toBe(0);
    const doc = JSON.parse(listed.stdout);
    // The profile file is read first, so its `dup` is the one that runs.
    expect(doc.hooks).toHaveLength(1);
    expect(doc.hooks[0]).toMatchObject({ id: "dup", command: "echo profile >&2; exit 2" });
    expect(doc.problems).toHaveLength(1);
    expect(doc.problems[0].file.endsWith(join(".fx", "hooks.json"))).toBe(true);
    expect(doc.problems[0].message).toBe(`id "dup" is also used in ${profileHooks}; this hook is skipped`);
  });

  test("a failing hook set to block makes a deny", async () => {
    const root = createRoot({
      hooks: {
        PreToolUse: [
          {
            matcher: "shell",
            hooks: [{ type: "command", id: "blocker", command: "echo boom >&2; exit 1", on_failure: "block" }],
          },
        ],
      },
    });

    const ran = await hook(root, testArgs("--json"));
    expect(ran.code).toBe(0);
    const doc = JSON.parse(ran.stdout);
    expect(doc).toMatchObject({ kind: "hook_test", ran: 1, decision: "deny", decided_by: "blocker" });
    expect(doc.reason).toBe("blocker failed and is set to block on failure: exited with code 1: boom");
  });

  test(
    "SIGINT to fx hook test ends fx and the hook's process group",
    async () => {
      const root = createRoot();
      const pidFile = join(root.workspace, "hook.pid");
      const fifo = join(root.workspace, "hook.fifo");
      makeFifo(fifo);
      writeFileSync(
        join(root.workspace, ".fx", "hooks.json"),
        JSON.stringify({
          hooks: {
            PreToolUse: [
              {
                matcher: "shell",
                hooks: [{ type: "command", id: "sleepy", command: `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`, timeout: 60 }],
              },
            ],
          },
        }),
      );
      expect((await hook(root, ["hook", "trust"])).code).toBe(0);

      // The hook writes its pid before it sleeps, and it holds the FIFO open until its last process exits.
      const hookGone = untilWritersGone(fifo);
      const child = startFx(root, testArgs());
      const fxExited = childExited(child);
      try {
        await untilChange(root.workspace, () => pidWritten(pidFile));
        const pid = Number(readFileSync(pidFile, "utf8").trim());
        expect(processGroupAlive(pid)).toBe(true);

        child.kill("SIGINT");
        expect(await fxExited).toBe(true);
        // Each process the hook started holds the FIFO open, so end of file means all have exited (a group check races the exit).
        expect(await hookGone).toBe(true);
      } finally {
        if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
      }
    },
    60_000,
  );

  // A shell starts a background job with SIGINT ignored, and fx keeps that setting: a SIGINT does not stop the
  // hook. The hook appends a line while it runs, so the test waits for those lines, not for a fixed delay.
  test(
    "a SIGINT that fx starts ignored leaves the hook running; SIGTERM then ends fx and the hook's process group",
    async () => {
      const root = createRoot();
      const pidFile = join(root.workspace, "hook.pid");
      const beatFile = join(root.workspace, "hook.beat");
      const fifo = join(root.workspace, "hook.fifo");
      makeFifo(fifo);
      writeFileSync(
        join(root.workspace, ".fx", "hooks.json"),
        JSON.stringify({
          hooks: {
            PreToolUse: [
              {
                matcher: "shell",
                hooks: [
                  {
                    type: "command",
                    id: "beating",
                    command: `exec 3> '${fifo}'; echo $$ > '${pidFile}'; while :; do echo beat >> '${beatFile}'; sleep 0.05; done`,
                    timeout: 60,
                  },
                ],
              },
            ],
          },
        }),
      );

      const hookGone = untilWritersGone(fifo);
      const child = startFx(root, testArgs(), { ignoreInt: true });
      const fxExited = childExited(child);
      try {
        await untilChange(root.workspace, () => pidWritten(pidFile));
        const pid = Number(readFileSync(pidFile, "utf8").trim());
        await untilChange(root.workspace, () => lineCount(beatFile) >= 1);

        const beats = lineCount(beatFile);
        child.kill("SIGINT");
        // The hook keeps beating after the SIGINT, so fx neither stopped the hook nor exited.
        await untilChange(root.workspace, () => lineCount(beatFile) >= beats + 3);
        expect(child.exitCode).toBeNull();
        expect(child.signalCode).toBeNull();
        expect(processGroupAlive(pid)).toBe(true);

        child.kill("SIGTERM");
        expect(await fxExited).toBe(true);
        // Each process the hook started holds the FIFO open, so end of file means all have exited (a group check races the exit).
        expect(await hookGone).toBe(true);
      } finally {
        if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
      }
    },
    60_000,
  );
});

// The profile folder's file of a name, such as hooks.json.
function profileFile(root: Root, name: string): string {
  return join(root.env.FX_HOME as string, name);
}
