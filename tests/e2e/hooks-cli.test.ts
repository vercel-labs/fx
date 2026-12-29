// `fx hook` from the outside: failed writes keep the user's file, commands at the same time keep every change,
// a signal leaves no hook behind, and control text cannot reach the screen.
import { afterEach, describe, expect, test } from "bun:test";
import { chmodSync, existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, statSync, symlinkSync, unlinkSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { HOOK_TIMEOUT, HookWorld } from "./hook-harness";
import { fakeGatewayFinalText } from "./tmux-helpers";
import { spawn as nodeSpawn, type ChildProcess } from "node:child_process";
import { FX_BIN, fxChildEnv, plainEnv, runFx } from "../evals/eval-helpers";
import { spawnFx } from "./fx-spawn";
import { childExited, makeFifo, pidWritten, untilChange, untilWritersGone } from "./fixtures/wait-helpers";
import { processGroupAlive } from "./process-alive";

let worlds: HookWorld[] = [];
afterEach(() => {
  for (const world of worlds.splice(0)) world.cleanup();
});
function makeWorld(): HookWorld {
  const world = new HookWorld();
  worlds.push(world);
  return world;
}

function holdLock(lockPath: string, readyPath: string): ReturnType<typeof Bun.spawn> {
  const proc = Bun.spawn(
    [
      "perl",
      "-e",
      'open my $f, ">>", $ARGV[0] or die; flock($f, 2) or die; open my $r, ">", $ARGV[1]; print $r "ok"; close $r; sleep 20;',
      lockPath,
      readyPath,
    ],
    { stdout: "ignore", stderr: "ignore" },
  );
  return proc;
}

async function waitForFile(path: string): Promise<void> {
  for (let i = 0; i < 200; i++) {
    if (existsSync(path)) return;
    await Bun.sleep(10);
  }
  throw new Error(`file was not written: ${path}`);
}

function trustWithFullList(home: string): void {
  const hooks = Array.from({ length: 4096 }, (_, i) => ({
    path: "/nonexistent/hooks.json",
    id: `full-${i}`,
    sha256: "0".repeat(64),
  }));
  const text = JSON.stringify({
    version: 1,
    trusted: [],
    folders: [],
    approved: [],
    disabled: [],
    hooks,
  });
  writeFileSync(join(home, ".fx", "hooks-trust.json"), text);
}

/// Starts `fx hook test` for a hook that beats into a file until something stops it, and waits for the first beat.
/// `ignoreInt` starts fx with SIGINT ignored, as a shell does for a background job.
async function startBeatingHook(world: HookWorld, ignoreInt: boolean) {
  const pidFile = join(world.workspace, "hook.pid");
  const beatFile = join(world.workspace, "hook.beat");
  const fifo = join(world.workspace, "hook.fifo");
  makeFifo(fifo);
  const body = `exec 3> '${fifo}'; echo $$ > '${pidFile}'; while :; do echo beat >> '${beatFile}'; sleep 0.05; done`;
  world.writeOwn({ hooks: { PreToolUse: [{ id: "beating", tool: "shell", command: "/bin/sh", args: ["-c", body], timeout: 60 }] } });
  await world.trust();
  // Every process of the hook holds the FIFO open, so end of file means that all of them are gone.
  const hookGone = untilWritersGone(fifo);
  const start = ignoreInt ? 'trap "" INT; exec "$0" "$@"' : 'exec "$0" "$@"';
  const child: ChildProcess = nodeSpawn("/bin/sh", ["-c", start, FX_BIN, "hook", "test", "beating"], {
    cwd: world.workspace,
    env: plainEnv(fxChildEnv({ HOME: world.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0", NO_COLOR: "1" })),
    stdio: ["ignore", "pipe", "pipe"],
  });
  const exited = childExited(child);
  const beats = () => (existsSync(beatFile) ? readFileSync(beatFile, "utf8").split("\n").length - 1 : 0);
  await untilChange(world.workspace, () => pidWritten(pidFile) && beats() >= 1);
  return { child, exited, hookGone, beats, pid: Number(readFileSync(pidFile, "utf8").trim()) };
}

function printRawEscape(text: string): boolean {
  return text.includes("\x1b");
}

describe("[dev-experiment:hooks] fx hook commands", () => {
  test("failed writes never lose a hook or a schema line", async () => {
    const world = makeWorld();
    const existing = JSON.stringify(
      {
        $schema: "keep me // a comment-like line",
        hooks: { PreToolUse: [{ id: "keep", tool: "shell", command: "/usr/bin/true" }] },
      },
      null,
      2,
    );
    world.writeOwn(existing);
    const beforeReadOnlyFile = readFileSync(world.ownFile);
    chmodSync(world.ownFile, 0o444);
    const blockedFile = await world.fx(["hook", "add", "added", "PreToolUse", "--tool", "shell", "--", "/usr/bin/true"]);
    expect(blockedFile.code).not.toBe(0);
    expect(readFileSync(world.ownFile).equals(beforeReadOnlyFile)).toBe(true);
    chmodSync(world.ownFile, 0o600);

    const projectBefore = JSON.stringify(
      {
        $schema: "project comment",
        hooks: { PreToolUse: [{ id: "pkeep", tool: "shell", command: "/usr/bin/true" }] },
      },
      null,
      2,
    );
    writeFileSync(world.projectFile, projectBefore);
    const beforeReadOnlyDir = readFileSync(world.projectFile);
    chmodSync(join(world.workspace, ".fx"), 0o555);
    const blockedDir = await world.fx(["hook", "add", "padded", "PreToolUse", "--project", "--", "/usr/bin/true"]);
    chmodSync(join(world.workspace, ".fx"), 0o755);
    expect(blockedDir.code).not.toBe(0);
    expect(readFileSync(world.projectFile).equals(beforeReadOnlyDir)).toBe(true);

    trustWithFullList(world.home);
    const beforeFull = readFileSync(world.ownFile);
    const beforeTrust = readFileSync(world.trustFile);
    const full = await world.fx(["hook", "add", "nope", "PreToolUse", "--tool", "shell", "--", "/usr/bin/true"]);
    expect(full.code).not.toBe(0);
    expect(readFileSync(world.ownFile).equals(beforeFull)).toBe(true);
    expect(readFileSync(world.trustFile).equals(beforeTrust)).toBe(true);

    world.writeOwn(existing);
    writeFileSync(world.trustFile, JSON.stringify({ version: 1, trusted: [], folders: [], approved: [], disabled: [], hooks: [] }));
    const busyReady = join(world.top, "busy-lock-ready");
    const busy = holdLock(`${world.ownFile}.lock`, busyReady);
    try {
      await waitForFile(busyReady);
      const before = readFileSync(world.ownFile);
      const blocked = await world.fx(["hook", "add", "blocked", "PreToolUse", "--tool", "shell", "--", "/usr/bin/true"]);
      expect(blocked.code).not.toBe(0);
      expect(readFileSync(world.ownFile).equals(before)).toBe(true);
    } finally {
      busy.kill();
    }

    const ready = join(world.top, "lock-ready");
    const holder = holdLock(`${world.ownFile}.lock`, ready);
    try {
      await waitForFile(ready);
      const running = world.fx(["hook", "add", "new", "PreToolUse", "--tool", "shell", "--", "/usr/bin/true"]);
      await Bun.sleep(50);
      const edited = JSON.parse(existing);
      edited.hooks.PreToolUse.push({ id: "edited", tool: "shell", command: "/usr/bin/true" });
      writeFileSync(world.ownFile, JSON.stringify(edited, null, 2));
      holder.kill();
      const added = await running;
      expect(added.code, added.stderr).toBe(0);
      const after = JSON.parse(readFileSync(world.ownFile, "utf8"));
      expect(after.$schema).toBe("keep me // a comment-like line");
      expect(after.hooks.PreToolUse.map((hook: { id: string }) => hook.id)).toEqual(["keep", "edited", "new"]);
    } finally {
      holder.kill();
    }

    world.writeOwn(existing);
    writeFileSync(world.trustFile, JSON.stringify({ version: 1, trusted: [], folders: [], approved: [], disabled: [], hooks: [] }));
    const ok = await world.fx(["hook", "add", "after", "PreToolUse", "--tool", "shell", "--", "/usr/bin/true"]);
    expect(ok.code, ok.stderr).toBe(0);
    const afterOk = JSON.parse(readFileSync(world.ownFile, "utf8"));
    expect(afterOk.$schema).toBe("keep me // a comment-like line");
    expect(afterOk.hooks.PreToolUse.map((hook: { id: string }) => hook.id)).toEqual(["keep", "after"]);
  }, 60_000);

  test("an outside edit while add reads keeps the edit and the schema", async () => {
    let blocked = 0;
    let kept = 0;
    for (let attempt = 0; attempt < 12 && kept < 4; attempt++) {
      const world = makeWorld();
      const longArg = "x".repeat(3000);
      const hooks = Array.from({ length: 200 }, (_, i) => ({
        id: `keep-${i}`,
        tool: "shell",
        command: "/usr/bin/true",
        args: [longArg],
      }));
      world.writeOwn({ $schema: "race comment", hooks: { PreToolUse: hooks } });
      const running = world.fx(["hook", "add", "new", "PreToolUse", "--tool", "shell", "--", "/usr/bin/true"]);
      const dir = dirname(world.ownFile);
      for (let spin = 0; spin < 5000; spin++) {
        if (readdirSync(dir).some((name) => name.startsWith("hooks.json.tmp"))) break;
        await Bun.sleep(0);
      }
      const file = JSON.parse(readFileSync(world.ownFile, "utf8"));
      file.hooks.PreToolUse.push({ id: "edited", tool: "shell", command: "/usr/bin/true" });
      writeFileSync(world.ownFile, JSON.stringify(file));
      const result = await running;
      if (result.code !== 0) blocked++;
      const after = JSON.parse(readFileSync(world.ownFile, "utf8"));
      expect(after.$schema).toBe("race comment");
      const ids = after.hooks.PreToolUse.map((hook: { id: string }) => hook.id);
      if (ids.includes("edited")) kept++;
    }
    expect(kept).toBeGreaterThan(0);
    expect(blocked).toBeGreaterThan(0);
  }, 60_000);

  function writeHookScript(path: string, marker: string): void {
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, `#!/bin/sh\ntouch '${marker}'\n`);
    chmodSync(path, 0o755);
  }

  test("typed command paths resolve from the current folder and save by the file rule", async () => {
    const world = makeWorld();
    const ws = world.workspace;
    const markers = {
      own: join(world.top, "ran-own"),
      pguard: join(world.top, "ran-pguard"),
      scripts: join(world.top, "ran-scripts"),
      hooks: join(world.top, "ran-hooks"),
      fxguard: join(world.top, "ran-fxguard"),
      outside: join(world.top, "ran-outside"),
    };
    writeHookScript(join(ws, "guard.sh"), markers.own);
    writeHookScript(join(ws, ".fx", "pguard.sh"), markers.pguard);
    writeHookScript(join(ws, "scripts", "a.sh"), markers.scripts);
    writeHookScript(join(ws, ".fx", "hooks", "h.sh"), markers.hooks);
    writeHookScript(join(ws, ".fxguard.sh"), markers.fxguard);
    const outside = join(world.top, "outside-guard.sh");
    writeHookScript(outside, markers.outside);

    const cases = [
      ["own-guard", false, "./guard.sh"],
      ["own-path", false, "true"],
      ["pguard", true, "./.fx/pguard.sh"],
      ["scripts", true, "scripts/a.sh"],
      ["hooks", true, join(ws, ".fx", "hooks", "h.sh")],
      ["fxguard", true, join(ws, ".fxguard.sh")],
      ["outside", true, outside],
    ] as const;
    for (const [id, project, command] of cases) {
      const args = ["hook", "add", id, "PreToolUse", "--tool", "shell", ...(project ? ["--project"] : []), "--", command];
      const added = await world.fx(args);
      expect(added.code, `${id}: ${added.stderr}`).toBe(0);
    }
    const own = JSON.parse(readFileSync(world.ownFile, "utf8"));
    const ownCommand = (id: string) => own.hooks.PreToolUse.find((hook: { id: string }) => hook.id === id).command;
    expect(ownCommand("own-guard")).toBe(join(ws, "guard.sh"));
    expect(ownCommand("own-path")).toBe("true");
    const project = JSON.parse(readFileSync(world.projectFile, "utf8"));
    const projectCommand = (id: string) => project.hooks.PreToolUse.find((hook: { id: string }) => hook.id === id).command;
    expect(projectCommand("pguard")).toBe("./pguard.sh");
    expect(projectCommand("scripts")).toBe("./../scripts/a.sh");
    expect(projectCommand("hooks")).toBe("./hooks/h.sh");
    expect(projectCommand("fxguard")).toBe("./../.fxguard.sh");
    expect(projectCommand("outside")).toBe(outside);

    for (const id of ["own-guard", "own-path", "pguard", "scripts", "hooks", "fxguard", "outside"]) {
      const tested = await world.fx(["hook", "test", id, "--input", "{}"]);
      expect(tested.code, `${id}: ${tested.stderr}`).toBe(0);
      if (id !== "own-path") expect(existsSync(markers[{ "own-guard": "own", pguard: "pguard", scripts: "scripts", hooks: "hooks", fxguard: "fxguard", outside: "outside" }[id]]), id).toBe(true);
    }
  }, 60_000);

  test("a linked hook file writes its target, keeps the link, and refuses a broken link", async () => {
    const world = makeWorld();
    const dotfiles = join(world.top, "dotfiles");
    mkdirSync(dotfiles, { recursive: true });
    const target = join(dotfiles, "hooks.json");
    writeFileSync(target, JSON.stringify({ hooks: { PreToolUse: [{ id: "keep", tool: "shell", command: "/usr/bin/true" }] } }));
    symlinkSync(target, world.ownFile);

    const added = await world.fx(["hook", "add", "added", "PreToolUse", "--tool", "shell", "--", "/usr/bin/true"]);
    expect(added.code, added.stderr).toBe(0);
    expect(lstatSync(world.ownFile).isSymbolicLink()).toBe(true);
    let ids = JSON.parse(readFileSync(target, "utf8")).hooks.PreToolUse.map((hook: { id: string }) => hook.id);
    expect(ids).toEqual(["keep", "added"]);

    const removed = await world.fx(["hook", "remove", "keep"]);
    expect(removed.code, removed.stderr).toBe(0);
    expect(lstatSync(world.ownFile).isSymbolicLink()).toBe(true);
    ids = JSON.parse(readFileSync(target, "utf8")).hooks.PreToolUse.map((hook: { id: string }) => hook.id);
    expect(ids).toEqual(["added"]);

    unlinkSync(world.ownFile);
    const missing = join(dotfiles, "missing.json");
    symlinkSync(missing, world.ownFile);
    const fxDir = join(world.home, ".fx");
    const before = readdirSync(fxDir).sort();
    const broken = await world.fx(["hook", "add", "nope", "PreToolUse", "--tool", "shell", "--", "/usr/bin/true"]);
    expect(broken.code).not.toBe(0);
    expect(`${broken.stdout}${broken.stderr}`).toContain("~/.fx/hooks.json");
    expect(`${broken.stdout}${broken.stderr}`).toContain("link");
    expect(lstatSync(world.ownFile).isSymbolicLink()).toBe(true);
    expect(existsSync(missing)).toBe(false);
    expect(readdirSync(fxDir).sort()).toEqual(before);
  }, 60_000);

  test("trust refuses a bad project file in an untrusted folder and changes nothing", async () => {
    const badFiles = [
      { text: "{broken\n", expected: "line 1 is not valid JSON" },
      { text: JSON.stringify({ hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "old", command: "/usr/bin/true" }] }] } }), expected: "The same hooks in the new format" },
    ];
    for (const bad of badFiles) {
      const world = makeWorld();
      writeFileSync(world.projectFile, bad.text);
      writeFileSync(join(world.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { demo: { command: "/usr/bin/true" } } }));
      const settingsPath = join(world.home, ".fx", "settings.json");
      const beforeSettings = readFileSync(settingsPath);
      const beforeTrustExists = existsSync(world.trustFile);
      const beforeTrust = beforeTrustExists ? readFileSync(world.trustFile) : null;
      const refused = await world.fx(["hook", "trust"]);
      expect(refused.code).not.toBe(0);
      const text = `${refused.stdout}${refused.stderr}`;
      expect(text).toContain("fx cannot read .fx/hooks.json:");
      expect(text).toContain(bad.expected);
      expect(readFileSync(settingsPath).equals(beforeSettings)).toBe(true);
      expect(existsSync(world.trustFile)).toBe(beforeTrustExists);
      if (beforeTrust) expect(readFileSync(world.trustFile).equals(beforeTrust)).toBe(true);
    }
  }, 60_000);

  test("add and remove print the full old-format conversion text", async () => {
    const world = makeWorld();
    const old = JSON.stringify(
      {
        hooks: {
          PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "old", command: "/usr/bin/true" }] }],
          ConfigChange: [{ hooks: [{ type: "command", id: "cfg", command: "true" }] }],
        },
      },
      null,
      2,
    );
    world.writeOwn(old);
    const before = readFileSync(world.ownFile);
    for (const command of [
      ["hook", "add", "new", "PreToolUse", "--tool", "shell", "--", "/usr/bin/true"],
      ["hook", "remove", "old"],
    ]) {
      const refused = await world.fx(command);
      expect(refused.code).not.toBe(0);
      const text = `${refused.stdout}${refused.stderr}`;
      expect(text).toContain("old hook format");
      expect(text).toContain("The same hooks in the new format");
      expect(text).toContain('"id": "old"');
      expect(text).toContain('"tool": "shell"');
      expect(text).toContain('fx has no event "ConfigChange"');
      expect(readFileSync(world.ownFile).equals(before)).toBe(true);
    }
  }, 60_000);

  test("deep JSON values do not crash the hook commands", async () => {
    const world = makeWorld();
    world.writeOwn({
      hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: "/usr/bin/true" }] },
    });
    const deep = "[" .repeat(300) + "]".repeat(300);
    const tooDeep = `{"tool_input":${deep}}`;
    const refused = await world.fx(["hook", "test", "guard", "--input", tooDeep]);
    expect(refused.code).not.toBe(0);
    expect(`${refused.stdout}${refused.stderr}`).toContain("fx hook test: --input nests too deeply");
    const refusedJson = await world.fx(["hook", "test", "guard", "--input", tooDeep, "--json"]);
    expect(refusedJson.code).not.toBe(0);
    expect(JSON.parse(refusedJson.stdout)).toMatchObject({ kind: "hook_test", code: "HookInputTooDeep" });
    const atLimit = `{"tool_input":${"[".repeat(255)}${"]".repeat(255)}}`;
    const accepted = await world.fx(["hook", "test", "guard", "--input", atLimit, "--json"]);
    expect(accepted.code, accepted.stderr).toBe(0);
    expect(JSON.parse(accepted.stdout)).toMatchObject({ kind: "hook_test", decision: "none" });

    const deepSchema = `{"$schema":${deep},"hooks":{}}`;
    world.writeOwn(deepSchema);
    const before = readFileSync(world.ownFile);
    const refusedSchema = await world.fx(["hook", "add", "x", "Stop", "--", "/usr/bin/true"]);
    expect(refusedSchema.code).not.toBe(0);
    expect(readFileSync(world.ownFile).equals(before)).toBe(true);
    const limitSchema = `{"$schema":${"[".repeat(255)}${"]".repeat(255)},"hooks":{}}`;
    world.writeOwn(limitSchema);
    const added = await world.fx(["hook", "add", "x", "Stop", "--", "/usr/bin/true"]);
    expect(added.code, added.stderr).toBe(0);
    expect(readFileSync(world.ownFile, "utf8")).toContain("\"$schema\"");
  }, 60_000);

  test("untrust takes back trusted .mcp.json servers and keeps each server's own choice", async () => {
    const world = makeWorld();
    world.writeProject({
      hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: "/usr/bin/true" }] },
    });
    writeFileSync(
      join(world.workspace, ".mcp.json"),
      JSON.stringify({ mcpServers: { docs: { command: "/usr/bin/true" }, other: { command: "/usr/bin/true" } } }),
    );
    const settingsPath = join(world.home, ".fx", "settings.json");
    const settings = () => JSON.parse(readFileSync(settingsPath, "utf8"));
    const folderSettings = () => settings().workspaces?.[world.workspace] ?? {};

    const trusted = await world.fx(["hook", "trust"]);
    expect(trusted.code, trusted.stderr).toBe(0);
    expect(trusted.stdout).toContain("Trusted the servers in .mcp.json.");
    expect(trusted.stdout).toContain("Trusted this folder:");
    expect(trusted.stdout).toContain("guard  PreToolUse shell: /usr/bin/true");
    expect(statSync(world.trustFile).mode & 0o777).toBe(0o600);
    expect(folderSettings().enableAllProjectMcpServers).toBe(true);
    const again = await world.fx(["hook", "trust", "--json"]);
    expect(again.code, again.stderr).toBe(0);
    expect(JSON.parse(again.stdout)).toMatchObject({ kind: "hook_trust", trusted: [], folder: world.workspace, files: [] });

    const untrusted = await world.fx(["hook", "untrust"]);
    expect(untrusted.code, untrusted.stderr).toBe(0);
    expect(untrusted.stdout).toContain("Removed the trust of this folder: its hooks and the servers in .mcp.json.");
    expect(folderSettings().enableAllProjectMcpServers ?? false).toBe(false);
    const list = await world.fx(["hook", "list"]);
    expect(list.stdout).toMatch(/guard\s+PreToolUse\s+shell\s+waits for trust/);
    writeFileSync(
      settingsPath,
      JSON.stringify({ ...settings(), workspaces: { ...(settings().workspaces ?? {}), [world.workspace]: { disabledMcpjsonServers: ["other"] } } }),
    );
    expect((await world.fx(["hook", "trust"])).code).toBe(0);
    expect(folderSettings().disabledMcpjsonServers).toEqual(["other"]);
    expect((await world.fx(["hook", "untrust"])).code).toBe(0);
    expect(folderSettings().enableAllProjectMcpServers ?? false).toBe(false);
    expect(folderSettings().disabledMcpjsonServers).toEqual(["other"]);
    expect((await world.fx(["hook", "trust"])).code).toBe(0);
    const json = await world.fx(["hook", "untrust", "--json"]);
    expect(json.code, json.stderr).toBe(0);
    expect(JSON.parse(json.stdout)).toMatchObject({ kind: "hook_untrust", folder: world.workspace, removed: true, mcp: true });
    expect(folderSettings().enableAllProjectMcpServers ?? false).toBe(false);
  }, 60_000);

  test("an old trust file loads, keeps disabled hooks, and keeps old entries on save", async () => {
    const world = makeWorld();
    world.writeProject({
      hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: "/usr/bin/true" }] },
    });
    const oldEntry = { digest: "ab".repeat(32), label: "PreToolUse hook guard", identity: "" };
    writeFileSync(
      world.trustFile,
      JSON.stringify({ version: 1, trusted: [oldEntry], disabled: [{ workspace: world.workspace, id: "guard" }] }),
    );
    chmodSync(world.trustFile, 0o600);
    expect((await world.fx(["hook", "list"])).stdout).toMatch(/guard\s+PreToolUse\s+shell\s+disabled/);
    const trusted = await world.fx(["hook", "trust"]);
    expect(trusted.code, trusted.stderr).toBe(0);
    const saved = JSON.parse(readFileSync(world.trustFile, "utf8"));
    expect(saved.trusted).toEqual([oldEntry]);
    expect(saved.disabled).toEqual([{ workspace: world.workspace, id: "guard" }]);
    expect(saved.folders).toContain(world.workspace);
    expect((await world.fx(["hook", "list"])).stdout).toMatch(/guard\s+PreToolUse\s+shell\s+disabled/);
  }, 60_000);

  test("a disabled hook does not come back by rename or by trust again, and enable works", async () => {
    const world = makeWorld();
    const guard = { id: "guard", tool: "shell", command: "/usr/bin/true" };
    world.writeProject({ hooks: { PreToolUse: [guard] } });
    expect((await world.fx(["hook", "trust"])).code).toBe(0);
    const disabled = await world.fx(["hook", "disable", "guard", "--json"]);
    expect(disabled.code, disabled.stderr).toBe(0);
    expect(JSON.parse(disabled.stdout)).toMatchObject({ kind: "hook_state", id: "guard", disabled: true });
    expect((await world.fx(["hook", "list"])).stdout).toMatch(/guard\s+PreToolUse\s+shell\s+disabled/);
    expect((await world.fx(["hook", "trust"])).code).toBe(0);
    expect((await world.fx(["hook", "list"])).stdout).toMatch(/guard\s+PreToolUse\s+shell\s+disabled/);
    expect((await world.fx(["hook", "enable", "guard"])).code).toBe(0);
    expect((await world.fx(["hook", "list"])).stdout).toMatch(/guard\s+PreToolUse\s+shell\s+runs/);

    expect((await world.fx(["hook", "disable", "guard"])).code).toBe(0);
    world.writeProject({ hooks: { PreToolUse: [{ ...guard, id: "guard2" }] } });
    const listed = await world.fx(["hook", "list", "--json"]);
    expect(listed.code, listed.stderr).toBe(0);
    expect(JSON.parse(listed.stdout).hooks).toEqual([expect.objectContaining({ id: "guard2", state: "waiting" })]);
    const trusted = await world.fx(["hook", "trust", "--json"]);
    expect(trusted.code, trusted.stderr).toBe(0);
    const trustedDoc = JSON.parse(trusted.stdout);
    expect(trustedDoc.trusted).toEqual(["guard2"]);
    expect(trustedDoc.files[0].hooks[0].id).toBe("guard2");
    expect((await world.fx(["hook", "list"])).stdout).toMatch(/guard2\s+PreToolUse\s+shell\s+runs/);
  }, 60_000);

  test("own hook approval holds in every folder, and a schema edit does not stop it", async () => {
    const world = makeWorld();
    world.writeOwn({
      hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: "/usr/bin/true" }] },
    });
    expect((await world.fx(["hook", "list"])).stdout).toMatch(/guard\s+PreToolUse\s+shell\s+waits for trust/);
    expect((await world.fx(["hook", "trust"])).code).toBe(0);
    expect((await world.fx(["hook", "list"])).stdout).toMatch(/guard\s+PreToolUse\s+shell\s+runs/);
    const other = join(world.top, "other");
    mkdirSync(other, { recursive: true });
    const elsewhere = await runFx(["hook", "list"], {
      cwd: other,
      env: { HOME: world.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" },
      timeoutMs: 60_000,
    });
    expect(elsewhere.code, elsewhere.stderr).toBe(0);
    expect(elsewhere.stdout).toMatch(/guard\s+PreToolUse\s+shell\s+runs/);
    world.writeOwn(JSON.stringify({ $schema: "changed", hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: "/usr/bin/true" }] } }, null, 2));
    expect((await world.fx(["hook", "list"])).stdout).toMatch(/guard\s+PreToolUse\s+shell\s+runs/);
    world.writeOwn(JSON.stringify({ $schema: "changed", hooks: { Stop: [{ id: "guard", command: "/usr/bin/true" }] } }, null, 2));
    expect((await world.fx(["hook", "list"])).stdout).toMatch(/guard\s+Stop\s+-\s+changed/);
  }, 60_000);

  test("trust takes no hook id and no --all", async () => {
    const world = makeWorld();
    world.writeProject({
      hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: "/usr/bin/true" }] },
    });
    const byId = await world.fx(["hook", "trust", "guard"]);
    expect(byId.code).not.toBe(0);
    expect(byId.stderr).toContain("trust takes no hook ID: it trusts every hook in this folder");
    const all = await world.fx(["hook", "trust", "--all"]);
    expect(all.code).not.toBe(0);
    expect(existsSync(world.trustFile)).toBe(false);
  }, 60_000);

  test("a Stop hook that continues shows in test and in the log", async () => {
    const world = makeWorld();
    world.writeOwn({
      hooks: {
        Stop: [{ id: "tests", command: "/bin/sh", args: ["-c", `printf '{"decision":"continue","reason":"run the tests"}'`] }],
      },
    });
    expect((await world.fx(["hook", "trust"])).code).toBe(0);
    const stopInput = JSON.stringify({ last_assistant_message: "Done." });
    const text = await world.fx(["hook", "test", "tests", "--input", stopInput]);
    expect(text.code, text.stderr).toBe(0);
    expect(text.stdout).toContain("tests: continue");
    expect(text.stdout).toContain("run the tests");
    const asJson = await world.fx(["hook", "test", "tests", "--input", stopInput, "--json"]);
    expect(asJson.code, asJson.stderr).toBe(0);
    expect(JSON.parse(asJson.stdout)).toMatchObject({ kind: "hook_test", decision: "continue" });
    const log = await world.fx(["hook", "log"]);
    expect(log.code, log.stderr).toBe(0);
    expect(log.stdout).toMatch(/Stop\s+-\s+1\s+continue\s+tests/);
  }, 60_000);

  test("a trust file that others can write stops every hook", async () => {
    const world = makeWorld();
    world.writeOwn({
      hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: "/usr/bin/true" }] },
    });
    expect((await world.fx(["hook", "trust"])).code).toBe(0);
    chmodSync(world.trustFile, 0o664);
    const listed = await world.fx(["hook", "list", "--json"]);
    expect(listed.code, listed.stderr).toBe(0);
    const doc = JSON.parse(listed.stdout);
    expect(doc.trust_refused).toBe(true);
    expect(doc.problems.length).toBeGreaterThan(0);
    const tested = await world.fx(["hook", "test", "guard", "--input", "{}"]);
    expect(tested.code).not.toBe(0);
    expect(`${tested.stdout}${tested.stderr}`).toContain("hooks-trust.json");
    expect(`${tested.stdout}${tested.stderr}`).toContain("other users can write");
    const trust = await world.fx(["hook", "trust", "--json"]);
    expect(trust.code, trust.stderr).toBe(0);
    expect(JSON.parse(trust.stdout)).toMatchObject({ kind: "hook_trust", trusted: ["guard"] });
    const backups = readdirSync(join(world.home, ".fx")).filter((name) => name.startsWith("hooks-trust.json.damaged"));
    expect(backups.length).toBeGreaterThan(0);
    expect((await world.fx(["hook", "list"])).stdout).toMatch(/guard\s+PreToolUse\s+shell\s+runs/);
  }, 60_000);

  test("a hook file that is a loop of links is a problem in text and JSON", async () => {
    const world = makeWorld();
    if (existsSync(world.projectFile)) unlinkSync(world.projectFile);
    symlinkSync("hooks.json", world.projectFile);
    const listed = await world.fx(["hook", "list", "--json"]);
    expect(listed.code, listed.stderr).toBe(0);
    const doc = JSON.parse(listed.stdout);
    expect(doc.problems).toHaveLength(1);
    expect(doc.problems[0].file.endsWith(join(".fx", "hooks.json"))).toBe(true);
    expect(doc.problems[0].message).not.toContain("SymLinkLoop");
    const text = await world.fx(["hook", "list"]);
    expect(text.code, text.stderr).toBe(0);
    expect(text.stdout).toContain("hooks.json");
    expect(`${text.stdout}${text.stderr}`).not.toContain("SymLinkLoop");
  }, 60_000);

  test("a hook whose program does not exist says why in test output", async () => {
    const world = makeWorld();
    world.writeOwn({
      hooks: {
        PreToolUse: [{ id: "missingbin", tool: "shell", command: "/nonexistent/fx-hook-bin", if_broken: "block" }],
      },
    });
    const ran = await world.fx(["hook", "test", "missingbin", "--input", "{}"]);
    expect(ran.code, ran.stderr).toBe(0);
    expect(`${ran.stdout}${ran.stderr}`).toContain("/nonexistent/fx-hook-bin");
    expect(`${ran.stdout}${ran.stderr}`).not.toContain("FileNotFound");
    const json = await world.fx(["hook", "test", "missingbin", "--input", "{}", "--json"]);
    expect(json.code, json.stderr).toBe(0);
    expect(JSON.parse(json.stdout)).toMatchObject({ kind: "hook_test", id: "missingbin", decision: "broken" });
  }, 60_000);

  test("fx hook --help lists every subcommand", async () => {
    const world = makeWorld();
    const help = await world.fx(["hook", "--help"]);
    expect(help.code, help.stderr).toBe(0);
    for (const text of [
      "add ID EVENT",
      "remove ID",
      "list",
      "show ID",
      "trust",
      "untrust",
      "enable ID",
      "disable ID",
      "test ID",
      "log",
      "List the hooks for this workspace and whether each runs",
      "Run one hook on a sample input and show what it answered; the hook command really runs",
    ]) {
      expect(help.stdout).toContain(text);
    }
    expect(help.stdout).toContain("A folder's trust covers the scripts its hooks run: a changed script runs without asking again.");
    const alias = await world.fx(["hooks", "--help"]);
    expect(alias.code, alias.stderr).toBe(0);
    expect(alias.stdout).toBe(help.stdout);
  }, 60_000);

  test("log --limit keeps only the newest runs", async () => {
    const world = makeWorld();
    world.writeOwn({
      hooks: {
        PreToolUse: [{
          id: "guard",
          tool: "shell",
          command: "/bin/sh",
          args: ["-c", `printf '{"decision":"deny","reason":"no"}'`],
        }],
      },
    });
    for (let run = 0; run < 2; run++) {
      expect((await world.fx(["hook", "test", "guard", "--input", "{}"])).code).toBe(0);
    }
    const log = await world.fx(["hook", "log", "--json"]);
    expect(log.code, log.stderr).toBe(0);
    const doc = JSON.parse(log.stdout);
    expect(doc.kind).toBe("hook_log");
    expect(doc.entries).toHaveLength(2);
    for (const entry of doc.entries) {
      expect(entry).toMatchObject({ event: "PreToolUse", ran: 1, decision: "deny", decided_by: "guard" });
    }
    const limited = await world.fx(["hook", "log", "--limit", "1", "--json"]);
    expect(limited.code, limited.stderr).toBe(0);
    expect(JSON.parse(limited.stdout).entries).toHaveLength(1);
    const badLimit = await world.fx(["hook", "log", "--limit", "0"]);
    expect(badLimit.code).not.toBe(0);
    expect(badLimit.stderr).toContain("--limit must be a positive whole number");
  }, 60_000);

  test("a valid hook file still loads when the other file is not valid JSON", async () => {
    const world = makeWorld();
    world.writeOwn({
      hooks: { PreToolUse: [{ id: "p1", tool: "shell", command: "/usr/bin/true" }] },
    });
    writeFileSync(world.projectFile, "{not json");
    const listed = await world.fx(["hook", "list", "--json"]);
    expect(listed.code, listed.stderr).toBe(0);
    const doc = JSON.parse(listed.stdout);
    expect(doc.hooks.map((entry: { id: string }) => entry.id)).toEqual(["p1"]);
    expect(doc.problems).toHaveLength(1);
    expect(doc.problems[0].file.endsWith(join(".fx", "hooks.json"))).toBe(true);
    expect(doc.problems[0].message).toContain("not valid JSON");
  }, 60_000);

  test("fx hook test inside fx's own agent refuses an untrusted hook and runs it for a person", async () => {
    const world = makeWorld();
    world.writeProject({
      hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: "/usr/bin/true" }] },
    });
    const agent = await world.fx(["hook", "test", "guard", "--input", "{}", "--json"], { AI_AGENT: "fx" });
    expect(agent.code).not.toBe(0);
    expect(`${agent.stdout}${agent.stderr}`).toContain("waits for trust");
    const person = await world.fx(["hook", "test", "guard", "--input", "{}", "--json"]);
    expect(person.code, person.stderr).toBe(0);
    expect(JSON.parse(person.stdout)).toMatchObject({ kind: "hook_test", id: "guard", decision: "none" });
    expect((await world.fx(["hook", "trust"])).code).toBe(0);
    const trustedAgent = await world.fx(["hook", "test", "guard", "--input", "{}", "--json"], { AI_AGENT: "fx" });
    expect(trustedAgent.code, trustedAgent.stderr).toBe(0);
    expect(JSON.parse(trustedAgent.stdout)).toMatchObject({ kind: "hook_test", id: "guard", decision: "none" });
  }, 60_000);

  test("trust and untrust name the settings file or lock when saving fails", async () => {
    // Settings file is not a regular file.
    {
      const world = makeWorld();
      world.writeProject("{}");
      writeFileSync(join(world.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { docs: { command: "/usr/bin/true" } } }));
      const settingsPath = join(world.home, ".fx", "settings.json");
      unlinkSync(settingsPath);
      mkdirSync(settingsPath);
      for (const verb of ["trust", "untrust"]) {
        const result = await world.fx(["hook", verb]);
        expect(result.code).not.toBe(0);
        expect(`${result.stdout}${result.stderr}`).toContain(settingsPath);
        const json = await world.fx(["hook", verb, "--json"]);
        expect(json.code).not.toBe(0);
        expect(JSON.parse(json.stdout)).toMatchObject({ kind: `hook_${verb}`, code: verb === "trust" ? "McpTrustNotSaved" : "McpUntrustNotSaved" });
      }
    }
    // Settings lock is a folder.
    {
      const world = makeWorld();
      world.writeProject("{}");
      writeFileSync(join(world.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { docs: { command: "/usr/bin/true" } } }));
      const lock = join(world.home, ".fx", "settings.lock");
      mkdirSync(lock);
      for (const verb of ["trust", "untrust"]) {
        const result = await world.fx(["hook", verb]);
        expect(result.code).not.toBe(0);
        expect(`${result.stdout}${result.stderr}`).toContain(lock);
      }
    }
  }, 60_000);

  test("project hook links outside the project are refused and change nothing", async () => {
    const world = makeWorld();
    const hookText = JSON.stringify({ hooks: { PreToolUse: [{ id: "keep", tool: "shell", command: "/usr/bin/true" }] } });
    const outside = join(world.top, "outside");
    mkdirSync(outside, { recursive: true });
    const outsideFile = join(outside, "hooks.json");
    writeFileSync(outsideFile, hookText);
    symlinkSync(outsideFile, world.projectFile);
    const before = readFileSync(outsideFile);
    const added = await world.fx(["hook", "add", "escape", "PreToolUse", "--project", "--tool", "shell", "--", "/usr/bin/true"]);
    expect(added.code).not.toBe(0);
    const addText = added.stdout + added.stderr;
    expect(addText).toContain(".fx/hooks.json");
    expect(addText.toLowerCase()).toContain("outside");
    expect(addText.toLowerCase()).toContain("project");
    expect(readFileSync(outsideFile).equals(before)).toBe(true);
    expect(lstatSync(world.projectFile).isSymbolicLink()).toBe(true);
    expect(readdirSync(outside)).toEqual(["hooks.json"]);

    const removed = await world.fx(["hook", "remove", "keep"]);
    expect(removed.code).not.toBe(0);
    expect((removed.stdout + removed.stderr).toLowerCase()).toContain("outside");
    expect(readFileSync(outsideFile).equals(before)).toBe(true);
    expect(lstatSync(world.projectFile).isSymbolicLink()).toBe(true);
    expect(readdirSync(outside)).toEqual(["hooks.json"]);

    const project = join(world.top, "project");
    mkdirSync(project);
    const outsideFx = join(world.top, "outside-fx");
    mkdirSync(outsideFx);
    const linkedHooks = join(outsideFx, "hooks.json");
    writeFileSync(linkedHooks, hookText);
    symlinkSync(outsideFx, join(project, ".fx"));
    const runProject = (args: string[]) => runFx(args, {
      cwd: project,
      env: { HOME: world.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" },
      timeoutMs: 60_000,
    });
    const addedFolder = await runProject(["hook", "add", "escape", "PreToolUse", "--project", "--tool", "shell", "--", "/usr/bin/true"]);
    expect(addedFolder.code).not.toBe(0);
    expect((addedFolder.stdout + addedFolder.stderr).toLowerCase()).toContain("outside");
    expect(readFileSync(linkedHooks).equals(before)).toBe(true);
    expect(readdirSync(outsideFx)).toEqual(["hooks.json"]);
    const removedFolder = await runProject(["hook", "remove", "keep"]);
    expect(removedFolder.code).not.toBe(0);
    expect((removedFolder.stdout + removedFolder.stderr).toLowerCase()).toContain("outside");
    expect(readFileSync(linkedHooks).equals(before)).toBe(true);
    expect(readdirSync(outsideFx)).toEqual(["hooks.json"]);

    const emptyProject = join(world.top, "empty-project");
    mkdirSync(emptyProject);
    const emptyFx = join(world.top, "empty-outside-fx");
    mkdirSync(emptyFx);
    symlinkSync(emptyFx, join(emptyProject, ".fx"));
    const addedEmpty = await runFx(["hook", "add", "escape", "PreToolUse", "--project", "--tool", "shell", "--", "/usr/bin/true"], {
      cwd: emptyProject,
      env: { HOME: world.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" },
      timeoutMs: 60_000,
    });
    expect(addedEmpty.code).not.toBe(0);
    expect((addedEmpty.stdout + addedEmpty.stderr).toLowerCase()).toContain("outside");
    expect(readdirSync(emptyFx)).toEqual([]);

    const insideFile = join(world.workspace, ".fx", "real-hooks.json");
    writeFileSync(insideFile, hookText);
    unlinkSync(world.projectFile);
    symlinkSync("real-hooks.json", world.projectFile);
    const insideAdd = await world.fx(["hook", "add", "inside", "PreToolUse", "--project", "--tool", "shell", "--", "/usr/bin/true"]);
    expect(insideAdd.code, insideAdd.stderr).toBe(0);
    expect(lstatSync(world.projectFile).isSymbolicLink()).toBe(true);
    let ids = JSON.parse(readFileSync(insideFile, "utf8")).hooks.PreToolUse.map((hook: { id: string }) => hook.id);
    expect(ids).toEqual(["keep", "inside"]);
    const insideRemove = await world.fx(["hook", "remove", "keep"]);
    expect(insideRemove.code, insideRemove.stderr).toBe(0);
    expect(lstatSync(world.projectFile).isSymbolicLink()).toBe(true);
    ids = JSON.parse(readFileSync(insideFile, "utf8")).hooks.PreToolUse.map((hook: { id: string }) => hook.id);
    expect(ids).toEqual(["inside"]);
  }, 60_000);

  test("a planted temp link is replaced and never followed", async () => {
    const world = makeWorld();
    world.writeOwn({ hooks: { PreToolUse: [{ id: "keep", tool: "shell", command: "/usr/bin/true" }] } });
    const victim = join(world.top, "victim");
    writeFileSync(victim, "do not touch");
    const tempPath = join(world.home, ".fx", "hooks.json.tmp");
    symlinkSync(victim, tempPath);
    const added = await world.fx(["hook", "add", "added", "PreToolUse", "--tool", "shell", "--", "/usr/bin/true"]);
    expect(added.code, added.stderr).toBe(0);
    expect(readFileSync(victim, "utf8")).toBe("do not touch");
    expect(existsSync(tempPath)).toBe(false);
    expect(lstatSync(world.ownFile).isSymbolicLink()).toBe(false);
    const ids = JSON.parse(readFileSync(world.ownFile, "utf8")).hooks.PreToolUse.map((hook: { id: string }) => hook.id);
    expect(ids).toEqual(["keep", "added"]);
  }, 60_000);

  test("a planted temp folder stops add and changes nothing", async () => {
    const world = makeWorld();
    world.writeOwn({ hooks: { PreToolUse: [{ id: "keep", tool: "shell", command: "/usr/bin/true" }] } });
    const tempPath = join(world.home, ".fx", "hooks.json.tmp");
    mkdirSync(tempPath);
    const sentinel = join(tempPath, "sentinel");
    writeFileSync(sentinel, "keep folder");
    const before = readFileSync(world.ownFile);
    const added = await world.fx(["hook", "add", "added", "PreToolUse", "--tool", "shell", "--", "/usr/bin/true"]);
    expect(added.code).not.toBe(0);
    const text = added.stdout + added.stderr;
    expect(text).toContain("hooks.json");
    expect(text).not.toContain("PathAlreadyExists");
    expect(readFileSync(world.ownFile).equals(before)).toBe(true);
    expect(lstatSync(tempPath).isDirectory()).toBe(true);
    expect(readFileSync(sentinel, "utf8")).toBe("keep folder");
  }, 60_000);

  test("20 random kill -9 runs leave at most one temp file and lose no hook", async () => {
    const world = makeWorld();
    const hooks = Array.from({ length: 140 }, (_, i) => ({ id: `keep-${i}`, tool: "shell", command: "/usr/bin/true", args: ["x".repeat(3000)] }));
    world.writeOwn({ hooks: { PreToolUse: hooks } });
    const idsNow = () => JSON.parse(readFileSync(world.ownFile, "utf8")).hooks.PreToolUse.map((hook: { id: string }) => hook.id) as string[];
    const temps = () => readdirSync(join(world.home, ".fx")).filter((name) => name.startsWith("hooks.json.tmp"));
    let known = idsNow();
    for (let round = 0; round < 20; round++) {
      const child = spawnFx(["hook", "add", `add-${round}`, "PreToolUse", "--tool", "shell", "--", "/usr/bin/true"], {
        cwd: world.workspace,
        env: { HOME: world.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0", NO_COLOR: "1" },
        stdio: ["ignore", "ignore", "ignore"],
      });
      const exited = childExited(child);
      await Bun.sleep(round % 12);
      if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
      await exited;
      expect(temps().length, `round ${round}`).toBeLessThanOrEqual(1);
      const after = idsNow();
      for (const id of known) expect(after, `round ${round}`).toContain(id);
      known = after;
    }
    const added = await world.fx(["hook", "add", "final", "PreToolUse", "--tool", "shell", "--", "/usr/bin/true"]);
    expect(added.code, added.stderr).toBe(0);
    expect(temps()).toEqual([]);
    const after = idsNow();
    for (const id of known) expect(after).toContain(id);
    expect(after).toContain("final");
  }, 120_000);

  test("20 rounds of add, remove, disable, and trust at once lose nothing", async () => {
    for (let round = 0; round < 20; round++) {
      const world = makeWorld();
      world.writeOwn({
        hooks: {
          PreToolUse: [
            { id: "old", tool: "shell", command: "/usr/bin/true" },
            { id: "keep", tool: "shell", command: "/usr/bin/true" },
          ],
        },
      });
      const initial = await world.fx(["hook", "trust"]);
      expect(initial.code, initial.stderr).toBe(0);
      const results = await Promise.all([
        world.fx(["hook", "add", "new", "PreToolUse", "--tool", "shell", "--", "/usr/bin/true"]),
        world.fx(["hook", "remove", "old"]),
        world.fx(["hook", "disable", "keep"]),
        world.fx(["hook", "trust"]),
      ]);
      for (const [index, result] of results.entries()) {
        expect(result.code, `round ${round} command ${index}: ${result.stderr}`).toBe(0);
      }
      const doc = JSON.parse(readFileSync(world.ownFile, "utf8"));
      const ids = doc.hooks.PreToolUse.map((hook: { id: string }) => hook.id);
      expect(ids, `round ${round}`).toEqual(["keep", "new"]);
      const trust = JSON.parse(readFileSync(world.trustFile, "utf8"));
      const disabled = (trust.disabled as { workspace: string; id: string }[]).map((entry) => entry.id);
      expect(disabled, `round ${round}`).toContain("keep");
      const shown = await world.fx(["hook", "show", "new"]);
      expect(shown.code, `round ${round}: ${shown.stderr}`).toBe(0);
    }
  }, 180_000);

  test("a linked folder and its real folder trust the same hooks", async () => {
    const world = makeWorld();
    world.writeProject({
      hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: "/usr/bin/true" }] },
    });
    const link = join(world.top, "linked-workspace");
    symlinkSync(world.workspace, link);
    const viaLink = await runFx(["hook", "trust"], {
      cwd: link,
      env: { HOME: world.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" },
      timeoutMs: 60_000,
    });
    expect(viaLink.code, viaLink.stderr).toBe(0);
    const realList = await world.fx(["hook", "list"]);
    expect(realList.code, realList.stderr).toBe(0);
    expect(realList.stdout).toMatch(/guard\s+PreToolUse\s+shell\s+runs\s+\.fx\/hooks\.json/);

    expect((await world.fx(["hook", "untrust"])).code).toBe(0);
    const untrustedList = await world.fx(["hook", "list"]);
    expect(untrustedList.code, untrustedList.stderr).toBe(0);
    expect(untrustedList.stdout).toMatch(/guard\s+PreToolUse\s+shell\s+waits for trust/);
    const realTrust = await world.fx(["hook", "trust"]);
    expect(realTrust.code, realTrust.stderr).toBe(0);
    const linkList = await runFx(["hook", "list"], {
      cwd: link,
      env: { HOME: world.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" },
      timeoutMs: 60_000,
    });
    expect(linkList.code, linkList.stderr).toBe(0);
    expect(linkList.stdout).toMatch(/guard\s+PreToolUse\s+shell\s+runs\s+\.fx\/hooks\.json/);
  }, 60_000);

  test("fx's own agent cannot change hooks or trust through any changing verb", async () => {
    const world = makeWorld();
    world.writeOwn({
      hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: "/usr/bin/true" }] },
    });
    world.writeProject({
      hooks: { PreToolUse: [{ id: "proj", tool: "shell", command: "/usr/bin/true" }] },
    });
    expect((await world.fx(["hook", "trust"])).code).toBe(0);
    const files = [world.ownFile, world.projectFile, world.trustFile];
    const commands = [
      ["hook", "add", "added", "PreToolUse", "--tool", "shell", "--", "/usr/bin/true"],
      ["hook", "remove", "guard"],
      ["hook", "trust"],
      ["hook", "untrust"],
      ["hook", "enable", "guard"],
      ["hook", "disable", "guard"],
    ];
    for (const command of commands) {
      const before = files.map((file) => readFileSync(file));
      const refused = await world.fx(command, { AI_AGENT: "fx" });
      expect(refused.code, `${command.join(" ")}: ${refused.stdout}${refused.stderr}`).not.toBe(0);
      expect(`${refused.stdout}${refused.stderr}`).toContain("needs a person");
      files.forEach((file, index) => expect(readFileSync(file).equals(before[index])).toBe(true));
    }
    const disabled = await world.fx(["hook", "disable", "guard"]);
    expect(disabled.code, disabled.stderr).toBe(0);
    const beforeEnable = readFileSync(world.trustFile);
    const refusedEnable = await world.fx(["hook", "enable", "guard"], { AI_AGENT: "fx" });
    expect(refusedEnable.code).not.toBe(0);
    expect(`${refusedEnable.stdout}${refusedEnable.stderr}`).toContain("needs a person");
    expect(readFileSync(world.trustFile).equals(beforeEnable)).toBe(true);
    expect((await world.fx(["hook", "list"])).stdout).toMatch(/guard\s+PreToolUse\s+shell\s+disabled/);
    const enabled = await world.fx(["hook", "enable", "guard"]);
    expect(enabled.code, enabled.stderr).toBe(0);
    expect((await world.fx(["hook", "list"])).stdout).toMatch(/guard\s+PreToolUse\s+shell\s+runs/);
  }, 60_000);

  test("fx hook add trusts only the own hook and never the folder or its servers", async () => {
    const world = makeWorld();
    writeFileSync(
      join(world.workspace, ".mcp.json"),
      JSON.stringify({ mcpServers: { demo: { command: "/usr/bin/true" } } }),
    );
    const added = await world.fx([
      "hook",
      "add",
      "no-rm",
      "PreToolUse",
      "--tool",
      "shell",
      "--",
      "/usr/bin/true",
    ]);
    expect(added.code, added.stderr).toBe(0);
    const list = await world.fx(["hook", "list"]);
    expect(list.code, list.stderr).toBe(0);
    expect(list.stdout).toMatch(/no-rm\s+PreToolUse\s+shell\s+runs/);
    const trust = JSON.parse(readFileSync(world.trustFile, "utf8"));
    expect(trust.folders.map((entry: { workspace: string }) => entry.workspace)).not.toContain(world.workspace);
    const settingsPath = join(world.home, ".fx", "settings.json");
    const settings = readFileSync(settingsPath, "utf8");
    expect(settings).not.toContain("enableAllProjectMcpServers");
    expect(settings).not.toContain("enabledMcpjsonServers");

    const inHome = await runFx(["hook", "add", "home-hook", "Stop", "--", "/usr/bin/true"], {
      cwd: world.home,
      env: { HOME: world.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" },
      timeoutMs: 60_000,
    });
    expect(inHome.code, inHome.stderr).toBe(0);
    const afterTrust = JSON.parse(readFileSync(world.trustFile, "utf8"));
    const folders = afterTrust.folders.map((entry: { workspace: string }) => entry.workspace);
    expect(folders).not.toContain(world.workspace);
    expect(folders).not.toContain(world.home);
    expect(readFileSync(settingsPath, "utf8")).not.toContain("enableAllProjectMcpServers");
  }, 60_000);

  test("two concurrent disables keep both changes ten times", async () => {
    for (let round = 0; round < 10; round++) {
      const world = makeWorld();
      world.writeProject({
        hooks: {
          PreToolUse: [
            { id: "a", tool: "shell", command: "/usr/bin/true" },
            { id: "b", tool: "shell", command: "/usr/bin/true" },
          ],
        },
      });
      expect((await world.fx(["hook", "trust"])).code).toBe(0);
      const [disableA, disableB] = await Promise.all([
        world.fx(["hook", "disable", "a"]),
        world.fx(["hook", "disable", "b"]),
      ]);
      expect(disableA.code, `round ${round}: ${disableA.stderr}`).toBe(0);
      expect(disableB.code, `round ${round}: ${disableB.stderr}`).toBe(0);
      const trust = JSON.parse(readFileSync(world.trustFile, "utf8"));
      const disabled = (trust.disabled as { workspace: string; id: string }[])
        .filter((entry) => entry.workspace === world.workspace)
        .map((entry) => entry.id);
      expect(disabled, `round ${round}`).toEqual(expect.arrayContaining(["a", "b"]));
    }
  }, 60_000);

  test("control characters cannot change the screen in list, show, test, or log", async () => {
    const world = makeWorld();
    const guard = world.answers("guard", { decision: "deny", reason: "\x1b[31mrm\x1b[0m" });
    world.writeOwn({
      hooks: {
        PreToolUse: [
          { id: "guard", tool: "shell", command: guard },
          { id: "bad-show", tool: "sh\x1b[31mell", command: "./\x1b[31mcmd", args: ["a\x1b[32mb"] },
        ],
      },
    });
    expect((await world.fx(["hook", "trust"])).code).toBe(0);

    const list = await world.fx(["hook", "list"]);
    expect(list.code, list.stderr).toBe(0);
    expect(printRawEscape(list.stdout)).toBe(false);

    const show = await world.fx(["hook", "show", "bad-show"]);
    expect(show.code, show.stderr).toBe(0);
    expect(printRawEscape(show.stdout)).toBe(false);
    expect(show.stdout).toContain("\\x1b");

    const tested = await world.fx(["hook", "test", "guard", "--input", '{"command":"rm"}']);
    expect(tested.code, tested.stderr).toBe(0);
    expect(printRawEscape(tested.stdout)).toBe(false);
    expect(tested.stdout).toContain("\\x1b");

    const logDir = join(world.home, ".fx", "logs");
    mkdirSync(logDir, { recursive: true });
    const logPath = join(logDir, "hook-runs.jsonl");
    writeFileSync(
      logPath,
      [
        JSON.stringify({ time_ms: 1, event: "PreToolUse", hook: "old", decision: "allow", duration_ms: 2 }),
        "not a log line",
        JSON.stringify({
          time_ms: 2,
          event: "Stop\x1b[31m",
          hook: "hook\x1b[31m",
          decision: "deny\x1b[31m",
          duration_ms: 1,
        }),
      ].join("\n") + "\n",
    );
    const log = await world.fx(["hook", "log"]);
    expect(log.code, log.stderr).toBe(0);
    expect(printRawEscape(log.stdout)).toBe(false);
    expect(log.stdout).toContain("\\x1b");
    expect(log.stdout).toContain("could not be read");

    const evil = join(world.top, "evil\x1b[31mfolder");
    mkdirSync(join(evil, ".fx"), { recursive: true });
    writeFileSync(
      join(evil, ".fx", "hooks.json"),
      JSON.stringify({ hooks: { Stop: [{ id: "s", command: "/usr/bin/true" }] } }),
    );
    const trustEvil = await runFx(["hook", "trust"], {
      cwd: evil,
      env: { HOME: world.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" },
      timeoutMs: 60_000,
    });
    expect(trustEvil.code, trustEvil.stderr).toBe(0);
    expect(printRawEscape(trustEvil.stdout)).toBe(false);
  }, 60_000);

  for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"] as const) {
    test(`${signal} to fx hook test ends fx and every process of the hook`, async () => {
      const { child, exited, hookGone, pid } = await startBeatingHook(makeWorld(), false);
      try {
        expect(processGroupAlive(pid)).toBe(true);
        child.kill(signal);
        expect(await exited).toBe(true);
        expect(await hookGone).toBe(true);
      } finally {
        if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
      }
    }, 60_000);
  }

  test("a SIGINT that fx starts ignored leaves the hook running, and SIGTERM then ends both", async () => {
    const world = makeWorld();
    const { child, exited, hookGone, beats, pid } = await startBeatingHook(world, true);
    try {
      const before = beats();
      child.kill("SIGINT");
      await untilChange(world.workspace, () => beats() >= before + 3);
      expect(child.exitCode).toBeNull();
      expect(child.signalCode).toBeNull();
      expect(processGroupAlive(pid)).toBe(true);
      child.kill("SIGTERM");
      expect(await exited).toBe(true);
      expect(await hookGone).toBe(true);
    } finally {
      if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
    }
  }, 60_000);

  test("log and disable say in words what is wrong with their file, also in JSON", async () => {
    const world = makeWorld();
    world.writeOwn({ hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: "true" }] } });
    mkdirSync(join(world.home, ".fx", "logs", "hook-runs.jsonl"), { recursive: true });
    mkdirSync(join(world.home, ".fx", "hooks-trust.json.lock"));
    for (const [args, kind] of [[["hook", "log"], "hook_log"], [["hook", "disable", "guard"], "hook_state"]] as const) {
      const text = await world.fx([...args]);
      expect(text.code, args.join(" ")).toBe(1);
      expect(text.stderr.trim().length, args.join(" ")).toBeGreaterThan(20);
      expect(text.stderr, "an error name is not words").not.toMatch(/\b[A-Z][a-z]+[A-Z][A-Za-z]+\b/);
      const json = await world.fx([...args, "--json"]);
      expect(json.code, args.join(" ")).toBe(1);
      expect(JSON.parse(json.stdout)).toMatchObject({ kind, error: text.stderr.trim() });
    }
  }, 60_000);
});


test("[E11] a trusted hook runs and fx ask finishes when the run log is a FIFO", async () => {
  const world = makeWorld();
  const context = "FIFO-CONTEXT";
  world.writeOwn({ hooks: { UserPromptSubmit: [{ id: "ctx", command: world.answers("ctx", { additional_context: context }) }] } });
  await world.trust();
  const logs = join(world.home, ".fx", "logs");
  mkdirSync(logs, { recursive: true });
  const log = join(logs, "hook-runs.jsonl");
  makeFifo(log);
  const first = await world.ask("Say hello.", [fakeGatewayFinalText("hello")]);
  expect(first.code, first.stderr).toBe(0);
  expect(first.bodies[0]).toContain(context);
  expect(statSync(log).isFIFO()).toBe(true);
  const second = await world.ask("Say hello again.", [fakeGatewayFinalText("again")]);
  expect(second.code, second.stderr).toBe(0);
  expect(second.bodies[0]).toContain(context);
}, HOOK_TIMEOUT);

test("[E11] no hook run writes no run log line", async () => {
  const world = makeWorld();
  world.writeOwn({ hooks: { PreToolUse: [{ id: "never", tool: "shell", command: world.script("never", "exit 0") }] } });
  await world.trust();
  const turn = await world.ask("Say hello.", [fakeGatewayFinalText("hello")]);
  expect(turn.code, turn.stderr).toBe(0);
  expect(existsSync(join(world.home, ".fx", "logs", "hook-runs.jsonl"))).toBe(false);
}, HOOK_TIMEOUT);

test("[E11] a regular run log takes appended lines in order", async () => {
  const world = makeWorld();
  world.writeOwn({ hooks: { PreToolUse: [
    { id: "first", tool: "shell", command: world.script("first", "exit 0") },
    { id: "second", tool: "shell", command: world.script("second", "exit 0") },
  ] } });
  await world.trust();
  for (const id of ["first", "second"]) {
    const tested = await world.fx(["hook", "test", id, "--input", "{}"]);
    expect(tested.code, tested.stderr).toBe(0);
  }
  const log = await world.fx(["hook", "log", "--json"]);
  expect(log.code, log.stderr).toBe(0);
  const entries = (JSON.parse(log.stdout) as { entries: Array<{ hook?: string; decided_by?: string }> }).entries;
  const names = entries.slice(-2).map((entry) => entry.hook ?? entry.decided_by);
  expect(names).toEqual(["first", "second"]);
}, HOOK_TIMEOUT);
