// What the TUI saves for its main agent's tool calls stays the same whatever
// draws the cards: a command with a secret in its arguments, a command a rule
// denied, an edit, and a command the user cancelled while it ran. The pin is
// the session's log and blobs, with what changes from run to run taken out.
// UPDATE_SAVED_CARDS=1 writes the golden.
import { afterEach, expect, test } from "bun:test";
import { existsSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { createStoryRoot, type StoryRoot } from "./fixtures/story-model";
import { storeRoot } from "./saved-sessions";
import { FAKE_GATEWAY_MODEL, fakeGatewayToolCall, startDynamicFakeGateway, TmuxSession, tmuxAvailable } from "./tmux-helpers";

const TIMEOUT = 90_000;
const UPDATE = process.env.UPDATE_SAVED_CARDS === "1";
const GOLDEN = join(import.meta.dir, "fixtures", "saved-cards", "main-agent-calls.json");
const PROMPT = "Run the steps.";
const KEY = "sk-" + "abcdefghijklmnopqrstuvwxyz123456";
const SECRET_COMMAND = `printf 'ok\\n' # deploy --token ${KEY}`;

const roots: StoryRoot[] = [];
const sessions: TmuxSession[] = [];
const gateways: Array<{ stop(): void }> = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) rmSync(root.root, { recursive: true, force: true });
});

const TIME_KEY = /(^|_)(ts|at|ms|time|timestamp|duration|elapsed|seconds)$|At$|Ms$|Time$|Seconds$|Duration$/i;
/// The records of the main agent's calls, which the cards' drawing could change. A model
/// call's record, the recovery records and the session's settings are left out: their
/// sizes, tokens and times change from run to run, and no card writes them.
const CALL_RECORDS = new Set(["tool_running", "tool_call", "tool_result", "cancelled_command", "file_review", "interruption"]);

/// The session's call records and the blobs they name, with its folders, times, durations
/// and checksums taken out, and each blob and replay run as the order they are first named.
function savedCalls(home: string, root: string): unknown {
  const dirs = readdirSync(storeRoot(home)).filter((name) => existsSync(join(storeRoot(home), name, "log.jsonl")));
  expect(dirs.length).toBe(1);
  const dir = join(storeRoot(home), dirs[0]);
  const names = new Map<string, string>();
  const nameOf = (value: string) => {
    if (!names.has(value)) names.set(value, `name${names.size + 1}`);
    return names.get(value)!;
  };
  const blobs = existsSync(join(dir, "blobs")) ? readdirSync(join(dir, "blobs")) : [];
  const text = (value: string) => {
    let out = value.split(root).join("<root>").split(dirs[0]).join("<session>");
    out = out.replace(/fx-command-replay-([0-9a-f]+)-/g, (_, run) => `fx-command-replay-${nameOf(run)}-`);
    out = out.replace(/"duration_ms":\d+/g, "\"duration_ms\":0");
    for (const blob of blobs) out = out.split(blob).join(nameOf(blob));
    return out;
  };
  const walk = (value: any, key = ""): any => {
    if (Array.isArray(value)) return value.map((item) => walk(item, key));
    if (value && typeof value === "object") {
      return Object.fromEntries(Object.entries(value).filter(([k]) => k !== "crc").map(([k, v]) => [k, walk(v, k)]));
    }
    if (typeof value === "number" && TIME_KEY.test(key)) return 0;
    if (typeof value === "string" && TIME_KEY.test(key)) return "0";
    if (typeof value === "string") return text(value);
    return value;
  };
  const kept = readFileSync(join(dir, "log.jsonl"), "utf8")
    .split("\n")
    .filter((line) => line.trim())
    .filter((line) => {
      const record = JSON.parse(line);
      return record.kind === "turn_interrupted" || (record.kind === "item" && CALL_RECORDS.has(record.type));
    });
  const log = kept.map((line) => walk(JSON.parse(line)));
  const named = blobs.filter((blob) => kept.some((line) => line.includes(blob)));
  const saved = Object.fromEntries(named.map((blob) => [nameOf(blob), text(readFileSync(join(dir, "blobs", blob), "utf8"))]).sort(([a], [b]) => a.localeCompare(b)));
  return { log, blobs: saved };
}

test.skipIf(!tmuxAvailable())(
  "the TUI saves its main agent's calls the same way: a secret in a command, a denied command, an edit and a cancelled command",
  async () => {
    const root = createStoryRoot({ permission_mode: "ask", permission: { "*": "allow", bash: { "*": "allow", "rm *": "deny" } } });
    roots.push(root);
    let sleeping = false;
    const replies: Array<() => Response> = [
      () => fakeGatewayToolCall("saved_secret", "shell", { action: "run", command: SECRET_COMMAND, yield_time_ms: 30_000 }),
      () => fakeGatewayToolCall("saved_denied", "shell", { action: "run", command: "rm -f gone.txt" }),
      () => fakeGatewayToolCall("saved_edit", "edit_file", { path: "desktop/src/main.ts", old_string: "createTray } from", new_string: "createTrayIcon } from" }),
      () => {
        sleeping = true;
        return fakeGatewayToolCall("saved_cancelled", "shell", { action: "run", command: "sleep 30", yield_time_ms: 60_000 });
      },
    ];
    const gateway = await startDynamicFakeGateway(async () => replies.shift()?.() ?? new Response("unexpected request", { status: 500 }), {
      models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 128_000 }],
    });
    gateways.push(gateway);
    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: {
        HOME: root.home,
        AI_GATEWAY_API_KEY: "fake-saved-cards-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        NO_COLOR: "1",
      },
      width: 120,
      height: 40,
    });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText(PROMPT);
    // A command fx asks about gets "Yes", until the cancelled command runs.
    let answered = 0;
    const deadline = Date.now() + 60_000;
    for (;;) {
      const pane = await session.capturePane();
      if (pane.includes("Permission needed")) {
        await session.sendKeys("1");
        answered += 1;
        await Bun.sleep(500);
      } else if (pane.includes("Running sleep 30")) {
        break;
      } else if (Date.now() > deadline) {
        throw new Error(`the cancelled command never ran; the pane:\n${pane}`);
      } else {
        await Bun.sleep(100);
      }
    }
    expect(sleeping).toBe(true);
    // Let the command start, then cancel the turn as a person does.
    await Bun.sleep(1_000);
    await session.sendKeys("Escape");
    await session.waitForText("esc again to interrupt", TIMEOUT);
    await session.sendKeys("Escape");
    await session.waitForText("Cancelled", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    // fx writes the turn's interruption after the screen shows it: wait for it before the TUI closes.
    const saveDeadline = Date.now() + 30_000;
    const interrupted = () => readdirSync(storeRoot(root.home)).some((name) => {
      const log = join(storeRoot(root.home), name, "log.jsonl");
      return existsSync(log) && readFileSync(log, "utf8").includes("\"turn_interrupted\"");
    });
    while (!interrupted()) {
      if (Date.now() > saveDeadline) throw new Error("fx never saved the turn's interruption");
      await Bun.sleep(100);
    }
    await session.kill();

    const saved = savedCalls(root.home, root.root);
    const text = `${JSON.stringify(saved, null, 2)}\n`;
    if (process.env.DUMP_SAVED_CARDS === "1") console.log(text);
    if (UPDATE) {
      mkdirSync(join(GOLDEN, ".."), { recursive: true });
      writeFileSync(GOLDEN, text);
      return;
    }
    expect(existsSync(GOLDEN)).toBe(true);
    expect(text).toBe(readFileSync(GOLDEN, "utf8"));
  },
  TIMEOUT,
);
