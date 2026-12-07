// What the TUI saves for its main agent's tool calls stays the same whatever
// draws the cards: a command with a secret in its arguments, a command a rule
// denied, an edit, and a command the user cancelled while it ran. The pin is
// the session's log and blobs, with what changes from run to run taken out.
// UPDATE_SAVED_CARDS=1 writes the golden. SAVED_CARDS_REVERSE_BLOBS=1 reads the session's blob
// folder in the reverse of the order readdirSync gives, which must not change the golden.
import { afterEach, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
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

/// The order the blob folder is read in: as readdirSync gives it, or reversed.
type BlobOrder = (blobs: string[]) => string[];
const asListed: BlobOrder = (blobs) => blobs;
const reversed: BlobOrder = (blobs) => [...blobs].reverse();

/// The session's call records and the blobs they name, with its folders, times, durations
/// and checksums taken out. Each blob and command replay run is numbered where it first
/// appears: string by string in the log's order, and by position within a string. So the
/// numbers depend neither on the order the blob folder is read in nor on the names, and a
/// blob that no call record names gets no number.
function savedCalls(home: string, root: string, order: BlobOrder = asListed): unknown {
  const dirs = readdirSync(storeRoot(home)).filter((name) => existsSync(join(storeRoot(home), name, "log.jsonl")));
  expect(dirs.length).toBe(1);
  const dir = join(storeRoot(home), dirs[0]);
  const names = new Map<string, string>();
  const nameOf = (value: string) => {
    if (!names.has(value)) names.set(value, `name${names.size + 1}`);
    return names.get(value)!;
  };
  const blobs = order(existsSync(join(dir, "blobs")) ? readdirSync(join(dir, "blobs")) : []);
  const escaped = [...blobs].sort((a, b) => b.length - a.length).map((blob) => blob.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"));
  const numbered = new RegExp([...escaped, "(?<=fx-command-replay-)[0-9a-f]+(?=-)"].join("|"), "g");
  const text = (value: string) => {
    const out = value.split(root).join("<root>").split(dirs[0]).join("<session>").replace(/"duration_ms":\d+/g, "\"duration_ms\":0");
    return out.replace(numbered, (match) => nameOf(match));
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
  // The named blobs in the order of their numbers, which is the order the map took them in.
  const named = [...names.keys()].filter((value) => blobs.includes(value));
  const saved = Object.fromEntries(named.map((blob) => [names.get(blob)!, text(readFileSync(join(dir, "blobs", blob), "utf8"))]));
  return { log, blobs: saved };
}

test("the saved calls name each blob and replay run by where it first appears, whatever order the blob folder is read in", () => {
  const home = mkdtempSync(join(tmpdir(), "fx-saved-cards-names-"));
  try {
    const dir = join(storeRoot(home), "session1");
    mkdirSync(join(dir, "blobs"), { recursive: true });
    // The blob named first sorts after the second, and a third blob no call record names.
    const first = "b".repeat(64);
    const second = "a".repeat(64);
    const unnamed = "c".repeat(64);
    const records = [
      { kind: "item", type: "tool_call", data: { call_id: "call1", blobs: [first, second] } },
      { kind: "item", type: "tool_result", data: { call_id: "call1", artifact_ref: `result-${second}.txt`, command_replay_ref: `fx-command-replay-0005c2cfb90b-${first}.bin` } },
      { kind: "item", type: "model_call", data: { blob: unnamed } },
    ];
    writeFileSync(join(dir, "log.jsonl"), records.map((record) => `${JSON.stringify(record)}\n`).join(""));
    writeFileSync(join(dir, "blobs", first), "the first blob\n");
    writeFileSync(join(dir, "blobs", second), `the second blob, after ${first}\n`);
    writeFileSync(join(dir, "blobs", unnamed), "a blob no call names\n");

    const expected = {
      log: [
        { kind: "item", type: "tool_call", data: { call_id: "call1", blobs: ["name1", "name2"] } },
        { kind: "item", type: "tool_result", data: { call_id: "call1", artifact_ref: "result-name2.txt", command_replay_ref: "fx-command-replay-name3-name1.bin" } },
      ],
      blobs: { name1: "the first blob\n", name2: "the second blob, after name1\n" },
    };
    expect(savedCalls(home, home, asListed)).toEqual(expected);
    expect(savedCalls(home, home, reversed)).toEqual(expected);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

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

    const saved = savedCalls(root.home, root.root, process.env.SAVED_CARDS_REVERSE_BLOBS === "1" ? reversed : asListed);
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
