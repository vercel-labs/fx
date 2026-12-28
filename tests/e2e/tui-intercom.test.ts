// Intercom in the terminal UI. `experimental.walkie_talkie` is a secret
// personal profile switch (`src/core/config/experiments.zig`), off by default,
// that each fx reads when it launches. These tests pin that an fx with it off
// (including retired `experimental.intercom` or a non-boolean value) keeps its
// file picker, `/agents`, and resume, and shows nothing of Intercom: no
// command, help, tool, or instructions. Later work adds its own cases here,
// each with the switch off as well as on.
//
// Discovery: an fx with `experimental.walkie_talkie` on offers the chat it has
// open in `~/.fx/intercom/v2/<scope>/<id>.<nonce16>.json`, beside a lock it
// holds, from its first frame on, so another fx of the profile finds the chat
// before it holds a turn. These tests read that folder as a reader's scan does;
// the scan's own rules (stale records, locks, records a scan cannot read) are
// pinned by the tests in src/core/intercom/contacts.zig.
import { expect, test } from "bun:test";
import { existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { hostname } from "node:os";
import { join } from "node:path";
import { runFx } from "../evals/eval-helpers";
import { waitForCondition } from "./fixtures/shared-helpers";
import { Profile, type Shell } from "./shell-sessions";
import { tmuxAvailable } from "./tmux-helpers";

const TIMEOUT = 60_000;

// The setting absent, set only via retired `experimental.intercom`, set only
// where fx must not read it, or set to a value that isn't true or false.
for (const [label, setup] of [
  ["absent", (_profile: Profile) => {}],
  ["retired experimental.intercom set to true", (profile: Profile) => profile.settings({ experimental: { intercom: true } })],
  [
    "set only in .fx.json and a workspace entry",
    (profile: Profile) => {
      writeFileSync(join(profile.workspace, ".fx.json"), JSON.stringify({ experimental: { walkie_talkie: true } }));
      profile.settings({ workspaces: { [profile.workspace]: { experimental: { walkie_talkie: true } } } });
    },
  ],
  ["set to the string \"true\"", (profile: Profile) => profile.settings({ experimental: { walkie_talkie: "true" } })],
] as const) {
  test.skipIf(!tmuxAvailable())(`with experimental.walkie_talkie ${label}, fx keeps @ files, /agents, and resume, and shows nothing of Intercom`, async () => {
    const profile = new Profile("off");
    let passed = false;
    try {
      setup(profile);
      mkdirSync(join(profile.workspace, "src"));
      writeFileSync(join(profile.workspace, "src", "backend.ts"), "export {};\n");
      const shell = await profile.launch();
      const session = shell.session;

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
        const toolNames = tools.map((tool) => tool.name ?? tool.function?.name);
        expect(toolNames).not.toContain("intercom");
        expect(toolNames).not.toContain("session_message");
        expect(body).not.toContain("session_message");
        expect(body.toLowerCase()).not.toContain("intercom");
        expect(body.toLowerCase()).not.toContain("walkie_talkie");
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
      // It offered no chat: fx made no intercom folder at all.
      expect(existsSync(join(profile.home, ".fx", "intercom"))).toBe(false);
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

const SCOPE_DIR = /^[0-9a-f]{32}(?:-[0-9]+)?$/;

function contactsDir(profile: Profile): string | null {
  const v2 = join(profile.home, ".fx", "intercom", "v2");
  if (!existsSync(v2)) return null;
  const scopes = readdirSync(v2, { withFileTypes: true })
    .filter((entry) => entry.isDirectory() && SCOPE_DIR.test(entry.name))
    .map((entry) => entry.name)
    .sort();
  if (scopes.length > 1) {
    throw new Error(`expected at most one discovery scope dir, found: ${scopes.join(", ")}`);
  }
  return scopes.length > 0 ? join(v2, scopes[0]!) : null;
}

function contactFiles(profile: Profile): string[] {
  const dir = contactsDir(profile);
  if (!dir || !existsSync(dir)) return [];
  return readdirSync(dir).filter((name) => name !== ".tmp" && name !== "d" && name !== "inbox" && name !== ".gc");
}

function hasLockFor(profile: Profile, id: string): boolean {
  return contactFiles(profile).some((name) => {
    if (!name.endsWith(".lock")) return false;
    const stem = name.slice(0, -".lock".length);
    const dot = stem.lastIndexOf(".");
    return dot > 0 && stem.slice(0, dot) === id && /^[0-9a-f]{16}$/.test(stem.slice(dot + 1));
  });
}

/// Each record in the profile's contacts folder, by chat id.
function contacts(profile: Profile): Record<string, Contact> {
  const dir = contactsDir(profile);
  if (!dir || !existsSync(dir)) return {};
  const found: Record<string, Contact> = {};
  for (const name of readdirSync(dir)) {
    if (!name.endsWith(".json")) continue;
    const stem = name.slice(0, -".json".length);
    const dot = stem.lastIndexOf(".");
    if (dot <= 0 || !/^[0-9a-f]{16}$/.test(stem.slice(dot + 1))) continue;
    const id = stem.slice(0, dot);
    found[id] = JSON.parse(readFileSync(join(dir, name), "utf8"));
  }
  return found;
}

async function waitForContacts(profile: Profile, check: (found: Record<string, Contact>) => boolean, what: string) {
  if (!(await waitForCondition(() => check(contacts(profile)), TIMEOUT))) {
    throw new Error(`the contacts folder never showed ${what}: ${JSON.stringify(contacts(profile))}`);
  }
}

function intercomOn(profile: Profile) {
  profile.settings({ experimental: { walkie_talkie: true } });
}

/// Launches fx in its own folder under the profile, and waits until its
/// first frame is on screen.
async function launchIn(profile: Profile, folder: string, args: string[] = []): Promise<Shell> {
  const cwd = join(profile.root, folder);
  mkdirSync(cwd, { recursive: true });
  return profile.launch({ cwd, args });
}

test.skipIf(!tmuxAvailable())("with experimental.walkie_talkie on, a chat is offered by its id before its first prompt, through a rename, its first save, and a restart, and withdrawn at exit", async () => {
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
    expect(hasLockFor(profile, id!)).toBe(true);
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
    expect(hasLockFor(profile, id!)).toBe(false);

    // A restart into the saved chat offers it again under the same id.
    await shell.quit();
    expect(contacts(profile)).toEqual({});
    expect(contactFiles(profile)).toEqual([]);
    const doorbellDir = contactsDir(profile);
    if (doorbellDir && existsSync(`${doorbellDir}/d`)) expect(readdirSync(`${doorbellDir}/d`)).toEqual([]);
    const resumed = await launchIn(profile, "api", ["--resume", id!]);
    await waitForContacts(profile, (found) => found[id!] !== undefined, `chat ${id} again`);
    const again = contacts(profile)[id!]!;
    expect(again).toMatchObject({ id, title: "backend", pid: resumed.pid });
    expect(again.started_ms).toBeGreaterThanOrEqual(fresh.started_ms);
    await resumed.quit();
    expect(contactFiles(profile)).toEqual([]);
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
    profile.settings({ experimental: { walkie_talkie: false } });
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

test.skipIf(!tmuxAvailable())("fx session send stays dark when off, refuses FX_AGENT, fails offline, delivers to a live auto session, holds cross-class, and hints on SessionBusy", async () => {
  const profile = new Profile("session-send");
  let passed = false;
  try {
    const cliEnv = (extra: Record<string, string> = {}) => ({
      HOME: profile.home,
      AI_GATEWAY_API_KEY: "status-session-fixture",
      FX_GATEWAY_BASE_URL: profile.gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: profile.gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: profile.gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${profile.gateway.baseUrl}/coding-agent/v1/models`,
      FX_DISABLE_KEYCHAIN: "1",
      AI_AGENT: "",
      ...extra,
    });

    // Flag off: `send` stays a session ID and help hides it.
    const darkSend = await runFx(["session", "send", "--json"], { cwd: profile.workspace, env: cliEnv() });
    expect(darkSend.code).toBe(1);
    expect(JSON.parse(darkSend.stdout).code).toBe("SessionNotFound");
    const darkHelp = await runFx(["session", "--help"], { cwd: profile.workspace, env: cliEnv() });
    expect(darkHelp.code).toBe(0);
    expect(darkHelp.stdout).not.toContain("send <target>");

    intercomOn(profile);

    // Plural `fx sessions send` still exits 2.
    const plural = await runFx(["sessions", "send"], { cwd: profile.workspace, env: cliEnv() });
    expect(plural.code).toBe(2);

    // Non-empty FX_AGENT is refused with exit 1 and SubagentCallerRefused.
    const subagent = await runFx(["session", "send", "any-id", "hi", "--json"], {
      cwd: profile.workspace,
      env: cliEnv({ FX_AGENT: "child1" }),
    });
    expect(subagent.code).toBe(1);
    expect(JSON.parse(subagent.stdout)).toMatchObject({ kind: "session_send", code: "SubagentCallerRefused" });

    // Root agent shell callers (AI_AGENT=fx) are also refused.
    const rootAgent = await runFx(["session", "send", "does-not-exist", "hi", "--json"], {
      cwd: profile.workspace,
      env: cliEnv({ AI_AGENT: "fx" }),
    });
    expect(rootAgent.code).toBe(1);
    expect(JSON.parse(rootAgent.stdout)).toMatchObject({ kind: "session_send", code: "AgentCallerRefused" });

    // Unknown target exits 1 with SessionNotFound.
    const missing = await runFx(["session", "send", "does-not-exist", "hi", "--json"], {
      cwd: profile.workspace,
      env: cliEnv(),
    });
    expect(missing.code).toBe(1);
    expect(JSON.parse(missing.stdout)).toMatchObject({ kind: "session_send", code: "SessionNotFound" });

    // Live `auto` TUI session receives a delivered ack with `--wait --timeout 5`.
    profile.answer("ping from cli", "PONG_FROM_AUTO");
    const autoCwd = join(profile.root, "auto-peer");
    mkdirSync(autoCwd, { recursive: true });
    const autoShell = await profile.launch({ cwd: autoCwd, env: { FX_PERMISSION_MODE: "auto" } });
    const autoId = autoShell.current()!;
    await waitForContacts(profile, (found) => found[autoId] !== undefined, `live auto chat ${autoId}`);

    const delivered = await runFx(
      ["session", "send", autoId, "ping from cli", "--json", "--wait", "--timeout", "5"],
      { cwd: profile.workspace, env: cliEnv() },
    );
    expect(delivered.code).toBe(0);
    const deliveredJson = JSON.parse(delivered.stdout);
    expect(deliveredJson).toMatchObject({ kind: "session_send", status: "delivered", target_id: autoId });
    expect(deliveredJson.schema_version).toBeUndefined();
    await autoShell.session.waitForText("PONG_FROM_AUTO", TIMEOUT);
    await waitForContacts(profile, (found) => found[autoId]?.state === "idle", "auto chat idle after cli message");

    // Ensure the session is saved on disk before checking SessionBusy and TargetOffline.
    await autoShell.prompt("Save once.", "SAVED_AUTO");
    const busyText = await runFx(["ask", "--resume", autoId, "hello"], {
      cwd: autoCwd,
      env: cliEnv({ FX_PERMISSION_MODE: "auto" }),
    });
    expect(busyText.code).toBe(1);
    expect(busyText.stderr).toContain(`fx session send ${autoId}`);

    const busyJson = await runFx(["ask", "--json", "--resume", autoId, "hello"], {
      cwd: autoCwd,
      env: cliEnv({ FX_PERMISSION_MODE: "auto" }),
    });
    expect(busyJson.code).toBe(1);
    expect(JSON.parse(busyJson.stdout).error).toBe("SessionBusy");
    expect(busyJson.stderr).toBe("");

    await autoShell.quit();

    // Saved offline session fails fast with TargetOffline and resume hint.
    const offline = await runFx(["session", "send", autoId, "after exit", "--json"], {
      cwd: profile.workspace,
      env: cliEnv(),
    });
    expect(offline.code).toBe(1);
    const offlineJson = JSON.parse(offline.stdout);
    expect(offlineJson).toMatchObject({ kind: "session_send", code: "TargetOffline" });
    expect(offlineJson.error).toContain(`fx session resume ${autoId}`);

    // Cross-class hold: CLI is clamped to prompting even when FX_PERMISSION_MODE=full-access.
    const fullShell = await launchIn(profile, "full-peer");
    const fullId = fullShell.current()!;
    await waitForContacts(profile, (found) => found[fullId] !== undefined, `live full-access chat ${fullId}`);
    const held = await runFx(
      ["session", "send", fullId, "ping full access", "--json", "--wait", "--timeout", "1"],
      { cwd: profile.workspace, env: cliEnv({ FX_PERMISSION_MODE: "full-access" }) },
    );
    expect(held.code).toBe(1);
    const heldJson = JSON.parse(held.stdout);
    expect(heldJson).toMatchObject({ kind: "session_send", target_id: fullId, reason: "timeout" });
    expect(["held", "queued"]).toContain(heldJson.status);
    await fullShell.session.sendKeys("Escape");
    await fullShell.session.waitForStableComposer(TIMEOUT);
    await fullShell.quit();
    passed = true;
  } finally {
    await profile.close(!passed);
  }
}, TIMEOUT * 3);
