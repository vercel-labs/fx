// A joiner of a TUI-led session gets every message of the TUI's turn that the TUI's own shadow
// gets, in order and byte for byte (S14a-3, S14c-2). The TUI writes its shadow's messages to
// FX_TEST_TUI_MESSAGES, and the joiner reads the TUI's leader socket, which the session's lock
// names. The joiner lists every extension the shadow lists, with notices and compaction, so it
// takes the same version of each message.
import { afterEach, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createConnection, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";
import { FAKE_GATEWAY_MODEL, fakeGatewayFinalText, fakeGatewaySse, startFakeGateway, TmuxSession, tmuxAvailable, turnSettled } from "./tmux-helpers";

const TIMEOUT = 60_000;
const SAVED = "JOINER_FIRST_TURN_SAVED";
// The extensions the TUI's shadow lists (`listed_extensions` in src/core/app/tui_messages.zig).
const SHADOW_EXTENSIONS = [
  "promptDelivery", "toolCall", "permissionMode", "modelResponseRecovery", "turnProgress", "modelCalls", "usage",
  "commandResult", "sessionClients", "sessionState", "listChanges", "contextNotice", "fxText", "rawText", "toolPresentation",
];

type Message = { id?: number; method?: string; params?: any; result?: any; error?: any };

const cleanups: Array<() => void | Promise<void>> = [];

afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup();
});

/// A client on the TUI's leader socket that keeps every line it is sent.
class Joiner {
  readonly lines: string[] = [];
  private buffer = "";
  private readonly socket: Socket;

  constructor(path: string) {
    this.socket = createConnection({ path });
    this.socket.setEncoding("utf8");
    this.socket.on("data", (chunk: string) => {
      this.buffer += chunk;
      for (let end = this.buffer.indexOf("\n"); end !== -1; end = this.buffer.indexOf("\n")) {
        this.lines.push(this.buffer.slice(0, end));
        this.buffer = this.buffer.slice(end + 1);
      }
    });
  }

  send(message: object): void {
    this.socket.write(`${JSON.stringify(message)}\n`);
  }

  messages(from = 0): Message[] {
    return this.lines.slice(from).map((line) => JSON.parse(line) as Message);
  }

  close(): void {
    this.socket.destroy();
  }
}

/// The session id and leader socket that a live TUI wrote in its session's lock, if any.
function leaderRecord(home: string): { sessionId: string; socket: string } | undefined {
  const sessions = join(home, ".fx", "sessions");
  if (!existsSync(sessions)) return undefined;
  for (const path of readdirSync(sessions, { recursive: true }).map(String)) {
    if (basename(path) !== "lock") continue;
    try {
      const record = JSON.parse(readFileSync(join(sessions, path), "utf8"));
      if (typeof record.socket === "string") return { sessionId: basename(dirname(join(sessions, path))), socket: record.socket };
    } catch {
      // A lock with only a PID, or one being written, names no socket yet.
    }
  }
  return undefined;
}

async function until(what: string, holds: () => boolean, timeoutMs = TIMEOUT): Promise<void> {
  const start = Date.now();
  while (!holds()) {
    if (Date.now() - start > timeoutMs) throw new Error(`timed out waiting for ${what}`);
    await Bun.sleep(50);
  }
}

const key = (message: Message) => `${message.method} ${JSON.stringify(message.params)}`;
const callOf = (message: Message) => message.params?.update?.toolCallId as string | undefined;
const isFinal = (message: Message) =>
  message.params?.update?.sessionUpdate === "tool_call_update" && ["completed", "failed"].includes(message.params?.update?.status);

/// The shadow's messages that the joiner did not get, in the shadow's order.
function missingFrom(joined: Message[], shadow: Message[]): string[] {
  const missing: string[] = [];
  let at = 0;
  for (const message of shadow) {
    const found = joined.findIndex((other, index) => index >= at && key(other) === key(message));
    if (found === -1) missing.push(`${message.params?.update?.sessionUpdate ?? message.method} ${callOf(message) ?? ""}`.trim());
    else at = found + 1;
  }
  return missing;
}

test.skipIf(!tmuxAvailable())(
  "a joiner of a TUI-led session gets every message of an interrupted turn, with the final updates of the cards the turn's end closes",
  async () => {
    const root = mkdtempSync(join(tmpdir(), "fx-joiner-"));
    cleanups.push(() => rmSync(root, { recursive: true, force: true }));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const shadowFile = join(root, "shadow.jsonl");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace);
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
    const gateway = startFakeGateway([
      fakeGatewayFinalText(SAVED),
      // Two commands in one step: the interrupt stops the first while it runs, so the second is
      // still pending when the turn ends, and the turn's end closes its card.
      fakeGatewaySse([
        { type: "tool-call", toolCallId: "joiner_sleep_1", toolName: "shell", input: { action: "run", command: "sleep 30", yield_time_ms: 60_000 } },
        { type: "tool-call", toolCallId: "joiner_skipped_1", toolName: "shell", input: { action: "run", command: "echo skipped" } },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]),
    ]);
    cleanups.push(() => gateway.stop());
    const session = await TmuxSession.create({
      cwd: workspace,
      env: {
        HOME: home,
        // A short folder of its own, so the leader socket's path fits.
        TMPDIR: mkdtempSync(join(tmpdir(), "fxj-")),
        AI_GATEWAY_API_KEY: "fake-joiner-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_PERMISSION_MODE: "full-access",
        FX_SOUND: "0",
        FX_TEST_TUI_MESSAGES: shadowFile,
      },
      width: 120,
      height: 40,
    });
    cleanups.push(() => session.kill());
    await session.waitForComposer(TIMEOUT);
    // The first turn saves the session, so the TUI leads it on its leader socket.
    await session.sendText("Say it is saved.");
    await session.waitForReplyAndTurnEnd(SAVED, TIMEOUT);
    await until("the session's leader record", () => leaderRecord(home) !== undefined);
    const record = leaderRecord(home)!;

    const joiner = new Joiner(record.socket);
    cleanups.push(() => joiner.close());
    const meta = Object.fromEntries(SHADOW_EXTENSIONS.map((name) => [`sh.fx/${name}`, {}]));
    joiner.send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1, clientCapabilities: { session: { notices: {}, compaction: {} }, _meta: meta } } });
    joiner.send({ jsonrpc: "2.0", id: 2, method: "session/load", params: { sessionId: record.sessionId, cwd: workspace, mcpServers: [] } });
    await until("the load's answer", () => joiner.messages().some((message) => message.id === 2));
    expect(joiner.messages().find((message) => message.id === 2)?.result).toBeDefined();
    const shadowLines = () => (existsSync(shadowFile) ? readFileSync(shadowFile, "utf8").split("\n").filter((line) => line.length > 0) : []);
    const shadowFrom = shadowLines().length;
    const joinedFrom = joiner.lines.length;
    const shadow = () => shadowLines().slice(shadowFrom).map((line) => JSON.parse(line) as Message);
    const joined = () => joiner.messages(joinedFrom).filter((message) => message.method !== undefined);

    await session.sendText("Run both commands.");
    await until("the first command running", () =>
      shadow().some((message) => callOf(message) === "joiner_sleep_1" && message.params?.update?.status === "in_progress"));
    await session.sendInterruptEscapePair();
    await session.waitForPane((pane) => turnSettled(pane), TIMEOUT);
    await until("the second card's final update in the shadow", () =>
      shadow().some((message) => callOf(message) === "joiner_skipped_1" && isFinal(message)));
    // The joiner reads a socket, so its copy can trail the shadow's by a moment.
    await until("the joiner's copy", () => missingFrom(joined(), shadow()).length === 0, 5_000).catch(() => {});

    const skippedFinal = shadow().filter((message) => callOf(message) === "joiner_skipped_1" && isFinal(message));
    expect(skippedFinal).toHaveLength(1);
    expect(JSON.stringify(skippedFinal[0].params.update.content)).toContain("Cancelled");
    expect(missingFrom(joined(), shadow())).toEqual([]);
  },
  TIMEOUT,
);
