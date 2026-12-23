// Intercom in the terminal UI. `experimental.intercom` is a personal profile
// switch, off by default, that each fx reads when it launches. These tests pin
// which settings turn it on, and that an fx with it off keeps its file picker,
// `/agents`, and resume, and shows nothing of Intercom: no command, help,
// tool, or instructions. Later Intercom work adds its own cases here, each
// with the switch off as well as on.
//
// Discovery: an fx with Intercom on offers the chat it has open
// in `~/.fx/intercom/<id>.json`, beside a lock it holds, from its first frame
// on, so another fx of the profile finds the chat before it holds a turn.
// These tests read that folder as a reader's scan does; the scan's own rules
// (stale records, locks, records a scan cannot read) are pinned by the tests
// in src/core/intercom/contacts.zig and walked by
// tests/tla/drivers/intercom/discovery.ts.
import { expect, test } from "bun:test";
import { existsSync, mkdirSync, readdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { hostname } from "node:os";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, runFx } from "../evals/eval-helpers";
import { waitForCondition } from "./fixtures/shared-helpers";
import { Profile, type Shell } from "./shell-sessions";
import { tmuxAvailable } from "./tmux-helpers";
import { menuShown, helpMenuShown } from "./tui-render-assertions";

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
      expect(menuShown(picker, "sessions")).toBe(false);
      await session.sendKeys("Escape");
      await session.sendKeys("C-u");
      await session.waitForStableComposer(TIMEOUT);

      // `/intercom` is no command: help lists none, and Enter calls no model.
      await session.sendText("/help");
      await session.waitForPane(helpMenuShown, TIMEOUT);
      await session.sendLiteral("intercom");
      await session.waitForPane((pane) => menuShown(pane, "commands", 0), TIMEOUT);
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
      await session.waitForPane((pane) => menuShown(pane, "agents"), TIMEOUT);
      await session.sendKeys("Escape");
      await session.waitForStableComposer(TIMEOUT);

      // The session resumes as before, with its history.
      const id = await shell.quit();
      expect(id).not.toBeNull();
      expect(shell.stderrText()).toBe("");
      const resumed = await profile.launch({ args: ["--resume", id!] });
      await resumed.session.waitForText("HELLO_INTERCOM_OFF", TIMEOUT);
      expect(resumed.current()).toBe(id);
      // It offered no chat: fx made no contacts folder.
      expect(existsSync(contactsDir(profile))).toBe(false);
      passed = true;
    } finally {
      await profile.close(!passed);
    }
  }, TIMEOUT * 2);
}

type Contact = {
  version: number;
  id: string;
  title: string;
  folder: string;
  mode: string;
  state: "working" | "idle";
  activity_ms: number;
  pid: number;
  started_ms: number;
  host: string;
};

function contactsDir(profile: Profile): string {
  return join(profile.home, ".fx", "intercom");
}

/// Each record in the profile's contacts folder, by chat id.
function contacts(profile: Profile): Record<string, Contact> {
  const dir = contactsDir(profile);
  if (!existsSync(dir)) return {};
  const found: Record<string, Contact> = {};
  for (const name of readdirSync(dir)) {
    if (!name.endsWith(".json")) continue;
    found[name.slice(0, -".json".length)] = JSON.parse(readFileSync(join(dir, name), "utf8"));
  }
  return found;
}

async function waitForContacts(profile: Profile, check: (found: Record<string, Contact>) => boolean, what: string) {
  if (!(await waitForCondition(() => check(contacts(profile)), TIMEOUT))) {
    throw new Error(`the contacts folder never showed ${what}: ${JSON.stringify(contacts(profile))}`);
  }
}

function intercomOn(profile: Profile) {
  profile.settings({ experimental: { intercom: true } });
}

/// Launches fx in its own folder under the profile, and waits until its
/// first frame is on screen.
async function launchIn(profile: Profile, folder: string, args: string[] = []): Promise<Shell> {
  const cwd = join(profile.root, folder);
  mkdirSync(cwd, { recursive: true });
  return profile.launch({ cwd, args });
}

test.skipIf(!tmuxAvailable())("with experimental.intercom on, a chat is offered by its id before its first prompt, through a rename, its first save, and a restart, and withdrawn at exit", async () => {
  const profile = new Profile("discovery");
  let passed = false;
  try {
    intercomOn(profile);
    const shell = await launchIn(profile, "api");
    const id = shell.current();
    expect(id).not.toBeNull();

    // Offered from its first frame: no prompt, no saved chat, no model call.
    await waitForContacts(profile, (found) => found[id!] !== undefined, `chat ${id}`);
    const fresh = contacts(profile)[id!]!;
    expect(fresh).toMatchObject({
      version: 1,
      id,
      title: "",
      folder: join(profile.root, "api"),
      mode: "full-access",
      state: "idle",
      pid: shell.pid,
      host: hostname(),
    });
    expect(Object.keys(contacts(profile))).toEqual([id!]);
    expect(existsSync(join(contactsDir(profile), `${id}.lock`))).toBe(true);
    expect(profile.disk()).toEqual({});
    expect(profile.gateway.requests.length).toBe(0);
    // `fx sessions --live` still lists only saved chats, as before.
    const live = await runFx(["sessions", "--live", "--json"], { cwd: profile.workspace, env: { HOME: profile.home, AI_GATEWAY_API_KEY: "", FX_DISABLE_KEYCHAIN: "1" } });
    expect(live.code).toBe(0);
    expect(JSON.parse(live.stdout).sessions ?? JSON.parse(live.stdout)).toEqual([]);

    // A rename before any prompt keeps the id and changes the record.
    await shell.command("/rename backend");
    await waitForContacts(profile, (found) => found[id!]?.title === "backend", "the new title");
    expect(profile.disk()).toEqual({});
    expect(profile.gateway.requests.length).toBe(0);

    // A turn shows as working, and its first save keeps the id.
    const turn = await shell.begin("Suggest a login endpoint.");
    await waitForContacts(profile, (found) => found[id!]?.state === "working", "the turn working");
    await turn.release("POST /login");
    await waitForContacts(profile, (found) => found[id!]?.state === "idle", "the turn's end");
    expect(Object.keys(profile.disk())).toEqual([id!]);
    const saved = contacts(profile)[id!]!;
    expect(saved).toMatchObject({ id, title: "backend", pid: shell.pid, started_ms: fresh.started_ms });
    expect(saved.activity_ms).toBeGreaterThanOrEqual(fresh.activity_ms);

    // /new lets the chat go and offers the new one.
    const next = await shell.newSession("/new");
    await waitForContacts(profile, (found) => found[next] !== undefined && found[id!] === undefined, "the switch");
    expect(existsSync(join(contactsDir(profile), `${id}.lock`))).toBe(false);

    // A restart into the saved chat offers it again under the same id.
    await shell.quit();
    expect(contacts(profile)).toEqual({});
    expect(readdirSync(contactsDir(profile))).toEqual([]);
    const resumed = await launchIn(profile, "api", ["--resume", id!]);
    await waitForContacts(profile, (found) => found[id!] !== undefined, `chat ${id} again`);
    const again = contacts(profile)[id!]!;
    expect(again).toMatchObject({ id, title: "backend", pid: resumed.pid });
    expect(again.started_ms).toBeGreaterThanOrEqual(fresh.started_ms);
    await resumed.quit();
    expect(readdirSync(contactsDir(profile))).toEqual([]);
    expect(shell.stderrText()).toBe("");
    expect(resumed.stderrText()).toBe("");
    passed = true;
  } finally {
    await profile.close(!passed);
  }
}, TIMEOUT * 3);

test.skipIf(!tmuxAvailable())("two fresh fx processes with Intercom on are offered side by side; one launched with it off, fx ask, and another profile offer nothing here", async () => {
  const profile = new Profile("discovery-pair");
  const other = new Profile("discovery-other");
  let passed = false;
  try {
    intercomOn(profile);
    intercomOn(other);
    const a = await launchIn(profile, "shop");
    const b = await launchIn(profile, "shop/api");
    await waitForContacts(profile, (found) => Object.keys(found).length === 2, "two chats");
    const found = contacts(profile);
    expect(found[a.current()!]).toMatchObject({ folder: join(profile.root, "shop"), pid: a.pid });
    expect(found[b.current()!]).toMatchObject({ folder: join(profile.root, "shop/api"), pid: b.pid });

    // An fx that launched with the switch off offers nothing, though the
    // profile has it on again by the time the others look.
    profile.settings({ experimental: { intercom: false } });
    const off = await launchIn(profile, "docs");
    intercomOn(profile);
    await off.command("/rename editor");

    // fx ask with the switch on is headless and offers nothing.
    profile.answer("Say hi.", "HI_FROM_ASK");
    const ask = await runFx(["ask", "Say hi."], {
      cwd: profile.workspace,
      env: {
        HOME: profile.home,
        AI_GATEWAY_API_KEY: "status-session-fixture",
        FX_GATEWAY_BASE_URL: profile.gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: profile.gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: profile.gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${profile.gateway.baseUrl}/coding-agent/v1/models`,
        FX_PERMISSION_MODE: "full-access",
        FX_DISABLE_KEYCHAIN: "1",
      },
    });
    expect(ask.stdout).toContain("HI_FROM_ASK");

    // A chat of another profile is in that profile's folder only.
    const elsewhere = await other.launch();
    await waitForContacts(other, (entries) => entries[elsewhere.current()!] !== undefined, "the other profile's chat");

    await waitForContacts(profile, (entries) => entries[off.current()!] === undefined, "nothing from the fx with Intercom off");
    expect(Object.keys(contacts(profile)).sort()).toEqual([a.current()!, b.current()!].sort());
    expect(Object.keys(contacts(other))).toEqual([elsewhere.current()!]);

    // kill -9 leaves the record; the lock it held is free, so the next scan
    // finds it stale and removes it (src/core/intercom/contacts.zig).
    await b.crash();
    expect(Object.keys(contacts(profile)).sort()).toEqual([a.current()!, b.current()!].sort());
    await a.quit();
    await off.quit();
    await elsewhere.quit();
    expect(Object.keys(contacts(profile))).toEqual([b.current()!]);
    for (const shell of [a, off]) expect(shell.stderrText()).toBe("");
    passed = true;
  } finally {
    await profile.close(!passed);
    await other.close(!passed);
  }
}, TIMEOUT * 3);
