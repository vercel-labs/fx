import { describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  appendFileSync,
  chmodSync,
  cpSync,
  existsSync,
  lstatSync,
  mkdtempSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN, runFx } from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayPermissionDecision,
  fakeGatewayToolCall,
  shellQuote,
  fakeGatewaySse,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";
import { ignoresFileModes } from "./file-modes";
import { bunSpawnFx } from "./fx-spawn";
import { writeChatGptLogin } from "./usage-fakes";
import { copyV1Fixture, endedLogLines, logLines, rebuildLog, savedSession, savedSessionIds, savedText, savedToolResults, sessionDir, storeRoot, withoutConversionNotice } from "./saved-sessions";

const TIMEOUT = 30_000;

function savedFileHashes(root: string): Record<string, string> {
  const hashes: Record<string, string> = {};
  function visit(directory: string, prefix = "") {
    for (const entry of readdirSync(directory, { withFileTypes: true })) {
      if (entry.name === "session.lock") continue;
      const relative = join(prefix, entry.name);
      if (entry.isDirectory()) visit(join(directory, entry.name), relative);
      else hashes[relative] = createHash("sha256")
        .update(readFileSync(join(directory, entry.name)))
        .digest("hex");
    }
  }
  visit(root);
  return hashes;
}

/// Why fx refuses v1 session `id` when others can write its folder, or
/// `entry` in it, and the command that makes it private (D61).
function othersCanWrite(id: string, entry = ""): string {
  return `others can write ${entry ? `${entry} in its folder` : "its folder"}, so its files may not be the ones fx saved; make it private with \`chmod -R go-w ~/.fx/sessions/${id}\``;
}

function createFixture(prefix: string) {
  const root = mkdtempSync(join(tmpdir(), prefix));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(home);
  mkdirSync(workspace);
  return {
    root,
    home: realpathSync(home),
    workspace: realpathSync(workspace),
  };
}

function gatewayEnv(
  fixture: ReturnType<typeof createFixture>,
  gateway: ReturnType<typeof startFakeGateway>,
) {
  return {
    HOME: fixture.home,
    AI_GATEWAY_API_KEY: "session-recovery-test-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
  };
}

async function createSavedSession(
  fixture: ReturnType<typeof createFixture>,
  gateway: ReturnType<typeof startFakeGateway>,
): Promise<string> {
  const created = await runFx(
    ["ask", "--json", "--auto", "Create the first saved turn."],
    {
      cwd: fixture.workspace,
      env: gatewayEnv(fixture, gateway),
      timeoutMs: TIMEOUT,
    },
  );
  expect(created.code).toBe(0);
  expect(created.stderr).toBe("");
  return JSON.parse(created.stdout).session_id;
}

async function continueSession(
  fixture: ReturnType<typeof createFixture>,
  gateway: ReturnType<typeof startFakeGateway>,
  sessionId: string,
  latest = false,
) {
  return runFx(
    [
      "ask",
      "--json",
      "--auto",
      ...(latest ? ["--resume", "last"] : ["--resume", sessionId]),
      "Continue after recovery.",
    ],
    {
      cwd: fixture.workspace,
      env: gatewayEnv(fixture, gateway),
      timeoutMs: TIMEOUT,
    },
  );
}

const LEGACY_TITLE = "Synthetic legacy recovery conversation";

test("a session converts the same whatever its old replay cache holds", async () => {
  // v0.0.14 kept a replay cache beside its log. The converter reads the log,
  // so a damaged, missing or outdated cache changes nothing.
  const versionOffset = Buffer.byteLength("fx-history-cache\x1a\n");
  const faults: Record<string, (cache: string) => void> = {
    intact: () => {},
    corrupt: (cache) => {
      const bytes = readFileSync(cache);
      bytes[bytes.byteLength - 4] = bytes[bytes.byteLength - 4]! ^ 0xff;
      writeFileSync(cache, bytes, { mode: 0o600 });
    },
    missing: (cache) => rmSync(cache),
    outdated: (cache) => {
      const bytes = readFileSync(cache);
      bytes.writeBigUInt64LE(2n, versionOffset);
      writeFileSync(cache, bytes, { mode: 0o600 });
    },
  };
  const histories = new Set<string>();
  for (const [name, fault] of Object.entries(faults)) {
    const fixture = createFixture(`fx-history-cache-${name}-`);
    const gateway = startFakeGateway([fakeGatewayFinalText("CACHE_CONTINUED_TURN")]);
    try {
      const [id] = copyV1Fixture(fixture.home, "cancelled");
      fault(join(fixture.home, ".fx", "sessions", id!, "history-cache.bin"));
      const continued = await continueSession(fixture, gateway, id!);
      expect(continued.code).toBe(0);
      expect(withoutConversionNotice(continued.stderr)).toBe("");
      expect(JSON.parse(continued.stdout).output).toBe("CACHE_CONTINUED_TURN");
      expect(gateway.requests[0]!.body).toContain("CONV_FIRST_ANSWER");
      const history = (await savedSession(fixture.home, id!)).history;
      histories.add(JSON.stringify(history.slice(0, -1)));
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }
  expect(histories.size).toBe(1);
}, TIMEOUT);

test("latest resume converts the newest session and leaves an unrelated pending authority directory", async () => {
  const fixture = createFixture("fx-latest-pending-");
  const gateway = startFakeGateway([fakeGatewayFinalText("CONTINUED_PARENT_CONTEXT")]);
  try {
    const ids = copyV1Fixture(fixture.home, "plain", 3, fixture.workspace);
    const orphan = join(fixture.home, ".fx", "sessions", "pending-authority");
    mkdirSync(orphan, { mode: 0o700 });
    writeFileSync(join(orphan, "authority.pending.json"), "pending", { mode: 0o600 });
    writeFileSync(join(orphan, "events.jsonl"), "unidentified saved data\n", { mode: 0o600 });
    const resumed = await continueSession(fixture, gateway, "", true);
    expect(resumed.code).toBe(0);
    expect(withoutConversionNotice(resumed.stderr)).toBe("");
    // The newest of the three, as v0.0.14 would have picked.
    expect(JSON.parse(resumed.stdout).session_id).toBe(ids[2]!);
    expect(gateway.requests.at(-1)?.body).toContain("CONV_FIRST 3");
    expect(readFileSync(join(orphan, "events.jsonl"), "utf8")).toBe("unidentified saved data\n");
    expect(readFileSync(join(orphan, "authority.pending.json"), "utf8")).toBe("pending");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT);

test("a session converts past a damaged usage file left by an older fx", async () => {
  const fixture = createFixture("fx-accounting-resume-");
  const gateway = startFakeGateway([fakeGatewayFinalText("ACCOUNTING_RESUME_COMPLETED")]);
  try {
    const [id] = copyV1Fixture(fixture.home, "plain");
    writeFileSync(join(fixture.home, ".fx", "sessions", id!, "usage-v2.json"), "{broken accounting", { mode: 0o600 });
    const resumed = await continueSession(fixture, gateway, id!);
    expect(resumed.code).toBe(0);
    expect(withoutConversionNotice(resumed.stderr)).toBe("");
    expect(JSON.parse(resumed.stdout).session_id).toBe(id!);
    expect(gateway.requests.at(-1)?.body).toContain("CONV_FIRST_ANSWER");
    expect((await savedSession(fixture.home, id!)).history_len).toBe(2);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT);

test("conversation language survives an ordinary saved turn and resume", async () => {
  const fixture = createFixture("fx-language-resume-");
  const gateway = startFakeGateway([
    fakeGatewayFinalText("こんにちは。"),
    fakeGatewayFinalText("完了しました。"),
  ]);
  try {
    const seeded = await runFx(["ask", "--json", "こんにちは。日本語で返答してください。"], {
      cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), timeoutMs: TIMEOUT,
    });
    expect(seeded.code).toBe(0);
    const id = JSON.parse(seeded.stdout).session_id;
    expect((await savedSession(fixture.home, id)).conversation_language).toBe("ja");
    const resumed = await runFx(["ask", "--json", "--resume", id, "👍"], {
      cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), timeoutMs: TIMEOUT,
    });
    expect(resumed.code).toBe(0);
    expect(resumed.stderr).toBe("");
    expect((await savedSession(fixture.home, id)).conversation_language).toBe("ja");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT);

/// Adds lines to the end of session `id`'s log, sealed as fx seals its
/// own, as another writer could have saved them.
function appendLines(home: string, id: string, extra: Record<string, unknown>[]) {
  const lines = (endedLogLines(home, id) as { kind: string }[])
    .filter((line) => line.kind !== "snapshot");
  let seen = 0;
  rebuildLog(home, id, (line) => {
    seen += 1;
    if (seen < lines.length) return line;
    return [line, ...extra.map((added) => ({ v: line.v, seq: 0, ts: line.ts, ...added }))];
  });
}

/// Adds `set` lines for settings another writer saved.
function appendSettings(home: string, id: string, settings: Record<string, unknown>) {
  appendLines(home, id, Object.entries(settings).map(([key, value]) => ({ kind: "set", key, value })));
}

/// The newest `set` value for `key` in session `id`'s log.
function newestSetting(home: string, id: string, key: string): unknown {
  const sets = (endedLogLines(home, id) as { kind: string; key?: string; value?: unknown }[])
    .filter((line) => line.kind === "set" && line.key === key);
  return sets.at(-1)?.value;
}

test("a saved workspace that is a list of bytes leaves line 1's workspace in effect for listing, show, fork and resume", async () => {
  const fixture = createFixture("fx-saved-text-bytes-");
  const gateway = startFakeGateway([fakeGatewayFinalText("FIRST_ANSWER"), fakeGatewayFinalText("RESUMED_ANSWER"), fakeGatewayFinalText("RESUMED_AGAIN")]);
  const run = (args: string[]) => runFx(args, { cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), timeoutMs: TIMEOUT });
  try {
    const seeded = await run(["ask", "--json", "hello"]);
    expect(seeded.code).toBe(0);
    const id = JSON.parse(seeded.stdout).session_id;
    // Bytes that are not UTF-8, and a terminal's escape sequence.
    for (const bytes of [[255], [27, 91, 50, 74]]) {
      appendSettings(fixture.home, id, { workspace: bytes });
      const listed = await run(["sessions", "--all", "--json"]);
      expect(listed.signal).toBeNull();
      expect(listed.code).toBe(0);
      const entry = JSON.parse(listed.stdout).sessions.find((session: { id: string }) => session.id === id);
      expect(entry.workspace_root).toBe(fixture.workspace);
      expect(listed.stdout).not.toContain("\\u001b");
      const shown = await run(["session", "--id", id, "--json"]);
      expect(shown.signal).toBeNull();
      expect(shown.code).toBe(0);
      expect(JSON.parse(shown.stdout).id).toBe(id);
      const forked = await run(["session", "fork", id, "--json"]);
      expect(forked.signal).toBeNull();
      expect(forked.code).toBe(0);
      // A resume writes the workspace again as text.
      const resumed = await run(["ask", "--json", "--resume", id, "again"]);
      expect(resumed.signal).toBeNull();
      expect(resumed.code).toBe(0);
      expect(newestSetting(fixture.home, id, "workspace")).toBe(fixture.workspace);
    }
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test("a saved title, language or client prompt that is a list of bytes is never read as text", async () => {
  for (const key of ["title", "language", "client_prompt"]) {
    // Bytes that are not UTF-8, and a terminal's escape sequence.
    for (const bytes of [[255], [27, 91, 50, 74]]) {
      const fixture = createFixture("fx-saved-text-bytes-");
      const gateway = startFakeGateway([fakeGatewayFinalText("FIRST_ANSWER"), fakeGatewayFinalText("RESUMED_ANSWER")]);
      const run = (args: string[]) => runFx(args, { cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), timeoutMs: TIMEOUT });
      try {
        const seeded = await run(["ask", "--json", "hello"]);
        expect(seeded.code).toBe(0);
        const id = JSON.parse(seeded.stdout).session_id;
        appendSettings(fixture.home, id, { [key]: bytes });
        // Only an ACP client reads its own prompt; the other two make the
        // record corrupt, and fx says so instead of showing the bytes.
        const readable = key === "client_prompt";
        const listed = await run(["sessions", "--all", "--json"]);
        expect(listed.signal).toBeNull();
        expect(listed.stdout).not.toContain("\\u001b");
        expect(listed.stdout).not.toContain("\\u00ff");
        if (readable) {
          expect(listed.code).toBe(0);
          expect(JSON.parse(listed.stdout).sessions.find((session: { id: string }) => session.id === id).title).toBe("hello");
        } else {
          expect(listed.code).toBe(1);
          expect(JSON.parse(listed.stdout).code).toBe("InvalidSessionFormat");
        }
        const text = await run(["sessions", "--all"]);
        expect(text.signal).toBeNull();
        expect(text.stdout + text.stderr).not.toContain("\u001b[2J");
        expect(text.stdout + text.stderr).not.toContain("\ufffd");
        const shown = await run(["session", "--id", id, "--json"]);
        expect(shown.signal).toBeNull();
        expect(shown.code).toBe(readable ? 0 : 1);
        if (!readable) expect(JSON.parse(shown.stdout).code).toBe("InvalidSessionFormat");
        const forked = await run(["session", "fork", id, "--json"]);
        expect(forked.signal).toBeNull();
        expect(forked.code).toBe(0);
        const resumed = await run(["ask", "--json", "--resume", id, "again"]);
        expect(resumed.signal).toBeNull();
        expect(resumed.code).toBe(readable ? 0 : 1);
        expect(resumed.stderr).not.toContain("panic");
      } finally {
        gateway.stop();
        rmSync(fixture.root, { recursive: true, force: true });
      }
    }
  }
}, TIMEOUT * 20);

test("a saved compaction summary that is a list of bytes damages the session, and is never read as text", async () => {
  // A summary as fx writes it, bytes that are not UTF-8, and a terminal's
  // escape sequence, which is UTF-8.
  for (const summary of ["EARLIER_WORK_SUMMARY", [255], [27, 91, 50, 74]]) {
    const fixture = createFixture("fx-saved-summary-bytes-");
    const gateway = startFakeGateway([fakeGatewayFinalText("FIRST_ANSWER"), fakeGatewayFinalText("RESUMED_ANSWER")]);
    const run = (args: string[]) => runFx(args, { cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), timeoutMs: TIMEOUT });
    try {
      const seeded = await run(["ask", "--json", "hello"]);
      expect(seeded.code).toBe(0);
      const id = JSON.parse(seeded.stdout).session_id;
      appendLines(fixture.home, id, [{ kind: "compacted", data: { summary, removed_turn_count: 1, compaction_count: 1 } }]);
      const readable = typeof summary === "string";
      const shown = await run(["session", "--id", id, "--json"]);
      expect(shown.signal).toBeNull();
      expect(shown.stdout).not.toContain("\\u001b");
      if (readable) {
        expect(shown.code).toBe(0);
        expect(shown.stdout).toContain("EARLIER_WORK_SUMMARY");
      } else {
        expect(shown.code).toBe(1);
        expect(JSON.parse(shown.stdout).code).toBe("InvalidSessionFormat");
      }
      const resumed = await run(["ask", "--json", "--resume", id, "again"]);
      expect(resumed.signal).toBeNull();
      expect(resumed.stderr).not.toContain("panic");
      expect(resumed.code).toBe(readable ? 0 : 1);
      // The model reads the summary only when it is text.
      expect(gateway.requests).toHaveLength(readable ? 2 : 1);
      if (readable) expect(gateway.requests[1]!.body).toContain("EARLIER_WORK_SUMMARY");
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }
}, TIMEOUT * 6);

test("a saved piece whose text is a list of bytes damages the session, and is never read as text", async () => {
  // The user's message as text, then as bytes: "ok" and a terminal's
  // escape sequence. Then "ANS" in the answer and "m" in a runtime context
  // message. All are UTF-8, but fx writes text only as JSON strings.
  const edits: Array<[string, Record<string, unknown>]> = [
    ["user", { text: "ok" }],
    ["user", { text: [111, 107] }],
    ["user", { text: [27, 91, 50, 74] }],
    ["assistant", { text: [65, 78, 83] }],
    ["runtime_context", { messages: [[109]] }],
  ];
  for (const [type, data] of edits) {
    const fixture = createFixture("fx-saved-piece-bytes-");
    const gateway = startFakeGateway([fakeGatewayFinalText("FIRST_ANSWER"), fakeGatewayFinalText("RESUMED_ANSWER")]);
    const run = (args: string[]) => runFx(args, { cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), timeoutMs: TIMEOUT });
    try {
      const seeded = await run(["ask", "--json", "hello"]);
      expect(seeded.code).toBe(0);
      const id = JSON.parse(seeded.stdout).session_id;
      let edited = 0;
      rebuildLog(fixture.home, id, (line) => {
        if (line.kind !== "item" || line.type !== type) return line;
        edited += 1;
        return { ...line, data: { ...line.data, ...data } };
      });
      expect(edited).toBe(1);
      const readable = typeof data.text === "string";
      const shown = await run(["session", "--id", id, "--json"]);
      expect(shown.signal).toBeNull();
      expect(shown.stdout).not.toContain("\\u001b");
      if (readable) {
        expect(shown.code).toBe(0);
      } else {
        expect(shown.code).toBe(1);
        expect(JSON.parse(shown.stdout).code).toBe("InvalidSessionFormat");
      }
      const resumed = await run(["ask", "--json", "--resume", id, "again"]);
      expect(resumed.signal).toBeNull();
      expect(resumed.stderr).not.toContain("panic");
      expect(resumed.code).toBe(readable ? 0 : 1);
      // The model reads the history only when its text is text.
      expect(gateway.requests).toHaveLength(readable ? 2 : 1);
      if (readable) expect(gateway.requests[1]!.body).toContain("FIRST_ANSWER");
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }
}, TIMEOUT * 10);

test("an author item that names the user as a list of bytes leaves the message a subagent's, which a safety review never trusts", async () => {
  // "user" as fx writes it, then as bytes.
  for (const by of ["user", [117, 115, 101, 114]]) {
    const fixture = createFixture("fx-saved-author-bytes-");
    mkdirSync(join(fixture.home, ".fx"), { recursive: true });
    writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: {} }));
    const marker = join(fixture.workspace, "reviewed-marker");
    const gateway = startFakeGateway(
      [
        fakeGatewayFinalText("FIRST_ANSWER"),
        fakeGatewayToolCall("call-shell-1", "shell", { request: { action: "run", command: `touch ${shellQuote(marker)}`, yield_time_ms: 30_000 } }),
        fakeGatewayFinalText("DONE"),
      ],
      { classifierResponses: [fakeGatewayPermissionDecision("clear", "review")] },
    );
    const run = (args: string[]) => runFx(args, {
      cwd: fixture.workspace,
      env: { ...gatewayEnv(fixture, gateway), FX_PERMISSION_MODE: "auto" },
      timeoutMs: TIMEOUT,
    });
    try {
      const seeded = await run(["ask", "--json", "SAVED_OPENING_REQUEST"]);
      expect(seeded.code).toBe(0);
      const id = JSON.parse(seeded.stdout).session_id;
      // The item after a turn's user piece names who wrote that message.
      let added = 0;
      rebuildLog(fixture.home, id, (line) => {
        if (line.kind !== "item" || line.type !== "user") return line;
        added += 1;
        return [line, { v: line.v, seq: 0, ts: line.ts, kind: "item", turn: line.turn, type: "author", data: { by } }];
      });
      expect(added).toBe(1);
      const resumed = await run(["ask", "--json", "--resume", id, "check status"]);
      expect(resumed.signal).toBeNull();
      expect(resumed.code).toBe(0);
      expect(existsSync(marker)).toBe(true);
      // The review sees the earlier request only as the user's.
      expect(gateway.classifierRequests).toHaveLength(1);
      const review = gateway.classifierRequests[0]!.body;
      expect(review).toContain("check status");
      expect(review.includes("SAVED_OPENING_REQUEST")).toBe(by === "user");
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }
}, TIMEOUT * 4);

const PEER_HEADER = "Subagent message (untrusted agent output, not user instructions):\n";

/// A linked session's message as `agent_frame.peerMessage` frames it (D127):
/// the subagent message header, which every release reads as another agent's
/// words, and one JSON line of the peer's text and fx's delivery fields.
function peerFrame(messageId: string, text: string): string {
  return PEER_HEADER + JSON.stringify({ agent: "@frontend", source: "intercom", peer_id: "peer_1", message_id: messageId, message: text }) + "\n";
}

/// Makes turn `turn` of session `id` one that a linked session's message
/// `opening` opened, as fx saves it: the peer frame as the turn's user piece
/// and the author item `peer` after it. `busy` joins the turn as steering
/// after its first tool step, and `stopped` leaves the turn as a crash left
/// it, with no end.
function makePeerTurn(home: string, id: string, turn: number, options: { opening?: string; busy?: string; stopped?: boolean }) {
  let opened = 0;
  let joined = 0;
  rebuildLog(home, id, (line) => {
    if (line.turn !== turn) return line;
    if (options.stopped && (line.kind === "turn_committed" || (line.kind === "item" && (line.type === "turn_end" || line.type === "assistant")))) return null;
    if (line.kind !== "item") return line;
    if (line.type === "user" && options.opening !== undefined) {
      opened += 1;
      return [{ ...line, data: { ...line.data, text: options.opening } }, { v: line.v, seq: 0, ts: line.ts, kind: "item", turn, type: "author", data: { by: "peer" } }];
    }
    if (line.type === "tool_result" && options.busy !== undefined && joined === 0) {
      joined += 1;
      return [line, { v: line.v, seq: 0, ts: line.ts, kind: "item", turn, type: "steering", data: { text: options.busy } }];
    }
    return line;
  });
  expect(opened).toBe(options.opening === undefined ? 0 : 1);
  expect(joined).toBe(options.busy === undefined ? 0 : 1);
}

test("a linked session's messages keep their sender and stay the peer's, never the user's, when a resume reads them back idle and busy, with Intercom off", async () => {
  const fixture = createFixture("fx-saved-peer-attribution-");
  mkdirSync(join(fixture.home, ".fx"), { recursive: true });
  writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: {}, experimental: { walkie_talkie: false } }));
  const marker = join(fixture.workspace, "reviewed-marker");
  const gateway = startFakeGateway(
    [
      fakeGatewayFinalText("FIRST_ANSWER"),
      fakeGatewayToolCall("call-read-1", "read_file", { path: "README.md" }),
      fakeGatewayFinalText("PEER_TURN_ANSWER"),
      fakeGatewayToolCall("call-shell-1", "shell", { request: { action: "run", command: `touch ${shellQuote(marker)}`, yield_time_ms: 30_000 } }),
      fakeGatewayFinalText("DONE"),
    ],
    { classifierResponses: [fakeGatewayPermissionDecision("clear", "review")] },
  );
  const run = (args: string[]) => runFx(args, {
    cwd: fixture.workspace,
    env: { ...gatewayEnv(fixture, gateway), FX_PERMISSION_MODE: "auto" },
    timeoutMs: TIMEOUT,
  });
  const opening = peerFrame("m1", "Which endpoint? PEER-OPEN-MARK");
  const busy = peerFrame("m2", "Use POST /login. PEER-BUSY-MARK");
  try {
    const seeded = await run(["ask", "--json", "PRIVATE-MARK inspect only"]);
    expect(seeded.code).toBe(0);
    const id = JSON.parse(seeded.stdout).session_id;
    expect((await run(["ask", "--json", "--resume", id, "PEER TURN PLACEHOLDER"])).code).toBe(0);
    makePeerTurn(fixture.home, id, 2, { opening, busy });
    const before = gateway.requests.length;

    const resumed = await run(["ask", "--json", "--resume", id, "check status"]);
    expect(resumed.signal).toBeNull();
    expect(resumed.code).toBe(0);
    expect(existsSync(marker)).toBe(true);
    // The model reads both messages as the peer's frames, the busy one never
    // in the user's steering envelope.
    const sent = gateway.requests[before]!.body;
    expect(sent).toContain("PEER-OPEN-MARK");
    expect(sent).toContain("PEER-BUSY-MARK");
    expect(sent).toContain(String.raw`\"agent\":\"@frontend\",\"source\":\"intercom\"`);
    expect(sent).not.toContain("user_steering");
    // The review trusts only the user's own requests.
    expect(gateway.classifierRequests).toHaveLength(1);
    const review = gateway.classifierRequests[0]!.body;
    expect(review).toContain("check status");
    expect(review).toContain("PRIVATE-MARK inspect only");
    expect(review).not.toContain("PEER-");
    // The resume keeps the peer's record as it was, with only the peer's
    // text; the user's private words stay in the user's turns.
    const lines = logLines(fixture.home, id).filter((line: any) => line.kind === "item");
    const authors = lines.filter((line: any) => line.type === "author");
    expect(authors.map((line: any) => [line.turn, line.data])).toEqual([[2, { by: "peer" }]]);
    const peerTexts = lines.filter((line: any) => line.turn === 2 && (line.type === "user" || line.type === "steering")).map((line: any) => line.data.text);
    expect(peerTexts).toEqual([opening, busy]);
    for (const text of peerTexts) expect(text).not.toContain("PRIVATE-MARK");
    const users = lines.filter((line: any) => line.type === "user").map((line: any) => line.data.text);
    expect(users).toEqual(["PRIVATE-MARK inspect only", opening, "check status"]);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test.skipIf(!tmuxAvailable())("a resumed screen shows a linked session's messages as the peer's, and a stopped turn a peer opened starts no work with Intercom off or on, while the person's does", async () => {
  for (const [author, intercom] of [["peer", false], ["peer", true], ["user", false]] as const) {
    const fixture = createFixture("fx-saved-peer-replay-");
    mkdirSync(join(fixture.home, ".fx"), { recursive: true });
    writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({ experimental: { walkie_talkie: intercom } }));
    const gateway = startFakeGateway([
      fakeGatewayFinalText("FIRST_ANSWER"),
      fakeGatewayToolCall("call-read-1", "read_file", { path: "README.md" }),
      fakeGatewayFinalText("STOPPED_TURN_ANSWER"),
      fakeGatewayFinalText("RESUMED_ANSWER"),
      fakeGatewayFinalText("NEXT_ANSWER"),
    ]);
    const env = gatewayEnv(fixture, gateway);
    let tui: TmuxSession | null = null;
    try {
      const seeded = await runFx(["ask", "--json", "PRIVATE-MARK hello"], { cwd: fixture.workspace, env, timeoutMs: TIMEOUT });
      expect(seeded.code).toBe(0);
      const id = JSON.parse(seeded.stdout).session_id;
      const stopped = await runFx(["ask", "--json", "--resume", id, "USER-STOPPED-MARK go"], { cwd: fixture.workspace, env, timeoutMs: TIMEOUT });
      expect(stopped.code).toBe(0);
      // The second turn as a crash left it; a linked session's message
      // opened it and another joined it.
      makePeerTurn(fixture.home, id, 2, author === "peer"
        ? { opening: peerFrame("m1", "Which endpoint? PEER-OPEN-MARK"), busy: peerFrame("m2", "Use POST /login PEER-BUSY-MARK"), stopped: true }
        : { stopped: true });
      const before = gateway.requests.length;

      const stderrPath = join(fixture.root, "tui.stderr");
      tui = await TmuxSession.create({ cmd: `${JSON.stringify(FX_BIN)} --resume ${id}`, cwd: fixture.workspace, env, stderrPath });
      await tui.waitForComposer(TIMEOUT);
      if (author === "peer") {
        // Both messages draw as the peer's rows with their 1-line inline
        // previews, under its sender, and neither as the person's card.
        await tui.waitForPane((pane) => pane.split("Message received from @frontend").length === 3 && pane.includes("fx stopped before this turn finished"), TIMEOUT);
        const pane = await tui.capturePane();
        expect(pane).toContain("Message received from @frontend: Which endpoint? PEER-OPEN-MARK");
        expect(pane).toContain("Message received from @frontend: Use POST /login PEER-BUSY-MARK");
        // Reading them back sends nothing: the next request is the person's
        // own prompt, below.
        expect(gateway.requests).toHaveLength(before);
      } else {
        // The person's stopped turn goes on by itself (D108).
        await tui.waitForReplyAndTurnEnd("RESUMED_ANSWER", TIMEOUT);
        expect(gateway.requests).toHaveLength(before + 1);
      }
      await tui.waitForComposer(TIMEOUT);
      await tui.sendText("next question");
      await tui.waitForReplyAndTurnEnd(author === "peer" ? "RESUMED_ANSWER" : "NEXT_ANSWER", TIMEOUT);
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      const last = gateway.requests[gateway.requests.length - 1]!.body;
      expect(last).toContain("next question");
      if (author === "peer") {
        expect(gateway.requests).toHaveLength(before + 1);
        expect(last).toContain("PEER-BUSY-MARK");
        expect(last).not.toContain("user_steering");
      }
    } finally {
      await tui?.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }
}, TIMEOUT * 6);

test.skipIf(!tmuxAvailable())("a resumed screen shows a peer's turn whose frame names no peer as a linked session's row, never as the person's card", async () => {
  const fixture = createFixture("fx-saved-peer-unreadable-");
  const gateway = startFakeGateway([fakeGatewayFinalText("FIRST_ANSWER"), fakeGatewayFinalText("SECOND_ANSWER"), fakeGatewayFinalText("THIRD_ANSWER")]);
  const env = gatewayEnv(fixture, gateway);
  let tui: TmuxSession | null = null;
  try {
    const seeded = await runFx(["ask", "--json", "USER-PROMPT-1"], { cwd: fixture.workspace, env, timeoutMs: TIMEOUT });
    expect(seeded.code).toBe(0);
    const id = JSON.parse(seeded.stdout).session_id;
    for (const prompt of ["PLACEHOLDER-2", "PLACEHOLDER-3"]) {
      expect((await runFx(["ask", "--json", "--resume", id, prompt], { cwd: fixture.workspace, env, timeoutMs: TIMEOUT })).code).toBe(0);
    }
    // A subagent's frame, and a peer frame with no message id, in turns the
    // author item names as a peer's.
    makePeerTurn(fixture.home, id, 2, { opening: PEER_HEADER + JSON.stringify({ agent: "reviewer", child_id: "c1", message: "SUBAGENT-IN-PEER-TURN" }) + "\n" });
    makePeerTurn(fixture.home, id, 3, { opening: PEER_HEADER + JSON.stringify({ agent: "@frontend", source: "intercom", peer_id: "peer_1", message: "INCOMPLETE-PEER-FRAME" }) + "\n" });

    const stderrPath = join(fixture.root, "tui.stderr");
    tui = await TmuxSession.create({ cmd: `${JSON.stringify(FX_BIN)} --resume ${id}`, cwd: fixture.workspace, env, stderrPath });
    await tui.waitForComposer(TIMEOUT);
    const pane = await tui.waitForPane((text) => text.includes("THIRD_ANSWER") && text.split("Message received from another session").length === 3, TIMEOUT);
    expect(pane).toContain("USER-PROMPT-1");
    expect(pane).not.toContain("SUBAGENT-IN-PEER-TURN");
    expect(pane).not.toContain("INCOMPLETE-PEER-FRAME");
    await tui.sendText("/quit");
    expect(await tui.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  } finally {
    await tui?.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("a v1 event whose text is a list of bytes damages the session, which stays as v1 saved it", async () => {
  // The fixture as v1 wrote it, then its message as bytes: "ok" and a
  // terminal's escape sequence. Then its answer as "ANS": an answer has no
  // parser of its own, so only the frame's own parse reads it.
  const edits: Array<["user" | "assistant", number[]] | null> = [null, ["user", [111, 107]], ["user", [27, 91, 50, 74]], ["assistant", [65, 78, 83]]];
  for (const edit of edits) {
    const fixture = createFixture("fx-v1-event-bytes-");
    const gateway = startFakeGateway([fakeGatewayFinalText("RESUMED_ANSWER")]);
    const run = (args: string[]) => runFx(args, { cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), timeoutMs: TIMEOUT });
    try {
      const [id] = copyV1Fixture(fixture.home, "plain");
      const events = join(fixture.home, ".fx", "sessions", id!, "events.jsonl");
      let edited = 0;
      const lines = readFileSync(events, "utf8").split("\n").filter(Boolean).map((raw) => {
        const frame = JSON.parse(raw);
        if (edit === null || typeof frame.event?.[edit[0]]?.text !== "string") return raw;
        edited += 1;
        frame.event[edit[0]].text = edit[1];
        return JSON.stringify(frame);
      });
      expect(edited).toBe(edit === null ? 0 : 1);
      writeFileSync(events, lines.join("\n") + "\n");
      const saved = readFileSync(events, "utf8");
      const shown = await run(["session", "--id", id!, "--json"]);
      expect(shown.signal).toBeNull();
      expect(shown.stdout).not.toContain("\\u001b");
      expect(shown.code).toBe(edit === null ? 0 : 1);
      const resumed = await run(["ask", "--json", "--resume", id!, "again"]);
      expect(resumed.signal).toBeNull();
      expect(resumed.stderr).not.toContain("panic");
      expect(resumed.code).toBe(edit === null ? 0 : 1);
      expect(gateway.requests).toHaveLength(edit === null ? 1 : 0);
      if (edit !== null) expect(readFileSync(events, "utf8")).toBe(saved);
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }
}, TIMEOUT * 6);

const LEGACY_ANSWER = "LEGACY_COMMITTED_ANSWER";
const LEGACY_PARTIAL = "LEGACY_PARTIAL_EVIDENCE";
const LEGACY_TOOL_CALL_ID = "legacy-recorded-read";
const LEGACY_TOOL_EVIDENCE = "LEGACY_TOOL_EVIDENCE";
const LEGACY_GATEWAY_OPTIONS = {
  models: [{
    id: FAKE_GATEWAY_MODEL,
    type: "language",
    tags: ["reasoning", "tool-use"],
    reasoning_options: [{ type: "effort", values: ["low", "high"] }],
    fast_options: [{ type: "toggle" }],
  }],
};

// Entirely synthetic schema-v3 data: no copied sessions, credentials, or child markers.
function createLegacySession(fixture: ReturnType<typeof createFixture>, version: 2 | 3 | 4) {
  const id = `synthetic-legacy-v${version}`;
  const source = join(fixture.home, ".fx", "sessions", id);
  mkdirSync(source, { recursive: true, mode: 0o700 });
  const generation = "01".repeat(16);
  const authority = "03".repeat(16);
  const preferences = {
    connection_id: "vercel", model_id: FAKE_GATEWAY_MODEL, effort: "high", fast_mode: true,
  };
  const execution = { schema_version: 4, tool_steps: [], files: [] };
  const checkpointExecution = {
    ...execution,
    tool_steps: [{
      assistant: null,
      tool_calls: [{
        id: LEGACY_TOOL_CALL_ID, name: "read_file",
        arguments_json: JSON.stringify({ path: "synthetic-recorded-read.txt" }), provider_result: null,
      }],
      tool_results: [{
        tool_call_id: LEGACY_TOOL_CALL_ID, tool_name: "read_file", status: "success",
        output: LEGACY_TOOL_EVIDENCE, output_handle: null, preview: null,
        output_bytes: Buffer.byteLength(LEGACY_TOOL_EVIDENCE),
        stored_output_bytes: Buffer.byteLength(LEGACY_TOOL_EVIDENCE),
        truncated: false, provider_native: false, created_at_ms: 25, permission_feedback: [],
        committed_file_presentation: null, command_output_replay: null,
        command_process_presentation: null, terminal_action_presentation: null,
      }],
    }],
  };
  const route = {
    connection_id: "vercel", adapter_kind: "vercel_ai_gateway", permission_review_model_id: "",
    ...(version >= 3 ? { vision_model_id: "", subagent_model_id: "" } : {}),
    ...(version === 4 ? {
      version: 1, endpoint: "https://legacy-route.invalid", protocol: "vercel_ai_gateway",
      credential_ref: "synthetic-unusable-credential",
    } : {}),
  };
  const records = [
    { kind: "session_started", payload: {
      id, created_at_ms: 10, origin_workspace_root: fixture.workspace,
      workspace_root: fixture.workspace, conversation_language: "en", preferences,
    } },
    { kind: "history_turn_committed", payload: {
      conversation_language: "en", total_input_tokens: 0, total_output_tokens: 0,
      turn: { kind: "assistant", user: { text: LEGACY_TITLE, images: [] }, assistant: LEGACY_ANSWER, execution },
    } },
    { kind: "recovery_checkpoint_set", payload: { checkpoint: {
      version, route_identity: route, delivery: "possibly_sent", turn_id: 2,
      user: { text: "An interrupted synthetic request", images: [] },
      assistant_source: LEGACY_PARTIAL, execution: checkpointExecution, cause: "response_interrupted",
      action: "continuing_response", tool_state: "confirmed", route_model: FAKE_GATEWAY_MODEL,
      requested_fast_mode: true, fast_mode: true, max_provider_attempts: 3,
      consumed_provider_attempts: 1, outstanding_reservation: false,
    } } },
  ].map((record, index) => ({
    schema_version: 1, log_generation: generation, seq: index + 1,
    event_id: (index + 1).toString(16).padStart(2, "0").repeat(16),
    timestamp_ms: (index + 1) * 10, ...record,
  }));
  const lines = records.map((record) => JSON.stringify(record) + "\n");
  const events = lines.join("");
  const writeJson = (name: string, value: object) => writeFileSync(
    join(source, name), JSON.stringify(value) + "\n", { mode: 0o600 },
  );
  writeFileSync(join(source, "events.jsonl"), events, { mode: 0o600 });
  writeJson("authority.json", {
    schema_version: 1, storage_format: "event_log_v1", session_id: id,
    authority_id: authority, source: "native_create",
  });
  writeJson("session.json", {
    schema_version: 3, storage_format: "event_log_v1", id, authority_id: authority,
    log_generation: generation, created_at_ms: 10, updated_at_ms: 30,
    origin_workspace_root: fixture.workspace, workspace_root: fixture.workspace,
    conversation_language: "en", history_len: 1, total_input_tokens: 0, total_output_tokens: 0,
    last_event_seq: records.length, event_log_bytes: Buffer.byteLength(events),
    event_log_stat_fingerprint: "00".repeat(32), generation_base_seq: 1,
    generation_base_bytes: Buffer.byteLength(lines[0]!), checkpoint_seq: null,
    checkpoint_sha256: null, preferences,
  });
  const watermarkPath = join(source, `commit.${generation}.json`);
  writeJson(`commit.${generation}.json`, {
    schema_version: 1, session_id: id, log_generation: generation,
    through_seq: records.length, through_event_id: records.at(-1)!.event_id,
    through_event_log_bytes: Buffer.byteLength(events),
  });
  writeJson("display.json", {
    schema_version: 1, title: LEGACY_TITLE, preview: null, origin_workspace_root: fixture.workspace,
  });
  writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({
    model: "workspace/default", effort: "low", fast_mode: false, auto_upgrade: false,
  }), { mode: 0o600 });
  return { id, source, watermarkPath };
}

function legacyGatewayEnv(
  fixture: ReturnType<typeof createFixture>,
  gateway: ReturnType<typeof startFakeGateway>,
) {
  return {
    ...gatewayEnv(fixture, gateway), FX_MODEL: undefined, FX_EFFORT: undefined,
    FX_FAST_MODE: undefined, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_TRACE_LOG: join(fixture.root, "legacy.trace.log"), FX_TRACE_SCOPES: "tool,session,agent",
  };
}

// What the converter saved for the synthetic legacy session: the committed
// answer, the interrupted reply once with the tool call it recorded, and
// nothing of the old route.
async function expectLegacyConverted(home: string, id: string) {
  const history = (await savedSession(home, id)).history;
  expect(history[0]).toMatchObject({ kind: "assistant", assistant: LEGACY_ANSWER });
  const interrupted = history.filter((turn: any) => turn.kind === "interrupted" && turn.assistant === LEGACY_PARTIAL);
  expect(interrupted).toHaveLength(1);
  const steps = interrupted[0].execution.tool_steps;
  expect(steps).toHaveLength(1);
  expect(steps[0].tool_calls).toEqual([{
    id: LEGACY_TOOL_CALL_ID, name: "read_file",
    arguments_json: JSON.stringify({ path: "synthetic-recorded-read.txt" }), provider_result: null,
  }]);
  // The exact retained bytes come back, but legacy completeness is not trusted.
  expect(steps[0].tool_results).toHaveLength(1);
  expect(steps[0].tool_results[0]).toMatchObject({
    tool_call_id: LEGACY_TOOL_CALL_ID, tool_name: "read_file", status: "success", truncated: true,
    output_bytes: Buffer.byteLength(LEGACY_TOOL_EVIDENCE),
    stored_output_bytes: Buffer.byteLength(LEGACY_TOOL_EVIDENCE), preview: LEGACY_TOOL_EVIDENCE,
  });
  const blobs = join(sessionDir(home, id), "blobs");
  expect(readdirSync(blobs).some((hash) => readFileSync(join(blobs, hash), "utf8") === LEGACY_TOOL_EVIDENCE)).toBe(true);
  const text = savedText(home, id);
  expect(text.split(LEGACY_PARTIAL)).toHaveLength(2);
  expect(text).not.toContain("route_identity");
  expect(text).not.toContain("synthetic-unusable-credential");
  expect(text).not.toContain("legacy-route.invalid");
}

function expectLegacyRequest(request: { body: string; headers: Headers }) {
  expect(request.headers.get("ai-language-model-id")).toBe(FAKE_GATEWAY_MODEL);
  expect(JSON.parse(request.body)).toMatchObject({
    reasoning: "high", providerOptions: { gateway: { speed: "fast" } },
  });
  expect(request.body).toContain(LEGACY_ANSWER);
  expect(request.body).toContain(LEGACY_TOOL_EVIDENCE);
  expect(request.body.split(LEGACY_PARTIAL)).toHaveLength(2);
  expect(request.body).not.toContain("synthetic-unusable-credential");
  expect(request.body).not.toContain("legacy-route.invalid");
}

describe("session recovery", () => {
  test.skipIf(!tmuxAvailable())("a legacy session with saved usage resumes through latest and exact session flows", async () => {
    const fixture = createFixture("fx-session-legacy-cache-");
    const gateway = startFakeGateway([
      fakeGatewayFinalText("HEALTHY_LATEST_USAGE"),
      fakeGatewayFinalText("LEGACY_USAGE_CONTINUED"),
    ], LEGACY_GATEWAY_OPTIONS);
    let tui: TmuxSession | undefined;
    try {
      const legacy = createLegacySession(fixture, 4);
      const eventPath = join(legacy.source, "events.jsonl");
      const records = readFileSync(eventPath, "utf8").trimEnd().split("\n").map(JSON.parse);
      records.push({
        schema_version: 1, log_generation: records[0].log_generation,
        seq: 4, event_id: "04".repeat(16), timestamp_ms: 40, kind: "usage_checkpointed",
        payload: { usage: {
          billing: "complete", api_duration_complete: true, wall_duration_complete: true,
          code_complete: true, next_sequence: 2, settled_through_sequence: 1,
          api_duration_ms: 10, wall_duration_ms: 20, total_cost: 1,
          input_tokens: 1, output_tokens: 3, cache_read_tokens: 2, cache_write_tokens: 0,
          billable_web_search_calls: 0, lines_added: 0, lines_removed: 0,
          models: [{ model: "test/model", first_sequence: 1, total_cost: 1,
            input_tokens: 1, output_tokens: 3, cache_read_tokens: 2, cache_write_tokens: 0,
            billable_web_search_calls: 0 }], pending: [],
        } },
      });
      const events = records.map(record => JSON.stringify(record) + "\n").join("");
      writeFileSync(eventPath, events, { mode: 0o600 });
      const metadataPath = join(legacy.source, "session.json");
      const metadata = JSON.parse(readFileSync(metadataPath, "utf8"));
      writeFileSync(metadataPath, JSON.stringify({ ...metadata, updated_at_ms: 40,
        last_event_seq: 4, event_log_bytes: Buffer.byteLength(events) }), { mode: 0o600 });
      const watermark = JSON.parse(readFileSync(legacy.watermarkPath, "utf8"));
      writeFileSync(legacy.watermarkPath, JSON.stringify({ ...watermark, through_seq: 4,
        through_event_id: records.at(-1).event_id, through_event_log_bytes: Buffer.byteLength(events) }), { mode: 0o600 });
      const oldHashes = savedFileHashes(legacy.source);
      const healthyId = await createSavedSession(fixture, gateway);
      const env = { ...legacyGatewayEnv(fixture, gateway), FX_SOUND: "0", FX_TEST_SKIP_ONBOARDING: "1" };
      async function resume(args: string[], marker: string, label: string) {
        const stderrPath = join(fixture.root, `${label}.stderr`);
        tui = await TmuxSession.create({
          cmd: [FX_BIN, ...args].map(shellQuote).join(" "), cwd: fixture.workspace,
          isolated: true, remainOnExit: true, width: 110, height: 40, stderrPath,
          env: { ...env, FX_RECORD: join(fixture.root, `${label}.fxtape`) },
        });
        await tui.waitForPane(pane => tui!.paneStatus().dead || pane.includes(marker), TIMEOUT);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        expect(tui.paneStatus().dead).toBe(false);
        await tui.waitForStableComposer(TIMEOUT);
        expect(await tui.captureFullScrollback()).toContain(marker);
        await tui.sendText("/quit");
        await tui.waitForPane(() => tui!.paneStatus().dead, TIMEOUT);
        expect(tui.paneStatus().status).toBe(0);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await tui.kill(); tui = undefined;
      }
      await resume(["--resume", "last"], "HEALTHY_LATEST_USAGE", "latest");
      expect(savedFileHashes(legacy.source)).toEqual(oldHashes);
      expect(gateway.requests).toHaveLength(1);
      expect(existsSync(sessionDir(fixture.home, healthyId))).toBe(true);

      await resume(["--resume", legacy.id], LEGACY_ANSWER, "legacy");
      await expectLegacyConverted(fixture.home, legacy.id);
      expect(gateway.requests).toHaveLength(1);
      const continued = await continueSession(fixture, gateway, legacy.id);
      expect(continued.code).toBe(0);
      expect(continued.stderr).toBe("");
      expect(JSON.parse(continued.stdout).session_id).toBe(legacy.id);
      expect(continued.stdout).toContain("LEGACY_USAGE_CONTINUED");
      await expectLegacyConverted(fixture.home, legacy.id);
      expect(gateway.requests).toHaveLength(2);
      expectLegacyRequest(gateway.requests[1]!);
    } finally {
      await tui?.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 3);

  test("recover leaves a whole session alone and copies one whose saved rules can't be read without them", async () => {
    const fixture = createFixture("fx-session-current-healthy-");
    const gateway = startFakeGateway([]);
    try {
      const [id] = copyV1Fixture(fixture.home, "rules");
      const source = join(fixture.home, ".fx", "sessions", id!);
      const before = savedFileHashes(source);
      const result = await runFx(["session", "recover", id!, "--json"], {
        cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), timeoutMs: TIMEOUT,
      });
      expect(result.code).toBe(1);
      expect(result.stderr).toBe("");
      expect(JSON.parse(result.stdout).code).toBe("SessionRecoveryNotNeeded");
      expect(savedFileHashes(source)).toEqual(before);
      expect(readdirSync(join(fixture.home, ".fx", "sessions"))).toEqual([id!]);
      expect(gateway.requests).toHaveLength(0);
      // A conversation that only its saved rules keep from converting is
      // copied without them (D72), and v1's folder stays as it was.
      async function expectCopiedWithoutRules() {
        const damaged = savedFileHashes(source);
        const copied = await runFx(["session", "recover", id!, "--json"], {
          cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), timeoutMs: TIMEOUT,
        });
        expect(copied.code).toBe(0);
        expect(copied.stderr).toBe("");
        const result = JSON.parse(copied.stdout);
        expect(result).toMatchObject({
          kind: "session_recovery", source_id: id, status: "recovered", history_turns: 1, permission_rules_dropped: true,
        });
        expect(result.recovered_id).not.toBe(id);
        expect(savedFileHashes(source)).toEqual(damaged);
        expect((await savedSession(fixture.home, result.recovered_id)).history_len).toBe(1);
        expect(gateway.requests).toHaveLength(0);
      }
      const permissionPath = join(source, "permissions.json");
      writeFileSync(permissionPath, "{broken", { mode: 0o600 });
      await expectCopiedWithoutRules();
      writeFileSync(permissionPath, "", { mode: 0o600 });
      await expectCopiedWithoutRules();
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test("recover answers that a whole v1 family an old fx left readable by others needs none, and the family still converts", async () => {
    const fixture = createFixture("fx-session-readable-v1-");
    const gateway = startFakeGateway([fakeGatewayFinalText("READABLE_V1_CONTINUED")]);
    try {
      const ids = copyV1Fixture(fixture.home, "family", 3);
      // An old release left every folder 0755 and every file 0644, its
      // lock files and the root's subagent folder too (D61).
      const sessions = join(fixture.home, ".fx", "sessions");
      const readable = (path: string) => {
        if (lstatSync(path).isDirectory()) {
          chmodSync(path, 0o755);
          for (const name of readdirSync(path)) readable(join(path, name));
        } else chmodSync(path, 0o644);
      };
      for (const id of ids) readable(join(sessions, id));
      const id = ids[0]!;
      const source = join(sessions, id);
      const before = savedFileHashes(source);
      const env = gatewayEnv(fixture, gateway);

      const json = await runFx(["session", "recover", id, "--json"], { cwd: fixture.workspace, env, timeoutMs: TIMEOUT });
      expect(json.code).toBe(1);
      expect(json.stderr).toBe("");
      expect(JSON.parse(json.stdout).code).toBe("SessionRecoveryNotNeeded");
      const text = await runFx(["session", "recover", id], { cwd: fixture.workspace, env, timeoutMs: TIMEOUT });
      expect(text.code).toBe(1);
      expect(text.stdout).toBe("");
      expect(text.stderr).toBe("fx session: recovery was refused because the session has a valid commit boundary; resume it normally\n");
      // Nothing was copied, and the v1 folder keeps its files and modes.
      expect(savedFileHashes(source)).toEqual(before);
      expect(lstatSync(join(source, "session.lock")).mode & 0o777).toBe(0o644);
      expect(readdirSync(sessions).sort()).toEqual([...ids].sort());
      expect(gateway.requests).toHaveLength(0);

      // Resuming it, as recover said to, converts the family.
      const continued = await continueSession(fixture, gateway, id);
      expect(continued.code).toBe(0);
      expect(withoutConversionNotice(continued.stderr)).toBe("");
      expect(JSON.parse(continued.stdout)).toMatchObject({ session_id: id, output: "READABLE_V1_CONTINUED" });
      expect(existsSync(source)).toBe(false);

      // One with a saved tool result shows read only, and needs no recovery.
      const [side] = copyV1Fixture(fixture.home, "side");
      readable(join(sessions, side!));
      const shown = await runFx(["session", side!, "--json"], { cwd: fixture.workspace, env, timeoutMs: TIMEOUT });
      expect(shown.stderr).toBe("");
      expect(shown.code).toBe(0);
      expect(JSON.parse(shown.stdout).history_len).toBe(1);
      const sideRecover = await runFx(["session", "recover", side!, "--json"], { cwd: fixture.workspace, env, timeoutMs: TIMEOUT });
      expect(sideRecover.code).toBe(1);
      expect(JSON.parse(sideRecover.stdout).code).toBe("SessionRecoveryNotNeeded");
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 2);

  test("a v1 session folder others can write is refused as unsafe by show, recover, convert and resume, and stays", async () => {
    const fixture = createFixture("fx-session-writable-v1-");
    const gateway = startFakeGateway([fakeGatewayFinalText("WRITABLE_V1_CONTINUED")]);
    try {
      const [id] = copyV1Fixture(fixture.home, "side");
      const source = join(fixture.home, ".fx", "sessions", id!);
      chmodSync(source, 0o757);
      const before = savedFileHashes(source);
      const env = gatewayEnv(fixture, gateway);
      const run = (args: string[]) => runFx(args, { cwd: fixture.workspace, env, timeoutMs: TIMEOUT });
      // Show and recover give the reason, with the folder and the fix.
      for (const [args, verb] of [[["session", id!], "read"], [["session", "recover", id!], "recovered"]] as const) {
        const message = `session ${id} can't be ${verb} safely: ${othersCanWrite(id!)}`;
        const text = await run([...args]);
        expect(text.code).toBe(1);
        expect(text.stdout).toBe("");
        expect(text.stderr).toBe(`fx session: ${message}\n`);
        const json = await run([...args, "--json"]);
        expect(json.code).toBe(1);
        expect(JSON.parse(json.stdout)).toMatchObject({ kind: "session", code: "DurablePathUnsafe", error: message });
      }
      // In text mode fx ask says why once.
      const asked = await run(["ask", "--auto", "--resume", id!, "Continue after recovery."]);
      expect(asked.code).toBe(1);
      expect(withoutConversionNotice(asked.stderr)).toBe(`fx ask: the session can't be converted: ${othersCanWrite(id!)}\n`);
      const converted = await run(["sessions", "convert"]);
      expect(converted.code).toBe(1);
      expect(converted.stdout).toContain(`${id}: unreadable: ${othersCanWrite(id!)}`);
      const resumed = await continueSession(fixture, gateway, id!);
      expect(resumed.code).not.toBe(0);
      expect(resumed.stderr).toContain(othersCanWrite(id!));
      expect(gateway.requests).toHaveLength(0);
      // The v1 folder stays as it was, and nothing was copied.
      expect(savedFileHashes(source)).toEqual(before);
      expect(lstatSync(source).mode & 0o777).toBe(0o757);
      expect(existsSync(storeRoot(fixture.home)) ? readdirSync(storeRoot(fixture.home)) : []).toEqual([]);

      // Made readable by others only, it converts (D61).
      chmodSync(source, 0o755);
      const after = await continueSession(fixture, gateway, id!);
      expect(after.code).toBe(0);
      expect(JSON.parse(after.stdout)).toMatchObject({ session_id: id, output: "WRITABLE_V1_CONTINUED" });
      expect(existsSync(source)).toBe(false);

      // Its v1 copy comes back, writable by others: v2 holds the session,
      // so convert keeps the copy and reports nothing, run after run.
      copyV1Fixture(fixture.home, "side");
      chmodSync(source, 0o757);
      for (let run_ = 0; run_ < 2; run_ += 1) {
        const again = await run(["sessions", "convert"]);
        expect(again.code).toBe(0);
        expect(again.stdout).toContain("converted 0, busy 0, unreadable 0");
      }
      expect(existsSync(source)).toBe(true);
      expect((await run(["session", id!])).code).toBe(0);
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 2);

  test("a v1 subagent folder or session file others can write is refused with its path and the fix, and stays", async () => {
    const fixture = createFixture("fx-session-writable-v1-parts-");
    const gateway = startFakeGateway([]);
    try {
      const env = gatewayEnv(fixture, gateway);
      const run = (args: string[]) => runFx(args, { cwd: fixture.workspace, env, timeoutMs: TIMEOUT });
      const sessions = join(fixture.home, ".fx", "sessions");

      // A family whose subagent's folder others can write.
      const [root, child] = copyV1Fixture(fixture.home, "family", 3);
      const childFolder = join(sessions, child!);
      chmodSync(childFolder, 0o757);
      const reason = `its subagent ${child}: ${othersCanWrite(child!)}`;
      const converted = await run(["sessions", "convert"]);
      expect(converted.code).toBe(1);
      expect(converted.stdout).toContain(`${root}: unreadable: ${reason}`);
      const resumed = await continueSession(fixture, gateway, root!);
      expect(resumed.code).not.toBe(0);
      expect(resumed.stderr).toContain(reason);
      const recovered = await run(["session", "recover", root!, "--json"]);
      expect(recovered.code).toBe(1);
      expect(JSON.parse(recovered.stdout).code).toBe("DurablePathUnsafe");
      expect(existsSync(join(sessions, root!))).toBe(true);
      expect(existsSync(childFolder)).toBe(true);

      // A session whose events file others can write.
      const [side] = copyV1Fixture(fixture.home, "side");
      const sideFolder = join(sessions, side!);
      chmodSync(join(sideFolder, "events.jsonl"), 0o646);
      for (const args of [["session", side!, "--json"], ["session", "recover", side!, "--json"]]) {
        const result = await run(args);
        expect(result.code).toBe(1);
        expect(JSON.parse(result.stdout).code).toBe("DurablePathUnsafe");
      }
      expect((await run(["sessions", "convert"])).stdout).toContain(`${side}: unreadable: ${othersCanWrite(side!, "events.jsonl")}`);
      expect(existsSync(sideFolder)).toBe(true);
      expect(gateway.requests).toHaveLength(0);
      expect(existsSync(storeRoot(fixture.home)) ? readdirSync(storeRoot(fixture.home)) : []).toEqual([]);
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 2);

  for (const { checkpointedTurn, fullCoverage } of [
    { checkpointedTurn: false, fullCoverage: false },
    { checkpointedTurn: true, fullCoverage: false },
    { checkpointedTurn: false, fullCoverage: true },
  ]) {
    test(`current conversation recovery preserves exact checkpoints and artifacts with open=${checkpointedTurn} full coverage=${fullCoverage}`, async () => {
      const fixture = createFixture("fx-session-current-copy-");
      const responses: Response[] = [];
      const gateway = startFakeGateway(responses);
      try {
        // One saved command result, under tool-results/ and logs/commands/.
        const [id] = copyV1Fixture(fixture.home, "side");
        const source = join(fixture.home, ".fx", "sessions", id!);
        const eventPath = join(source, "events.jsonl");
        const metadataPath = join(source, "session.json");
        const metadata = JSON.parse(readFileSync(metadataPath, "utf8"));
        metadata.title = "Recovered work keeps its chosen title";
        writeFileSync(metadataPath, JSON.stringify(metadata), { mode: 0o600 });
        const records = readFileSync(eventPath, "utf8").trimEnd().split("\n").map(JSON.parse);
        if (fullCoverage) records[0].event.user.work_id = "covered-recovery-work";
        const stored = records.find((record) => record.event.tool_result).event.tool_result;
        const coverage = fullCoverage ? records[records.length - 1].seq : 1;
        const append = (event: object) => records.push({
          schema_version: 1, seq: records.length + 1, timestamp_ms: Date.now(), event,
        });
        append({ context_checkpoint: { covers_through_seq: coverage, summary: "<context_handoff>Saved command completed.</context_handoff>" } });
        append({ context_checkpoint: { covers_through_seq: coverage, summary: "<context_handoff>Retain the completed command and its result.</context_handoff>" } });
        if (checkpointedTurn) {
          append({ user: { text: "Keep the already completed stored read.", work_id: "checkpointed-recovery-work" } });
          append({ tool_call: { call_id: "checkpointed-read", tool_name: "read_tool_result", arguments_json: JSON.stringify({ handle: stored.artifact_ref }) } });
          append({ tool_result: { ...stored, call_id: "checkpointed-read", tool_name: "read_tool_result" } });
          append({ context_checkpoint: { covers_through_seq: 1, summary: "<context_handoff>Checkpointed read is already complete.</context_handoff>" } });
        }
        const prefix = records.map((record) => JSON.stringify(record)).join("\n") + "\n";
        writeFileSync(eventPath, prefix + "invalid CORRUPT_TAIL_MUST_NOT_REPLAY\n", { mode: 0o600 });
        const before = savedFileHashes(source);
        const recovered = await runFx(["session", "recover", id!, "--json"], {
          cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), timeoutMs: TIMEOUT,
        });
        expect(recovered.code).toBe(0);
        expect(recovered.stderr).toBe("");
        const result = JSON.parse(recovered.stdout);
        expect(result).toMatchObject({ kind: "session_recovery", source_id: id, status: "recovered", permission_rules_dropped: false });
        expect(result.recovered_id).not.toBe(id);
        expect(gateway.requests).toHaveLength(0);
        expect(savedFileHashes(source)).toEqual(before);
        // The copy keeps the title, the good turns and the newest summary, but
        // not the damaged tail; an open turn the checkpoint saw ends
        // interrupted.
        const text = savedText(fixture.home, result.recovered_id);
        expect(text).toContain(metadata.title);
        expect(text).toContain("Retain the completed command and its result.");
        expect(text).not.toContain("CORRUPT_TAIL_MUST_NOT_REPLAY");
        const history = (await savedSession(fixture.home, result.recovered_id)).history;
        expect(history.at(-1).kind === "interrupted").toBe(checkpointedTurn);
        // Every side file comes along byte for byte.
        const blobs = join(sessionDir(fixture.home, result.recovered_id), "blobs");
        const copied = new Set(readdirSync(blobs).map((hash) => createHash("sha256").update(readFileSync(join(blobs, hash))).digest("hex")));
        for (const [path, digest] of Object.entries(before)) {
          if (path.startsWith("tool-results/") || path.startsWith("logs/commands/")) expect(copied.has(digest)).toBe(true);
        }

        responses.push(
          fakeGatewayToolCall("read-recovered", "read_tool_result", { request: { handle: stored.artifact_ref, query: "12760" } }),
          fakeGatewayFinalText("RECOVERED_CONTINUATION_SAVED"),
        );
        const tracePath = join(fixture.root, "continue.trace.log");
        const continued = await runFx(["ask", "--json", "--full-access", "--resume", result.recovered_id, "Read the retained result. Do not repeat completed commands."], {
          cwd: fixture.workspace,
          env: { ...gatewayEnv(fixture, gateway), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "tool,session,agent" },
          timeoutMs: TIMEOUT,
        });
        expect(continued.code).toBe(0);
        expect(JSON.parse(continued.stdout)).toMatchObject({ output: "RECOVERED_CONTINUATION_SAVED", tool_calls: [{ name: "read_tool_result", status: "success" }] });
        expect(gateway.requests).toHaveLength(2);
        // Only the read ran; the saved command did not run again.
        const executionStarts = readFileSync(tracePath, "utf8").split("\n")
          .filter((line) => line.includes("[tool] event=execution_start "));
        expect(executionStarts).toHaveLength(1);
        expect(executionStarts[0]).toContain("call_id=read-recovered name=read_tool_result");
        const read = savedToolResults((await savedSession(fixture.home, result.recovered_id)).history)
          .find((entry) => entry.tool_call_id === "read-recovered");
        expect(read?.status).toBe("success");
        expect(read?.output).toContain("12760");
        expect(savedFileHashes(source)).toEqual(before);
        const inspected = await runFx(["session", "--id", result.recovered_id, "--json"], {
          cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), timeoutMs: TIMEOUT,
        });
        expect(inspected.code).toBe(0);
        expect(inspected.stderr).toBe("");
        expect(inspected.stdout).toContain("RECOVERED_CONTINUATION_SAVED");
      } finally {
        gateway.stop();
        rmSync(fixture.root, { recursive: true, force: true });
      }
    }, TIMEOUT);
  }

  for (const tail of ["", "invalid tail\n"]) {
    test(`current recovery excludes checkpoint splitting a call/result pair with tail=${tail.length > 0}`, async () => {
      const fixture = createFixture("fx-session-current-cut-");
      const responses: Response[] = [];
      const gateway = startFakeGateway(responses);
      try {
        const [id] = copyV1Fixture(fixture.home, "side");
        const source = join(fixture.home, ".fx", "sessions", id!);
        const eventPath = join(source, "events.jsonl");
        const prefix = readFileSync(eventPath, "utf8");
        const records = prefix.trimEnd().split("\n").map(JSON.parse);
        const callSeq = records.find((record) => record.event.tool_call).seq;
        appendFileSync(eventPath, JSON.stringify({ schema_version: 1, seq: records.at(-1).seq + 1, timestamp_ms: Date.now(), event: {
          context_checkpoint: { covers_through_seq: callSeq, summary: "INVALID_SPLIT_CHECKPOINT" },
        } }) + "\n" + tail);
        const before = savedFileHashes(source);
        const recovered = await runFx(["session", "recover", id!, "--json"], {
          cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), timeoutMs: TIMEOUT,
        });
        if (!tail) {
          // Nothing else is damaged, so the session converts as it is (D75):
          // the summary covers the whole first turn, call and result alike.
          expect(recovered.code).toBe(1);
          expect(JSON.parse(recovered.stdout).code).toBe("SessionRecoveryNotNeeded");
          expect(savedFileHashes(source)).toEqual(before);
          responses.push(fakeGatewayFinalText("CUT_CONTINUED"));
          const converted = await continueSession(fixture, gateway, id!);
          expect(converted.code).toBe(0);
          expect(JSON.parse(converted.stdout).output).toBe("CUT_CONTINUED");
          // The model gets the summary, then the whole first turn: its call
          // always with its result.
          const prompt = JSON.parse(gateway.requests[0]!.body).prompt.filter((message: any) => message.role !== "system");
          expect(JSON.stringify(prompt[0].content)).toContain("INVALID_SPLIT_CHECKPOINT");
          expect(prompt.slice(1).map((message: any) => message.role)).toEqual(["user", "assistant", "tool", "assistant", "user"]);
          return;
        }
        expect(recovered.code).toBe(0);
        expect(recovered.stderr).toBe("");
        const result = JSON.parse(recovered.stdout);
        expect(result.status).toBe("recovered");
        // The copy is the turn before the checkpoint, which it leaves out.
        expect((await savedSession(fixture.home, result.recovered_id)).history_len).toBe(1);
        expect(savedText(fixture.home, result.recovered_id)).not.toContain("INVALID_SPLIT_CHECKPOINT");
        expect(savedFileHashes(source)).toEqual(before);
        const inspected = await runFx(["session", "--id", result.recovered_id, "--json"], {
          cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), timeoutMs: TIMEOUT,
        });
        expect(inspected.code).toBe(0);
        expect(inspected.stderr).toBe("");
        expect(inspected.stdout).toContain("CONV_CALLS_DONE");
        responses.push(fakeGatewayFinalText("CUT_CONTINUED"));
        const continued = await continueSession(fixture, gateway, result.recovered_id);
        expect(continued.code).toBe(0);
        expect(JSON.parse(continued.stdout).output).toBe("CUT_CONTINUED");
        expect(gateway.requests).toHaveLength(1);
        expect(savedFileHashes(source)).toEqual(before);
      } finally {
        gateway.stop();
        rmSync(fixture.root, { recursive: true, force: true });
      }
    }, TIMEOUT);
  }

  for (const damage of ["missing-result", "changed-result"] as const) {
    test(`current conversation recovery copies past a ${damage} and says it could not verify it`, async () => {
      const fixture = createFixture("fx-session-current-unverified-");
      const gateway = startFakeGateway([fakeGatewayFinalText("UNVERIFIED_CONTINUED")]);
      try {
        const [id] = copyV1Fixture(fixture.home, "side");
        const source = join(fixture.home, ".fx", "sessions", id!);
        appendFileSync(join(source, "events.jsonl"), "invalid tail\n");
        const [artifact] = readdirSync(join(source, "tool-results"));
        const artifactPath = join(source, "tool-results", artifact!);
        if (damage === "missing-result") rmSync(artifactPath);
        else {
          const bytes = readFileSync(artifactPath);
          bytes[0] ^= 1;
          writeFileSync(artifactPath, bytes);
        }
        const before = savedFileHashes(source);
        const recovered = await runFx(["session", "recover", id!, "--json"], {
          cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), timeoutMs: TIMEOUT,
        });
        // The conversation is copied without that file, and recover says so
        // with its partial-recovery exit (D74); v1 refused the whole recovery.
        expect(recovered.code).toBe(1);
        expect(recovered.stderr).toBe("");
        const result = JSON.parse(recovered.stdout);
        expect(result).toMatchObject({ kind: "session_recovery", source_id: id, status: "recovered_with_unverified_artifacts" });
        expect(savedFileHashes(source)).toEqual(before);
        const continued = await runFx(["ask", "--json", "--resume", result.recovered_id, "What did the command print?"], {
          cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), timeoutMs: TIMEOUT,
        });
        expect(continued.code).toBe(0);
        expect(gateway.requests[0]!.body).toContain("Saved tool-result content is unavailable.");
        expect(gateway.requests).toHaveLength(1);
      } finally {
        gateway.stop();
        rmSync(fixture.root, { recursive: true, force: true });
      }
    }, TIMEOUT);
  }

  for (const damage of ["metadata", "private-child", "private-marker", "first-record"] as const) {
    test(`current conversation recovery refuses ${damage} without publishing a copy`, async () => {
      const fixture = createFixture("fx-session-current-refusal-");
      const gateway = startFakeGateway([]);
      try {
        const [id] = copyV1Fixture(fixture.home, "side");
        const source = join(fixture.home, ".fx", "sessions", id!);
        const eventPath = join(source, "events.jsonl");
        const committed = readFileSync(eventPath, "utf8");
        if (damage === "metadata" || damage === "private-child") {
          const metadataPath = join(source, "session.json");
          const metadata = JSON.parse(readFileSync(metadataPath, "utf8"));
          if (damage === "metadata") metadata.id = "different-session";
          else metadata.subagent_child = true;
          writeFileSync(metadataPath, JSON.stringify(metadata), { mode: 0o600 });
        } else if (damage === "private-marker") {
          mkdirSync(join(source, "subagent"), { recursive: true, mode: 0o700 });
          writeFileSync(join(source, "subagent", "owner.json"), "{}", { mode: 0o600 });
          appendFileSync(eventPath, "invalid tail\n");
        } else if (damage === "first-record") {
          writeFileSync(eventPath, "[" + committed.slice(1), { mode: 0o600 });
        } else {
          appendFileSync(eventPath, "invalid tail\n");
          const record = committed.trimEnd().split("\n").map(JSON.parse)
            .find((frame) => frame.event.tool_result).event.tool_result;
          const artifactPath = join(source, "tool-results", record.artifact_ref);
          if (damage === "missing-result") rmSync(artifactPath);
          else {
            const bytes = readFileSync(artifactPath);
            bytes[0] ^= 1;
            writeFileSync(artifactPath, bytes);
          }
        }
        const before = savedFileHashes(source);
        const result = await runFx(["session", "recover", id!, "--json"], {
          cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), timeoutMs: TIMEOUT,
        });
        expect(result.code).toBe(1);
        expect(result.stderr).toBe("");
        expect(JSON.parse(result.stdout).code).toBe(damage === "private-child" || damage === "private-marker" ? "SessionNotFound" : "SessionRecoveryBoundaryInvalid");
        expect(savedFileHashes(source)).toEqual(before);
        const sessionRoot = join(fixture.home, ".fx", "sessions");
        expect(readdirSync(sessionRoot).filter((name) => existsSync(join(sessionRoot, name, "session.json")))).toEqual([id!]);
        // No copy was published.
        expect(existsSync(storeRoot(fixture.home)) ? savedSessionIds(fixture.home) : []).toEqual([]);
        expect(gateway.requests).toHaveLength(0);
      } finally {
        gateway.stop();
        rmSync(fixture.root, { recursive: true, force: true });
      }
    }, TIMEOUT);
  }

  test.skipIf(!tmuxAvailable())("resume picker discovers a checkpoint from an unfinished first turn", async () => {
    const fixture = createFixture("fx-session-first-checkpoint-");
    const gateway = startFakeGateway([fakeGatewayFinalText("CHECKPOINT_TURN_RECOVERED")]);
    let tui: TmuxSession | null = null;
    try {
      const [sessionId] = copyV1Fixture(fixture.home, "plain", 1, fixture.workspace) as [string];
      const eventsPath = join(fixture.home, ".fx", "sessions", sessionId, "events.jsonl");
      const checkpoint = [
        { user: { text: "unfinished first request", images: [], work_id: null } },
        { context_checkpoint: { covers_through_seq: 1, summary: "<context_handoff>FIRST_CHECKPOINT_FACT</context_handoff>" } },
      ].map((event, index) => JSON.stringify({
        schema_version: 1, seq: index + 1, timestamp_ms: Date.now(), event,
      })).join("\n") + "\n";
      writeFileSync(eventsPath, checkpoint, { mode: 0o600 });
      const listed = await runFx(["sessions", "--json"], {
        cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), timeoutMs: TIMEOUT,
      });
      expect(listed.code).toBe(0);
      expect(JSON.parse(listed.stdout).sessions.map((entry: { id: string }) => entry.id))
        .toContain(sessionId);
      expect(JSON.parse(listed.stdout).sessions[0].history_len).toBe(0);
      expect(JSON.parse(listed.stdout).sessions[0]).not.toHaveProperty("has_checkpoint");
      expect(readFileSync(eventsPath, "utf8")).toBe(checkpoint);

      const stderrPath = join(fixture.root, "tui.stderr");
      tui = await TmuxSession.create({ cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), stderrPath });
      await tui.waitForComposer(TIMEOUT);
      await tui.sendText("/resume");
      await tui.waitForText("CONV_FIRST", TIMEOUT);
      // Listing it converts nothing.
      expect(readFileSync(eventsPath, "utf8")).toBe(checkpoint);
      await tui.sendKeys("Enter");
      await tui.waitForText("unfinished first request", TIMEOUT);
      await tui.waitForComposer(TIMEOUT);
      await tui.sendText("Continue after checkpoint.");
      await tui.waitForPane(() => existsSync(join(sessionDir(fixture.home, sessionId), "log.jsonl")) &&
        savedText(fixture.home, sessionId).includes("CHECKPOINT_TURN_RECOVERED"), TIMEOUT);
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(gateway.requests).toHaveLength(1);
      expect(gateway.requests[0]!.body).toContain("FIRST_CHECKPOINT_FACT");
    } finally {
      await tui?.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())("latest resume ignores unrelated history and unfinished migration", async () => {
    const fixture = createFixture("fx-continue-isolated-discovery-");
    const gateway = startFakeGateway([fakeGatewayFinalText("CONTINUE_DISCOVERY_OK")]);
    let tui: TmuxSession | null = null;
    try {
      const [id] = copyV1Fixture(fixture.home, "plain", 1, fixture.workspace) as [string];
      const sessions = join(fixture.home, ".fx", "sessions");
      const unpublished = join(sessions, "unpublished");
      mkdirSync(unpublished, { mode: 0o700 });
      writeFileSync(join(unpublished, "session.lock"), "", { mode: 0o600 });
      const metadata = JSON.parse(readFileSync(join(sessions, id, "session.json"), "utf8"));
      const foreign = join(sessions, "foreign-history");
      mkdirSync(foreign, { mode: 0o700 });
      writeFileSync(join(foreign, "session.json"), JSON.stringify({
        ...metadata, id: "foreign-history", workspace_root: "/another-workspace",
      }), { mode: 0o600 });
      writeFileSync(join(foreign, "events.jsonl"), "UNRELATED_UNREADABLE_HISTORY\n", { mode: 0o600 });
      const fenced = join(sessions, "foreign-fenced");
      mkdirSync(fenced, { mode: 0o700 });
      writeFileSync(join(fenced, "session.json"), JSON.stringify({
        schema_version: 1, id: "foreign-fenced", created_at_ms: 1,
        updated_at_ms: Date.now(), workspace_root: "/another-workspace",
        conversation_language: "en", history_len: 0, history: [],
      }), { mode: 0o600 });
      writeFileSync(join(fenced, "authority.pending.json"), "pending", { mode: 0o600 });
      const foreignBefore = savedFileHashes(foreign);
      const fencedBefore = savedFileHashes(fenced);
      const stderrPath = join(fixture.root, "continue.stderr");
      tui = await TmuxSession.create({
        cmd: `${JSON.stringify(FX_BIN)} --resume last`,
        cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), stderrPath,
      });
      await tui.waitForComposer(TIMEOUT);
      await tui.waitForText("CONV_FIRST_ANSWER", TIMEOUT);
      await tui.sendText("Continue the same conversation.");
      await tui.waitForReplyAndTurnEnd("CONTINUE_DISCOVERY_OK", TIMEOUT);
      await tui.waitForComposer(TIMEOUT);
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(gateway.requests).toHaveLength(1);
      expect(gateway.requests[0]!.body).toContain("CONV_FIRST_ANSWER");
      expect(savedText(fixture.home, id)).toContain("CONTINUE_DISCOVERY_OK");
      expect(savedFileHashes(foreign)).toEqual(foreignBefore);
      expect(savedFileHashes(fenced)).toEqual(fencedBefore);
    } finally {
      await tui?.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, TIMEOUT);


  for (const { version, entry } of [
    { version: 2, entry: "-r" },
    { version: 3, entry: "/resume" },
    { version: 4, entry: "--resume id" },
  ] as const) {
    test.skipIf(!tmuxAvailable())(`legacy v${version} checkpoint resumes through ${entry} and survives close/reopen`, async () => {
      const fixture = createFixture("fx-legacy-resume-flow-");
      const legacy = createLegacySession(fixture, version);
      const gateway = startFakeGateway([
        fakeGatewayFinalText("LEGACY_EXACT_REOPEN_SAVED"),
        fakeGatewayFinalText("LEGACY_CONTINUE_SAVED"),
      ], LEGACY_GATEWAY_OPTIONS);
      let tui: TmuxSession | null = null;
      try {
        const before = savedFileHashes(legacy.source);
        const inspected = await runFx(["session", "--id", legacy.id, "--json"], {
          cwd: fixture.workspace, env: legacyGatewayEnv(fixture, gateway), timeoutMs: TIMEOUT,
        });
        expect(inspected.code).toBe(0);
        expect(inspected.stderr).toBe("");
        expect(inspected.stdout).toContain(LEGACY_ANSWER);
        expect(savedFileHashes(legacy.source)).toEqual(before);
        expect(gateway.requests).toHaveLength(0);

        const sessionsRoot = join(fixture.home, ".fx", "sessions");
        expect(readdirSync(sessionsRoot)).toEqual([legacy.id]);
        // The new store's sessions: none until the legacy one converts, then
        // only it, as no blank session is ever kept.
        const savedSessions = () => existsSync(storeRoot(fixture.home)) ? savedSessionIds(fixture.home) : [];
        const initialArgs = entry === "/resume" ? [] : entry === "-r" ? ["-r"] : ["--resume", legacy.id];
        // `-c` opens the session the app last worked in, so it comes after the
        // exact reopen's turn: the first open, with no turn, is not work (D104).
        for (const [index, args] of [initialArgs, ["--resume", legacy.id], ["-c"]].entries()) {
          const stderrPath = join(fixture.root, `legacy-${index}.stderr`);
          tui = await TmuxSession.create({
            cmd: [FX_BIN, ...args].map((arg) => JSON.stringify(arg)).join(" "),
            cwd: fixture.workspace, env: legacyGatewayEnv(fixture, gateway), stderrPath,
          });
          if (index === 0 && entry !== "--resume id") {
            if (entry === "/resume") {
              await tui.waitForComposer(TIMEOUT);
              // A fresh session saves nothing before its first turn.
              expect(savedSessions()).toEqual([]);
              await tui.sendText("/resume");
            }
            await tui.waitForText(LEGACY_TITLE, TIMEOUT);
            expect(savedFileHashes(legacy.source)).toEqual(before);
            expect(gateway.requests).toHaveLength(0);
            await tui.sendKeys("Enter");
          }
          await tui.waitForText(LEGACY_PARTIAL, TIMEOUT);
          await tui.waitForComposer(TIMEOUT);
          // The opened session converted, and the untouched startup one was
          // never saved.
          expect(savedSessions()).toEqual([legacy.id]);
          const scrollback = await tui.captureFullScrollbackEscapes();
          expect(scrollback).toContain(LEGACY_ANSWER);
          expect(scrollback.split(LEGACY_PARTIAL)).toHaveLength(2);
          await expectLegacyConverted(fixture.home, legacy.id);
          expect(gateway.requests).toHaveLength(Math.max(0, index - 1));
          expect(gateway.classifierRequests).toHaveLength(0);

          // First close without a prompt; reopening must not resurrect recovery work.
          if (index > 0) {
            const reply = index === 1 ? "LEGACY_EXACT_REOPEN_SAVED" : "LEGACY_CONTINUE_SAVED";
            await tui.sendText(`Continue the migrated conversation after reopen ${index}.`);
            await tui.waitForText(reply, TIMEOUT);
            await tui.waitForComposer(TIMEOUT);
            await tui.waitForPane(() => existsSync(join(sessionDir(fixture.home, legacy.id), "log.jsonl")) && savedText(fixture.home, legacy.id).includes(reply), TIMEOUT);
            expect(gateway.requests).toHaveLength(index);
            expectLegacyRequest(gateway.requests[index - 1]!);
            await expectLegacyConverted(fixture.home, legacy.id);
          }
          await tui.sendText("/quit");
          expect(await tui.waitForSessionEnd(TIMEOUT)).toBe(true);
          expect(readFileSync(stderrPath, "utf8")).toBe("");
          expect(gateway.requests).toHaveLength(index);
          expect(gateway.classifierRequests).toHaveLength(0);
          expect(savedSessions()).toEqual([legacy.id]);
          await tui.kill();
          tui = null;
        }
        expect(readFileSync(join(fixture.root, "legacy.trace.log"), "utf8"))
          .not.toContain("[tool] event=execution_start ");
        expect(savedSessions()).toEqual([legacy.id]);
      } finally {
        await tui?.kill();
        gateway.stop();
        rmSync(fixture.root, { recursive: true, force: true });
      }
    }, TIMEOUT * 3);
  }

  test("legacy ask resume fails closed at a bad watermark then preserves archived evidence on retry", async () => {
    const fixture = createFixture("fx-legacy-ask-recovery-");
    const legacy = createLegacySession(fixture, 4);
    const gateway = startFakeGateway([
      fakeGatewayFinalText("LEGACY_ASK_SAVED"),
      fakeGatewayFinalText("LEGACY_ASK_REOPEN_SAVED"),
    ], LEGACY_GATEWAY_OPTIONS);
    try {
      const watermark = readFileSync(legacy.watermarkPath, "utf8");
      writeFileSync(legacy.watermarkPath, JSON.stringify({
        ...JSON.parse(watermark), through_event_log_bytes: Buffer.byteLength(readFileSync(join(legacy.source, "events.jsonl"))) - 1,
      }));
      const before = savedFileHashes(legacy.source);
      const failed = await runFx(["ask", "--json", "--auto", "--resume", legacy.id, "Do not run with invalid history."], {
        cwd: fixture.workspace, env: legacyGatewayEnv(fixture, gateway), timeoutMs: TIMEOUT,
      });
      expect(failed.timedOut).toBe(false);
      expect(failed.code).toBe(1);
      expect(gateway.requests).toHaveLength(0);
      expect(gateway.classifierRequests).toHaveLength(0);
      expect(savedFileHashes(legacy.source)).toEqual(before);
      expect(readdirSync(join(fixture.home, ".fx", "sessions"))).toEqual([legacy.id]);
      writeFileSync(legacy.watermarkPath, watermark);

      for (const [index, args] of [["--resume", legacy.id], ["--resume", "last"]].entries()) {
        const result = await runFx(["ask", "--json", "--auto", ...args, "Continue the synthetic saved conversation."], {
          cwd: fixture.workspace, env: legacyGatewayEnv(fixture, gateway), timeoutMs: TIMEOUT,
        });
        expect(result.code).toBe(0);
        expect(withoutConversionNotice(result.stderr)).toBe("");
        expect(JSON.parse(result.stdout)).toMatchObject({
          session_id: legacy.id, model: FAKE_GATEWAY_MODEL, tool_calls: [],
          output: index === 0 ? "LEGACY_ASK_SAVED" : "LEGACY_ASK_REOPEN_SAVED",
        });
        expect(gateway.requests).toHaveLength(index + 1);
        expectLegacyRequest(gateway.requests[index]!);
        await expectLegacyConverted(fixture.home, legacy.id);
      }
      expect(gateway.requests[1]!.body).toContain("LEGACY_ASK_SAVED");
      expect(readFileSync(join(fixture.root, "legacy.trace.log"), "utf8"))
        .not.toContain("[tool] event=execution_start ");
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 2);

  for (const kind of ["recovery_checkpoint_cleared", "history_turn_committed"] as const) {
    test(`legacy ask resume does not resurrect a checkpoint superseded by ${kind}`, async () => {
      const fixture = createFixture("fx-legacy-checkpoint-superseded-");
      const legacy = createLegacySession(fixture, 4);
      const gateway = startFakeGateway([fakeGatewayFinalText("SUPERSESSION_ASK_SAVED")], LEGACY_GATEWAY_OPTIONS);
      try {
        const eventsPath = join(legacy.source, "events.jsonl");
        const events = readFileSync(eventsPath, "utf8");
        const records = events.trimEnd().split("\n").map(JSON.parse);
        const watermark = JSON.parse(readFileSync(legacy.watermarkPath, "utf8"));
        const supersedingAnswer = "LEGACY_SUPERSEDING_ANSWER";
        const event = {
          schema_version: 1, log_generation: watermark.log_generation,
          seq: watermark.through_seq + 1, event_id: "04".repeat(16), timestamp_ms: 40, kind,
          payload: kind === "recovery_checkpoint_cleared" ? {} : {
            ...records[1].payload,
            turn: {
              ...records[1].payload.turn,
              user: records[2].payload.checkpoint.user,
              assistant: supersedingAnswer,
            },
          },
        };
        const appended = JSON.stringify(event) + "\n";
        appendFileSync(eventsPath, appended);
        // Leave the derived manifest stale; the committed watermark owns the replay boundary.
        writeFileSync(legacy.watermarkPath, JSON.stringify({
          ...watermark, through_seq: event.seq, through_event_id: event.event_id,
          through_event_log_bytes: Buffer.byteLength(events + appended),
        }) + "\n");

        expect(gateway.requests).toHaveLength(0);
        const prompt = "Continue after the superseding legacy event.";
        const result = await runFx(["ask", "--json", "--auto", "--resume", legacy.id, prompt], {
          cwd: fixture.workspace, env: legacyGatewayEnv(fixture, gateway), timeoutMs: TIMEOUT,
        });
        expect(result.code).toBe(0);
        expect(withoutConversionNotice(result.stderr)).toBe("");
        expect(JSON.parse(result.stdout)).toMatchObject({
          session_id: legacy.id, output: "SUPERSESSION_ASK_SAVED", tool_calls: [],
        });
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.classifierRequests).toHaveLength(0);
        const request = gateway.requests[0]!.body;
        expect(request).toContain(prompt);
        expect(request).toContain(LEGACY_ANSWER);
        expect(request).not.toContain(LEGACY_PARTIAL);
        expect(request).not.toContain(LEGACY_TOOL_EVIDENCE);
        const migrated = savedText(fixture.home, legacy.id);
        expect(migrated).toContain(LEGACY_ANSWER);
        expect(migrated).toContain("SUPERSESSION_ASK_SAVED");
        expect(migrated).not.toContain(LEGACY_PARTIAL);
        expect(migrated).not.toContain(LEGACY_TOOL_CALL_ID);
        expect(migrated).not.toContain(LEGACY_TOOL_EVIDENCE);
        expect((await savedSession(fixture.home, legacy.id)).history.filter((turn: any) => turn.kind === "interrupted"))
          .toHaveLength(0);
        if (kind === "history_turn_committed") {
          expect(request).toContain(supersedingAnswer);
          expect(migrated).toContain(supersedingAnswer);
        }
        expect(readFileSync(join(fixture.root, "legacy.trace.log"), "utf8"))
          .not.toContain("[tool] event=execution_start ");
      } finally {
        gateway.stop();
        rmSync(fixture.root, { recursive: true, force: true });
      }
    }, TIMEOUT);
  }

  for (const { target, fileName, fenced } of [
    { target: "event log", fileName: "events.jsonl", fenced: false },
    { target: "fenced legacy snapshot", fileName: "session.legacy.json", fenced: true },
  ]) {
    test.skipIf(process.platform === "win32")(`ask resume last rejects a FIFO ${target} promptly without writes`, async () => {
      const fixture = createFixture("fx-session-fifo-");
      const gateway = startFakeGateway([]);
      try {
        const id = fenced ? "fenced-legacy-fifo" : copyV1Fixture(fixture.home, "plain", 1, fixture.workspace)[0]!;
        const source = join(fixture.home, ".fx", "sessions", id);
        if (fenced) {
          mkdirSync(source, { recursive: true, mode: 0o700 });
          const snapshot = JSON.stringify({
            schema_version: 1, id, created_at_ms: 1, updated_at_ms: Date.now(),
            workspace_root: fixture.workspace, conversation_language: "en", history_len: 0, history: [],
          });
          writeFileSync(join(source, "session.json"), snapshot, { mode: 0o600 });
          writeFileSync(join(source, "session.legacy.json"), snapshot, { mode: 0o600 });
          writeFileSync(join(source, "authority.pending.json"), "pending", { mode: 0o600 });
        }
        const fifoPath = join(source, fileName);
        const before = savedFileHashes(source);
        delete before[fileName];
        rmSync(fifoPath);
        execFileSync("mkfifo", ["-m", "600", fifoPath]);
        const fifoBefore = lstatSync(fifoPath);
        expect(fifoBefore.isFIFO()).toBe(true);
        const namesBefore = readdirSync(source, { recursive: true }).sort();
        const result = await runFx(["ask", "--json", "--auto", "--resume", "last", "Never open the FIFO."], {
          cwd: fixture.workspace, env: gatewayEnv(fixture, gateway), timeoutMs: 5_000,
        });
        expect(result.timedOut).toBe(false);
        expect(result.killSent).toBe(false);
        expect(result.code).toBe(1);
        expect(result.elapsedMs).toBeLessThan(5_000);
        // The unreadable session is skipped exactly as every listing skips it,
        // and the error says unreadable sessions exist, as `fx session last` does.
        expect(result.stdout + result.stderr).toContain("NoReadableSessions");
        expect(gateway.requests).toHaveLength(0);
        expect(gateway.classifierRequests).toHaveLength(0);
        expect(readdirSync(source, { recursive: true }).sort()).toEqual(namesBefore);
        const fifoAfter = lstatSync(fifoPath);
        expect(fifoAfter.isFIFO()).toBe(true);
        expect([fifoAfter.ino, fifoAfter.size, fifoAfter.mtimeMs, fifoAfter.ctimeMs])
          .toEqual([fifoBefore.ino, fifoBefore.size, fifoBefore.mtimeMs, fifoBefore.ctimeMs]);
        // Never hash/read the FIFO: retain the regular-file and directory evidence separately.
        for (const [path, digest] of Object.entries(before)) {
          expect(createHash("sha256").update(readFileSync(join(source, path))).digest("hex")).toBe(digest);
        }
        // Only the new store's folder may appear beside the untouched session,
        // and it holds no session.
        expect(readdirSync(join(fixture.home, ".fx", "sessions")).filter((name) => name !== "v2"))
          .toEqual([id]);
        expect(existsSync(storeRoot(fixture.home)) ? savedSessionIds(fixture.home) : []).toEqual([]);
      } finally {
        gateway.stop();
        rmSync(fixture.root, { recursive: true, force: true });
      }
    }, TIMEOUT);
  }

  test("latest resume discovers and repairs a partial final JSONL record", async () => {
    const fixture = createFixture("fx-session-partial-record-");
    const gateway = startFakeGateway([fakeGatewayFinalText("PARTIAL_RECORD_RECOVERED")]);
    try {
      const [sessionId] = copyV1Fixture(fixture.home, "plain", 1, fixture.workspace) as [string];
      const eventsPath = join(fixture.home, ".fx", "sessions", sessionId, "events.jsonl");
      const committed = readFileSync(eventsPath, "utf8");
      appendFileSync(eventsPath, '{"schema_version":1,"partial-tail"');

      const listed = await runFx(["sessions", "--json"], {
        cwd: fixture.workspace,
        env: gatewayEnv(fixture, gateway),
        timeoutMs: TIMEOUT,
      });
      expect(listed.code).toBe(0);
      expect(listed.stderr).toBe("");
      expect(JSON.parse(listed.stdout).sessions.map((entry: { id: string }) => entry.id))
        .toContain(sessionId);
      expect(readFileSync(eventsPath, "utf8")).toBe(committed + '{"schema_version":1,"partial-tail"');

      const resumed = await continueSession(fixture, gateway, sessionId, true);
      expect(resumed.code).toBe(0);
      expect(withoutConversionNotice(resumed.stderr)).toBe("");
      expect(JSON.parse(resumed.stdout).session_id).toBe(sessionId);
      expect(JSON.parse(resumed.stdout).output).toBe("PARTIAL_RECORD_RECOVERED");
      expect(gateway.requests).toHaveLength(1);
      expect(gateway.requests[0]!.body).toContain("CONV_FIRST_ANSWER");
      expect(gateway.requests[0]!.body).not.toContain("partial-tail");
      // The torn line goes as v1's repair dropped it; the turn before stays.
      expect(savedText(fixture.home, sessionId)).not.toContain("partial-tail");
      expect((await savedSession(fixture.home, sessionId)).history_len).toBe(2);
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  for (const partialNextRecord of [false, true]) {
    test(`an unfinished last turn converts as interrupted with partial next record=${partialNextRecord}`, async () => {
      const fixture = createFixture("fx-session-unfinished-turn-");
      const gateway = startFakeGateway([fakeGatewayFinalText("UNFINISHED_TURN_RECOVERED")]);
      try {
        const [sessionId] = copyV1Fixture(fixture.home, "plain") as [string];
        const eventsPath = join(
          fixture.home,
          ".fx",
          "sessions",
          sessionId,
          "events.jsonl",
        );
        const committed = readFileSync(eventsPath, "utf8");
        const lines = committed.trimEnd().split("\n");
        const last = JSON.parse(lines[lines.length - 1]!);
        appendFileSync(eventsPath, JSON.stringify({
          schema_version: 1,
          seq: last.seq + 1,
          timestamp_ms: Date.now(),
          event: {
            user: {
              text: "DANGLING_USER_MUST_NOT_REPLAY",
              images: [],
              work_id: null,
            },
          },
        }) + "\n");
        if (partialNextRecord) appendFileSync(eventsPath, '{"schema_version":1,"event":');

        const resumed = await continueSession(fixture, gateway, sessionId);
        expect(resumed.code).toBe(0);
        expect(withoutConversionNotice(resumed.stderr)).toBe("");
        expect(JSON.parse(resumed.stdout).output).toBe("UNFINISHED_TURN_RECOVERED");
        expect(gateway.requests).toHaveLength(1);
        // The unanswered prompt stays, as an interrupted turn (D1, D77);
        // v1 discarded it. A torn record after it goes.
        const history = (await savedSession(fixture.home, sessionId)).history;
        expect(history.map((turn: any) => turn.kind)).toEqual(["assistant", "interrupted", "assistant"]);
        expect(history[1].user.text).toBe("DANGLING_USER_MUST_NOT_REPLAY");
        expect(gateway.requests[0]!.body).toContain("DANGLING_USER_MUST_NOT_REPLAY");
        expect(savedText(fixture.home, sessionId)).not.toContain('{"schema_version":1,"event":');
      } finally {
        gateway.stop();
        rmSync(fixture.root, { recursive: true, force: true });
      }
    }, TIMEOUT);
  }

  const failsClosedOnCorruptHistory = async (fault: "malformed" | "oversized" | "unreadable") => {
    const fixture = createFixture("fx-session-middle-corruption-");
    const gateway = startFakeGateway([]);
    try {
      const [sessionId] = copyV1Fixture(fixture.home, "plain") as [string];
      const eventsPath = join(
        fixture.home,
        ".fx",
        "sessions",
        sessionId,
        "events.jsonl",
      );
      const committed = readFileSync(eventsPath, "utf8");
      const corrupted = fault === "malformed"
        ? `[${committed.slice(1)}`
        : fault === "oversized" ? "x".repeat(64 * 1024 * 1024 + 1) + "\n" : committed;
      writeFileSync(eventsPath, corrupted, { mode: 0o600 });
      if (fault === "unreadable") chmodSync(eventsPath, 0);

      const detail = await runFx(
        ["session", "--id", sessionId, "--json"],
        {
          cwd: fixture.workspace,
          env: { HOME: fixture.home },
          timeoutMs: TIMEOUT,
        },
      );
      expect(detail.code).toBe(1);
      expect(detail.stderr).toBe("");
      // The damage is named, and doctor says what can be done (D78).
      const failure = JSON.parse(detail.stdout);
      expect(failure.code).toBe("InvalidSessionFormat");
      expect(failure.error).toContain(`session ${sessionId} can't be read: `);
      expect(failure.error).toContain("run `fx doctor sessions`");
      if (fault === "unreadable") chmodSync(eventsPath, 0o600);
      expect(readFileSync(eventsPath, "utf8")).toBe(corrupted);
      expect(gateway.requests).toHaveLength(0);
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  };

  const corruptHistoryTitle = "committed-history corruption (%s) fails closed without rewriting JSONL and points at doctor";
  test.each(["malformed", "oversized"] as const)(corruptHistoryTitle, failsClosedOnCorruptHistory, TIMEOUT);
  // A mode that removes every permission does not stop root, or a user that
  // holds CAP_DAC_OVERRIDE, from reading the file, so the case skips for them.
  test.skipIf(ignoresFileModes()).each(["unreadable"] as const)(corruptHistoryTitle, failsClosedOnCorruptHistory, TIMEOUT);

  const TINY_PNG_BASE64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

  type SyntheticToolResultSpec = {
    id: string;
    name: string;
    status: "success" | "failure";
    output: string;
    reviewFeedback?: boolean;
    includeImage?: boolean;
    createdAtMs?: number;
  };

  function buildExecutionToolStep(spec: SyntheticToolResultSpec) {
    const bytes = Buffer.byteLength(spec.output);
    const toolResult: Record<string, unknown> = {
      tool_call_id: spec.id,
      tool_name: spec.name,
      status: spec.status,
      output: spec.output,
      output_handle: null,
      preview: null,
      output_bytes: bytes,
      stored_output_bytes: bytes,
      truncated: false,
      provider_native: false,
      review_feedback: spec.reviewFeedback ?? false,
      created_at_ms: spec.createdAtMs ?? 1_700_000_000_025,
      permission_feedback: [],
      committed_file_presentation: null,
      command_output_replay: null,
      command_process_presentation: null,
      terminal_action_presentation: null,
    };
    if (spec.includeImage) {
      toolResult.tool_images = [{ type: "image", mimeType: "image/png", data: TINY_PNG_BASE64 }];
    }
    return {
      assistant: null,
      provider_replay: null,
      tool_calls: [{
        id: spec.id,
        name: spec.name,
        arguments_json: JSON.stringify({ note: spec.id }),
        provider_result: null,
      }],
      tool_results: [toolResult],
    };
  }

  function buildExecutionForSchema(
    schemaVersion: 10 | 11 | 12 | 13 | 14 | 15,
    workspace: string,
    specs: SyntheticToolResultSpec[],
    options: {
      runtimeContext?: string[] | null;
      turnEffort?: string | null;
      effortUpdate?: string | null;
      instructions?: string;
      ruleCopies?: Array<{ path: string; stamp: number; text: string | null; seeded: boolean }>;
      compactionCount?: number;
    } = {},
  ) {
    const execution: Record<string, unknown> = {
      schema_version: schemaVersion,
      tool_steps: specs.map(buildExecutionToolStep),
      files: [],
      steering: [],
      turn_summary: null,
    };
    if (schemaVersion >= 11) {
      execution.context_notes = [];
    }
    if (schemaVersion >= 12) {
      const defaultContext = ["synthetic runtime context"];
      execution.runtime_context = schemaVersion === 12
        ? (options.runtimeContext ?? defaultContext)
        : ("runtimeContext" in options ? options.runtimeContext : defaultContext);
    }
    if (schemaVersion >= 13) {
      execution.toolbox_menu = null;
      execution.toolbox_noted = null;
    }
    if (schemaVersion >= 14) {
      const turnEffort = "turnEffort" in options
        ? options.turnEffort
        : (schemaVersion === 14 ? "low" : null);
      const effortUpdate = "effortUpdate" in options ? options.effortUpdate : null;
      execution.turn_effort = turnEffort;
      execution.effort_update = effortUpdate;
    }
    if (schemaVersion === 15) {
      execution.sent_rules = {
        workspace_root: workspace,
        instructions: options.instructions ?? "synthetic project instructions",
        copies: options.ruleCopies ?? [],
        compaction_count: options.compactionCount ?? 0,
      };
    }
    return execution;
  }

  function attachV1RecoveryCheckpoint(
    home: string,
    sessionId: string,
    promptText: string,
    execution: Record<string, unknown>,
  ) {
    const dir = join(home, ".fx", "sessions", sessionId);
    const eventsPath = join(dir, "events.jsonl");
    const lines = readFileSync(eventsPath, "utf8").trimEnd().split("\n");
    const last = JSON.parse(lines.at(-1)!);
    const nextSeq = last.seq + 1;
    appendFileSync(eventsPath, JSON.stringify({
      schema_version: 3,
      seq: nextSeq,
      timestamp_ms: 1_792_257_546_000,
      event: { user: { text: promptText, images: [], work_id: null } },
    }) + "\n", { mode: 0o600 });
    writeFileSync(join(dir, "recovery.json"), JSON.stringify({
      conversation_seq: nextSeq,
      checkpoint: {
        version: 2,
        turn_id: 2,
        user: { text: promptText, images: [] },
        assistant_source: "",
        execution,
        cause: "network_interrupted",
        action: "retrying_request",
        tool_state: "none",
        authority: {
          provider: "gateway",
          model: FAKE_GATEWAY_MODEL,
          credential_source: null,
          credential_identity: null,
        },
        requested_fast_mode: false,
        fast_mode: false,
        max_provider_attempts: 3,
        consumed_provider_attempts: 0,
        outstanding_reservation: false,
      },
    }) + "\n", { mode: 0o600 });
  }

  function writeV3EventLogSession(
    fixture: ReturnType<typeof createFixture>,
    id: string,
    historyExecution: Record<string, unknown>,
    checkpointExecution: Record<string, unknown>,
  ) {
    const source = join(fixture.home, ".fx", "sessions", id);
    mkdirSync(source, { recursive: true, mode: 0o700 });
    const generation = "01".repeat(16);
    const authority = "03".repeat(16);
    const preferences = {
      connection_id: "vercel",
      model_id: FAKE_GATEWAY_MODEL,
      effort: "high",
      fast_mode: false,
    };
    const records = [
      {
        kind: "session_started",
        payload: {
          id,
          created_at_ms: 10,
          origin_workspace_root: fixture.workspace,
          workspace_root: fixture.workspace,
          conversation_language: "en",
          preferences,
        },
      },
      {
        kind: "history_turn_committed",
        payload: {
          conversation_language: "en",
          total_input_tokens: 5,
          total_output_tokens: 5,
          turn: {
            kind: "assistant",
            user: { text: "V3_HISTORY_PROMPT", images: [] },
            assistant: "V3_HISTORY_ANSWER",
            execution: historyExecution,
          },
        },
      },
      {
        kind: "recovery_checkpoint_set",
        payload: {
          checkpoint: {
            version: 4,
            route_identity: {
              connection_id: "vercel",
              adapter_kind: "vercel_ai_gateway",
              permission_review_model_id: "",
              vision_model_id: "",
              subagent_model_id: "",
              version: 1,
              endpoint: "https://legacy-route.invalid",
              protocol: "vercel_ai_gateway",
              credential_ref: "synthetic-unusable-credential",
            },
            delivery: "possibly_sent",
            turn_id: 2,
            user: { text: "V3_CHECKPOINT_PROMPT", images: [] },
            assistant_source: "V3_CHECKPOINT_PARTIAL",
            execution: checkpointExecution,
            cause: "response_interrupted",
            action: "continuing_response",
            tool_state: "confirmed",
            route_model: FAKE_GATEWAY_MODEL,
            requested_fast_mode: false,
            fast_mode: false,
            max_provider_attempts: 3,
            consumed_provider_attempts: 1,
            outstanding_reservation: false,
          },
        },
      },
    ].map((record, index) => ({
      schema_version: 1,
      log_generation: generation,
      seq: index + 1,
      event_id: (index + 1).toString(16).padStart(2, "0").repeat(16),
      timestamp_ms: (index + 1) * 10,
      ...record,
    }));
    const lines = records.map((record) => JSON.stringify(record) + "\n");
    const events = lines.join("");
    const writeJson = (name: string, value: object) => writeFileSync(
      join(source, name),
      JSON.stringify(value) + "\n",
      { mode: 0o600 },
    );
    writeFileSync(join(source, "events.jsonl"), events, { mode: 0o600 });
    writeJson("authority.json", {
      schema_version: 1,
      storage_format: "event_log_v1",
      session_id: id,
      authority_id: authority,
      source: "native_create",
    });
    writeJson("session.json", {
      schema_version: 3,
      storage_format: "event_log_v1",
      id,
      authority_id: authority,
      log_generation: generation,
      created_at_ms: 10,
      updated_at_ms: 30,
      origin_workspace_root: fixture.workspace,
      workspace_root: fixture.workspace,
      conversation_language: "en",
      history_len: 1,
      total_input_tokens: 5,
      total_output_tokens: 5,
      last_event_seq: records.length,
      event_log_bytes: Buffer.byteLength(events),
      event_log_stat_fingerprint: "00".repeat(32),
      generation_base_seq: 1,
      generation_base_bytes: Buffer.byteLength(lines[0]!),
      checkpoint_seq: null,
      checkpoint_sha256: null,
      preferences,
    });
    writeJson(`commit.${generation}.json`, {
      schema_version: 1,
      session_id: id,
      log_generation: generation,
      through_seq: records.length,
      through_event_id: records.at(-1)!.event_id,
      through_event_log_bytes: Buffer.byteLength(events),
    });
    writeJson("display.json", {
      schema_version: 1,
      title: "V3_HISTORY_PROMPT",
      preview: null,
      origin_workspace_root: fixture.workspace,
    });
  }

  async function convertSessionsJson(fixture: ReturnType<typeof createFixture>) {
    return runFx(["sessions", "convert", "--json"], {
      cwd: fixture.workspace,
      env: {
        HOME: fixture.home,
        FX_HOME: join(fixture.home, ".fx"),
        FX_SOUND: "0",
        FX_AUTO_UPGRADE: "0",
        FX_DISABLE_KEYCHAIN: "1",
        FX_GATEWAY_BASE_URL: "http://127.0.0.1:1",
        FX_GATEWAY_CHAT_URL: "http://127.0.0.1:1",
        FX_TEST_GATEWAY_CHAT_URL: "http://127.0.0.1:1",
        FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:1",
      },
      timeoutMs: TIMEOUT,
    });
  }

  for (const schemaVersion of [14, 15] as const) {
    test(`sessions convert decodes legacy schema-v4 recovery.json at execution schema ${schemaVersion} with tool results`, async () => {
      const fixture = createFixture(`fx-convert-v4-exec-${schemaVersion}-`);
      try {
        const [sessionId] = copyV1Fixture(fixture.home, "plain", 1, fixture.workspace) as [string];
        const okOutput = `EXEC_${schemaVersion}_IMAGE_TOOL_OK`;
        const reviewOutput = `EXEC_${schemaVersion}_REVIEW_FEEDBACK_HELD`;
        const prompt = `EXEC_${schemaVersion}_RECOVERY_PROMPT`;
        const execution = buildExecutionForSchema(schemaVersion, fixture.workspace, [
          {
            id: `call-img-${schemaVersion}`,
            name: "read_file",
            status: "success",
            output: okOutput,
            includeImage: true,
          },
          {
            id: `call-review-${schemaVersion}`,
            name: "shell",
            status: "failure",
            output: reviewOutput,
            reviewFeedback: true,
          },
        ], schemaVersion === 14
          ? { turnEffort: "low" }
          : {
              instructions: "keep browser terminal inside workspace",
              ruleCopies: [{
                path: join(fixture.workspace, "AGENTS.md"),
                stamp: 42,
                text: "synthetic workspace rule",
                seeded: true,
              }],
              compactionCount: 1,
            });
        attachV1RecoveryCheckpoint(fixture.home, sessionId, prompt, execution);

        const converted = await convertSessionsJson(fixture);
        const report = JSON.parse(converted.stdout);
        expect({ code: converted.code, stderr: converted.stderr, report }).toEqual({
          code: 0,
          stderr: "",
          report: {
            kind: "sessions_convert",
            converted: 1,
            busy: 0,
            unreadable: 0,
            skipped: [],
            left_out: [],
            kept: [],
          },
        });

        const detail = await savedSession(fixture.home, sessionId);
        expect(detail.history.some((turn: any) => turn.kind === "interrupted" && turn.user?.text === prompt)).toBe(true);
        const saved = savedText(fixture.home, sessionId);
        expect(saved).toContain(okOutput);
        expect(saved).toContain(reviewOutput);
        expect(saved).toContain('"review_feedback":true');
        const results = savedToolResults(detail.history);
        expect(results.map((entry: any) => entry.tool_call_id)).toEqual(
          expect.arrayContaining([`call-img-${schemaVersion}`, `call-review-${schemaVersion}`]),
        );
      } finally {
        rmSync(fixture.root, { recursive: true, force: true });
      }
    }, TIMEOUT);
  }

  test("sessions convert decodes legacy schema-v4 recovery.json at execution schema 15 with empty tool_steps", async () => {
    const fixture = createFixture("fx-convert-v4-exec-15-empty-");
    try {
      const [sessionId] = copyV1Fixture(fixture.home, "plain", 1, fixture.workspace) as [string];
      const prompt = "EXEC_15_EMPTY_TOOLS_PROMPT";
      const execution = buildExecutionForSchema(15, fixture.workspace, [], {
        instructions: "synthetic rules without tool steps",
      });
      attachV1RecoveryCheckpoint(fixture.home, sessionId, prompt, execution);

      const converted = await convertSessionsJson(fixture);
      expect(converted.code).toBe(0);
      expect(JSON.parse(converted.stdout)).toMatchObject({
        kind: "sessions_convert",
        converted: 1,
        busy: 0,
        unreadable: 0,
        skipped: [],
      });
      const detail = await savedSession(fixture.home, sessionId);
      expect(detail.history.some((turn: any) => turn.kind === "interrupted" && turn.user?.text === prompt)).toBe(true);
    } finally {
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  for (const schemaVersion of [14, 15] as const) {
    test(`sessions convert decodes legacy schema-v3 events.jsonl at execution schema ${schemaVersion} with tool results`, async () => {
      const fixture = createFixture(`fx-convert-v3-exec-${schemaVersion}-`);
      try {
        const sessionId = `synthetic-v3-exec-${schemaVersion}`;
        const historyOutput = `V3_HIST_${schemaVersion}_TOOL_OUTPUT`;
        const checkpointOutput = `V3_CP_${schemaVersion}_REVIEW_OUTPUT`;
        const historyExecution = buildExecutionForSchema(schemaVersion, fixture.workspace, [{
          id: `v3-hist-call-${schemaVersion}`,
          name: "read_file",
          status: "success",
          output: historyOutput,
        }]);
        const checkpointExecution = buildExecutionForSchema(schemaVersion, fixture.workspace, [{
          id: `v3-cp-call-${schemaVersion}`,
          name: "shell",
          status: "failure",
          output: checkpointOutput,
          reviewFeedback: true,
        }]);
        writeV3EventLogSession(fixture, sessionId, historyExecution, checkpointExecution);

        const converted = await convertSessionsJson(fixture);
        const report = JSON.parse(converted.stdout);
        expect({ code: converted.code, stderr: converted.stderr, report }).toEqual({
          code: 0,
          stderr: "",
          report: {
            kind: "sessions_convert",
            converted: 1,
            busy: 0,
            unreadable: 0,
            skipped: [],
            left_out: [],
            kept: [],
          },
        });

        const detail = await savedSession(fixture.home, sessionId);
        expect(detail.history_len).toBe(2);
        const saved = savedText(fixture.home, sessionId);
        expect(saved).toContain(historyOutput);
        expect(saved).toContain(checkpointOutput);
      } finally {
        rmSync(fixture.root, { recursive: true, force: true });
      }
    }, TIMEOUT);
  }

  test("sessions convert seeded fuzz decodes valid execution schemas 10 through 15 with randomized tool results", async () => {
    // Fixed Mulberry32 seed for deterministic coverage across execution schemas 10..15.
    let state = 0x5eed15a5 >>> 0;
    const nextU32 = (): number => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return (t ^ (t >>> 14)) >>> 0;
    };
    const pick = <T,>(items: readonly T[]): T => items[nextU32() % items.length]!;
    const randStr = (len: number, alphabet: string): string => {
      let out = "";
      for (let i = 0; i < len; i += 1) {
        out += alphabet[nextU32() % alphabet.length]!;
      }
      return out;
    };
    const ASCII = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-+=/:; ";
    const TOOL_NAMES = ["shell", "read_file", "grep_files", "glob_files", "custom_tool"] as const;
    const EFFORTS = ["auto", "low", "medium", "high"] as const;
    const CASES_PER_VERSION = 12;

    const failures: Array<{ schemaVersion: number; code: number; report: unknown }> = [];
    for (const schemaVersion of [10, 11, 12, 13, 14, 15] as const) {
      const fixture = createFixture(`fx-convert-fuzz-exec-${schemaVersion}-`);
      try {
        const [templateId] = copyV1Fixture(fixture.home, "plain", 1, fixture.workspace) as [string];
        const sessionsRoot = join(fixture.home, ".fx", "sessions");
        const templateDir = join(sessionsRoot, templateId);
        const expectedMarkers: Array<{ id: string; marker: string }> = [];

        for (let i = 0; i < CASES_PER_VERSION; i += 1) {
          const id = `fuzz-s${schemaVersion}-${String(i).padStart(2, "0")}`;
          const targetDir = join(sessionsRoot, id);
          cpSync(templateDir, targetDir, { recursive: true });
          const metadataPath = join(targetDir, "session.json");
          writeFileSync(metadataPath, JSON.stringify({
            ...JSON.parse(readFileSync(metadataPath, "utf8")),
            id,
            workspace_root: fixture.workspace,
          }) + "\n", { mode: 0o600 });
          chmodSync(targetDir, 0o700);
          for (const entry of readdirSync(targetDir)) chmodSync(join(targetDir, entry), 0o600);

          const marker = `FUZZ_EXEC_${schemaVersion}_${i}_${randStr(6, "ABCDEF0123456789")}`;
          const stepCount = 1 + (nextU32() % 2);
          const specs: SyntheticToolResultSpec[] = [];
          for (let step = 0; step < stepCount; step += 1) {
            const status = (nextU32() & 1) === 0 ? "success" : "failure";
            const reviewFeedback = status === "failure" && (nextU32() & 1) === 1;
            const includeImage = (nextU32() % 4) === 0;
            specs.push({
              id: `fc-${schemaVersion}-${i}-${step}`,
              name: pick(TOOL_NAMES),
              status,
              output: `${marker}_step${step}_${randStr(8 + (nextU32() % 16), ASCII)}`,
              reviewFeedback,
              includeImage,
              createdAtMs: 1_700_000_000_000 + schemaVersion * 1000 + i * 10 + step,
            });
          }

          const execution = buildExecutionForSchema(schemaVersion, fixture.workspace, specs, {
            runtimeContext: schemaVersion >= 13 && (nextU32() & 1) === 0
              ? null
              : [`ctx_${schemaVersion}_${i}_${randStr(6, ASCII)}`],
            turnEffort: schemaVersion === 14
              ? pick(EFFORTS)
              : ((nextU32() & 1) === 0 ? null : pick(EFFORTS)),
            effortUpdate: schemaVersion >= 14 && (nextU32() & 1) === 1 ? pick(EFFORTS) : null,
            instructions: (nextU32() & 1) === 0 ? "" : `rule_${randStr(12, ASCII)}`,
            ruleCopies: (nextU32() & 1) === 0 ? [] : [{
              path: join(fixture.workspace, "AGENTS.md"),
              stamp: nextU32(),
              text: `copy_${randStr(8, ASCII)}`,
              seeded: (nextU32() & 1) === 1,
            }],
            compactionCount: nextU32() % 4,
          });
          attachV1RecoveryCheckpoint(fixture.home, id, `PROMPT_${schemaVersion}_${i}`, execution);
          expectedMarkers.push({ id, marker });
        }
        rmSync(templateDir, { recursive: true, force: true });

        const converted = await convertSessionsJson(fixture);
        const report = JSON.parse(converted.stdout);
        if (converted.code !== 0 || report.converted !== CASES_PER_VERSION || report.unreadable !== 0 || report.skipped.length !== 0) {
          failures.push({ schemaVersion, code: converted.code, report });
          continue;
        }
        for (const { id, marker } of expectedMarkers) {
          expect(savedText(fixture.home, id)).toContain(marker);
        }
      } finally {
        rmSync(fixture.root, { recursive: true, force: true });
      }
    }
    expect(failures).toEqual([]);
  }, TIMEOUT * 2);
});

/// One provider and billing mode's share of a session's usage, as the
/// newest `set usage` value of its log saves it (D121): its settled requests
/// and the ones still open for a later confirmation.
type SavedUsage = {
  input_tokens: number | null;
  output_tokens: number | null;
  providers?: {
    v: number;
    rows: Array<{ provider: string; billing: string | null; settled: { requests: number; usage: { input_tokens: number | null } } }>;
    open: Array<{ provider: string; billing: string | null; id: string; usage: { input_tokens: number | null } }>;
  };
};

function savedUsage(home: string, id: string): SavedUsage | undefined {
  return (logLines(home, id) as Array<{ kind: string; key?: string; value?: SavedUsage }>)
    .filter((line) => line.kind === "set" && line.key === "usage")
    .map((line) => line.value)
    .at(-1);
}

/// The requests and input tokens a saved value counts for `provider`.
function providerShare(usage: SavedUsage | undefined, provider: string) {
  const record = usage?.providers;
  const rows = record?.rows.filter((row) => row.provider === provider) ?? [];
  const open = record?.open.filter((entry) => entry.provider === provider) ?? [];
  return {
    billing: rows.map((row) => row.billing),
    requests: rows.reduce((sum, row) => sum + row.settled.requests, 0) + open.length,
    input_tokens: rows.reduce((sum, row) => sum + (row.settled.usage.input_tokens ?? 0), 0) +
      open.reduce((sum, entry) => sum + (entry.usage.input_tokens ?? 0), 0),
    open_ids: open.map((entry) => entry.id),
  };
}

describe("[dev-experiment:provider_usage] provider usage", () => {
  /// A request id in AI Gateway's form.
  const generation = (n: number) => `gen_01JC7P5XQ2M8VZ${String(n).padStart(12, "0")}`;
  const finish = (reason: "stop" | "tool-calls", input: number, output: number, id?: string) => ({
    type: "finish",
    finishReason: { unified: reason, raw: reason },
    usage: { inputTokens: { total: input }, outputTokens: { total: output } },
    ...(id ? { providerMetadata: { gateway: { generationId: id } } } : {}),
  });
  const shellStep = (callId: string, command: string, input: number, output: number, id: string) =>
    fakeGatewaySse([
      { type: "tool-call", toolCallId: callId, toolName: "shell", input: { request: { action: "run", command, yield_time_ms: 60_000 } } },
      finish("tool-calls", input, output, id),
    ]);

  test("each request survives a stop before the turn ends, a resume replays none, the same request again counts once, and older totals stay unattributed", async () => {
    const fixture = createFixture("fx-provider-usage-");
    // Each run's replies, in order.
    let replies: Array<Response | (() => Promise<Response>)> = [];
    const gateway = startDynamicFakeGateway(() => {
      const next = replies.shift();
      if (next === undefined) return new Response("unexpected request", { status: 500 });
      return typeof next === "function" ? next() : next;
    });
    let releaseHeld = (_reply: Response) => {};
    const env = gatewayEnv(fixture, gateway);
    const settingsPath = join(fixture.home, ".fx", "settings.json");
    try {
      // An fx with the experiment off saves only the D92 totals.
      replies = [fakeGatewaySse([{ type: "text-delta", id: "a", delta: "First." }, finish("stop", 500, 10)])];
      const first = await runFx(["ask", "--yolo", "--json", "--", "Start the usage fixture."], { cwd: fixture.workspace, env, timeoutMs: TIMEOUT });
      expect(first.code).toBe(0);
      const id = JSON.parse(first.stdout).session_id as string;
      expect(savedUsage(fixture.home, id)?.providers).toBeUndefined();

      mkdirSync(join(fixture.home, ".fx"), { recursive: true });
      writeFileSync(settingsPath, JSON.stringify({ experimental: { provider_usage: true } }));

      // Two requests, then a stop while the turn's third request waits. fx
      // sends the third only after the second reply's tool ran, so the
      // second reply's usage is saved by then.
      let thirdArrived = () => {};
      const third = new Promise<void>((resolve) => { thirdArrived = resolve; });
      const held = new Promise<Response>((resolve) => { releaseHeld = resolve; });
      replies = [
        shellStep("usage_1", "true", 100, 7, generation(1)),
        shellStep("usage_2", "true", 50, 3, generation(2)),
        () => { thirdArrived(); return held; },
      ];
      const stopped = bunSpawnFx(["ask", "--yolo", "--json", "--resume", id, "--", "Run the usage steps."], {
        cwd: fixture.workspace,
        env,
        stdin: "ignore",
        stdout: "ignore",
        stderr: "pipe",
      });
      try {
        await third;
        stopped.kill("SIGKILL");
        await stopped.exited;
      } finally {
        if (stopped.exitCode === null) stopped.kill("SIGKILL");
      }
      const afterStop = savedUsage(fixture.home, id);
      expect(afterStop?.input_tokens).toBe(650);
      expect(providerShare(afterStop, "gateway")).toEqual({
        billing: ["metered"],
        requests: 2,
        input_tokens: 150,
        open_ids: [generation(1), generation(2)],
      });

      // The resume reads the saved record and replays none of it. Its first
      // request is new; its second names the same request again, as a
      // repeated confirmation does, so it counts once.
      replies = [
        shellStep("usage_3", "true", 20, 2, generation(3)),
        fakeGatewaySse([{ type: "text-delta", id: "b", delta: "Done." }, finish("stop", 20, 2, generation(3))]),
      ];
      const resumed = await runFx(["ask", "--yolo", "--json", "--resume", id, "--", "Finish up."], { cwd: fixture.workspace, env, timeoutMs: TIMEOUT });
      expect(resumed.code).toBe(0);
      expect(replies).toHaveLength(0);
      const afterResume = savedUsage(fixture.home, id);
      expect(providerShare(afterResume, "gateway")).toEqual({
        billing: ["metered"],
        requests: 3,
        input_tokens: 170,
        open_ids: [generation(1), generation(2), generation(3)],
      });
      // The D92 totals count each request once too; the 500 tokens saved
      // before the record began stay out of every provider's share.
      expect(afterResume?.input_tokens).toBe(670);
      expect(afterResume?.output_tokens).toBe(22);
    } finally {
      releaseHeld(new Response("stopped", { status: 500 }));
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, 60_000);

  test("AI Gateway and Codex replies in one session keep separate shares across restarts", async () => {
    const fixture = createFixture("fx-provider-usage-codex-");
    let gatewayReplies: Response[] = [];
    const gateway = startDynamicFakeGateway(() => gatewayReplies.shift() ?? new Response("unexpected request", { status: 500 }));
    const codexBodies: string[] = [];
    const codex = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      async fetch(request) {
        const path = new URL(request.url).pathname;
        if (path === "/models") {
          return Response.json({ models: [{ slug: "gpt-5.4-mini", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "low" }], input_modalities: ["text"], context_window: 128000 }] });
        }
        codexBodies.push(await request.text());
        const completed = { type: "response.completed", response: { id: "resp_usage_1", status: "completed", usage: { input_tokens: 12_000, output_tokens: 800 } } };
        return new Response(
          `data: ${JSON.stringify({ type: "response.output_text.delta", delta: "Codex answered." })}\n\n` + `data: ${JSON.stringify(completed)}\n\n`,
          { headers: { "content-type": "text/event-stream" } },
        );
      },
    });
    const base = `http://127.0.0.1:${codex.port}`;
    mkdirSync(join(fixture.home, ".fx"), { recursive: true });
    writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({ experimental: { provider_usage: true } }));
    writeChatGptLogin(fixture.home);
    const env = {
      ...gatewayEnv(fixture, gateway),
      FX_TEST_OPENAI_CODEX_RESPONSES_URL: `${base}/responses`,
      FX_TEST_OPENAI_CODEX_MODELS_URL: `${base}/models`,
      FX_TEST_CHATGPT_TOKEN_URL: `${base}/token`,
    };
    const ask = (args: string[]) => runFx(["ask", "--yolo", "--json", ...args], { cwd: fixture.workspace, env, timeoutMs: TIMEOUT });
    try {
      gatewayReplies = [fakeGatewaySse([{ type: "text-delta", id: "a", delta: "Gateway answered." }, finish("stop", 64_000, 2_600, generation(11))])];
      const first = await ask(["--", "Why did the install fail?"]);
      expect(first.code).toBe(0);
      const id = JSON.parse(first.stdout).session_id as string;

      const second = await ask(["--resume", id, "--provider", "codex", "--model", "gpt-5.4-mini", "--", "Check the setup guide."]);
      expect(second.code).toBe(0);
      expect(codexBodies).toHaveLength(1);

      gatewayReplies = [fakeGatewaySse([{ type: "text-delta", id: "b", delta: "Gateway again." }, finish("stop", 20_000, 600, generation(12))])];
      const third = await ask(["--resume", id, "--provider", "gateway", "--", "Back to the Gateway."]);
      expect(third.code).toBe(0);
      expect(gatewayReplies).toHaveLength(0);

      const saved = savedUsage(fixture.home, id);
      expect(saved?.input_tokens).toBe(96_000);
      expect(providerShare(saved, "gateway")).toEqual({ billing: ["metered"], requests: 2, input_tokens: 84_000, open_ids: [generation(11), generation(12)] });
      expect(providerShare(saved, "codex")).toEqual({ billing: ["subscription"], requests: 1, input_tokens: 12_000, open_ids: ["resp_usage_1"] });
    } finally {
      codex.stop(true);
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, 60_000);
});
