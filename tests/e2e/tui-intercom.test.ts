// Intercom in the terminal UI. `experimental.intercom` is a personal profile
// switch, off by default, that each fx reads when it launches. These tests pin
// which settings turn it on, and that an fx with it off keeps its file picker,
// `/agents`, and resume, and shows nothing of Intercom: no command, help,
// tool, or instructions. Later Intercom work adds its own cases here, each
// with the switch off as well as on.
import { expect, test } from "bun:test";
import { mkdirSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, runFx } from "../evals/eval-helpers";
import { Profile } from "./shell-sessions";
import { tmuxAvailable } from "./tmux-helpers";

const TIMEOUT = 60_000;
const KEY = "experimental.intercom";

/// What the setting resolves to with `profile` as `~/.fx/settings.json`
/// (null: no file) and `project` as the workspace's `.fx.json`. `fx config
/// get` reads the same resolved settings a launch reads. `{workspace}` in
/// `profile` stands for the workspace's path.
async function resolved(profile: string | null, project: string | null = null, args: string[] = []) {
  const root = realpathSync(createIsolatedTestHome());
  try {
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    mkdirSync(workspace);
    if (profile !== null) {
      writeFileSync(join(home, ".fx", "settings.json"), profile.replaceAll("{workspace}", JSON.stringify(workspace).slice(1, -1)), { mode: 0o600 });
    }
    if (project !== null) writeFileSync(join(workspace, ".fx.json"), project);
    const get = await runFx(["config", "get", ...args, KEY], {
      cwd: workspace,
      env: { HOME: home, AI_GATEWAY_API_KEY: "", VERCEL_OIDC_TOKEN: "", FX_DISABLE_KEYCHAIN: "1" },
    });
    return { code: get.code, stdout: get.stdout, stderr: get.stderr };
  } finally {
    cleanupIsolatedTestHome(root);
  }
}

test("experimental.intercom is on only when the profile's own settings.json holds the JSON boolean true", async () => {
  const on = { code: 0, stdout: "true\n", stderr: "" };
  const off = { code: 0, stdout: "false\n", stderr: "" };
  expect(await resolved(null)).toEqual(off);
  expect(await resolved("{}")).toEqual(off);
  expect(await resolved('{"experimental":{"intercom":false}}')).toEqual(off);
  expect(await resolved('{"experimental":{"intercom":true}}')).toEqual(on);

  // A value that is not a boolean is ignored alone: the switch stays off, the
  // rest of the profile loads, and fx names the value
  // (tests/tla/intercom/IntercomSwitch.tla InvalidValueStillStarts).
  for (const [bad, shown] of [['"true"', '"true"'], ["1", "1"], ["null", "null"], ['"\\u001b[31m"', '"\\u001b[31m"']]) {
    expect(await resolved(`{"theme":"light","experimental":{"intercom":${bad}}}`)).toEqual({
      ...off,
      stderr: `fx: ~/.fx/settings.json: experimental.intercom is ignored, since ${shown} isn't true or false, so Intercom stays off; other settings still load\n`,
    });
  }
  // An experimental group that is not an object still makes fx ignore the
  // file, as for every switch. A file that is not JSON at all is covered by
  // the loader's own test, since `fx config` refuses to read it.
  expect(await resolved('{"experimental":true}')).toEqual({ ...off, stderr: "fx: ~/.fx/settings.json is ignored: fx can't read it as settings\n" });

  // A repository's .fx.json never changes it, and fx says so.
  expect(await resolved(null, '{"experimental":{"intercom":true}}')).toEqual({
    ...off,
    stderr: "fx: .fx.json: experimental is ignored, since only ~/.fx/settings.json can set it\n",
  });
  // A workspace entry in the profile never changes it either, either way.
  expect(await resolved('{"workspaces":{"{workspace}":{"experimental":{"intercom":true}}}}', null, ["--show-origin"])).toEqual({
    ...off,
    stdout: "default\tfalse\n",
  });
  expect(await resolved('{"experimental":{"intercom":true},"workspaces":{"{workspace}":{"experimental":{"intercom":false}}}}', null, ["--show-origin"])).toEqual({
    ...on,
    stdout: "file:~/.fx/settings.json\ttrue\n",
  });
}, TIMEOUT);

// The setting absent, set to true only where fx must not read it, and set to
// a value that isn't true or false, which fx ignores with a notice.
for (const [label, setup, notice] of [
  ["absent", (_profile: Profile) => {}, false],
  [
    "set only in .fx.json and a workspace entry",
    (profile: Profile) => {
      writeFileSync(join(profile.workspace, ".fx.json"), JSON.stringify({ experimental: { intercom: true } }));
      profile.settings({ workspaces: { [profile.workspace]: { experimental: { intercom: true } } } });
    },
    false,
  ],
  ["set to the string \"true\"", (profile: Profile) => profile.settings({ experimental: { intercom: "true" } }), true],
] as const) {
  test.skipIf(!tmuxAvailable())(`with experimental.intercom ${label}, fx keeps @ files, /agents, and resume, and shows nothing of Intercom`, async () => {
    const profile = new Profile("off");
    let passed = false;
    try {
      setup(profile);
      mkdirSync(join(profile.workspace, "src"));
      writeFileSync(join(profile.workspace, "src", "backend.ts"), "export {};\n");
      const shell = await profile.launch();
      const session = shell.session;
      // fx starts; a value it ignored shows as a configuration issue.
      if (notice) await session.waitForText("1 configuration issue", TIMEOUT);

      // `@` offers files and no sessions.
      await session.sendLiteral("@back");
      const picker = await session.waitForPane((pane) => pane.includes("src/backend.ts"), TIMEOUT);
      expect(picker).not.toContain("Sessions");
      await session.sendKeys("Escape");
      await session.sendKeys("C-u");
      await session.waitForStableComposer(TIMEOUT);

      // `/intercom` is no command: help lists none, and Enter calls no model.
      await session.sendText("/help");
      await session.waitForText("Commands ", TIMEOUT);
      await session.sendLiteral("intercom");
      await session.waitForPane((pane) => /Commands 0\b/.test(pane), TIMEOUT);
      await session.sendKeys("Escape");
      await session.sendKeys("C-u");
      await session.waitForStableComposer(TIMEOUT);
      const before = profile.gateway.requests.length;
      await session.sendText("/intercom");
      await session.waitForText("Unknown command. Try /help.", TIMEOUT);
      expect(profile.gateway.requests.length).toBe(before);

      // A turn offers no Intercom tool and no Intercom instructions.
      await shell.prompt("Say hello.", "HELLO_INTERCOM_OFF");
      const bodies = profile.gateway.requests.map((request) => request.body);
      expect(bodies.length).toBeGreaterThan(0);
      for (const body of bodies) {
        const tools: Array<{ name?: string; function?: { name?: string } }> = JSON.parse(body).tools ?? [];
        expect(tools.map((tool) => tool.name ?? tool.function?.name)).not.toContain("intercom");
        expect(body.toLowerCase()).not.toContain("intercom");
      }

      // `/agents` opens as before.
      await session.sendText("/agents");
      await session.waitForText("Agents ", TIMEOUT);
      await session.sendKeys("Escape");
      await session.waitForStableComposer(TIMEOUT);

      // The session resumes as before, with its history.
      const id = await shell.quit();
      expect(id).not.toBeNull();
      expect(shell.stderrText()).toBe("");
      const resumed = await profile.launch({ args: ["--resume", id!] });
      await resumed.session.waitForText("HELLO_INTERCOM_OFF", TIMEOUT);
      expect(resumed.current()).toBe(id);
      passed = true;
    } finally {
      await profile.close(!passed);
    }
  }, TIMEOUT * 2);
}
