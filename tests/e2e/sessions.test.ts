import { expect, test } from "bun:test";
import { processAlive } from "./process-alive";
import { parseToolResultJson } from "./tool-result-json";
import { spawn, type SpawnOptions } from "node:child_process";
import { createHash } from "node:crypto";
import {
  appendFileSync,
  chmodSync,
  closeSync,
  copyFileSync,
  cpSync,
  existsSync,
  ftruncateSync,
  mkdirSync,
  mkdtempSync,
  openSync,
  readFileSync,
  readdirSync,
  realpathSync,
  rmSync,
  statSync,
  symlinkSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";
import { FX_BIN, fxChildEnv, makeSkillFixtureRoot, plainEnv, runFx } from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  type FakeGatewayOptions,
  fakeGatewayFinalText,
  fakeGatewaySerializedToolCall,
  fakeGatewaySse,
  fakeGatewayToolCall,
  fakeShellRun,
  heldFakeGatewayFinalText,
  isComposerLine,
  lastComposerLine,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
  turnSettled,
  hasEmptyComposer,
  droppedPath,
  shellQuote,
  answeredToolRun,
  nonRepeatingText,
  ProcessToolFailed,
} from "./tmux-helpers";
import { ignoresFileModes } from "./file-modes";
import { childLines, childWork, committedRootTurns, compactionRecordPath, copyV1Fixture, crc32c, endedJsonlLineTexts, endedLogLines, holdChildAnswerInOrder, type LogLine, logLines, logLinesWithCopies, onlySessionId, parseCompleteJsonlLines, parseEndedJsonlLines, rebuildLog, rewriteLogLines, rootSessionIds, savedSessionIds, savedText, sealLogLine, sessionDir, storeRoot, unlessGone, waitForRootTurnCommitted } from "./saved-sessions";
import { spawnFx } from "./fx-spawn";
import { withoutCallDetails } from "./ask-tool-calls";

// The session store: every `fx ask` entry and exit, the files it writes, and the faults a real disk and a real
// crash produce: kills mid-stream and mid-tool, a torn tail, a flipped
// byte, a second process, a read-only folder and a full disk.

const TIMEOUT = 30_000;

// A user that file modes do not hold back, such as root or one that holds
// CAP_DAC_OVERRIDE, writes into a read-only folder, so the tests that need a
// refused write skip for them.
const fileModesIgnored = ignoresFileModes();

type Fixture = { root: string; home: string; workspace: string };

function createFixture(_prefix: string): Fixture {
  const root = makeSkillFixtureRoot();
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(home);
  mkdirSync(workspace);
  return { root, home: realpathSync(home), workspace: realpathSync(workspace) };
}

function env(fixture: Fixture, gateway: { baseUrl: string; chatUrl: string }) {
  return {
    HOME: fixture.home,
    AI_GATEWAY_API_KEY: "sessions-test-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
  };
}




/// The log is whole: every line ends in a newline and carries a CRC32C over
/// the bytes before `,"crc":"`, `seq` counts from 1 without gaps, and each
/// `turn_started` ends once before the next one begins.
function expectWholeLog(fixture: Fixture, id: string) {
  const bytes = readFileSync(join(storeRoot(fixture.home), id, "log.jsonl"));
  expect(bytes.at(-1)).toBe(0x0a);
  const marker = Buffer.from(',"crc":"');
  let start = 0;
  let seq = 0;
  let open = false;
  while (start < bytes.length) {
    const end = bytes.indexOf(0x0a, start);
    const line = bytes.subarray(start, end + 1);
    const at = line.lastIndexOf(marker);
    const stored = parseInt(line.subarray(at + marker.length, at + marker.length + 8).toString(), 16);
    expect(crc32c(line.subarray(0, at))).toBe(stored);
    const entry = JSON.parse(line.toString());
    seq += 1;
    expect(entry.seq).toBe(seq);
    if (entry.kind === "turn_started") {
      expect(open).toBe(false);
      open = true;
    } else if (entry.kind === "turn_committed" || entry.kind === "turn_interrupted") {
      expect(open).toBe(true);
      open = false;
    }
    start = end + 1;
  }
}

/// Every tool call the model is sent has its result: an unpaired call is
/// rejected by providers.
/// The tool calls and tool results in a Gateway request's prompt.
function promptToolParts(body: string) {
  const prompt: any[] = JSON.parse(body).prompt ?? [];
  const parts: any[] = prompt.flatMap((message) => (Array.isArray(message.content) ? message.content : []));
  return {
    calls: parts.filter((part) => part.type === "tool-call"),
    results: parts.filter((part) => part.type === "tool-result"),
  };
}

/// The text of the assistant message that issued `callId`, in a request.
function assistantTextBeside(body: string, callId: string) {
  const prompt: any[] = JSON.parse(body).prompt ?? [];
  const message = prompt.find(
    (entry) =>
      entry.role === "assistant" &&
      Array.isArray(entry.content) &&
      entry.content.some((part: any) => part.type === "tool-call" && part.toolCallId === callId),
  );
  return (message?.content ?? [])
    .filter((part: any) => part.type === "text")
    .map((part: any) => part.text)
    .join("");
}

/// Every title the session's log stores, oldest first.
function storedTitles(fixture: Fixture, id: string): string[] {
  return logLines(fixture.home, id)
    .filter((line: any) => line.kind === "set" && line.key === "title")
    .map((line: any) => line.value);
}

function expectPairedToolCalls(body: string) {
  const { calls, results } = promptToolParts(body);
  expect(calls.length).toBeGreaterThan(0);
  const answered = new Set(results.map((part) => part.toolCallId));
  for (const call of calls) expect(answered.has(call.toolCallId)).toBe(true);
}

/// Waits until the log contains `needle`, or fails after `timeoutMs`.
async function waitForLog(fixture: Fixture, id: string, needle: string, timeoutMs = 10_000) {
  const path = join(storeRoot(fixture.home), id, "log.jsonl");
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (existsSync(path) && readFileSync(path, "utf8").includes(needle)) return;
    await Bun.sleep(50);
  }
  throw new Error(`log never contained ${needle}`);
}

/// Waits until session `id`'s log holds at least `count` `turn_committed`
/// lines, so a test that sends several prompts knows the last one landed.
async function waitForCommits(fixture: Fixture, id: string, count: number, timeoutMs = 10_000) {
  const path = join(storeRoot(fixture.home), id, "log.jsonl");
  const deadline = Date.now() + timeoutMs;
  let seen = 0;
  while (Date.now() < deadline) {
    if (existsSync(path)) {
      seen = parseCompleteJsonlLines(readFileSync(path, "utf8"))
        .filter((line) => line.kind === "turn_committed").length;
      if (seen >= count) return;
    }
    await Bun.sleep(50);
  }
  throw new Error(`log held ${seen} turn_committed lines, not ${count}`);
}

/// Waits until the parent's log holds `children` child finishes, a commit
/// after the last of them, and no open turn: a child's report starts a turn
/// of its own or joins a running one, so the parent is idle only then.
async function waitForSettledChild(fixture: Fixture, id: string, children: number, timeoutMs = 10_000) {
  const deadline = Date.now() + timeoutMs;
  let kinds: string[] = [];
  while (Date.now() < deadline) {
    kinds = logLines(fixture.home, id).map((line) => line.kind);
    const finished = kinds.lastIndexOf("child_finished");
    const count = (kind: string) => kinds.filter((value) => value === kind).length;
    if (count("child_finished") >= children && kinds.lastIndexOf("turn_committed") > finished && count("turn_started") === count("turn_committed")) return;
    await Bun.sleep(25);
  }
  throw new Error(`the parent never settled after its child: ${kinds.join(",")}`);
}

function spawnAsk(fixture: Fixture, gateway: any, args: string[], cwd = fixture.workspace) {
  const child = spawnFx(["ask", "--json", "--auto", ...args], {
    cwd,
    env: fxChildEnv({ ...env(fixture, gateway), FX_SOUND: "0" }) as Record<string, string>,
    stdio: "ignore",
  });
  const exited = new Promise((resolve) => child.on("exit", resolve));
  return { child, exited };
}

/// Bytes in one `ulimit -f` block of `/bin/sh`: bash, which is `/bin/sh` on
/// macOS, counts 1024; dash on Linux counts 512. Measured once.
const SH_LIMIT_BLOCK = (() => {
  const probe = join(tmpdir(), `fx-v2-ulimit-${process.pid}`);
  Bun.spawnSync(["/bin/sh", "-c", `trap '' XFSZ; ulimit -f 1; head -c 4096 /dev/zero > ${shellQuote(probe)}`]);
  const bytes = statSync(probe).size;
  rmSync(probe, { force: true });
  return bytes;
})();

/// The `ulimit -f` value that leaves at most one block of room past `path`.
function blocksJustPast(path: string) {
  return Math.ceil(statSync(path).size / SH_LIMIT_BLOCK) + 1;
}

/// `fx ask` under a file-size limit of `blocks` shell blocks with SIGXFSZ
/// ignored, so a write past it fails with EFBIG the way a full disk fails
/// with ENOSPC. The ignored signal survives the `exec`.
function askWithSizeLimit(fixture: Fixture, gateway: any, blocks: number, args: string[], extraEnv: Record<string, string | undefined> = {}) {
  return new Promise<{ code: number | null; stdout: string; stderr: string }>((resolve) => {
    const child = spawn(
      "/bin/sh",
      ["-c", `trap '' XFSZ; ulimit -f ${blocks}; exec "$0" "$@"`, FX_BIN, "ask", "--json", "--auto", ...args],
      { cwd: fixture.workspace, env: plainEnv(fxChildEnv({ ...env(fixture, gateway), ...extraEnv })) as Record<string, string> },
    );
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (chunk) => (stdout += chunk));
    child.stderr.on("data", (chunk) => (stderr += chunk));
    child.on("exit", (code) => resolve({ code, stdout, stderr }));
  });
}

test("the TypeScript CRC32C matches the standard check value", () => {
  expect(crc32c(Buffer.from("123456789"))).toBe(0xe3069283);
});

test("a sealed log line ends with the CRC32C of the bytes before its crc field", () => {
  expect(sealLogLine({ v: 1, seq: 1, kind: "closed" })).toBe('{"v":1,"seq":1,"kind":"closed","crc":"09337930"}\n');
});

/// Kinds and item types, in order: `item:user`, `turn_committed`, ...
function shape(lines: LogLine[]): string[] {
  return lines
    .filter((line) => line.kind !== "snapshot" && line.kind !== "set")
    .map((line) => (line.kind === "item" ? `item:${line.type}` : line.kind));
}

/// The v1 sessions folder holds nothing but the v2 root: no dual writes.
/// No v2 session ever makes a side folder either (D48).
function expectNoV1Sessions(fixture: Fixture) {
  const sessions = join(fixture.home, ".fx", "sessions");
  expect(readdirSync(sessions).filter((name) => name !== "v2")).toEqual([]);
  expect(existsSync(join(fixture.home, ".fx", "session-files"))).toBe(false);
}

/// The blob a v2 handle names: the hash at its end, in the session's own
/// folder (D44).
function blobPath(fixture: Fixture, id: string, handle: string): string {
  const match = /-([a-f0-9]{64})(\.[a-z]+)?$/.exec(handle);
  expect(match).not.toBeNull();
  return join(storeRoot(fixture.home), id, "blobs", match![1]!);
}

/// A session's blobs, each read-only (D49).
function blobNames(fixture: Fixture, id: string): string[] {
  const dir = join(storeRoot(fixture.home), id, "blobs");
  if (!existsSync(dir)) return [];
  const names = readdirSync(dir).filter((name) => /^[a-f0-9]{64}$/.test(name));
  for (const name of names) expect(statSync(join(dir, name)).mode & 0o777).toBe(0o400);
  return names;
}

/// A local command such as `fx sessions`, run in the fixture's workspace.
function command(fixture: Fixture, gateway: any, args: string[], cwd = fixture.workspace) {
  return runFx(args, { cwd, env: env(fixture, gateway), timeoutMs: TIMEOUT });
}

async function ask(fixture: Fixture, gateway: any, args: string[], extraEnv: Record<string, string | undefined> = {}) {
  const result = await runFx(["ask", "--json", "--auto", ...args], {
    cwd: fixture.workspace,
    env: { ...env(fixture, gateway), ...extraEnv },
    timeoutMs: TIMEOUT,
  });
  return result;
}

/// Runs git in the fixture's workspace with no user or system config.
function fixtureGit(fixture: Fixture, args: string[], gitDir?: string): string {
  const result = Bun.spawnSync(
    ["git", "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", ...(gitDir ? ["--git-dir", gitDir] : []), ...args],
    { cwd: fixture.workspace, env: { HOME: fixture.home, GIT_CONFIG_NOSYSTEM: "1", PATH: process.env.PATH ?? "/usr/bin:/bin" } },
  );
  if (result.exitCode !== 0) throw new Error(`git ${args.join(" ")}: ${result.stderr.toString()}`);
  return result.stdout.toString().replace(/\n+$/, "");
}

/// The `workspace_capture` items of a session's log, as their records (D98).
/// Pass `killed` when fx was SIGKILLed, since its log may end torn.
function workspaceCaptures(fixture: Fixture, id: string, killed = false): any[] {
  const lines = killed
    ? parseCompleteJsonlLines<any>(readFileSync(join(storeRoot(fixture.home), id, "log.jsonl"), "utf8"))
    : (endedLogLines(fixture.home, id) as any[]);
  return lines
    .filter((line) => line.kind === "item" && line.type === "workspace_capture")
    .map((line) => (typeof line.data === "string" ? JSON.parse(line.data) : line.data));
}

/// Whether any session in the fixture's profile has saved a
/// `workspace_capture` item yet, read while its fx still runs.
function anyWorkspaceCaptureSaved(fixture: Fixture): boolean {
  const root = storeRoot(fixture.home);
  if (!existsSync(root)) return false;
  return readdirSync(root).some((id) => {
    const log = join(root, id, "log.jsonl");
    return existsSync(log) && readFileSync(log, "utf8").includes('"type":"workspace_capture"');
  });
}

/// The one repository store under `~/.fx/captures`, beside retention's files.
function captureStore(fixture: Fixture): string {
  const captures = join(fixture.home, ".fx", "captures");
  const stores = readdirSync(captures).filter((name) => /^[0-9a-f]{32}$/.test(name));
  expect(stores.length).toBe(1);
  return join(captures, stores[0]!, "store.git");
}

/// A workspace repository with a commit, a tracked edit, an untracked file
/// and an untracked secret; returns its HEAD.
function makeCaptureRepository(fixture: Fixture): string {
  fixtureGit(fixture, ["init", "-q", "-b", "main"]);
  writeFileSync(join(fixture.workspace, "a.txt"), "one\n");
  fixtureGit(fixture, ["add", "a.txt"]);
  fixtureGit(fixture, ["commit", "-q", "-m", "first"]);
  writeFileSync(join(fixture.workspace, "a.txt"), "two\n");
  writeFileSync(join(fixture.workspace, "new.txt"), "untracked\n");
  writeFileSync(join(fixture.workspace, ".env"), "SECRET=1\n");
  return fixtureGit(fixture, ["rev-parse", "HEAD"]);
}

function enableWorkspaceCapture(fixture: Fixture) {
  mkdirSync(join(fixture.home, ".fx"), { recursive: true });
  writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({ experimental: { workspace_capture: true } }));
}

/// Turns on `experimental.child_cooperation`, which gives each command its
/// session in FX_SESSION_ID and makes `fx session current` read it.
function enableChildCooperation(fixture: Fixture) {
  mkdirSync(join(fixture.home, ".fx"), { recursive: true });
  writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({ experimental: { child_cooperation: true } }));
}

/// Each turn left a start and an end record of the repository, the secret
/// left out, and the end tree holding the uncommitted work in fx's store.
function expectTurnCaptures(fixture: Fixture, id: string, head: string, turns: number) {
  const records = workspaceCaptures(fixture, id);
  expect(records.map((record) => record.phase)).toEqual(Array.from({ length: turns }, () => ["start", "end"]).flat());
  for (const record of records) {
    expect(record.status).toBe("partial");
    expect(record.reason).toBe("sensitive");
    expect(record.head).toBe(head);
    expect(record.work_tree).toBe(fixture.workspace);
  }
  const store = captureStore(fixture);
  const end = records.at(-1)!;
  expect(fixtureGit(fixture, ["rev-parse", end.ref], store)).toBe(end.commit);
  expect(fixtureGit(fixture, ["cat-file", "-p", `${end.tree}:a.txt`], store)).toBe("two");
  expect(fixtureGit(fixture, ["ls-tree", "--name-only", end.tree], store).split("\n")).not.toContain(".env");
}

test("[dev-experiment:workspace_capture] fx ask records the repository at each turn's start and end only with experimental.workspace_capture", async () => {
  const fixture = createFixture("fx-v2-capture-");
  fixtureGit(fixture, ["init", "-q", "-b", "main"]);
  writeFileSync(join(fixture.workspace, "a.txt"), "one\n");
  fixtureGit(fixture, ["add", "a.txt"]);
  fixtureGit(fixture, ["commit", "-q", "-m", "first"]);
  const head = fixtureGit(fixture, ["rev-parse", "HEAD"]);
  writeFileSync(join(fixture.workspace, "a.txt"), "two\n");
  writeFileSync(join(fixture.workspace, "new.txt"), "untracked\n");
  writeFileSync(join(fixture.workspace, ".env"), "SECRET=1\n");
  const indexBefore = readFileSync(join(fixture.workspace, ".git", "index"));
  const refsBefore = fixtureGit(fixture, ["for-each-ref"]);
  const gateway = startFakeGateway([fakeGatewayFinalText("CAPTURE_OFF"), fakeGatewayFinalText("CAPTURE_ON")]);
  try {
    // Off by default: no item and no store.
    const off = await ask(fixture, gateway, ["Without captures."]);
    expect(off.code).toBe(0);
    expect(workspaceCaptures(fixture, JSON.parse(off.stdout).session_id)).toEqual([]);
    expect(existsSync(join(fixture.home, ".fx", "captures"))).toBe(false);

    writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({ experimental: { workspace_capture: true } }));
    const on = await ask(fixture, gateway, ["With captures."]);
    expect(on.code).toBe(0);
    expect(on.stderr).toBe("");
    expect(JSON.parse(on.stdout).output).toBe("CAPTURE_ON");
    const id: string = JSON.parse(on.stdout).session_id;
    const records = workspaceCaptures(fixture, id);
    expect(records.map((record) => record.phase)).toEqual(["start", "end"]);
    // The prompt reached the log before the start capture, so a kill
    // during the capture keeps it.
    const kinds = (endedLogLines(fixture.home, id) as any[])
      .filter((line) => line.kind === "item")
      .map((line) => line.type);
    expect(kinds.indexOf("user")).toBeGreaterThanOrEqual(0);
    expect(kinds.indexOf("user")).toBeLessThan(kinds.indexOf("workspace_capture"));
    for (const record of records) {
      // The secret is left out and named, so the capture is partial.
      expect(record.status).toBe("partial");
      expect(record.reason).toBe("sensitive");
      expect(record.head_state).toBe("commit");
      expect(record.head).toBe(head);
      expect(record.work_tree).toBe(fixture.workspace);
      expect(record.excluded.by_reason.sensitive).toBe(1);
      expect(record.excluded.sample[0].path).toBe(".env");
    }
    // The capture lives in fx's own store and holds the uncommitted work.
    const store = captureStore(fixture);
    const end = records[1]!;
    expect(fixtureGit(fixture, ["rev-parse", end.ref], store)).toBe(end.commit);
    expect(fixtureGit(fixture, ["cat-file", "-p", `${end.tree}:a.txt`], store)).toBe("two");
    expect(fixtureGit(fixture, ["cat-file", "-p", `${end.tree}:new.txt`], store)).toBe("untracked");
    expect(fixtureGit(fixture, ["ls-tree", "--name-only", end.tree], store).split("\n")).not.toContain(".env");
    // The user's repository is untouched.
    expect(readFileSync(join(fixture.workspace, ".git", "index")).equals(indexBefore)).toBe(true);
    expect(fixtureGit(fixture, ["for-each-ref"])).toBe(refsBefore);
    expect(fixtureGit(fixture, ["status", "--porcelain"]).split("\n").sort()).toEqual([" M a.txt", "?? .env", "?? new.txt"]);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT);

test("fx ask ignores experimental.workspace_capture in a project's .fx.json", async () => {
  const fixture = createFixture("fx-v2-capture-project-");
  fixtureGit(fixture, ["init", "-q", "-b", "main"]);
  writeFileSync(join(fixture.workspace, "a.txt"), "one\n");
  fixtureGit(fixture, ["add", "a.txt"]);
  fixtureGit(fixture, ["commit", "-q", "-m", "first"]);
  writeFileSync(join(fixture.workspace, "a.txt"), "two\n");
  writeFileSync(join(fixture.workspace, ".env"), "SECRET=1\n");
  // A project file holds committed defaults only; the profile owns this switch.
  writeFileSync(join(fixture.workspace, ".fx.json"), JSON.stringify({ experimental: { workspace_capture: true } }));
  const gateway = startFakeGateway([fakeGatewayFinalText("CAPTURE_PROJECT_OFF")]);
  try {
    const result = await ask(fixture, gateway, ["With a project setting."]);
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toBe("CAPTURE_PROJECT_OFF");
    expect(workspaceCaptures(fixture, JSON.parse(result.stdout).session_id)).toEqual([]);
    expect(existsSync(join(fixture.home, ".fx", "captures"))).toBe(false);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT);

test("[dev-experiment:workspace_capture] fx ask captures another repository a tool writes in before the write, with experimental.workspace_capture", async () => {
  const fixture = createFixture("fx-v2-capture-reach-");
  makeCaptureRepository(fixture);
  enableWorkspaceCapture(fixture);
  // A second repository outside the session's folder.
  const other = join(fixture.root, "other");
  mkdirSync(other, { recursive: true });
  const otherGit = (...args: string[]) => {
    const result = Bun.spawnSync(["git", "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", ...args], {
      cwd: other,
      env: { HOME: fixture.home, GIT_CONFIG_NOSYSTEM: "1", PATH: process.env.PATH ?? "/usr/bin:/bin" },
    });
    if (result.exitCode !== 0) throw new Error(`git ${args.join(" ")}: ${result.stderr.toString()}`);
    return result.stdout.toString().replace(/\n+$/, "");
  };
  otherGit("init", "-q", "-b", "main");
  writeFileSync(join(other, "base.txt"), "base\n");
  otherGit("add", "base.txt");
  otherGit("commit", "-q", "-m", "base");
  const target = join(other, "made.txt");
  const gateway = startDynamicFakeGateway((body) => {
    if (body.includes("reach-write")) return fakeGatewayFinalText("REACHED");
    return fakeGatewayToolCall("reach-write", "write_file", { path: target, content: "made\n" });
  }, { classifierDecision: "clear" });
  try {
    const result = await ask(fixture, gateway, ["Write in the other repository."]);
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("REACHED");
    expect(readFileSync(target, "utf8")).toBe("made\n");
    const records = workspaceCaptures(fixture, JSON.parse(result.stdout).session_id);
    const otherRoot = realpathSync(other);
    expect(records.map((record) => [record.phase, record.work_tree, record.trigger_tool])).toEqual([
      ["start", fixture.workspace, null],
      ["start", otherRoot, "write_file"],
      ["end", fixture.workspace, null],
      ["end", otherRoot, null],
    ]);
    // The other repository's start capture came before the write; its end
    // capture holds the file.
    const otherRecords = records.filter((record) => record.work_tree === otherRoot);
    const captures = join(fixture.home, ".fx", "captures");
    const store = readdirSync(captures)
      .filter((name) => /^[0-9a-f]{32}$/.test(name))
      .map((name) => join(captures, name, "store.git"))
      .find((candidate) => Bun.spawnSync(["git", "--git-dir", candidate, "rev-parse", "-q", "--verify", otherRecords[0].ref]).exitCode === 0)!;
    const names = (tree: string) => fixtureGit(fixture, ["ls-tree", "--name-only", tree], store).split("\n");
    expect(names(otherRecords[0].tree)).toEqual(["base.txt"]);
    expect(names(otherRecords[1].tree).sort()).toEqual(["base.txt", "made.txt"]);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT);

test("[dev-experiment:workspace_capture] fx ask sends the turn's request while its start capture runs, and saves that capture before the tool writes, with experimental.workspace_capture", async () => {
  const fixture = createFixture("fx-v2-capture-beside-");
  makeCaptureRepository(fixture);
  enableWorkspaceCapture(fixture);
  // The start capture waits at its hold until the turn's request arrives,
  // so the request never follows a saved start capture by chance.
  const held = join(fixture.root, "start-capture-held");
  const release = join(fixture.root, "start-capture-release");
  const target = join(fixture.workspace, "made.txt");
  const savedAtRequest: boolean[] = [];
  const gateway = startDynamicFakeGateway((body) => {
    if (body.includes("beside-write")) return fakeGatewayFinalText("WROTE");
    savedAtRequest.push(anyWorkspaceCaptureSaved(fixture));
    writeFileSync(release, "");
    return fakeGatewayToolCall("beside-write", "write_file", { path: target, content: "made\n" });
  }, { classifierDecision: "clear" });
  try {
    const result = await runFx(["ask", "--json", "--auto", "Write the file."], {
      cwd: fixture.workspace,
      env: { ...env(fixture, gateway), FX_TEST_WORKSPACE_CAPTURE_START_HELD: held, FX_TEST_WORKSPACE_CAPTURE_START_RELEASE: release },
      timeoutMs: TIMEOUT,
    });
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("WROTE");
    expect(readFileSync(target, "utf8")).toBe("made\n");
    // The turn's first request left before its start capture was saved.
    expect(savedAtRequest).toEqual([false]);
    expect(existsSync(held)).toBe(true);
    // The tool waited for the start capture: only the end tree has its file.
    const records = workspaceCaptures(fixture, JSON.parse(result.stdout).session_id);
    expect(records.map((record) => record.phase)).toEqual(["start", "end"]);
    const store = captureStore(fixture);
    const names = (tree: string) => fixtureGit(fixture, ["ls-tree", "--name-only", tree], store).split("\n");
    expect(names(records[0].tree)).not.toContain("made.txt");
    expect(names(records[1].tree)).toContain("made.txt");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT);

test("[dev-experiment:workspace_capture] fx started by runFx or spawnAsk ignores a start capture hold left in the developer's environment, with experimental.workspace_capture", async () => {
  const fixture = createFixture("fx-v2-capture-inherited-hold-");
  makeCaptureRepository(fixture);
  enableWorkspaceCapture(fixture);
  const held = join(fixture.root, "inherited-held");
  const release = join(fixture.root, "inherited-release");
  // The release comes with the first request, so an fx that takes the hold
  // still finishes and leaves its marker behind.
  const gateway = startDynamicFakeGateway(() => {
    writeFileSync(release, "");
    return fakeGatewayFinalText("DONE");
  });
  const before = {
    held: process.env.FX_TEST_WORKSPACE_CAPTURE_START_HELD,
    release: process.env.FX_TEST_WORKSPACE_CAPTURE_START_RELEASE,
  };
  process.env.FX_TEST_WORKSPACE_CAPTURE_START_HELD = held;
  process.env.FX_TEST_WORKSPACE_CAPTURE_START_RELEASE = release;
  try {
    const run = await runFx(["ask", "--json", "--auto", "First."], { cwd: fixture.workspace, env: env(fixture, gateway), timeoutMs: TIMEOUT });
    const runHeld = existsSync(held);
    rmSync(held, { force: true });
    const { exited } = spawnAsk(fixture, gateway, ["Second."]);
    const spawnedCode = await exited;
    expect({
      runFx: { code: run.code, held: runHeld },
      spawnAsk: { code: spawnedCode, held: existsSync(held) },
    }).toEqual({
      runFx: { code: 0, held: false },
      spawnAsk: { code: 0, held: false },
    });
  } finally {
    if (before.held === undefined) delete process.env.FX_TEST_WORKSPACE_CAPTURE_START_HELD;
    else process.env.FX_TEST_WORKSPACE_CAPTURE_START_HELD = before.held;
    if (before.release === undefined) delete process.env.FX_TEST_WORKSPACE_CAPTURE_START_RELEASE;
    else process.env.FX_TEST_WORKSPACE_CAPTURE_START_RELEASE = before.release;
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT);

test("[dev-experiment:workspace_capture] fx ask killed while its start capture is held keeps the prompt, and the resumed turn records its own captures, with experimental.workspace_capture", async () => {
  const fixture = createFixture("fx-v2-capture-kill-");
  makeCaptureRepository(fixture);
  enableWorkspaceCapture(fixture);
  // The release never comes, so the start capture is still held at the kill.
  const held = join(fixture.root, "start-capture-held");
  const release = join(fixture.root, "start-capture-release");
  let requested!: () => void;
  const turnRequested = new Promise<void>((resolve) => {
    requested = resolve;
  });
  const gateway = startDynamicFakeGateway((body) => {
    if (body.includes("After the kill.")) return fakeGatewayFinalText("AFTER_KILL");
    requested();
    return new Promise<Response>(() => {});
  });
  try {
    const child = spawnFx(["ask", "--json", "--auto", "Before the kill."], {
      cwd: fixture.workspace,
      env: fxChildEnv({ ...env(fixture, gateway), FX_TEST_WORKSPACE_CAPTURE_START_HELD: held, FX_TEST_WORKSPACE_CAPTURE_START_RELEASE: release }) as Record<string, string>,
      stdio: "ignore",
    });
    const exited = new Promise((resolve) => child.on("exit", resolve));
    await turnRequested;
    const deadline = Date.now() + 10_000;
    while (!existsSync(held) && Date.now() < deadline) await Bun.sleep(20);
    expect(existsSync(held)).toBe(true);
    child.kill("SIGKILL");
    await exited;

    const id = onlySessionId(fixture.home);
    expect(readFileSync(join(storeRoot(fixture.home), id, "log.jsonl"), "utf8")).toContain("Before the kill.");
    expect(workspaceCaptures(fixture, id, true)).toEqual([]);
    const resumed = await ask(fixture, gateway, ["--resume", id, "After the kill."]);
    expect(resumed.code).toBe(0);
    expect(JSON.parse(resumed.stdout).output).toBe("AFTER_KILL");
    expect(workspaceCaptures(fixture, id).map((record) => record.phase)).toEqual(["start", "end"]);
    expect(logLines(fixture.home, id).filter((line) => line.kind === "turn_interrupted").map((line) => line.reason)).toEqual(["crash"]);
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT);

test("[dev-experiment:workspace_capture] fx ask finishes and leaves a FIFO alone when one sits at its start capture's hold marker, with experimental.workspace_capture", async () => {
  const fixture = createFixture("fx-v2-capture-fifo-");
  makeCaptureRepository(fixture);
  enableWorkspaceCapture(fixture);
  // Nothing ever reads this FIFO, so opening it to write the marker would
  // block fx for good.
  const held = join(fixture.root, "start-capture-held");
  const release = join(fixture.root, "start-capture-release");
  const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("FIFO_LEFT_ALONE"));
  try {
    const mkfifo = Bun.spawnSync(["mkfifo", held]);
    expect(mkfifo.exitCode).toBe(0);
    const result = await runFx(["ask", "--json", "--auto", "Say done."], {
      cwd: fixture.workspace,
      env: { ...env(fixture, gateway), FX_TEST_WORKSPACE_CAPTURE_START_HELD: held, FX_TEST_WORKSPACE_CAPTURE_START_RELEASE: release },
      timeoutMs: TIMEOUT,
    });
    expect({ code: result.code, timedOut: result.timedOut }).toEqual({ code: 0, timedOut: false });
    expect(JSON.parse(result.stdout).output).toContain("FIFO_LEFT_ALONE");
    expect(statSync(held).isFIFO()).toBe(true);
    // The start capture skipped its hold and still ran.
    expect(workspaceCaptures(fixture, JSON.parse(result.stdout).session_id).map((record) => record.phase)).toEqual(["start", "end"]);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("[dev-experiment:workspace_capture] fx ask never captures a repository at the home folder that a tool writes in, with experimental.workspace_capture", async () => {
  const fixture = createFixture("fx-v2-capture-home-");
  makeCaptureRepository(fixture);
  enableWorkspaceCapture(fixture);
  // The home folder kept as a dotfiles repository.
  const homeGit = (...args: string[]) => {
    const result = Bun.spawnSync(["git", "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", ...args], {
      cwd: fixture.home,
      env: { HOME: fixture.home, GIT_CONFIG_NOSYSTEM: "1", PATH: process.env.PATH ?? "/usr/bin:/bin" },
    });
    if (result.exitCode !== 0) throw new Error(`git ${args.join(" ")}: ${result.stderr.toString()}`);
  };
  homeGit("init", "-q", "-b", "main");
  writeFileSync(join(fixture.home, ".profile"), "export A=1\n");
  homeGit("add", ".profile");
  homeGit("commit", "-q", "-m", "dotfiles");
  const target = join(fixture.home, "notes.txt");
  const trace = join(fixture.root, "home.trace.log");
  const gateway = startDynamicFakeGateway((body) => {
    if (body.includes("home-write")) return fakeGatewayFinalText("HOME_WRITTEN");
    return fakeGatewayToolCall("home-write", "write_file", { path: target, content: "private\n" });
  }, { classifierDecision: "clear" });
  try {
    const result = await runFx(["ask", "--json", "--auto", "Write a note in my home folder."], {
      cwd: fixture.workspace,
      env: { ...env(fixture, gateway), FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "workspace" },
      timeoutMs: TIMEOUT,
    });
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("HOME_WRITTEN");
    expect(readFileSync(target, "utf8")).toBe("private\n");
    const records = workspaceCaptures(fixture, JSON.parse(result.stdout).session_id);
    expect(records.map((record) => [record.phase, record.work_tree])).toEqual([
      ["start", fixture.workspace],
      ["end", fixture.workspace],
    ]);
    expect(readFileSync(trace, "utf8")).toMatch(/event=workspace_capture_reach_skipped session=\S+ tool=write_file reason=private_root/);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT);

test("[dev-experiment:workspace_capture] fx ask never captures a home folder kept as a repository when the session works inside it, with experimental.workspace_capture", async () => {
  const fixture = createFixture("fx-v2-capture-private-");
  enableWorkspaceCapture(fixture);
  // The home folder kept as a dotfiles repository, with a secret beside the
  // dotfiles and fx's own profile in it.
  const homeGit = (...args: string[]) => {
    const result = Bun.spawnSync(["git", "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", ...args], {
      cwd: fixture.home,
      env: { HOME: fixture.home, GIT_CONFIG_NOSYSTEM: "1", PATH: process.env.PATH ?? "/usr/bin:/bin" },
    });
    if (result.exitCode !== 0) throw new Error(`git ${args.join(" ")}: ${result.stderr.toString()}`);
  };
  homeGit("init", "-q", "-b", "main");
  writeFileSync(join(fixture.home, ".profile"), "export A=1\n");
  homeGit("add", ".profile");
  homeGit("commit", "-q", "-m", "dotfiles");
  mkdirSync(join(fixture.home, ".ssh"));
  writeFileSync(join(fixture.home, ".ssh", "config"), "Host private-marker\n");
  const notes = join(fixture.home, "notes");
  mkdirSync(notes);
  const trace = join(fixture.root, "private.trace.log");
  const gateway = startFakeGateway([fakeGatewayFinalText("PRIVATE_HOME")]);
  try {
    const result = await runFx(["ask", "--json", "--auto", "Work in my notes."], {
      cwd: notes,
      env: { ...env(fixture, gateway), FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "workspace" },
      timeoutMs: TIMEOUT,
    });
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("PRIVATE_HOME");
    const records = workspaceCaptures(fixture, JSON.parse(result.stdout).session_id);
    // Both phases are recorded as unavailable, and no tree is taken.
    expect(records.map((record) => [record.phase, record.status, record.reason, record.tree ?? null])).toEqual([
      ["start", "unavailable", "private_root", null],
      ["end", "unavailable", "private_root", null],
    ]);
    const captures = join(fixture.home, ".fx", "captures");
    const stores = existsSync(captures) ? readdirSync(captures).filter((name) => /^[0-9a-f]{32}$/.test(name)) : [];
    expect(stores).toEqual([]);
    expect(readFileSync(trace, "utf8")).toMatch(/event=workspace_capture_private session=\S+ reason=private_root/);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT);

test("[dev-experiment:workspace_capture] fx ask leaves fx's profile folder out of a captured repository that holds it, with experimental.workspace_capture", async () => {
  const fixture = createFixture("fx-v2-capture-profile-");
  const head = makeCaptureRepository(fixture);
  // fx's folder, `$FX_HOME`, inside the captured repository, holding the
  // session's log with the prompt and the capture store itself.
  const profile = join(fixture.workspace, ".fxprofile");
  mkdirSync(profile, { recursive: true });
  writeFileSync(join(profile, "settings.json"), JSON.stringify({ experimental: { workspace_capture: true } }));
  const gateway = startFakeGateway([fakeGatewayFinalText("PROFILE_INSIDE")]);
  try {
    const result = await runFx(["ask", "--json", "--auto", "Profile marker prompt."], {
      cwd: fixture.workspace,
      env: { ...env(fixture, gateway), FX_HOME: profile },
      timeoutMs: TIMEOUT,
    });
    expect(result.code).toBe(0);
    const id: string = JSON.parse(result.stdout).session_id;
    const log = readFileSync(join(profile, "sessions", "v2", id, "log.jsonl"), "utf8");
    const records = parseEndedJsonlLines<any>(log)
      .filter((line) => line.kind === "item" && line.type === "workspace_capture")
      .map((line) => (typeof line.data === "string" ? JSON.parse(line.data) : line.data));
    expect(records.map((record) => [record.phase, record.status, record.reason])).toEqual([
      ["start", "partial", "sensitive"],
      ["end", "partial", "sensitive"],
    ]);
    const captures = join(profile, "captures");
    const stores = readdirSync(captures).filter((name) => /^[0-9a-f]{32}$/.test(name));
    expect(stores.length).toBe(1);
    const store = join(captures, stores[0]!, "store.git");
    const end = records[1]!;
    expect(end.head).toBe(head);
    const files = fixtureGit(fixture, ["ls-tree", "-r", "--name-only", end.tree], store).split("\n");
    // The repository's own work is there; nothing of the profile is.
    expect(files).toContain("a.txt");
    expect(files).toContain("new.txt");
    expect(files.filter((name) => name.startsWith(".fxprofile"))).toEqual([]);
    // Only the untracked .env is excluded: the profile folder is never
    // listed, so its files add no exclusions however many captures it holds.
    expect(end.excluded.by_reason.sensitive).toBe(1);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT);

test("[dev-experiment:workspace_capture] fx ask records a budget refusal and writes nothing while the captures folder is over its budget", async () => {
  const fixture = createFixture("fx-v2-capture-budget-");
  makeCaptureRepository(fixture);
  enableWorkspaceCapture(fixture);
  const gateway = startFakeGateway([fakeGatewayFinalText("WITHIN_BUDGET"), fakeGatewayFinalText("OVER_BUDGET")]);
  try {
    const first = await ask(fixture, gateway, ["Within the budget."]);
    expect(first.code).toBe(0);
    const firstRecords = workspaceCaptures(fixture, JSON.parse(first.stdout).session_id);
    expect(firstRecords.map((record) => record.status)).toEqual(["partial", "partial"]);
    const captures = join(fixture.home, ".fx", "captures");
    const store = captureStore(fixture);
    const refsBefore = fixtureGit(fixture, ["for-each-ref"], store);

    // A sparse file beside the stores counts at its full size and takes no
    // disk, so the profile is 6 GiB, over its 5 GiB budget. The start
    // capture is refused at once and starts maintenance in the background;
    // the end capture is refused while it runs or, once it has run, because
    // the profile is still over.
    const ballast = openSync(join(captures, "ballast"), "w");
    ftruncateSync(ballast, 6 * 1024 ** 3);
    closeSync(ballast);
    const trace = join(fixture.root, "budget.trace.log");
    const over = await runFx(["ask", "--json", "--auto", "Over the budget."], {
      cwd: fixture.workspace,
      env: { ...env(fixture, gateway), FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "workspace" },
      timeoutMs: TIMEOUT,
    });
    expect(over.code).toBe(0);
    expect(over.stderr).toBe("");
    expect(JSON.parse(over.stdout).output).toBe("OVER_BUDGET");
    const records = workspaceCaptures(fixture, JSON.parse(over.stdout).session_id);
    expect(records.map((record) => [record.phase, record.status, record.reason])).toEqual([
      ["start", "unavailable", "budget"],
      ["end", "unavailable", "budget"],
    ]);
    const traced = readFileSync(trace, "utf8");
    expect(traced).toMatch(/event=workspace_capture_maintenance session=\S+ maintenance=started refusal=over_budget/);
    // Maintenance evicts the earlier session, which is neither current nor
    // open, in the background; fx ask lets it finish before it exits.
    expect(refsBefore).not.toBe("");
    const journalPath = join(captures, "evictions.jsonl");
    const journalPhases = () =>
      existsSync(journalPath)
        ? readFileSync(journalPath, "utf8")
            .trim()
            .split("\n")
            .filter(Boolean)
            .map((line) => JSON.parse(line).phase)
        : [];
    for (let waited = 0; waited < 10_000 && journalPhases().length < 2; waited += 50) await Bun.sleep(50);
    expect(journalPhases()).toEqual(["intent", "done"]);
    expect(fixtureGit(fixture, ["for-each-ref"], store)).toBe("");
    expect(traced).toMatch(/event=workspace_capture_maintenance_done admit=false refusal=over_budget used=\d+ maintained=true evicted=1/);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT);

test("fx ask saves to v2, resumes by id and by last, and never writes v1", async () => {
  const fixture = createFixture("fx-v2-ask-");
  const gateway = startFakeGateway([
    fakeGatewayFinalText("V2_FIRST_ANSWER"),
    fakeGatewayFinalText("V2_SECOND_ANSWER"),
    fakeGatewayFinalText("V2_THIRD_ANSWER"),
  ]);
  try {
    const created = await ask(fixture, gateway, ["First v2 question."]);
    expect(created.code).toBe(0);
    expect(created.stderr).toBe("");
    const first = JSON.parse(created.stdout);
    expect(first.output).toBe("V2_FIRST_ANSWER");
    const id: string = first.session_id;
    expect(id.length).toBeGreaterThan(0);
    // The first turn saves the rules its instructions hold (D93) and the
    // runtime context it captured (D94) right after its user message (an empty
    // catalog omits `item:toolbox_menu`, D103), checkpoints recovery before the
    // model call and clears it after the call completes, alongside the model
    // call (D96).
    expect(shape(logLines(fixture.home, id))).toEqual([
      "session_created",
      "turn_started",
      "item:user",
      "item:sent_rules",
      "item:runtime_context",
      "item:recovery",
      "item:model_call",
      "item:recovery",
      "item:assistant",
      "item:turn_end",
      "turn_committed",
      "closed",
    ]);
    expectNoV1Sessions(fixture);
    // Owner-only folders and files.
    expect(statSync(storeRoot(fixture.home)).mode & 0o777).toBe(0o700);
    expect(statSync(join(storeRoot(fixture.home), id, "log.jsonl")).mode & 0o777).toBe(0o600);

    const byId = await ask(fixture, gateway, ["--resume", id, "Second v2 question."]);
    expect(byId.code).toBe(0);
    expect(byId.stderr).toBe("");
    expect(JSON.parse(byId.stdout).session_id).toBe(id);
    expect(gateway.requests[1]!.body).toContain("V2_FIRST_ANSWER");

    const byLast = await ask(fixture, gateway, ["--resume", "last", "Third v2 question."]);
    expect(byLast.code).toBe(0);
    expect(JSON.parse(byLast.stdout).session_id).toBe(id);
    expect(gateway.requests[2]!.body).toContain("V2_SECOND_ANSWER");
    expect(gateway.requests[2]!.body).toContain("First v2 question.");

    const kinds = logLines(fixture.home, id).map((line) => line.kind);
    expect(kinds.filter((kind) => kind === "turn_committed").length).toBe(3);
    // The resumed turns send the saved copies and save none of their own.
    expect(shape(logLines(fixture.home, id)).filter((kind) => kind === "item:runtime_context").length).toBe(1);
    expect(shape(logLines(fixture.home, id)).filter((kind) => kind === "item:toolbox_menu").length).toBe(0);
    expect(shape(logLines(fixture.home, id)).filter((kind) => kind === "item:sent_rules").length).toBe(1);
    expectNoV1Sessions(fixture);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("fx session fork refuses a session with lines of a newer format after its last turn, as fx ask --resume does, and leaves it as it was (RULES H2)", async () => {
  const fixture = createFixture("fx-newer-fork-");
  const gateway = startFakeGateway([fakeGatewayFinalText("NEWER_FIRST_ANSWER")]);
  const run = (args: string[]) => runFx(args, { cwd: fixture.workspace, env: env(fixture, gateway), timeoutMs: TIMEOUT });
  try {
    const created = await ask(fixture, gateway, ["First question."]);
    expect(created.code).toBe(0);
    const id: string = JSON.parse(created.stdout).session_id;
    // A newer fx saved permissions after the turn and closed the session,
    // both in a format this fx does not read.
    const newer = 3;
    rebuildLog(fixture.home, id, (line) => line.kind !== "closed" ? line : [
      { v: newer, seq: 0, ts: line.ts, kind: "set", key: "permissions", value: { schema_version: 2, next_generation: 1, rules: [] } },
      { ...line, v: newer },
    ]);
    const log = join(storeRoot(fixture.home), id, "log.jsonl");
    const before = readFileSync(log);
    const lines = endedLogLines(fixture.home, id) as { v: number; kind: string }[];
    expect(lines.map((line) => line.v)).toEqual([...lines.slice(0, -2).map(() => 1), newer, newer]);
    expect(lines.findLastIndex((line) => line.kind === "turn_committed")).toBeLessThan(lines.length - 2);

    const resumed = await ask(fixture, gateway, ["--resume", id, "Again."]);
    expect(resumed.code).toBe(1);
    expect(JSON.parse(resumed.stdout).error).toBe("UnsupportedSessionFormat");

    const forkedJson = await run(["session", "fork", id, "--json"]);
    expect(forkedJson.signal).toBeNull();
    expect(forkedJson.code).toBe(1);
    expect(forkedJson.stderr).toBe("");
    expect(JSON.parse(forkedJson.stdout)).toMatchObject({ kind: "session", code: "UnsupportedSessionSchema" });

    for (const source of [id, "last"]) {
      const forked = await run(["session", "fork", source]);
      expect(forked.signal).toBeNull();
      expect(forked.code).toBe(1);
      expect(forked.stdout).toBe("");
      expect(forked.stderr).toBe(`fx session: session ${id} uses an unsupported session version\n`);
    }

    expect(rootSessionIds(fixture.home)).toEqual([id]);
    expect(readFileSync(log).equals(before)).toBe(true);
    // fx still shows it, without writing to it.
    const shown = await run(["session", "--id", id, "--json"]);
    expect(shown.code).toBe(0);
    expect(JSON.parse(shown.stdout).id).toBe(id);
    expect(readFileSync(log).equals(before)).toBe(true);
    expect(gateway.requests.length).toBe(1);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("fx sessions finds a saved conversation whose first index entry was torn off", async () => {
  const fixture = createFixture("fx-missing-entry-");
  const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("KEPT_ANSWER"));
  try {
    const first = await ask(fixture, gateway, ["Earlier conversation."]);
    expect(first.code).toBe(0);
    const index = join(storeRoot(fixture.home), "index.jsonl");
    const prefix = readFileSync(index);
    const second = await ask(fixture, gateway, ["Keep this conversation."]);
    expect(second.code).toBe(0);
    const id = JSON.parse(second.stdout).session_id;
    writeFileSync(index, readFileSync(index).subarray(0, prefix.length + 12));
    const listed = await command(fixture, gateway, ["sessions", "--json"]);
    expect(listed.code).toBe(0);
    expect(JSON.parse(listed.stdout).sessions.map((row: any) => row.id).sort()).toEqual([
      JSON.parse(first.stdout).session_id, id,
    ].sort());
    const repaired = readFileSync(index, "utf8");
    expect(endedJsonlLineTexts(repaired).map(line => JSON.parse(line).id).filter(value => value === id)).toEqual([id]);
    const resumed = await ask(fixture, gateway, ["--resume", id, "Continue this conversation."]);
    expect(resumed.code).toBe(0);
    expect(gateway.requests.at(-1)!.body).toContain("Keep this conversation.");
    expect(gateway.requests.at(-1)!.body).toContain("KEPT_ANSWER");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT);

test("fx sessions repairs an entry that a lost index write left behind (D107)", async () => {
  const fixture = createFixture("fx-v2-index-repair-");
  const gateway = startFakeGateway([
    fakeGatewayFinalText("REPAIR_FIRST_ANSWER"),
    fakeGatewayFinalText("REPAIR_SECOND_ANSWER"),
  ]);
  try {
    const created = await ask(fixture, gateway, ["First repair question."]);
    expect(created.code).toBe(0);
    expect(created.stderr).toBe("");
    const id: string = JSON.parse(created.stdout).session_id;
    const indexPath = join(storeRoot(fixture.home), "index.jsonl");
    const afterFirstTurn = readFileSync(indexPath);
    // The close wrote the log's own stamp, not a zero one, so the first
    // listing has nothing to repair and writes nothing, which is what a
    // read-only profile needs too (D107).
    const closedEntry = endedJsonlLineTexts(afterFirstTurn.toString()).at(-1)!;
    expect(closedEntry).toContain('"op":"put"');
    expect(closedEntry).not.toContain('"log":0,');
    const firstListing = JSON.parse((await command(fixture, gateway, ["sessions", "--json"])).stdout);
    expect(readFileSync(indexPath).toString()).toBe(afterFirstTurn.toString());
    const firstRow = firstListing.sessions.find((session: any) => session.id === id);
    expect(firstRow.history_len).toBe(1);

    const second = await ask(fixture, gateway, ["--resume", id, "Second repair question."]);
    expect(second.code).toBe(0);
    // A crash between the log's append and the index write, or a tab that
    // closed before either: the entry stays as it was while the log moved on.
    writeFileSync(indexPath, afterFirstTurn);
    const repairedListing = JSON.parse((await command(fixture, gateway, ["sessions", "--json"])).stdout);
    const repairedRow = repairedListing.sessions.find((session: any) => session.id === id);
    // One listing reads the log again and shows what it holds.
    expect(repairedRow.history_len).toBe(2);
    expect(repairedRow.updated_at_ms).toBeGreaterThan(firstRow.updated_at_ms);
    // And the repair is written, so the next listing need not read the log.
    const listedLines = endedJsonlLineTexts(readFileSync(indexPath, "utf8")).length;
    await command(fixture, gateway, ["sessions", "--json"]);
    expect(endedJsonlLineTexts(readFileSync(indexPath, "utf8")).length).toBe(listedLines);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("a listing of v1 sessions writes the rows it verified, and the next listing reuses them (D107)", async () => {
  const fixture = createFixture("fx-v1-catalog-cache-");
  const gateway = startFakeGateway([]);
  try {
    const ids = copyV1Fixture(fixture.home, "plain", 2);
    const cachePath = join(fixture.home, ".fx", "sessions", ".resume-catalog");
    const listing = async () => JSON.parse((await command(fixture, gateway, ["sessions", "--all", "--json"])).stdout);

    const first = await listing();
    expect(first.sessions.map((session: any) => session.id).sort()).toEqual([...ids].sort());
    expect(existsSync(cachePath)).toBe(true);
    const written = statSync(cachePath);

    // The rows it wrote are the ones it verified, so the next listing answers
    // from them and the file stays as it is.
    const second = await listing();
    expect(second.sessions.map((session: any) => session.id).sort()).toEqual([...ids].sort());
    expect(statSync(cachePath).mtimeMs).toBe(written.mtimeMs);

    // A folder that changes is read again, and its row follows it.
    const changed = ids[1]!;
    const metadataPath = join(fixture.home, ".fx", "sessions", changed, "session.json");
    const metadata = JSON.parse(readFileSync(metadataPath, "utf8"));
    writeFileSync(metadataPath, JSON.stringify({ ...metadata, title: "CACHED_ROW_REFUSED" }));
    const third = await listing();
    const row = third.sessions.find((session: any) => session.id === changed);
    expect(row.title).toBe("CACHED_ROW_REFUSED");
    expect(statSync(cachePath).mtimeMs).not.toBe(written.mtimeMs);
    // And the untouched session kept answering from its row.
    expect(third.sessions.map((session: any) => session.id).sort()).toEqual([...ids].sort());
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("a session whose subagent role cannot be checked is listed and never cached (D107)", async () => {
  const fixture = createFixture("fx-v1-cache-child-");
  const gateway = startFakeGateway([]);
  try {
    const [id] = copyV1Fixture(fixture.home, "plain", 1);
    const sessions = join(fixture.home, ".fx", "sessions");
    const cachePath = join(sessions, ".resume-catalog");
    // A control marker that cannot be read: whether this session is a child's
    // cannot be told, so its row must not be written back.
    mkdirSync(join(sessions, id!, "subagent"), { recursive: true, mode: 0o700 });
    writeFileSync(join(sessions, id!, "subagent", "control.json"), "{ not json");

    const listing = async () => JSON.parse((await command(fixture, gateway, ["sessions", "--all", "--json"])).stdout);
    const first = await listing();
    expect(first.sessions.map((session: any) => session.id)).toContain(id);
    expect(existsSync(cachePath)).toBe(false);

    // Read again, not remembered: a second listing sees the same thing.
    const second = await listing();
    expect(second.sessions.map((session: any) => session.id)).toContain(id);
    expect(existsSync(cachePath)).toBe(false);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("a listing with a held index lock answers within one wait (D107, RULES D10)", async () => {
  const fixture = createFixture("fx-v2-index-lock-");
  const gateway = startFakeGateway([
    fakeGatewayFinalText("LOCK_ONE"),
    fakeGatewayFinalText("LOCK_TWO"),
    fakeGatewayFinalText("LOCK_THREE"),
  ]);
  const store = storeRoot(fixture.home);
  let holder: ReturnType<typeof spawn> | undefined;
  try {
    for (const question of ["A lock question.", "Another lock question.", "A third lock question."]) {
      const run = await ask(fixture, gateway, [question]);
      expect(run.code).toBe(0);
      expect(run.stderr).toBe("");
    }
    // A line the fold cannot read, and two sessions whose folders are gone:
    // one listing wants three writes, and the store will take none of them.
    appendFileSync(join(store, "index.jsonl"), '{"op":"put","id":"unreadable","role":"root"}\n');
    const ids = rootSessionIds(fixture.home);
    expect(ids.length).toBe(3);
    for (const id of ids.slice(0, 2)) rmSync(join(store, id), { recursive: true, force: true });

    // Another fx holding the index lock. flock works for a root runner too,
    // so this covers the wait wherever the test runs.
    // Holds the lock until it is killed, so the test never depends on a pause.
    holder = spawn("python3", ["-c", "import fcntl,sys\nf=open(sys.argv[1],'r+')\nfcntl.flock(f,fcntl.LOCK_EX)\nprint('locked',flush=True)\nsys.stdin.read()", join(store, "index.lock")], { stdio: ["pipe", "pipe", "ignore"] });
    const held = holder;
    let locked = false;
    let exited = false;
    held.stdout!.on("data", (chunk) => {
      if (String(chunk).includes("locked")) locked = true;
    });
    held.on("exit", () => {
      exited = true;
    });
    await until(() => locked || exited, "the holder to lock the index");
    if (!locked) throw new Error("the holder exited before locking the index");

    const started = Date.now();
    const listed = await command(fixture, gateway, ["sessions", "--json"]);
    const elapsed = Date.now() - started;
    expect(listed.code).toBe(0);
    expect(listed.stderr).toBe("");
    // The session whose folder is there, and neither of the two whose folders
    // are gone: a listing that answered with a gone one, or with the wrong
    // one, would pass a count alone.
    const parsed = JSON.parse(listed.stdout);
    expect(parsed.count).toBe(1);
    expect(parsed.sessions[0]?.id).toBe(ids[2]);
    // One refusal for the damaged line and both gone folders, not three. And
    // it did contend for the lock, so a listing that never waited cannot pass.
    expect(elapsed).toBeGreaterThanOrEqual(1000);
    expect(elapsed).toBeLessThan(3000);
  } finally {
    holder?.kill("SIGKILL");
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test.skipIf(fileModesIgnored)("a listing answers on a read-only store, and heals the index once it can write (D107, RULES S6)", async () => {
  const fixture = createFixture("fx-v2-index-readonly-");
  const gateway = startFakeGateway([fakeGatewayFinalText("READONLY_ANSWER")]);
  const store = storeRoot(fixture.home);
  try {
    const created = await ask(fixture, gateway, ["A read-only index question."]);
    expect(created.code).toBe(0);
    expect(created.stderr).toBe("");
    const id: string = JSON.parse(created.stdout).session_id;
    const indexPath = join(store, "index.jsonl");
    // A line the fold cannot read, which it would rewrite the index to drop.
    appendFileSync(indexPath, '{"op":"put","id":"unreadable","role":"root"}\n');
    // And a store that will not take the rewrite.
    chmodSync(indexPath, 0o400);
    chmodSync(store, 0o500);

    // The listing reads what it has instead of failing, and it is the session
    // that is really there: a count alone would let a wrong one pass.
    const listed = await command(fixture, gateway, ["sessions", "--json"]);
    expect(listed.code).toBe(0);
    expect(listed.stderr).toBe("");
    const readOnly = JSON.parse(listed.stdout);
    expect(readOnly.count).toBe(1);
    expect(readOnly.sessions[0]?.id).toBe(id);

    // Once the store can be written, the same listing drops the line and still
    // answers with that session.
    chmodSync(store, 0o700);
    chmodSync(indexPath, 0o600);
    const healed = await command(fixture, gateway, ["sessions", "--json"]);
    expect(healed.code).toBe(0);
    const healedListing = JSON.parse(healed.stdout);
    expect(healedListing.count).toBe(1);
    expect(healedListing.sessions[0]?.id).toBe(id);
    expect(readFileSync(indexPath, "utf8")).not.toContain('"id":"unreadable"');
  } finally {
    // A failed ask can leave the profile missing, so restoring its modes must
    // not skip the cleanup.
    if (existsSync(store)) chmodSync(store, 0o700);
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("a v2 session saved before model identity existed emits one <fx-context-update> with the model on first resume and none on the next", async () => {
  const fixture = createFixture("fx-v2-pre-model-resume-");
  const gateway = startFakeGateway([
    fakeGatewayFinalText("PRE_MODEL_SEED"),
    fakeGatewayFinalText("PRE_MODEL_RESUME_1"),
    fakeGatewayFinalText("PRE_MODEL_RESUME_2"),
  ]);
  try {
    const seeded = await ask(fixture, gateway, ["Seed pre-model session."]);
    expect(seeded.code, seeded.stderr).toBe(0);
    const id = JSON.parse(seeded.stdout).session_id;

    // Strip any `model: ...` line from the saved `item:runtime_context` so the
    // log matches a v2 session saved before fx named the model in turn context.
    const logPath = join(storeRoot(fixture.home), id, "log.jsonl");
    let stripped = false;
    const rewritten = endedJsonlLineTexts(readFileSync(logPath, "utf8"))
      .map((line) => {
        if (line.includes('"type":"runtime_context"') && line.includes(`\\nmodel: ${FAKE_GATEWAY_MODEL}\\n`)) {
          const crcIdx = line.lastIndexOf(',"crc":"');
          expect(crcIdx).toBeGreaterThan(0);
          const prefix = line.slice(0, crcIdx).replace(`\\nmodel: ${FAKE_GATEWAY_MODEL}\\n`, "\\n");
          const crc = crc32c(Buffer.from(prefix)).toString(16).padStart(8, "0");
          stripped = true;
          return `${prefix},"crc":"${crc}"}`;
        }
        return line;
      })
      .join("\n") + "\n";
    expect(stripped).toBe(true);
    writeFileSync(logPath, rewritten, { mode: 0o600 });
    expectWholeLog(fixture, id);

    const resumed1 = await ask(fixture, gateway, ["--resume", id, "First resumed question."]);
    expect(resumed1.code, resumed1.stderr).toBe(0);
    const resumed2 = await ask(fixture, gateway, ["--resume", id, "Second resumed question."]);
    expect(resumed2.code, resumed2.stderr).toBe(0);

    expect(gateway.requests).toHaveLength(3);
    const contentText = (content: unknown): string => {
      if (typeof content === "string") return content;
      if (Array.isArray(content)) return content.map(contentText).join("");
      if (content && typeof content === "object") {
        const value = content as Record<string, unknown>;
        return [contentText(value.text), contentText(value.value), contentText(value.content)].join("");
      }
      return "";
    };
    const userMsg = (body: string) => {
      const prompt = JSON.parse(body).prompt as Array<{ role: string; content: unknown }>;
      return contentText(prompt.filter((m) => m.role === "user").at(-1)?.content);
    };
    const req1User = userMsg(gateway.requests[1]!.body);
    expect(req1User).toContain("<fx-context-update>");
    expect(req1User).toMatch(new RegExp(`date_utc: \\d{4}-\\d{2}-\\d{2}\\nmodel: ${FAKE_GATEWAY_MODEL}\\n`));

    const req2User = userMsg(gateway.requests[2]!.body);
    expect(req2User).not.toContain("<fx-context-update>");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("fx ask under FX_HOME whose parent is a dangling link warns, answers, and exits 0", async () => {
  const fixture = createFixture("fx-v2-dangling-home-");
  const gateway = startFakeGateway([fakeGatewayFinalText("DANGLING_ANSWER")]);
  try {
    // The folder above FX_HOME is a link to a folder that does not exist.
    symlinkSync("missing", join(fixture.root, "dangling"));
    const result = await ask(fixture, gateway, ["Question under a dangling FX_HOME."], { FX_HOME: join(fixture.root, "dangling", "home") });
    expect(result.code).toBe(0);
    expect(result.stderr).toContain("fx ask: warning: session persistence unavailable; error=NotDir; continuing without saving");
    const answer = JSON.parse(result.stdout);
    expect(answer.output).toBe("DANGLING_ANSWER");
    // A script reads the warning in `notices` too, and has no session to resume.
    expect(answer.session_id).toBe("");
    expect(answer.notices).toContainEqual({
      topic: "session",
      tone: "warning",
      text: "session persistence unavailable; error=NotDir; continuing without saving",
    });
    expect(existsSync(join(fixture.root, "missing"))).toBe(false);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("fx ask under FX_HOME whose parent is missing makes the parent and saves", async () => {
  const fixture = createFixture("fx-v2-missing-parent-");
  const gateway = startFakeGateway([fakeGatewayFinalText("MISSING_PARENT_ANSWER")]);
  try {
    const home = join(fixture.root, "made-parent", "home");
    const result = await ask(fixture, gateway, ["Question under a missing FX_HOME parent."], { FX_HOME: home });
    expect(result.code).toBe(0);
    expect(result.stderr).toBe("");
    expect(JSON.parse(result.stdout).output).toBe("MISSING_PARENT_ANSWER");
    expect(readdirSync(join(home, "sessions", "v2")).filter((name) => !name.startsWith(".") && !name.startsWith("index"))).toHaveLength(1);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("an ask saves only to the store, and --no-save writes nothing", async () => {
  const fixture = createFixture("fx-v2-flag-");
  const gateway = startFakeGateway([
    fakeGatewayFinalText("SAVED_ANSWER"),
    fakeGatewayFinalText("NOT_SAVED"),
  ]);
  try {
    const saved = await ask(fixture, gateway, ["Saved question."]);
    expect(saved.code).toBe(0);
    expect(saved.stderr).toBe("");
    const saved_id = JSON.parse(saved.stdout).session_id;
    expect(existsSync(join(storeRoot(fixture.home), saved_id, "log.jsonl"))).toBe(true);
    expectNoV1Sessions(fixture);

    const unsaved = await ask(fixture, gateway, ["--no-save", "Not saved."]);
    expect(unsaved.code).toBe(0);
    expect(JSON.parse(unsaved.stdout).session_id).toBe("");
    const folders = readdirSync(storeRoot(fixture.home)).filter((name) => !name.startsWith(".") && !name.startsWith("index"));
    expect(folders).toEqual([saved_id]);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("fx ask keeps the conversation language when a resumed turn has no language of its own", async () => {
  const fixture = createFixture("fx-v2-language-");
  const gateway = startFakeGateway([
    fakeGatewayFinalText("こんにちは。"),
    fakeGatewayFinalText("完了しました。"),
  ]);
  try {
    const seeded = await ask(fixture, gateway, ["こんにちは。日本語で返答してください。"]);
    expect(seeded.code).toBe(0);
    const id = JSON.parse(seeded.stdout).session_id;
    const languages = () =>
      (logLines(fixture.home, id) as any[]).filter((line) => line.kind === "set" && line.key === "language").map((line) => line.value);
    const seededLanguages = languages();
    expect(seededLanguages.at(-1)).toBe("ja");

    const resumed = await ask(fixture, gateway, ["--resume", id, "👍"]);
    expect(resumed.code).toBe(0);
    expect(resumed.stderr).toBe("");
    // The language is written only when it changes, so the resumed turn
    // adds none, and the session still reads as Japanese.
    expect(languages()).toEqual(seededLanguages);
    expect(gateway.requests).toHaveLength(2);
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);


const sha256 = (bytes: Buffer) => createHash("sha256").update(bytes).digest("hex");

for (const userHeavy of [false, true]) {
  test(`fx ask compacts on its own, keeps what it summarized as blobs, and resumes from the summary, userHeavy=${userHeavy}`, async () => {
    const fixture = createFixture("fx-v2-compaction-");
    const model = "fixture/compaction";
    const originalUser = "Keep café and the original constraint unchanged." +
      (userHeavy ? "\n" + "user_reference_abcdefghijklmnop ".repeat(10_000) + "USER_REFERENCE_END" : "");
    const assistant = "VERIFIED_VALUE=73\n" +
      Array.from({ length: 14_000 }, (_, n) => `Assistant reference ${n}: group ${n % 19}, historical data, not new completed work.\n`).join("") +
      "PENDING_CHECK=transport-resume\n";
    let phase: "seed" | "continue" | "read" = "seed";
    // fx-compactor's notes request. A turn with nothing between its message
    // and its final reply has nothing to note, so it may need none.
    let notesCalls = 0;
    const bodies: string[] = [];
    const gateway = startDynamicFakeGateway((body: string) => {
      bodies.push(body);
      if (body.includes("Write the compaction notes")) {
        notesCalls += 1;
        return fakeGatewayFinalText("none");
      }
      if (phase === "read") {
        if (body.includes("compaction-read-1")) return fakeGatewayFinalText("READ_SAVED_TURN_DONE");
        return fakeGatewayToolCall("compaction-read-1", "read_tool_result", { request: { handle: "M1", query: "Assistant reference 7000:" } });
      }
      if (phase !== "seed") return fakeGatewayFinalText("CONTINUED_FROM_COMMITTED_MEMORY");
      // No usage: the resumed fx scales its size estimates by the last usage
      // the session saved, and 3 input tokens would hide the seed's size.
      return fakeGatewaySse([
        { type: "text-delta", id: "answer_1", delta: assistant },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }, { models: [{ id: model, type: "language", tags: ["tool-use"], context_window: userHeavy ? 256_000 : 128_000, max_tokens: 8192 }] });
    const compactEnv = { ...env(fixture, gateway), FX_MODEL: model, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models` };
    const run = (args: string[], stdin?: string) =>
      runFx(["ask", "--json", ...args], { cwd: fixture.workspace, env: compactEnv, stdin, timeoutMs: TIMEOUT });
    try {
      const seed = await run([], originalUser);
      expect(seed.code).toBe(0);
      expect(seed.stderr).toBe("");
      expect(notesCalls).toBe(0);
      const id = JSON.parse(seed.stdout).session_id;
      const logPath = join(storeRoot(fixture.home), id, "log.jsonl");
      const before = readFileSync(logPath);

      phase = "continue";
      const continued = await run(["--resume", id, "Continue the saved task without losing its pending check."]);
      expect(continued.code).toBe(0);
      expect(continued.stderr).toBe("");
      expect(JSON.parse(continued.stdout).output).toBe("CONTINUED_FROM_COMMITTED_MEMORY");

      // One compaction line holding the compacted conversation, and the
      // turn it compacted saved whole as a compactor record, a blob of the
      // session (D50).
      const compactions = (logLines(fixture.home, id) as any[]).filter((line) => line.kind === "compacted");
      expect(compactions).toHaveLength(1);
      const data = typeof compactions[0].data === "string" ? JSON.parse(compactions[0].data) : compactions[0].data;
      expect(data.summary.startsWith("fx-compactor-v1\n")).toBe(true);
      const turnPath = compactionRecordPath(fixture.home, id, "compacted-M1.txt");
      expect(turnPath).toBeDefined();
      const savedTurn = readFileSync(turnPath!, "utf8");
      expect(savedTurn).toContain(originalUser);
      expect(savedTurn).toContain("Assistant reference 7000:");
      expect(savedTurn).toContain("PENDING_CHECK=transport-resume");
      // The model reads both ends of the long reply, and the saved turn's
      // handle for the rest.
      const sent = bodies.at(-1)!;
      expect(sent).toContain("VERIFIED_VALUE=73");
      expect(sent).toContain("PENDING_CHECK=transport-resume");
      expect(sent).not.toContain("Assistant reference 7000:");
      expect(sent).toContain("the whole text is saved in M1");
      // The user's message stays word for word unless it alone outgrows the
      // room; then it keeps its start and end.
      const promptText = (body: string) => JSON.stringify(JSON.parse(body).prompt);
      const shown = (text: string) => JSON.stringify(text).slice(1, -1);
      const expectUserShown = (body: string) => {
        const text = promptText(body);
        if (!userHeavy) return expect(text).toContain(shown(`User 1:\n${originalUser}\n`));
        expect(text).toContain(shown("User 1:\nKeep café and the original constraint unchanged.\n"));
        expect(text).toContain("USER_REFERENCE_END");
        expect(text).not.toContain(shown(originalUser));
      };
      expectUserShown(sent);
      expect(readFileSync(logPath).subarray(0, before.length).equals(before)).toBe(true);
      const notesCallsBeforeReopen = notesCalls;

      // A fresh process resumes from the summary: it sends the summary, not
      // the turns it replaced, and has nothing left to summarize.
      const reopened = await run(["--resume", id, "Continue after this fresh process restart."]);
      expect(reopened.code).toBe(0);
      expect(reopened.stderr).toBe("");
      expect(JSON.parse(reopened.stdout).output).toBe("CONTINUED_FROM_COMMITTED_MEMORY");
      expect(bodies.at(-1)).toContain("VERIFIED_VALUE=73");
      expect(bodies.at(-1)).not.toContain("Assistant reference 7000:");
      expectUserShown(bodies.at(-1)!);
      expect(notesCalls).toBe(notesCallsBeforeReopen);
      expect((logLines(fixture.home, id) as any[]).filter((line) => line.kind === "compacted")).toHaveLength(1);
      expect(readFileSync(logPath).subarray(0, before.length).equals(before)).toBe(true);

      // Another fresh process reads the saved turn by its ID, through the
      // records the session keeps as blobs (D50).
      phase = "read";
      const read = await run(["--resume", id, "Read the saved turn."]);
      expect(read.code).toBe(0);
      // Tool progress goes to stderr.
      expect(read.stderr).not.toContain("panic");
      expect(JSON.parse(read.stdout).output).toBe("READ_SAVED_TURN_DONE");
      expect(bodies.findLast((body) => body.includes("compaction-read-1"))).toContain("Assistant reference 7000: group 8");
      expectWholeLog(fixture, id);
      expectNoV1Sessions(fixture);
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, 90_000);
}

test("a tool turn keeps its result as a blob of the session", async () => {
  const fixture = createFixture("fx-v2-tool-");
  const gateway = startFakeGateway([
    fakeShellRun("v2-shell-1", "echo V2_TOOL_OUTPUT_7731"),
    fakeGatewayFinalText("V2_TOOL_DONE"),
    fakeGatewayFinalText("V2_TOOL_RESUMED"),
  ]);
  try {
    const created = await ask(fixture, gateway, ["Run the tool."]);
    expect(created.code).toBe(0);
    // Tool progress goes to stderr; the answer and session id to stdout.
    expect(created.stderr).toContain("V2_TOOL_OUTPUT_7731");
    const id = JSON.parse(created.stdout).session_id;
    const lines = logLines(fixture.home, id);
    expect(shape(lines)).toContain("item:tool_call");
    expect(shape(lines)).toContain("item:tool_result");
    // The body is a read-only blob named by its hash, not in the log, and
    // the result item lists it (D44).
    const result = (lines as any[]).find((line) => line.kind === "item" && line.type === "tool_result");
    const handle = /result-[a-f0-9]{64}\.txt/.exec(JSON.stringify(itemData(result)))?.[0] ?? "";
    expect(handle).toMatch(/^result-[a-f0-9]{64}\.txt$/);
    const hash = /-([a-f0-9]{64})\./.exec(handle)![1]!;
    expect(blobNames(fixture, id)).toContain(hash);
    expect(readFileSync(blobPath(fixture, id, handle), "utf8")).toContain("V2_TOOL_OUTPUT_7731");
    expect((lines as any[]).some((line) => (line.blobs ?? []).includes(hash))).toBe(true);

    const resumed = await ask(fixture, gateway, ["--resume", "last", "What did the tool print?"]);
    expect(resumed.code).toBe(0);
    expect(gateway.requests.at(-1)!.body).toContain("V2_TOOL_OUTPUT_7731");

    expectNoV1Sessions(fixture);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("a long command output is kept as one read-only blob, and the model pages it after a resume", async () => {
  const fixture = createFixture("fx-v2-replay-");
  // Past the inline capture limit, the output spools outside the session
  // while the command runs and is kept with a chunked copy (D44).
  const lineCount = 200_000;
  const expected = Array.from({ length: lineCount }, (_, i) => `${i + 1}\n`).join("");
  const gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes("Page the output again.")) {
      if (body.includes("replay-read-1")) return fakeGatewayFinalText("REPLAY_PAGED_DONE");
      const handle = /fx-command-replay-[a-f0-9]{12}-[a-f0-9]{64}\.bin/.exec(body)?.[0] ?? "missing-handle";
      return fakeGatewayToolCall("replay-read-1", "read_tool_result", {
        request: { handle, query: "150001" },
      });
    }
    if (body.includes("replay-run-1")) return fakeGatewayFinalText("LONG_RUN_DONE");
    return fakeShellRun("replay-run-1", `seq 1 ${lineCount}`);
  });
  try {
    const created = await ask(fixture, gateway, ["Run the long command."]);
    expect(created.code).toBe(0);
    expect(JSON.parse(created.stdout).output).toBe("LONG_RUN_DONE");
    const id = JSON.parse(created.stdout).session_id;

    const handle = /fx-command-replay-[a-f0-9]{12}-[a-f0-9]{64}\.bin/.exec(JSON.stringify(logLines(fixture.home, id)))?.[0] ?? "";
    // A run id, then the hash that names the blob (D44, D91).
    expect(handle).toMatch(/^fx-command-replay-[a-f0-9]{12}-[a-f0-9]{64}\.bin$/);
    const hash = /-([a-f0-9]{64})\./.exec(handle)![1]!;
    expect(blobNames(fixture, id)).toContain(hash);
    expect(blobNames(fixture, id).every((name) => /^[a-f0-9]{64}$/.test(name))).toBe(true);
    const blob = blobPath(fixture, id, handle);
    expect(statSync(blob).mode & 0o777).toBe(0o400);
    // The blob is the whole replay file, named by its own hash: the magic,
    // then frames of a stream byte, a little-endian u64 length and bytes.
    const replay = readFileSync(blob);
    expect(createHash("sha256").update(replay).digest("hex")).toBe(hash);
    expect(replay.subarray(0, 8).toString("latin1")).toBe("FXRPLY01");
    const stdout: Buffer[] = [];
    for (let offset = 8; offset < replay.length;) {
      const length = Number(replay.readBigUInt64LE(offset + 1));
      if (replay[offset] === 0) stdout.push(replay.subarray(offset + 9, offset + 9 + length));
      offset += 9 + length;
    }
    expect(Buffer.concat(stdout).toString("utf8")).toBe(expected);

    const resumed = await ask(fixture, gateway, ["--resume", id, "Page the output again."]);
    expect(resumed.code).toBe(0);
    expect(resumed.stderr).not.toContain("panic");
    expect(JSON.parse(resumed.stdout).output).toBe("REPLAY_PAGED_DONE");
    // The middle of the output reaches the model only through the page read.
    const beforeRead = gateway.requests.findLast((request: any) => request.body.includes("Page the output again.") && !request.body.includes("replay-read-1"));
    expect(beforeRead!.body).not.toContain("150001");
    // The replay store answers, from the decoded output rather than the
    // blob's raw frames: the matching line comes back as the model sees it.
    const afterRead = gateway.requests.findLast((request: any) => request.body.includes("replay-read-1"))!.body;
    expect(afterRead).toContain("<command_output_query handle=");
    expect(afterRead).toContain("150001\\n\\n[/stdout]\\n");
    expect(afterRead).not.toContain("150001\\\\x0a");
    expectWholeLog(fixture, id);
    expectNoV1Sessions(fixture);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("fx ask killed in the middle of a turn resumes with that turn interrupted", async () => {
  const fixture = createFixture("fx-v2-kill-");
  let stalled: () => void = () => {};
  const reachedStall = new Promise<void>((resolve) => (stalled = resolve));
  // Replies follow the request, not the call count: a fresh session also
  // asks for a title in the background.
  const gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes("After the kill.")) return fakeGatewayFinalText("AFTER_KILL_ANSWER");
    if (body.includes("This turn is killed.")) {
      stalled();
      return new Promise<Response>(() => {});
    }
    return fakeGatewayFinalText("BEFORE_KILL_ANSWER");
  });
  try {
    const created = await ask(fixture, gateway, ["Before the kill."]);
    expect(created.code).toBe(0);
    const id = JSON.parse(created.stdout).session_id;

    const child = spawnFx(["ask", "--json", "--auto", "--resume", id, "This turn is killed."], {
      cwd: fixture.workspace,
      env: fxChildEnv(env(fixture, gateway)) as Record<string, string>,
      stdio: "ignore",
    });
    await reachedStall;
    const exited = new Promise((resolve) => child.on("exit", resolve));
    child.kill("SIGKILL");
    await exited;

    const resumed = await ask(fixture, gateway, ["--resume", id, "After the kill."]);
    expect(resumed.code).toBe(0);
    expect(resumed.stderr).toBe("");
    expect(JSON.parse(resumed.stdout).output).toBe("AFTER_KILL_ANSWER");
    // The history the model sees keeps the first turn.
    expect(gateway.requests.at(-1)!.body).toContain("BEFORE_KILL_ANSWER");
    // The killed turn's user piece was saved before the model call; the
    // reopen ended that turn as a crash, and the model saw it.
    expect(gateway.requests.at(-1)!.body).toContain("This turn is killed.");
    const lines = logLines(fixture.home, id);
    for (const [index, line] of lines.entries()) expect(line.seq).toBe(index + 1);
    const crashed = lines.filter((line) => line.kind === "turn_interrupted");
    expect(crashed.map((line) => line.reason)).toEqual(["crash"]);
    expect(shape(lines).filter((kind) => kind === "turn_committed").length).toBe(2);
    expect(shape(lines).filter((kind) => kind === "item:user").length).toBe(3);
    expectWholeLog(fixture, id);
    expectNoV1Sessions(fixture);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("a kill while a tool runs keeps the finished tool and answers the running one", async () => {
  const fixture = createFixture("fx-v2-kill-tool-");
  let slowServed: () => void = () => {};
  const slowStarted = new Promise<void>((resolve) => (slowServed = resolve));
  const gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes("After the tool kill.")) return fakeGatewayFinalText("AFTER_TOOL_KILL");
    if (body.includes("Run two tools.") && body.includes("FIRST_TOOL_OUTPUT_5521")) {
      slowServed();
      return fakeShellRun("v2-slow-2", "sleep 5");
    }
    if (body.includes("Run two tools.")) return fakeShellRun("v2-fast-1", "echo FIRST_TOOL_OUTPUT_5521");
    return fakeGatewayFinalText("BEFORE_TOOL_KILL");
  });
  try {
    const created = await ask(fixture, gateway, ["Before the tool kill."]);
    expect(created.code).toBe(0);
    const id = JSON.parse(created.stdout).session_id;

    const run = spawnAsk(fixture, gateway, ["--resume", id, "Run two tools."]);
    await slowStarted;
    // The call is saved before it runs (D28).
    await waitForLog(fixture, id, "v2-slow-2");
    run.child.kill("SIGKILL");
    await run.exited;

    const resumed = await ask(fixture, gateway, ["--resume", id, "After the tool kill."]);
    expect(resumed.code).toBe(0);
    expect(resumed.stderr).toBe("");
    expect(JSON.parse(resumed.stdout).output).toBe("AFTER_TOOL_KILL");
    const body = gateway.requests.at(-1)!.body;
    expect(body).toContain("BEFORE_TOOL_KILL");
    // The finished tool survives the crash, and the running one comes back
    // answered as possibly run, so every call keeps a result.
    expect(body).toContain("FIRST_TOOL_OUTPUT_5521");
    expectPairedToolCalls(body);
    const { calls, results } = promptToolParts(body);
    expect(calls.map((part) => part.toolCallId)).toEqual(["v2-fast-1", "v2-slow-2"]);
    const slow = results.find((part) => part.toolCallId === "v2-slow-2");
    expect(slow?.output?.type).toBe("error-text");
    expect(slow?.output?.value).toContain("may have partly run");
    const lines = logLines(fixture.home, id);
    expect(lines.filter((line) => line.kind === "item" && line.type === "tool_running").length).toBe(2);
    expect(lines.filter((line) => line.kind === "turn_interrupted").map((line) => line.reason)).toEqual(["crash"]);
    expectWholeLog(fixture, id);
    expectNoV1Sessions(fixture);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("a kill while a tool runs keeps the text of the message that issued it", async () => {
  const fixture = createFixture("fx-v2-kill-text-");
  let slowServed: () => void = () => {};
  const slowStarted = new Promise<void>((resolve) => (slowServed = resolve));
  const shell = (command: string) => JSON.stringify({ request: { yield_time_ms: 30_000, action: "run", command } });
  const gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes("After the text kill.")) return fakeGatewayFinalText("AFTER_TEXT_KILL");
    if (body.includes("Run the build.") && body.includes("FIRST_STEP_OUTPUT_4410")) {
      slowServed();
      return fakeGatewaySerializedToolCall("v2-slow-2", "shell", shell("sleep 5"), "RUNNING_PLAN_7731 builds it now.");
    }
    if (body.includes("Run the build.")) {
      return fakeGatewaySerializedToolCall("v2-fast-1", "shell", shell("echo FIRST_STEP_OUTPUT_4410"), "EARLIER_PLAN_2209 reads first.");
    }
    return fakeGatewayFinalText("BEFORE_TEXT_KILL");
  });
  try {
    const created = await ask(fixture, gateway, ["Before the text kill."]);
    expect(created.code).toBe(0);
    const id = JSON.parse(created.stdout).session_id;

    const run = spawnAsk(fixture, gateway, ["--resume", id, "Run the build."]);
    await slowStarted;
    await waitForLog(fixture, id, "v2-slow-2");
    run.child.kill("SIGKILL");
    await run.exited;
    // The text is saved with the running call, before the tool finishes (D51).
    const running = logLines(fixture.home, id).filter((line) => line.kind === "item" && line.type === "assistant_running");
    expect(running.length).toBe(2);
    expect(JSON.stringify(running.at(-1))).toContain("RUNNING_PLAN_7731");

    const resumed = await ask(fixture, gateway, ["--resume", id, "After the text kill."]);
    expect(resumed.code).toBe(0);
    expect(resumed.stderr).toBe("");
    expect(JSON.parse(resumed.stdout).output).toBe("AFTER_TEXT_KILL");
    const body = gateway.requests.at(-1)!.body;
    expectPairedToolCalls(body);
    // Each step keeps its own text, beside its own call, once.
    expect(assistantTextBeside(body, "v2-fast-1")).toBe("EARLIER_PLAN_2209 reads first.");
    expect(assistantTextBeside(body, "v2-slow-2")).toBe("RUNNING_PLAN_7731 builds it now.");
    expect(body.split("RUNNING_PLAN_7731").length - 1).toBe(1);
    expect(body.split("EARLIER_PLAN_2209").length - 1).toBe(1);
    const { results } = promptToolParts(body);
    expect(results.find((part) => part.toolCallId === "v2-slow-2")?.output?.value).toContain("may have partly run");
    expect(logLines(fixture.home, id).filter((line) => line.kind === "turn_interrupted").map((line) => line.reason)).toEqual([
      "crash",
    ]);
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("a session whose first turn was killed takes its first prompt as title", async () => {
  const fixture = createFixture("fx-v2-first-kill-title-");
  let slowServed: () => void = () => {};
  const slowStarted = new Promise<void>((resolve) => (slowServed = resolve));
  const gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes("After the first-turn kill.")) return fakeGatewayFinalText("AFTER_FIRST_TURN_KILL");
    slowServed();
    return fakeShellRun("v2-first-slow", "sleep 30");
  });
  try {
    const run = spawnAsk(fixture, gateway, ["Why is the sky orange at dusk?"]);
    await slowStarted;
    const deadline = Date.now() + 10_000;
    while (savedSessionIds(fixture.home).length === 0 && Date.now() < deadline) await Bun.sleep(50);
    const id = onlySessionId(fixture.home);
    await waitForLog(fixture, id, "v2-first-slow");
    run.child.kill("SIGKILL");
    await run.exited;
    expect(storedTitles(fixture, id)).toEqual([]);

    const resumed = await ask(fixture, gateway, ["--resume", id, "After the first-turn kill."]);
    expect(resumed.code).toBe(0);
    expect(resumed.stderr).toBe("");
    // The title comes from the first prompt, which the crashed turn kept (D52).
    expect(storedTitles(fixture, id)).toEqual(["Why is the sky orange at dusk?"]);
    const listed = await command(fixture, gateway, ["sessions", "--json"]);
    expect(listed.code).toBe(0);
    const summary = JSON.parse(listed.stdout).sessions.find((entry: any) => entry.id === id);
    expect(summary.title).toBe("Why is the sky orange at dusk?");
    // Later turns leave it.
    expect((await ask(fixture, gateway, ["--resume", id, "After the first-turn kill. Again."])).code).toBe(0);
    expect(storedTitles(fixture, id)).toEqual(["Why is the sky orange at dusk?"]);
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("a torn tail is cut on resume and the session goes on", async () => {
  const fixture = createFixture("fx-v2-torn-");
  const gateway = startFakeGateway([
    fakeGatewayFinalText("BEFORE_TORN_TAIL"),
    fakeGatewayFinalText("AFTER_TORN_TAIL"),
  ]);
  try {
    const created = await ask(fixture, gateway, ["Before the torn tail."]);
    expect(created.code).toBe(0);
    const id = JSON.parse(created.stdout).session_id;
    // A write cut short by a power loss: part of a line, no newline.
    appendFileSync(join(storeRoot(fixture.home), id, "log.jsonl"), '{"v":1,"seq":99,"ts":1,"kind":"item","ty');

    const resumed = await ask(fixture, gateway, ["--resume", id, "After the torn tail."]);
    expect(resumed.code).toBe(0);
    expect(resumed.stderr).toBe("");
    expect(JSON.parse(resumed.stdout).output).toBe("AFTER_TORN_TAIL");
    expect(gateway.requests.at(-1)!.body).toContain("BEFORE_TORN_TAIL");
    expect(readFileSync(join(storeRoot(fixture.home), id, "log.jsonl"), "utf8")).not.toContain('"seq":99');
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("a flipped byte inside the log stops resume and leaves the file as it was", async () => {
  const fixture = createFixture("fx-v2-flip-");
  const gateway = startFakeGateway([
    fakeGatewayFinalText("FLIP_FIRST"),
    fakeGatewayFinalText("FLIP_SECOND"),
    fakeGatewayFinalText("FLIP_NEVER"),
  ]);
  try {
    const created = await ask(fixture, gateway, ["Flip question one."]);
    expect(created.code).toBe(0);
    const id = JSON.parse(created.stdout).session_id;
    expect((await ask(fixture, gateway, ["--resume", id, "Flip question two."])).code).toBe(0);
    const path = join(storeRoot(fixture.home), id, "log.jsonl");
    const damaged = readFileSync(path, "utf8").replace("Flip question one.", "Flip question 0ne.");
    writeFileSync(path, damaged);
    const requests = gateway.requests.length;

    const resumed = await ask(fixture, gateway, ["--resume", id, "Flip question three."]);
    expect(resumed.code).toBe(1);
    expect(resumed.stdout + resumed.stderr).toContain("InvalidSessionFormat");
    // No request was made, and the damaged file is left for recovery.
    expect(gateway.requests.length).toBe(requests);
    expect(readFileSync(path, "utf8")).toBe(damaged);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test.skipIf(!tmuxAvailable())("a flipped byte in a turn the newest compaction kept stops resume and ACP load as damage, and recover still salvages it", async () => {
  const fixture = createFixture("fx-v2-kept-flip-");
  // Compaction's requests carry the whole conversation, so they get the
  // newest turn's answer.
  const gateway = replyToLatest([
    ["Kept flip first request.", "KEPT_FLIP_FIRST"],
    ["Kept flip second request.", "KEPT_FLIP_SECOND"],
    ["Kept flip third request.", "KEPT_FLIP_THIRD"],
    ["Kept flip after the recovery.", "KEPT_FLIP_RECOVERED"],
  ]);
  let client: AcpRpc | undefined;
  try {
    const app = await startApp(fixture, gateway, []);
    for (const [prompt, answer] of [
      ["Kept flip first request.", "KEPT_FLIP_FIRST"],
      ["Kept flip second request.", "KEPT_FLIP_SECOND"],
      ["Kept flip third request.", "KEPT_FLIP_THIRD"],
    ]) {
      await app.session.sendText(prompt!);
      await scrollbackContains(app.session, answer!);
      await app.session.waitForPane((pane) => hasEmptyComposer(pane) && turnSettled(pane), TIMEOUT);
    }
    const id = onlySessionId(fixture.home);
    await app.session.sendText("/compact");
    await waitForLog(fixture, id, '"kind":"compacted"', TIMEOUT);
    await app.session.waitForPane((pane) => !/Compacting|Stopping compaction/.test(pane), TIMEOUT);
    await app.session.waitForComposer(TIMEOUT);
    await quitApp(app);

    // The compaction kept turns, so a resume reads back from it to the start
    // of the oldest one. One byte of that turn's prompt changes.
    const lines = logLines(fixture.home, id) as any[];
    const compaction = lines.findLast((line) => line.kind === "compacted");
    const data = typeof compaction.data === "string" ? JSON.parse(compaction.data) : compaction.data;
    const kept = data.keep_from_turn;
    expect(typeof kept).toBe("number");
    const path = join(storeRoot(fixture.home), id, "log.jsonl");
    const text = readFileSync(path, "utf8");
    // fx exited on its own and writes one record per line, so a record's index is its raw line's index: the strict reader refuses a blank line, so the indexes line up.
    const records = parseEndedJsonlLines<any>(text);
    const raw = text.split("\n");
    const at = records.findIndex((record) => record.kind === "item" && record.type === "user" && record.turn === kept);
    expect(at).toBeGreaterThan(0);
    raw[at] = raw[at]!.replace("request.", "requast.");
    const damaged = raw.join("\n");
    writeFileSync(path, damaged);
    const requests = gateway.requests.length;

    // fx ask refuses it as a damaged session.
    const asked = await ask(fixture, gateway, ["--resume", id, "Kept flip after the damage."]);
    expect(asked.code).toBe(1);
    expect(asked.stdout + asked.stderr).toContain("InvalidSessionFormat");

    // The interactive app says what to do.
    const resumed = await startApp(fixture, gateway, ["--resume", id], false);
    // The pane's wrapper records fx's exit status as fx exits; tmux can end
    // the session many seconds later.
    await until(() => resumed.session.recordedExitStatus() !== null, "the app to exit");
    await resumed.session.kill();
    expect(readFileSync(resumed.stderrPath, "utf8")).toBe(
      "fx: saved session is unreadable. Run `fx doctor sessions`; if it is recoverable, use `fx session recover <id>`.\n",
    );

    // An ACP client hears the session couldn't be loaded, not that it is missing.
    client = await AcpRpc.start(fixture, gateway);
    const loaded = await client.request("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    expect(loaded.error?.message).toBe("Session could not be loaded");
    expect(await client.close()).toBe(0);
    client = undefined;

    // Nothing was sent, and the damaged lines are left for recovery.
    expect(gateway.requests.length).toBe(requests);
    expect(readFileSync(path, "utf8").startsWith(damaged)).toBe(true);

    // fx session recover still copies the good turns, and the copy resumes.
    const result = await command(fixture, gateway, ["session", "recover", id, "--json"]);
    expect(result.code).toBe(0);
    const copy: string = JSON.parse(result.stdout).recovered_id;
    expect(copy).not.toBe(id);
    const after = await ask(fixture, gateway, ["--resume", copy, "Kept flip after the recovery."]);
    expect(after.code).toBe(0);
    expect(JSON.parse(after.stdout).output).toBe("KEPT_FLIP_RECOVERED");
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test("a blob that went missing stops resume as damage, not as a missing session", async () => {
  const fixture = createFixture("fx-v2-lost-blob-");
  const big = "LOST_BLOB_START " + nonRepeatingText("blob-body ".length * 30_000, 1, "blob-body ") + "LOST_BLOB_END";
  const gateway = startFakeGateway([fakeGatewayFinalText(big)]);
  try {
    const created = await ask(fixture, gateway, ["Answer at great length."]);
    expect(created.code).toBe(0);
    const id = JSON.parse(created.stdout).session_id;
    const referenced = (logLines(fixture.home, id) as any[]).find((line) => Array.isArray(line.blobs) && line.blobs.length === 1);
    rmSync(join(storeRoot(fixture.home), id, "blobs", referenced.blobs[0]));

    const resumed = await ask(fixture, gateway, ["--resume", id, "Continue after the lost blob."]);
    expect(resumed.code).toBe(1);
    expect(resumed.stdout + resumed.stderr).toContain("InvalidSessionFormat");
    expect(resumed.stdout + resumed.stderr).not.toContain("NotFound");
    expect(gateway.requests).toHaveLength(1);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("a second process on an open session is refused and writes nothing", async () => {
  const fixture = createFixture("fx-v2-busy-");
  let stalled: () => void = () => {};
  const reachedStall = new Promise<void>((resolve) => (stalled = resolve));
  const gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes("After the busy session.")) return fakeGatewayFinalText("AFTER_BUSY");
    if (body.includes("Hold the session.")) {
      stalled();
      return new Promise<Response>(() => {});
    }
    return fakeGatewayFinalText("BEFORE_BUSY");
  });
  try {
    const created = await ask(fixture, gateway, ["Before the busy session."]);
    expect(created.code).toBe(0);
    const id = JSON.parse(created.stdout).session_id;

    const holder = spawnAsk(fixture, gateway, ["--resume", id, "Hold the session."]);
    await reachedStall;
    const second = await ask(fixture, gateway, ["--resume", id, "A second process."]);
    expect(second.code).toBe(1);
    expect(second.stdout + second.stderr).toContain("SessionBusy");
    expect(readFileSync(join(storeRoot(fixture.home), id, "log.jsonl"), "utf8")).not.toContain("A second process.");
    holder.child.kill("SIGKILL");
    await holder.exited;

    const resumed = await ask(fixture, gateway, ["--resume", id, "After the busy session."]);
    expect(resumed.code).toBe(0);
    expect(JSON.parse(resumed.stdout).output).toBe("AFTER_BUSY");
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test.skipIf(fileModesIgnored)("a read-only session folder fails cleanly and resumes once writable", async () => {
  const fixture = createFixture("fx-v2-readonly-");
  const gateway = startFakeGateway([
    fakeGatewayFinalText("BEFORE_READ_ONLY"),
    fakeGatewayFinalText("AFTER_READ_ONLY"),
  ]);
  const folder = () => join(storeRoot(fixture.home), id);
  let id = "";
  try {
    const created = await ask(fixture, gateway, ["Before the read-only folder."]);
    expect(created.code).toBe(0);
    id = JSON.parse(created.stdout).session_id;
    const before = readFileSync(join(folder(), "log.jsonl"));
    chmodSync(join(folder(), "log.jsonl"), 0o400);
    chmodSync(folder(), 0o500);

    const refused = await ask(fixture, gateway, ["--resume", id, "While read-only."]);
    expect(refused.code).toBe(1);
    // The OS cause, not a bare `Io` (D29).
    expect(JSON.parse(refused.stdout).error).toBe("AccessDenied");
    expect(gateway.requests.length).toBe(1);
    expect(readFileSync(join(folder(), "log.jsonl")).equals(before)).toBe(true);

    chmodSync(folder(), 0o700);
    chmodSync(join(folder(), "log.jsonl"), 0o600);
    const resumed = await ask(fixture, gateway, ["--resume", id, "After the read-only folder."]);
    expect(resumed.code).toBe(0);
    expect(JSON.parse(resumed.stdout).output).toBe("AFTER_READ_ONLY");
    expectWholeLog(fixture, id);
  } finally {
    if (id) {
      chmodSync(folder(), 0o700);
      chmodSync(join(folder(), "log.jsonl"), 0o600);
    }
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("a full disk fails the turn cleanly and the session resumes after", async () => {
  const fixture = createFixture("fx-v2-full-");
  const gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes("After the full disk.")) return fakeGatewayFinalText("AFTER_FULL_DISK");
    if (body.includes("The disk is full.")) return fakeGatewayFinalText("X".repeat(8192));
    return fakeGatewayFinalText("BEFORE_FULL_DISK");
  });
  try {
    const created = await ask(fixture, gateway, ["Before the full disk."]);
    expect(created.code).toBe(0);
    const id = JSON.parse(created.stdout).session_id;
    const path = join(storeRoot(fixture.home), id, "log.jsonl");
    // A file-size limit just above the log, with SIGXFSZ ignored: the next
    // growing write fails with EFBIG, as a full disk fails with ENOSPC.
    const blocks = blocksJustPast(path);
    const full = await askWithSizeLimit(fixture, gateway, blocks, ["--resume", id, "The disk is full."]);
    // The answer was shown, but the turn could not be saved.
    expect(full.code).toBe(1);
    expect(JSON.parse(full.stdout).error).toBe("FileTooBig");

    const resumed = await ask(fixture, gateway, ["--resume", id, "After the full disk."]);
    expect(resumed.code).toBe(0);
    expect(JSON.parse(resumed.stdout).output).toBe("AFTER_FULL_DISK");
    expect(gateway.requests.at(-1)!.body).toContain("BEFORE_FULL_DISK");
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

// A compaction whose save the disk refuses: its batch is cut back (D123), and
// the session takes no more writes (D29, D40), so fx says to reopen the
// session, and the reopened session reads the log as it is.

const compactionFaultReply = (tag: string) => `${tag}\n` + "Compaction fault reference line. ".repeat(200);
const compactionFaultModel = "fixture/compaction-fault";
const reopenText = "Compaction could not confirm saved context. Reopen the session before retrying.";

// The summary keeps about 470 bytes of each user message and reply, so a
// compaction line grows with the number of turns, not with their length.
// Twelve more turns make the line more than 8 `ulimit -f` blocks of 1024
// bytes, the size of a block on macOS (about 11.5 KB), which
// `blocksInsideCompaction` needs. They also make the records line written just
// before it longer, so a test that leaves one block of room past the log does
// not add them.
const compactionFaultSeeds = Array.from({ length: 12 }, (_, i) => ({
  prompt: `Compaction fault seed ${i + 1}.`,
  reply: `COMPACTION_FAULT_SEED_${i + 1}\n` + "Compaction fault reference line. ".repeat(30),
}));

/// A session of three turns whose long replies make a long compaction line,
/// then the turns of `compactionFaultSeeds` when `longLine` is set, and a
/// gateway that answers each prompt the tests send.
async function seedCompactionFault(prefix: string, longLine = false) {
  const fixture = createFixture(prefix);
  const seeds = longLine ? compactionFaultSeeds : [];
  const pairs = [
    ["Compaction fault first.", compactionFaultReply("COMPACTION_FAULT_FIRST")],
    ["Compaction fault second.", compactionFaultReply("COMPACTION_FAULT_SECOND")],
    ["Compaction fault third.", compactionFaultReply("COMPACTION_FAULT_THIRD")],
    ...seeds.map(({ prompt, reply }) => [prompt, reply]),
    ["Compaction fault fourth.", "COMPACTION_FAULT_FOURTH"],
    ["Compaction fault after the reopen.", "COMPACTION_FAULT_REOPENED"],
  ];
  // Replies with no usage: a resumed fx scales its size estimates by the last
  // usage the session saved, and a count of a few tokens would hide the
  // replies' size from the automatic compaction.
  const gateway = startDynamicFakeGateway(async (body) => {
    // The tool step prompt reads `compactionFaultFile` first, so its turn
    // holds a tool step when its next request compacts.
    if (body.includes(compactionFaultToolPrompt)) {
      if (body.includes("You write compaction notes")) return fakeGatewayFinalText("Compaction fault notes.");
      if (!body.includes("COMPACTION_FAULT_FILE")) {
        return fakeGatewaySse([
          { type: "tool-call", toolCallId: "call_fault_read", toolName: "read_file", input: { path: compactionFaultFile } },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }
      return fakeGatewayFinalText("COMPACTION_FAULT_TOOL_DONE");
    }
    const answer = pairs.findLast(([prompt]) => body.includes(prompt!))?.[1] ?? "UNEXPECTED_REQUEST";
    return fakeGatewaySse([
      { type: "text-delta", id: "answer_1", delta: answer },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ]);
  }, { models: [{ id: compactionFaultModel, type: "language", tags: ["tool-use"], context_window: 32_000, max_tokens: 4_096 }] });
  const faultEnv = { FX_MODEL: compactionFaultModel, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models` };
  const created = await ask(fixture, gateway, ["Compaction fault first."], faultEnv);
  expect(created.code).toBe(0);
  const id: string = JSON.parse(created.stdout).session_id;
  expect((await ask(fixture, gateway, ["--resume", id, "Compaction fault second."], faultEnv)).code).toBe(0);
  expect((await ask(fixture, gateway, ["--resume", id, "Compaction fault third."], faultEnv)).code).toBe(0);
  for (const { prompt } of seeds) expect((await ask(fixture, gateway, ["--resume", id, prompt], faultEnv)).code).toBe(0);
  return { fixture, gateway, id, faultEnv, log: join(storeRoot(fixture.home), id, "log.jsonl") };
}

/// The `ulimit -f` value that cuts in half the compaction line that `fx ask`
/// with `args` writes: the same run on a copy of the profile, with no limit,
/// finds the line. Its first half leaves room for what any host writes
/// before it.
async function blocksInsideCompaction(fixture: Fixture, gateway: any, id: string, args: string[], extraEnv: Record<string, string | undefined>) {
  const probe: Fixture = { root: fixture.root, home: join(fixture.root, "probe-home"), workspace: fixture.workspace };
  cpSync(fixture.home, probe.home, { recursive: true });
  try {
    expect((await ask(probe, gateway, args, extraEnv)).code).toBe(0);
    const text = readFileSync(join(storeRoot(probe.home), id, "log.jsonl"), "utf8");
    // The line's start, whatever format version its header has.
    const kind = text.indexOf('"kind":"compacted"');
    expect(kind).toBeGreaterThan(0);
    const start = text.lastIndexOf("\n", kind) + 1;
    const length = text.indexOf("\n", start) - start;
    expect(length).toBeGreaterThan(8 * SH_LIMIT_BLOCK);
    return Math.floor((start + length / 2) / SH_LIMIT_BLOCK);
  } finally {
    rmSync(probe.home, { recursive: true, force: true });
  }
}

/// The compaction's batch that the disk refused is cut back whole (D123): the
/// log ends with a complete line and holds no compaction line. Returns the
/// log's length, which a test compares later to show nothing was written
/// after the write that failed.
function expectCompactionCutBack(path: string): number {
  const text = readFileSync(path, "utf8");
  expect(text.endsWith("\n")).toBe(true);
  expect(text).not.toContain('"kind":"compacted"');
  return statSync(path).size;
}

test.skipIf(!tmuxAvailable())("a /compact whose save the disk refuses says to reopen the session, and the reopened session goes on without it", async () => {
  const { fixture, gateway, id, faultEnv, log } = await seedCompactionFault("fx-v2-compact-fault-");
  try {
    const app = await startApp(fixture, gateway, ["--resume", id], true, faultEnv, blocksJustPast(log));
    await app.session.sendText("/compact");
    await app.session.waitForText(reopenText, TIMEOUT);
    expect(await app.session.capturePane()).not.toContain("Try /compact again");
    const cutBack = expectCompactionCutBack(log);
    await quitApp(app);
    expect(statSync(log).size).toBe(cutBack);

    const reopened = await ask(fixture, gateway, ["--resume", id, "Compaction fault after the reopen."], faultEnv);
    expect(reopened.code).toBe(0);
    expect(JSON.parse(reopened.stdout).output).toBe("COMPACTION_FAULT_REOPENED");
    expect(gateway.requests.at(-1)!.body).toContain("COMPACTION_FAULT_THIRD");
    expect((logLines(fixture.home, id) as any[]).some((line) => line.kind === "compacted")).toBe(false);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test.skipIf(!tmuxAvailable())("a second /compact after the save the disk refused says to reopen the session again, not try again", async () => {
  const { fixture, gateway, id, faultEnv, log } = await seedCompactionFault("fx-v2-compact-fault-again-");
  const trace = join(fixture.root, "again.trace.log");
  try {
    const app = await startApp(fixture, gateway, ["--resume", id], true, { ...faultEnv, FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "context_compaction,session" }, blocksJustPast(log));
    await app.session.sendText("/compact");
    await app.session.waitForText(reopenText, TIMEOUT);
    await app.session.waitForComposer(TIMEOUT);
    const cutBack = expectCompactionCutBack(log);
    await app.session.sendText("/compact");
    // The second compaction has failed once the trace holds two failures; its
    // row then replaces the first one's.
    const failures = () => readFileSync(trace, "utf8").split("event=transaction_failed").length - 1;
    const deadline = Date.now() + TIMEOUT;
    while (failures() < 2 && Date.now() < deadline) await Bun.sleep(50);
    expect(failures()).toBe(2);
    await app.session.waitForPane((pane) => !pane.includes("Compacting") && (pane.includes(reopenText) || pane.includes("Try /compact again")), TIMEOUT);
    const pane = await app.session.capturePane();
    expect(pane).toContain(reopenText);
    expect(pane).not.toContain("Try /compact again");
    expect(expectCompactionCutBack(log)).toBe(cutBack);
    await quitApp(app);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test("a turn whose own compaction the disk refuses ends fx ask with the reopen advice and no further write", async () => {
  const { fixture, gateway, id, faultEnv, log } = await seedCompactionFault("fx-v2-ask-compaction-fault-", true);
  const trace = join(fixture.root, "ask.trace.log");
  // At 10% of the window the fourth turn compacts the earlier ones first.
  const compactEnv = { ...faultEnv, FX_AUTO_COMPACT_PERCENT: "10" };
  const args = ["--resume", id, "Compaction fault fourth."];
  try {
    const blocks = await blocksInsideCompaction(fixture, gateway, id, args, compactEnv);
    const failed = await askWithSizeLimit(fixture, gateway, blocks, args, { ...compactEnv, FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "agent,session" });
    expect(failed.code).toBe(1);
    expect(JSON.parse(failed.stdout).error).toBe("SessionPersistenceUncertain");
    expectCompactionCutBack(log);
    const traced = readFileSync(trace, "utf8");
    expect(traced).toContain("event=sessions_v2_compaction_uncertain");
    // The turn ends with no write to end it: none could land.
    expect(traced).not.toContain("failed_turn_left_open");

    const reopened = await ask(fixture, gateway, ["--resume", id, "Compaction fault after the reopen."], faultEnv);
    expect(reopened.code).toBe(0);
    expect(JSON.parse(reopened.stdout).output).toBe("COMPACTION_FAULT_REOPENED");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test.skipIf(!tmuxAvailable())("a turn whose own compaction the disk refuses shows the reopen advice in the app, not try again", async () => {
  const { fixture, gateway, id, faultEnv, log } = await seedCompactionFault("fx-v2-app-compaction-fault-", true);
  const compactEnv = { ...faultEnv, FX_AUTO_COMPACT_PERCENT: "10" };
  try {
    const blocks = await blocksInsideCompaction(fixture, gateway, id, ["--resume", id, "Compaction fault fourth."], compactEnv);
    const app = await startApp(fixture, gateway, ["--resume", id], true, compactEnv, blocks);
    await app.session.sendText("Compaction fault fourth.");
    await app.session.waitForText(reopenText, TIMEOUT);
    await app.session.waitForComposer(TIMEOUT);
    // The app's runtime context is not the one fx ask saved, so its turn
    // holds a context note and still saves itself as failed. The session
    // refuses that write too (D40), and its notice names the cause. The
    // notice can paint a few milliseconds after the composer comes back.
    await app.session.waitForText("Couldn't save this turn: a file-size limit was reached.", TIMEOUT);
    const pane = await app.session.capturePane();
    expect(pane).not.toContain("Try /compact again");
    expect(pane).not.toContain("Request failed");
    const cutBack = expectCompactionCutBack(log);
    await app.session.sendText("/quit");
    expect(await app.session.waitForSessionEnd()).toBe(true);
    await app.session.kill();
    expect(statSync(log).size).toBe(cutBack);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test("an ACP turn whose own compaction the disk refuses tells the client to reopen the session", async () => {
  const { fixture, gateway, id, faultEnv, log } = await seedCompactionFault("fx-v2-acp-compaction-fault-", true);
  const compactEnv = { ...faultEnv, FX_AUTO_COMPACT_PERCENT: "10" };
  let client: AcpRpc | undefined;
  try {
    const blocks = await blocksInsideCompaction(fixture, gateway, id, ["--resume", id, "Compaction fault fourth."], compactEnv);
    client = await AcpRpc.start(fixture, gateway, compactEnv, blocks);
    await client.ok("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    const failed = await client.request("session/prompt", { sessionId: id, ...acpPrompt("Compaction fault fourth.") }, TIMEOUT);
    expect(failed.error?.message).toBe(reopenText);
    const cutBack = expectCompactionCutBack(log);
    // The session takes no more writes (D40), so the next prompt's own
    // compaction cannot save its records either, and says the same.
    const next = await client.request("session/prompt", { sessionId: id, ...acpPrompt("Compaction fault after the reopen.") }, TIMEOUT);
    expect(next.error?.message).toBe(reopenText);
    expect(expectCompactionCutBack(log)).toBe(cutBack);
  } finally {
    await client?.close();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

const compactionFaultToolPrompt = "Compaction fault tool step.";
const compactionFaultFile = "fault-notes.txt";

test("a turn whose compaction after a tool step the disk refuses still ends fx ask and ACP with the reopen advice", async () => {
  const { fixture, gateway, id, faultEnv, log } = await seedCompactionFault("fx-v2-tool-compaction-fault-", true);
  writeFileSync(join(fixture.workspace, compactionFaultFile), "COMPACTION_FAULT_FILE\n" + "Compaction fault file line.\n".repeat(1000));
  // The session's last request is about 15.5K tokens, about 4.9K of them
  // instructions and tools, and the file adds about 3.7K, so at 55% of the
  // room those leave the turn's first request stays under the threshold and
  // its second, after the tool step, compacts (50% to 60% do).
  const compactEnv = { ...faultEnv, FX_AUTO_COMPACT_PERCENT: "55" };
  const args = ["--resume", id, compactionFaultToolPrompt];
  const acpHome = join(fixture.root, "acp-home");
  let client: AcpRpc | undefined;
  try {
    const blocks = await blocksInsideCompaction(fixture, gateway, id, args, compactEnv);
    cpSync(fixture.home, acpHome, { recursive: true });

    const failed = await askWithSizeLimit(fixture, gateway, blocks, args, compactEnv);
    expect(failed.code).toBe(1);
    expect(JSON.parse(failed.stdout).error).toBe("SessionPersistenceUncertain");
    expectCompactionCutBack(log);
    expect(readFileSync(log, "utf8")).toContain('"read_file"');

    const acp: Fixture = { ...fixture, home: acpHome };
    const acpLog = join(storeRoot(acpHome), id, "log.jsonl");
    client = await AcpRpc.start(acp, gateway, compactEnv, blocks);
    await client.ok("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    const answered = await client.request("session/prompt", { sessionId: id, ...acpPrompt(compactionFaultToolPrompt) }, TIMEOUT);
    expect(answered.error?.message).toBe(reopenText);
    expectCompactionCutBack(acpLog);
    expect(readFileSync(acpLog, "utf8")).toContain('"read_file"');
  } finally {
    await client?.close();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

function cloneFixtureHome(base: Fixture, name: string): Fixture {
  const home = join(base.root, name);
  cpSync(base.home, home, { recursive: true });
  return { root: base.root, home, workspace: base.workspace };
}

function lockBlobsDir(fixture: Fixture, id: string, mode: number, locked: Set<string>): string {
  const dir = join(storeRoot(fixture.home), id, "blobs");
  if (!existsSync(dir)) mkdirSync(dir, { recursive: true });
  chmodSync(dir, mode);
  if (mode !== 0o755 && mode !== 0o700) locked.add(dir);
  else locked.delete(dir);
  return dir;
}

function askPlainWithSizeLimit(fixture: Fixture, gateway: any, blocks: number, args: string[], extraEnv: Record<string, string | undefined> = {}) {
  return new Promise<{ code: number | null; stdout: string; stderr: string }>((resolve) => {
    const child = spawn(
      "/bin/sh",
      ["-c", `trap '' XFSZ; ulimit -f ${blocks}; exec "$0" "$@"`, FX_BIN, "ask", "--auto", ...args],
      { cwd: fixture.workspace, env: plainEnv(fxChildEnv({ ...env(fixture, gateway), ...extraEnv })) as Record<string, string> },
    );
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (chunk) => (stdout += chunk));
    child.stderr.on("data", (chunk) => (stderr += chunk));
    child.on("exit", (code) => resolve({ code, stdout, stderr }));
  });
}

function mulberry32(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function expectValidJsonlLog(path: string) {
  const text = readFileSync(path, "utf8");
  expect(text.endsWith("\n")).toBe(true);
  const lines = parseCompleteJsonlLines<any>(text);
  expect(lines.length).toBeGreaterThan(0);
  expect(lines.length).toBe(text.split("\n").length - 1);
  return text;
}

test.skipIf(ignoresFileModes())("save-cause: real fx reports concrete save causes across ask, ACP, and ulimit -f", async () => {
  const short = await seedCompactionFault("fx-v2-save-cause-");
  const long = await seedCompactionFault("fx-v2-save-cause-long-", true);
  const compactEnv = { ...short.faultEnv, FX_AUTO_COMPACT_PERCENT: "10" };
  const longCompactEnv = { ...long.faultEnv, FX_AUTO_COMPACT_PERCENT: "10" };
  const locked = new Set<string>();
  const clients: AcpRpc[] = [];
  const trace = (fixture: Fixture, name: string) => ({ FX_TRACE_LOG: join(fixture.root, `${name}.trace.log`), FX_TRACE_SCOPES: "context_compaction,session" });
  const listBlobs = (blobsDir: string) => readdirSync(blobsDir).sort().map((name) => [name, statSync(join(blobsDir, name)).size] as const);
  const snapshot = (fixture: Fixture, id: string) => {
    const dir = join(storeRoot(fixture.home), id);
    const logPath = join(dir, "log.jsonl");
    const blobsDir = join(dir, "blobs");
    return { logPath, blobsDir, log: Buffer.from(readFileSync(logPath)), blobs: listBlobs(blobsDir) };
  };
  const expectUntouched = (snap: ReturnType<typeof snapshot>, label: string, exactLog: boolean) => {
    const afterLog = Buffer.from(readFileSync(snap.logPath));
    expect(afterLog.subarray(0, snap.log.length).equals(snap.log), `${label}: log.jsonl prefix modified`).toBe(true);
    if (exactLog) {
      expect(afterLog.length, `${label}: log.jsonl grew (${snap.log.length} -> ${afterLog.length} B)`).toBe(snap.log.length);
    } else {
      // Auto-compact runs inside a new prompt turn, so the accepted turn's own
      // lines may append while zero compaction records or `.compacted` lines land.
      const tail = afterLog.subarray(snap.log.length).toString("utf8");
      const added = tail.length > 0 ? parseCompleteJsonlLines<any>(tail) : [];
      for (const line of added) {
        expect(line.kind, `${label}: unexpected compaction line`).not.toBe("compacted");
        expect(line.key, `${label}: unexpected compaction_records set`).not.toBe("compaction_records");
        expect(line.blobs ?? [], `${label}: unexpected blob ref`).toEqual([]);
      }
    }
    expect(listBlobs(snap.blobsDir), `${label}: blobs/ changed`).toEqual(snap.blobs);
  };
  try {
    // (a) fx ask plain stderr on blobs/ EACCES
    const fPlain = cloneFixtureHome(short.fixture, "plain");
    lockBlobsDir(fPlain, short.id, 0o555, locked);
    const snapPlain = snapshot(fPlain, short.id);
    const plain = await runFx(["ask", "--auto", "--resume", short.id, "Compaction fault fourth."], {
      cwd: fPlain.workspace,
      env: { ...env(fPlain, short.gateway), ...compactEnv, ...trace(fPlain, "plain") },
      timeoutMs: TIMEOUT,
    });
    expect(plain.code).toBe(1);
    expect(plain.stderr).toBe("fx: session could not be saved: permission denied\n");
    expectUntouched(snapPlain, "fx ask plain", false);
    lockBlobsDir(fPlain, short.id, 0o755, locked);
    const plainRecover = await runFx(["ask", "--auto", "--resume", short.id, "Compaction fault fourth."], {
      cwd: fPlain.workspace,
      env: { ...env(fPlain, short.gateway), ...compactEnv, ...trace(fPlain, "plain-recover") },
      timeoutMs: TIMEOUT,
    });
    expect(plainRecover.code, plainRecover.stderr || plainRecover.stdout).toBe(0);
    expect(readFileSync(snapPlain.logPath, "utf8")).toContain('"kind":"compacted"');

    // (b) fx ask --json on blobs/ EACCES
    const fJson = cloneFixtureHome(short.fixture, "json");
    lockBlobsDir(fJson, short.id, 0o555, locked);
    const snapJson = snapshot(fJson, short.id);
    const json = await ask(fJson, short.gateway, ["--resume", short.id, "Compaction fault fourth."], { ...compactEnv, ...trace(fJson, "json") });
    expect(json.code).toBe(1);
    expect(JSON.parse(json.stdout).error).toBe("AccessDenied");
    expect(json.stdout).not.toContain("StoreFailed");
    expectUntouched(snapJson, "fx ask --json", false);
    lockBlobsDir(fJson, short.id, 0o755, locked);
    const jsonRecover = await ask(fJson, short.gateway, ["--resume", short.id, "Compaction fault fourth."], { ...compactEnv, ...trace(fJson, "json-recover") });
    expect(jsonRecover.code, jsonRecover.stderr || jsonRecover.stdout).toBe(0);
    expect(readFileSync(snapJson.logPath, "utf8")).toContain('"kind":"compacted"');

    // (c) fx acp manual /compact on blobs/ EACCES
    const fManual = cloneFixtureHome(short.fixture, "acp-manual");
    lockBlobsDir(fManual, short.id, 0o555, locked);
    const manualClient = await AcpRpc.start(fManual, short.gateway, { ...short.faultEnv, ...trace(fManual, "acp-manual") });
    clients.push(manualClient);
    await manualClient.ok("session/load", { sessionId: short.id, cwd: fManual.workspace, mcpServers: [] });
    const snapManual = snapshot(fManual, short.id);
    const manual = await manualClient.request("session/prompt", { sessionId: short.id, ...acpPrompt("/compact") }, TIMEOUT);
    expect(manual.error?.message).toBe("Session could not be saved: permission denied");
    expect(manual.error?.message).not.toContain("Compaction could not confirm");
    expect(manual.error?.message).not.toContain("Compaction failed. Try /compact again.");
    expectUntouched(snapManual, "fx acp manual /compact", true);
    lockBlobsDir(fManual, short.id, 0o755, locked);
    const manualRecover = await manualClient.request("session/prompt", { sessionId: short.id, ...acpPrompt("/compact") }, TIMEOUT);
    expect(manualRecover.error).toBeUndefined();
    expect(readFileSync(snapManual.logPath, "utf8")).toContain('"kind":"compacted"');

    // (d) fx acp auto-compact v2 on blobs/ EACCES
    const fAuto = cloneFixtureHome(short.fixture, "acp-auto");
    lockBlobsDir(fAuto, short.id, 0o555, locked);
    const autoClient = await AcpRpc.start(fAuto, short.gateway, { ...compactEnv, ...trace(fAuto, "acp-auto") });
    clients.push(autoClient);
    await autoClient.ok("session/load", { sessionId: short.id, cwd: fAuto.workspace, mcpServers: [] });
    const snapAuto = snapshot(fAuto, short.id);
    const auto = await autoClient.request("session/prompt", { sessionId: short.id, ...acpPrompt("Compaction fault fourth.") }, TIMEOUT);
    expect(auto.error?.message).toBe("Session could not be saved: permission denied");
    expect(auto.error?.message).not.toContain("StoreFailed");
    expectUntouched(snapAuto, "fx acp auto-compact", false);
    lockBlobsDir(fAuto, short.id, 0o755, locked);
    const autoRecover = await autoClient.request("session/prompt", { sessionId: short.id, ...acpPrompt("Compaction fault fourth.") }, TIMEOUT);
    expect(autoRecover.error).toBeUndefined();
    expect(readFileSync(snapAuto.logPath, "utf8")).toContain('"kind":"compacted"');

    // (e) ulimit -f EFBIG during fx ask plain and --json
    const longArgs = ["--resume", long.id, "Compaction fault fourth."];
    const blocks = await blocksInsideCompaction(long.fixture, long.gateway, long.id, longArgs, longCompactEnv);
    const fEfbigJson = cloneFixtureHome(long.fixture, "efbig-json");
    const efbigJson = await askWithSizeLimit(fEfbigJson, long.gateway, blocks, longArgs, { ...longCompactEnv, ...trace(fEfbigJson, "efbig-json") });
    expect(efbigJson.code).toBe(1);
    expect(JSON.parse(efbigJson.stdout).error).toBe("SessionPersistenceUncertain");
    expect(efbigJson.stdout).not.toContain("StoreFailed");

    const fEfbigPlain = cloneFixtureHome(long.fixture, "efbig-plain");
    const efbigPlain = await askPlainWithSizeLimit(fEfbigPlain, long.gateway, blocks, longArgs, { ...longCompactEnv, ...trace(fEfbigPlain, "efbig-plain") });
    expect(efbigPlain.code).toBe(1);
    expect(efbigPlain.stderr).toContain("compaction could not confirm saved context; reopen the session before retrying");
    expect(efbigPlain.stderr).not.toContain("StoreFailed");
  } finally {
    for (const client of clients) await client.close();
    for (const dir of locked) chmodSync(dir, 0o755);
    short.gateway.stop();
    long.gateway.stop();
    rmSync(short.fixture.root, { recursive: true, force: true });
    rmSync(long.fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 6);

test.skipIf(ignoresFileModes())("save-cause fuzz: randomized fault and recovery order on real fx (fixed seed 0x5A7E0075)", async () => {
  const fixture = createFixture("fx-v2-save-cause-fuzz-");
  const model = compactionFaultModel;
  const gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes("You write compaction notes") || body.includes("Write the compaction notes")) {
      return fakeGatewayFinalText("Fuzz compaction notes.");
    }
    const matches = [...body.matchAll(/Save-cause fuzz turn (\d+) \((big|small)\)\./g)];
    const last = matches.at(-1);
    if (!last) return fakeGatewayFinalText("UNEXPECTED_FUZZ_REQUEST");
    const text = last[2] === "big" ? compactionFaultReply(`FUZZ_BIG_${last[1]}`) : `FUZZ_SMALL_${last[1]}`;
    return fakeGatewaySse([
      { type: "text-delta", id: "answer_1", delta: text },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ]);
  }, { models: [{ id: model, type: "language", tags: ["tool-use"], context_window: 32_000, max_tokens: 4_096 }] });
  const faultEnv = { FX_MODEL: model, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models` };
  const locked = new Set<string>();
  const rand = mulberry32(0x5A7E0075);
  let turnSeq = 0;
  let uncompactedBig = 0;
  // A failed `ulimit -f` compaction can leave an already-hashed record blob in
  // `blobs/` (deduped by `storeBlob`), so require one extra uncompacted turn
  // before `lock_compact` tries to write a brand-new record blob.
  let orphanBlobs = 0;
  const nextPrompt = (size: "big" | "small") => `Save-cause fuzz turn ${++turnSeq} (${size}).`;
  try {
    const first = await ask(fixture, gateway, [nextPrompt("big")], { ...faultEnv, FX_AUTO_COMPACT_PERCENT: "80" });
    expect(first.code, first.stderr || first.stdout).toBe(0);
    const id: string = JSON.parse(first.stdout).session_id;
    const log = join(storeRoot(fixture.home), id, "log.jsonl");
    uncompactedBig = 1;
    const ensureCompactable = async (extra = 0) => {
      lockBlobsDir(fixture, id, 0o755, locked);
      while (uncompactedBig < 3 + extra) {
        const seed = await ask(fixture, gateway, ["--resume", id, nextPrompt("big")], { ...faultEnv, FX_AUTO_COMPACT_PERCENT: "80" });
        expect(seed.code, seed.stderr || seed.stdout).toBe(0);
        uncompactedBig += 1;
      }
    };

    type Op = "normal" | "lock_compact" | "unlock_compact" | "ulimit_compact";
    const ops: Op[] = ["normal", "normal", "lock_compact", "lock_compact", "lock_compact", "unlock_compact", "unlock_compact", "ulimit_compact", "ulimit_compact", "normal"];
    for (let i = ops.length - 1; i > 0; i -= 1) {
      const j = Math.floor(rand() * (i + 1));
      [ops[i], ops[j]] = [ops[j]!, ops[i]!];
    }

    let sawAccessDenied = 0;
    let sawUnlockedRecovery = 0;
    let sawUlimit = 0;
    for (let step = 0; step < ops.length; step += 1) {
      const op = ops[step]!;
      const traceEnv = { FX_TRACE_LOG: join(fixture.root, `fuzz-${step}-${op}.trace.log`), FX_TRACE_SCOPES: "context_compaction,session" };
      if (op === "normal") {
        lockBlobsDir(fixture, id, 0o755, locked);
        const res = await ask(fixture, gateway, ["--resume", id, nextPrompt("small")], { ...faultEnv, FX_AUTO_COMPACT_PERCENT: "80", ...traceEnv });
        expect(res.code, `step ${step} ${op}: ${res.stderr || res.stdout}`).toBe(0);
      } else if (op === "lock_compact") {
        await ensureCompactable(orphanBlobs);
        lockBlobsDir(fixture, id, 0o555, locked);
        const res = await ask(fixture, gateway, ["--resume", id, nextPrompt("big")], { ...faultEnv, FX_AUTO_COMPACT_PERCENT: "10", ...traceEnv });
        expect(res.code, `step ${step} ${op} (sawAD=${sawAccessDenied} sawUR=${sawUnlockedRecovery} sawUL=${sawUlimit}): ${readFileSync(traceEnv.FX_TRACE_LOG, "utf8").split("\n").slice(-6).join(" | ")}`).toBe(1);
        expect(res.stderr.toLowerCase()).not.toContain("store failed");
        const payload = JSON.parse(res.stdout);
        expect(payload.error).not.toBe("StoreFailed");
        expect(["AccessDenied", "SessionPersistenceUncertain"]).toContain(payload.error);
        if (payload.error === "AccessDenied") sawAccessDenied += 1;
      } else if (op === "unlock_compact") {
        await ensureCompactable();
        lockBlobsDir(fixture, id, 0o755, locked);
        const res = await ask(fixture, gateway, ["--resume", id, nextPrompt("big")], { ...faultEnv, FX_AUTO_COMPACT_PERCENT: "10", ...traceEnv });
        expect(res.code, `step ${step} ${op}: ${res.stderr || res.stdout}`).toBe(0);
        uncompactedBig = 1;
        orphanBlobs = 0;
        sawUnlockedRecovery += 1;
      } else {
        await ensureCompactable();
        lockBlobsDir(fixture, id, 0o755, locked);
        const args = ["--resume", id, nextPrompt("big")];
        const blocks = blocksJustPast(log);
        const res = await askWithSizeLimit(fixture, gateway, blocks, args, { ...faultEnv, FX_AUTO_COMPACT_PERCENT: "10", ...traceEnv });
        expect(res.code, `step ${step} ${op}: ${res.stderr || res.stdout}`).toBe(1);
        expect(res.stderr.toLowerCase()).not.toContain("store failed");
        const payload = JSON.parse(res.stdout);
        expect(payload.error).not.toBe("StoreFailed");
        expect(["SessionPersistenceUncertain", "FileTooBig"]).toContain(payload.error);
        orphanBlobs += 1;
        sawUlimit += 1;
      }
      expectValidJsonlLog(log);
    }
    expect(sawAccessDenied).toBeGreaterThan(0);
    expect(sawUnlockedRecovery).toBeGreaterThan(0);
    expect(sawUlimit).toBeGreaterThan(0);
    expectWholeLog(fixture, id);
  } finally {
    for (const dir of locked) chmodSync(dir, 0o755);
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 8);

// A long turn that two crashes stop: the first while a compaction inside it
// runs, the second right after the resume's own compaction landed and before
// the turn's continuation was on disk. Its saved record M1 must still hold
// the whole turn (`tests/tla/compaction/OpenTurnParts.tla` `SavedTurnExact`,
// `open-turn-parts-design-b`).

const doubleCrashPrompt = "Run the double crash job.";
const doubleCrashSecondPrompt = "Run the double crash second job.";
const doubleCrashModel = "fixture/double-crash";

test.skipIf(!tmuxAvailable())("a long turn that crashes during a compaction, and again after the resume's compaction, saves its record whole", async () => {
  const fixture = createFixture("fx-v2-double-crash-");
  // Each step reads a file of its own, so its line in M1 names it.
  const fileLine = "Double crash file line. ".repeat(250);
  for (let n = 1; n <= 80; n += 1) writeFileSync(join(fixture.workspace, `dc-${n}.txt`), `DC_FILE_${n}\n${fileLine}\n`);
  type Phase = "first" | "resumed" | "finishing" | "second" | "done";
  let phase: Phase = "first";
  let steps = 0;
  let finishingSteps = 0;
  let compactions = 0;
  let resumedCompactions = 0;
  let secondCompactions = 0;
  const holds: Hold[] = [];
  let firstHeld: () => void = () => {};
  const firstHold = new Promise<void>((resolve) => (firstHeld = resolve));
  let secondHeld: () => void = () => {};
  const secondHold = new Promise<void>((resolve) => (secondHeld = resolve));
  const hold = (then: () => void) => {
    const held: Hold = { started: false, cancelled: false };
    holds.push(held);
    then();
    return heldReply(held, "");
  };
  // Each reply reports the request's size as its usage, as a provider does,
  // so a resume sizes the stopped turn by it and compacts before it sends.
  const step = (body: string) => {
    steps += 1;
    return fakeGatewaySse([
      { type: "tool-call", toolCallId: `dc_${steps}`, toolName: "read_file", input: { path: `dc-${steps}.txt` } },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage: { inputTokens: { total: Math.ceil(body.length / 4) }, outputTokens: { total: 5 } } },
    ]);
  };
  const gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes("You write compaction notes")) {
      compactions += 1;
      // The first run dies while its fourth compaction waits on its notes.
      if (phase === "first" && compactions === 4) return hold(firstHeld);
      if (phase === "resumed") resumedCompactions += 1;
      if (phase === "second") secondCompactions += 1;
      return fakeGatewayFinalText("Double crash notes.");
    }
    if (body.includes(doubleCrashSecondPrompt) && phase !== "first" && phase !== "resumed") {
      phase = "second";
      // A compaction in the second job folds the long turn whole, and so saves M1.
      if (secondCompactions > 0) {
        phase = "done";
        return fakeGatewayFinalText("DOUBLE_CRASH_SECOND_DONE");
      }
      return step(body);
    }
    if (phase === "first") return step(body);
    // The resume compacts first; the request after its compaction never returns.
    if (phase === "resumed") return resumedCompactions > 0 ? hold(secondHeld) : step(body);
    if (phase === "finishing") {
      finishingSteps += 1;
      if (finishingSteps > 4) return fakeGatewayFinalText("DOUBLE_CRASH_DONE");
      return step(body);
    }
    return fakeGatewayFinalText("DOUBLE_CRASH_UNEXPECTED");
  }, { models: [{ id: doubleCrashModel, type: "language", tags: ["tool-use"], context_window: 32_000, max_tokens: 4_096 }] });
  const appEnv = {
    FX_MODEL: doubleCrashModel,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_PERMISSION_MODE: "full-access",
  };
  try {
    const app = await startApp(fixture, gateway, [], true, appEnv);
    await app.session.sendText(doubleCrashPrompt);
    await firstHold;
    const id = onlySessionId(fixture.home);
    Bun.spawnSync(["kill", "-9", String(app.session.processPid())]);
    await app.session.kill();

    phase = "resumed";
    const resumed = await startApp(fixture, gateway, ["--resume", id], false, appEnv);
    await secondHold;
    // The resume's compaction is in the log before the turn's continuation.
    await waitForLog(fixture, id, '"crashes":1');
    Bun.spawnSync(["kill", "-9", String(resumed.session.processPid())]);
    await resumed.session.kill();
    const kinds = logLines(fixture.home, id).filter((line) => ["compacted", "turn_started", "turn_interrupted"].includes(line.kind));
    const stopped = kinds.findIndex((line) => line.kind === "turn_interrupted");
    expect(kinds.slice(stopped, stopped + 3).map((line) => [line.kind, line.kind === "compacted" ? (line as any).turn ?? null : (line as any).turn])).toEqual([
      ["turn_interrupted", 1],
      ["compacted", null],
      ["turn_started", 2],
    ]);

    phase = "finishing";
    const finished = await startApp(fixture, gateway, ["--resume", id], false, appEnv);
    await finished.session.waitForText("DOUBLE_CRASH_DONE", TIMEOUT * 2);
    await finished.session.waitForComposer(TIMEOUT);
    const longTurnSteps = steps;
    await finished.session.sendText(doubleCrashSecondPrompt);
    await finished.session.waitForText("DOUBLE_CRASH_SECOND_DONE", TIMEOUT * 2);
    await quitApp(finished);

    const recordPath = compactionRecordPath(fixture.home, id, "compacted-M1.txt");
    expect(recordPath).toBeDefined();
    const record = readFileSync(recordPath!, "utf8");
    expect(record).toContain(doubleCrashPrompt);
    // Every step of the long turn is in its record once, in order.
    const read = [...record.matchAll(/\[T\d+ read_file: dc-(\d+)\.txt/g)].map((match) => Number(match[1]));
    expect(read).toEqual(Array.from({ length: longTurnSteps }, (_, index) => index + 1));
    expect(record).toContain("DOUBLE_CRASH_DONE");
    expect(record).not.toContain("This saved turn is partial");
  } finally {
    for (const held of holds) held.release?.();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 8);

/// The fault fixture's session opened from a second workspace once its own is
/// gone, so the session moves there (D112): the turn's runtime context then
/// differs from the one saved, so the turn holds a context note of its own and
/// saves itself as failed after the fault.
function inOtherWorkspace(fixture: Fixture): Fixture {
  const workspace = join(fixture.root, "other-workspace");
  mkdirSync(workspace, { recursive: true });
  rmSync(fixture.workspace, { recursive: true, force: true });
  return { ...fixture, workspace: realpathSync(workspace) };
}

test("a turn with work of its own whose compaction the disk refuses still ends fx ask with the reopen advice", async () => {
  const { fixture, gateway, id, faultEnv, log } = await seedCompactionFault("fx-v2-ask-work-compaction-fault-", true);
  const other = inOtherWorkspace(fixture);
  const trace = join(fixture.root, "ask.trace.log");
  const compactEnv = { ...faultEnv, FX_AUTO_COMPACT_PERCENT: "10" };
  const args = ["--resume", id, "Compaction fault fourth."];
  try {
    const blocks = await blocksInsideCompaction(other, gateway, id, args, compactEnv);
    const failed = await askWithSizeLimit(other, gateway, blocks, args, { ...compactEnv, FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "agent,session" });
    expect(failed.code).toBe(1);
    // The turn's own save fails with the disk error too (D40), but the
    // error fx reports is still the compaction's.
    expect(JSON.parse(failed.stdout).error).toBe("SessionPersistenceUncertain");
    expectCompactionCutBack(log);
    expect(readFileSync(trace, "utf8")).toContain("event=sessions_v2_compaction_uncertain");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test("an ACP turn with work of its own whose compaction the disk refuses still tells the client to reopen the session", async () => {
  const { fixture, gateway, id, faultEnv, log } = await seedCompactionFault("fx-v2-acp-work-compaction-fault-", true);
  const other = inOtherWorkspace(fixture);
  const compactEnv = { ...faultEnv, FX_AUTO_COMPACT_PERCENT: "10" };
  let client: AcpRpc | undefined;
  try {
    const blocks = await blocksInsideCompaction(other, gateway, id, ["--resume", id, "Compaction fault fourth."], compactEnv);
    client = await AcpRpc.start(other, gateway, compactEnv, blocks);
    await client.ok("session/load", { sessionId: id, cwd: other.workspace, mcpServers: [] });
    const failed = await client.request("session/prompt", { sessionId: id, ...acpPrompt("Compaction fault fourth.") }, TIMEOUT);
    expect(failed.error?.message).toBe(reopenText);
    expectCompactionCutBack(log);
  } finally {
    await client?.close();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

// ---------------------------------------------------------------------------
// The interactive app

/// Answers the newest prompt in the request, in the order given: every
/// request carries the earlier prompts, and a fresh session also asks for a
/// title. A null answer holds that request open and calls `held`.
function replyToLatest(pairs: [string, string | null][], held?: () => void, options: FakeGatewayOptions = {}) {
  return startDynamicFakeGateway(async (body) => {
    for (let index = pairs.length - 1; index >= 0; index -= 1) {
      const [prompt, answer] = pairs[index]!;
      if (!body.includes(prompt)) continue;
      if (answer !== null) return fakeGatewayFinalText(answer);
      held?.();
      return new Promise<Response>(() => {});
    }
    return fakeGatewayFinalText("UNEXPECTED_REQUEST");
  }, options);
}

async function startApp(fixture: Fixture, gateway: any, args: string[], waitForComposer = true, extraEnv: Record<string, string> = {}, limitBlocks?: number) {
  const stderrPath = join(fixture.root, "stderr.log");
  writeFileSync(stderrPath, "");
  // With `limitBlocks`, under a file-size limit as `askWithSizeLimit` sets.
  const limit = limitBlocks === undefined ? "" : `/bin/sh -c ${shellQuote(`trap '' XFSZ; ulimit -f ${limitBlocks}; exec "$0" "$@"`)} `;
  const session = await TmuxSession.create({
    cmd: `${limit}${shellQuote(FX_BIN)} ${args.join(" ")}`.trim(),
    cwd: fixture.workspace,
    env: { ...env(fixture, gateway), NO_COLOR: "1", ...extraEnv },
    stderrPath,
  });
  if (waitForComposer) await session.waitForComposer(TIMEOUT);
  return { session, stderrPath };
}

async function quitApp(app: { session: TmuxSession; stderrPath: string }) {
  await app.session.sendText("/quit");
  expect(await app.session.waitForSessionEnd()).toBe(true);
  await app.session.kill();
  expect(readFileSync(app.stderrPath, "utf8")).toBe("");
}



async function scrollbackContains(session: TmuxSession, marker: string) {
  const deadline = Date.now() + TIMEOUT;
  let latest = "";
  while (Date.now() < deadline) {
    latest = await session.captureFullScrollback();
    if (latest.includes(marker)) return latest;
    await Bun.sleep(100);
  }
  throw new Error(`scrollback never showed ${marker}`);
}

test.skipIf(!tmuxAvailable())("the interactive app saves to v2 and resumes with -c, --resume last and the id", async () => {
  const fixture = createFixture("fx-v2-app-");
  const gateway = replyToLatest([
    ["First interactive question.", "APP_V2_FIRST"],
    ["Continue with -c.", "APP_V2_CONTINUE"],
    ["Continue with --resume last.", "APP_V2_LAST"],
    ["Continue with the id.", "APP_V2_BY_ID"],
  ]);
  try {
    const first = await startApp(fixture, gateway, []);
    await first.session.sendText("First interactive question.");
    await first.session.waitForReplyAndTurnEnd("APP_V2_FIRST", TIMEOUT);
    await quitApp(first);
    const id = onlySessionId(fixture.home);
    expectNoV1Sessions(fixture);

    const runs: [string[], string, string, string][] = [
      [["-c"], "APP_V2_FIRST", "Continue with -c.", "APP_V2_CONTINUE"],
      [["--resume", "last"], "APP_V2_CONTINUE", "Continue with --resume last.", "APP_V2_LAST"],
      [["--resume", id], "APP_V2_LAST", "Continue with the id.", "APP_V2_BY_ID"],
    ];
    for (const [args, restored, prompt, answer] of runs) {
      const app = await startApp(fixture, gateway, args);
      expect(await scrollbackContains(app.session, restored)).toContain(restored);
      await app.session.sendText(prompt);
      await app.session.waitForText(answer, TIMEOUT);
      await quitApp(app);
      expect(onlySessionId(fixture.home)).toBe(id);
    }
    expect(gateway.requests.at(-1)!.body).toContain("First interactive question.");
    const kinds = logLines(fixture.home, id).map((line) => line.kind);
    expect(kinds.filter((kind) => kind === "turn_committed").length).toBe(4);
    expectWholeLog(fixture, id);
    expectNoV1Sessions(fixture);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 6);

test.skipIf(!tmuxAvailable())("the interactive app resumes a session with a shell result and takes the next prompt", async () => {
  const fixture = createFixture("fx-v2-app-shell-resume-");
  const gateway = startFakeGateway([
    fakeShellRun("app-shell-1", "printf 'APP_SHELL_OUTPUT_4417\\n'"),
    fakeGatewayFinalText("APP_SHELL_DONE"),
    fakeGatewayFinalText("APP_AFTER_SHELL_RESUME"),
  ]);
  try {
    const first = await startApp(fixture, gateway, []);
    await first.session.sendText("Run the shell command.");
    await scrollbackContains(first.session, "APP_SHELL_DONE");
    await first.session.waitForPane(turnSettled, TIMEOUT);
    await first.session.waitForComposer(TIMEOUT);
    await quitApp(first);
    const id = onlySessionId(fixture.home);

    // Drawing the saved shell row reads its command replay from the side
    // folder while the history is being visited.
    const resumed = await startApp(fixture, gateway, ["-c"]);
    const shown = await scrollbackContains(resumed.session, "APP_SHELL_DONE");
    expect(shown).toContain("printf 'APP_SHELL_OUTPUT_4417");
    await resumed.session.sendText("Continue after the shell turn.");
    await resumed.session.waitForText("APP_AFTER_SHELL_RESUME", TIMEOUT);
    await quitApp(resumed);
    expect(onlySessionId(fixture.home)).toBe(id);
    expect(gateway.requests.at(-1)!.body).toContain("APP_SHELL_OUTPUT_4417");
    expectWholeLog(fixture, id);
    expectNoV1Sessions(fixture);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test.skipIf(!tmuxAvailable())("the interactive app saves under FX_HOME when a folder above it is a symlink, and resumes there", async () => {
  const fixture = createFixture("fx-v2-fxhome-link-");
  const gateway = replyToLatest([
    ["Question under a linked FX_HOME.", "LINKED_HOME_FIRST"],
    ["Continue under a linked FX_HOME.", "LINKED_HOME_CONTINUE"],
  ]);
  try {
    // The folder above FX_HOME is a symlink, as macOS's /tmp is to /private/tmp.
    mkdirSync(join(fixture.root, "real", "home"), { recursive: true });
    symlinkSync(join(fixture.root, "real"), join(fixture.root, "link"));
    const fxHome = join(fixture.root, "link", "home");
    const first = await startApp(fixture, gateway, [], true, { FX_HOME: fxHome });
    await first.session.sendText("Question under a linked FX_HOME.");
    await first.session.waitForReplyAndTurnEnd("LINKED_HOME_FIRST", TIMEOUT);
    await quitApp(first);
    // The same names savedSessionIds counts under $HOME/.fx: session folders, not the index.
    expect(readdirSync(join(fixture.root, "real", "home", "sessions", "v2")).filter((name) => !name.startsWith(".") && !name.startsWith("index"))).toHaveLength(1);

    const again = await startApp(fixture, gateway, ["-c"], true, { FX_HOME: fxHome });
    expect(await scrollbackContains(again.session, "LINKED_HOME_FIRST")).toContain("LINKED_HOME_FIRST");
    await again.session.sendText("Continue under a linked FX_HOME.");
    await again.session.waitForText("LINKED_HOME_CONTINUE", TIMEOUT);
    await quitApp(again);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 6);

test.skipIf(!tmuxAvailable())("the interactive app says at start that its sessions are not saved when the sessions folder is a symlink", async () => {
  const fixture = createFixture("fx-v2-unsaved-notice-");
  const gateway = replyToLatest([]);
  try {
    // $FX_HOME/sessions is a symlink, so the store refuses to open (D67).
    const fxHome = join(fixture.root, "profile");
    mkdirSync(join(fixture.root, "elsewhere"));
    mkdirSync(fxHome);
    symlinkSync(join(fixture.root, "elsewhere"), join(fxHome, "sessions"));
    const app = await startApp(fixture, gateway, [], false, { FX_HOME: fxHome });
    await app.session.waitForText("Sessions are not saved: fx could not open $FX_HOME/sessions (SessionPathUnsafe)", TIMEOUT);
    await app.session.waitForComposer(TIMEOUT);
    await quitApp(app);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test.skipIf(!tmuxAvailable())("an app quit before its first prompt leaves no session and no folder outside the manager", async () => {
  const fixture = createFixture("fx-v2-app-pristine-");
  const gateway = replyToLatest([]);
  try {
    const app = await startApp(fixture, gateway, []);
    await quitApp(app);
    expect(existsSync(storeRoot(fixture.home)) ? savedSessionIds(fixture.home) : []).toEqual([]);
    expect(existsSync(join(fixture.home, ".fx", "session-files"))).toBe(false);
    const terminals = join(fixture.home, ".fx", "terminal");
    expect(existsSync(terminals) ? readdirSync(terminals) : []).toEqual([]);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test.skipIf(!tmuxAvailable())("a killed interactive turn comes back interrupted and -c continues it", async () => {
  const fixture = createFixture("fx-v2-app-kill-");
  let held: () => void = () => {};
  const reachedHold = new Promise<void>((resolve) => (held = resolve));
  const gateway = replyToLatest(
    [
      ["Before the interactive kill.", "APP_BEFORE_KILL"],
      ["This interactive turn is killed.", null],
      ["After the interactive kill.", "APP_AFTER_KILL"],
    ],
    () => held(),
  );
  try {
    const app = await startApp(fixture, gateway, []);
    await app.session.sendText("Before the interactive kill.");
    await app.session.waitForText("APP_BEFORE_KILL", TIMEOUT);
    await app.session.sendText("This interactive turn is killed.");
    await reachedHold;
    Bun.spawnSync(["kill", "-9", String(app.session.processPid())]);
    await app.session.kill();
    const id = onlySessionId(fixture.home);

    const resumed = await startApp(fixture, gateway, ["-c"]);
    expect(await scrollbackContains(resumed.session, "APP_BEFORE_KILL")).toContain("APP_BEFORE_KILL");
    await resumed.session.sendText("After the interactive kill.");
    await resumed.session.waitForText("APP_AFTER_KILL", TIMEOUT);
    await quitApp(resumed);
    expect(onlySessionId(fixture.home)).toBe(id);
    // The killed prompt was saved before its request, and the model sees it.
    expect(gateway.requests.at(-1)!.body).toContain("This interactive turn is killed.");
    const lines = logLines(fixture.home, id);
    expect(lines.filter((line) => line.kind === "turn_interrupted").map((line) => line.reason)).toEqual(["crash"]);
    expectWholeLog(fixture, id);
    expectNoV1Sessions(fixture);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test.skipIf(!tmuxAvailable())("the picker lists v2 sessions, /rename sticks, and /new starts another", async () => {
  const fixture = createFixture("fx-v2-app-picker-");
  const gateway = replyToLatest([
    ["Picker session one.", "PICK_ONE"],
    ["Picker session two.", "PICK_TWO"],
    ["Back in session one.", "PICK_BACK"],
  ]);
  try {
    const app = await startApp(fixture, gateway, []);
    await app.session.sendText("Picker session one.");
    await app.session.waitForText("PICK_ONE", TIMEOUT);
    await app.session.sendText("/rename Renamed picker session");
    await app.session.waitForText('renamed to "Renamed picker session"', TIMEOUT);
    await app.session.waitForStableComposer();
    await app.session.sendText("/new");
    await app.session.waitForStableComposer();
    await app.session.sendText("Picker session two.");
    await app.session.waitForText("PICK_TWO", TIMEOUT);
    await quitApp(app);
    const ids = savedSessionIds(fixture.home);
    expect(ids.length).toBe(2);

    const picker = await startApp(fixture, gateway, ["-r"], false);
    await picker.session.waitForPane((pane) => pane.includes("Renamed picker session") && pane.includes("enter resume"), TIMEOUT);
    await picker.session.sendLiteralText("Renamed");
    await picker.session.waitForPane((pane) => pane.includes("Renamed picker session"), TIMEOUT);
    await picker.session.sendKeys("Enter");
    await picker.session.waitForComposer(TIMEOUT);
    expect(await scrollbackContains(picker.session, "PICK_ONE")).toContain("PICK_ONE");
    await picker.session.sendText("Back in session one.");
    await picker.session.waitForText("PICK_BACK", TIMEOUT);
    await quitApp(picker);

    // The resumed session is the renamed one: its log holds both of its turns.
    const renamed = ids.find((id) => readFileSync(join(storeRoot(fixture.home), id, "log.jsonl"), "utf8").includes("Renamed picker session"))!;
    const log = readFileSync(join(storeRoot(fixture.home), renamed, "log.jsonl"), "utf8");
    expect(log).toContain("Back in session one.");
    expect(log).not.toContain("Picker session two.");
    for (const id of ids) expectWholeLog(fixture, id);
    expectNoV1Sessions(fixture);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 6);

test.skipIf(!tmuxAvailable())("the picker shows a session open in another fx as busy at once, and opens it once the owner quits", async () => {
  const fixture = createFixture("fx-v2-app-picker-busy-");
  const gateway = replyToLatest([["Hold this session open.", "PICKER_BUSY_SAVED"]]);
  const busy = "This session is open in another fx. Fork it, or close it there and retry.";
  let contender: TmuxSession | null = null;
  try {
    const owner = await startApp(fixture, gateway, []);
    await owner.session.sendText("Hold this session open.");
    await owner.session.waitForReplyAndTurnEnd("PICKER_BUSY_SAVED", TIMEOUT);
    const id = onlySessionId(fixture.home);

    const contenderStderr = join(fixture.root, "contender-stderr.log");
    writeFileSync(contenderStderr, "");
    contender = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} -r`,
      cwd: fixture.workspace,
      env: { ...env(fixture, gateway), NO_COLOR: "1" },
      stderrPath: contenderStderr,
    });
    await contender.waitForPane((pane) => pane.includes("Hold this session open.") && pane.includes("enter resume"), TIMEOUT);
    // v1's picker takes no lock wait, and neither does v2's (D38).
    const pressed = Date.now();
    await contender.sendKeys("Enter");
    await contender.waitForPane((pane) => pane.includes(busy), 1_000);
    expect(Date.now() - pressed).toBeLessThan(1_000);
    expect(owner.session.isPaneAlive()).toBe(true);

    await quitApp(owner);
    await contender.sendKeys("Enter");
    await contender.waitForComposer(TIMEOUT);
    expect(await scrollbackContains(contender, "PICKER_BUSY_SAVED")).toContain("PICKER_BUSY_SAVED");
    await contender.sendText("/quit");
    expect(await contender.waitForSessionEnd()).toBe(true);
    expect(readFileSync(contenderStderr, "utf8")).toBe("");
    expect(onlySessionId(fixture.home)).toBe(id);
    expectWholeLog(fixture, id);
    expectNoV1Sessions(fixture);
  } finally {
    if (contender) await contender.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

const DAY_MS = 86_400_000;

/// The rows of the `fx -r` picker on screen, top to bottom, as title and age.
function pickerRows(pane: string, titles: readonly string[]): { title: string; age: string }[] {
  const rows: { title: string; age: string }[] = [];
  for (const line of pane.split("\n")) {
    const title = titles.find((candidate) => new RegExp(`(^|\\s)${candidate}\\s`).test(line));
    const age = / · (now|\d+[mhd]) · /.exec(line)?.[1];
    if (title && age) rows.push({ title, age });
  }
  return rows;
}

/// Gives v1 session `id` a symlink in its `terminal/` folder named `name`,
/// which a conversion leaves out and names.
function leaveOutNamed(fixture: Fixture, id: string, name: string) {
  const terminal = join(fixture.home, ".fx", "sessions", id, "terminal");
  mkdirSync(terminal, { recursive: true });
  symlinkSync("/etc/hosts", join(terminal, name));
}

test("a v1 file name's escape bytes show as text in fx ask and fx sessions convert, and its JSON keeps the name", async () => {
  // A name a v1 folder can hold: CSI, OSC with BEL, and a joined emoji.
  const name = "bad\x1b[31m\x1b]999;owned\x07link \u{1f469}\u{200d}\u{1f4bb}";
  const shown = "terminal/bad\\x1b[31m\\x1b]999;owned\\x07link \u{1f469}\u{200d}\u{1f4bb}";
  const fixture = createFixture("fx-v2-convert-escapes-");
  const jsonFixture = createFixture("fx-v2-convert-escapes-json-");
  const gateway = replyToLatest([["CONVERT_ESCAPES_ASK", "CONVERT_ESCAPES_OK"]]);
  try {
    const [askId, convertId] = copyV1Fixture(fixture.home, "plain", 2, fixture.workspace);
    for (const id of [askId!, convertId!]) leaveOutNamed(fixture, id, name);

    const asked = await ask(fixture, gateway, ["--resume", askId!, "CONVERT_ESCAPES_ASK"]);
    expect(asked.code).toBe(0);
    expect(asked.stderr).toContain(`fx ask: This session was converted without ${shown} because it is not a file or folder.`);
    expect(asked.stderr).not.toContain("\x1b");
    expect(asked.stderr).not.toContain("\x07");

    const text = await command(fixture, gateway, ["sessions", "convert"]);
    expect(text.code).toBe(0);
    expect(text.stdout).toContain(`${convertId}: converted without ${shown} because it is not a file or folder`);
    expect(text.stdout).not.toContain("\x1b");
    expect(text.stdout).not.toContain("\x07");

    const [jsonId] = copyV1Fixture(jsonFixture.home, "plain", 1, jsonFixture.workspace);
    leaveOutNamed(jsonFixture, jsonId!, name);
    const json = await command(jsonFixture, gateway, ["sessions", "convert", "--json"]);
    expect(json.code).toBe(0);
    expect(json.stdout).not.toContain("\x1b");
    expect(JSON.parse(json.stdout).left_out[0].file).toBe(`terminal/${name}`);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
    rmSync(jsonFixture.root, { recursive: true, force: true });
  }
}, TIMEOUT);

test("fx session shows a damaged v1 session's file name escape bytes as text, and its JSON keeps the name", async () => {
  // A name a v1 folder can hold: CSI, OSC with BEL, and a joined emoji.
  const leaf = "bad\x1b[31m\x1b]999;owned\x07img \u{1f469}\u{200d}\u{1f4bb}.png";
  const shown = "images/bad\\x1b[31m\\x1b]999;owned\\x07img \u{1f469}\u{200d}\u{1f4bb}.png can't be read";
  const fixture = createFixture("fx-v2-session-detail-escapes-");
  const gateway = replyToLatest([]);
  try {
    const [id] = copyV1Fixture(fixture.home, "image", 1, fixture.workspace);
    // The log names an image at that name, which is a folder, and a broken
    // line after it keeps the session from converting.
    const folder = join(fixture.home, ".fx", "sessions", id!);
    const events = join(folder, "events.jsonl");
    const named = readFileSync(events, "utf8").replace(/images\/image-1-[0-9a-f]+\.bin/g, `images/${JSON.stringify(leaf).slice(1, -1)}`);
    writeFileSync(events, `${named}{broken-json\n`);
    mkdirSync(join(folder, "images", leaf), { recursive: true, mode: 0o700 });

    const text = await command(fixture, gateway, ["session", id!]);
    expect(text.code).toBe(1);
    expect(text.stderr).toContain(`fx session: session ${id} can't be read: ${shown}`);
    expect(text.stderr).not.toContain("\x1b");
    expect(text.stderr).not.toContain("\x07");

    const json = await command(fixture, gateway, ["session", id!, "--json"]);
    expect(json.code).toBe(1);
    expect(json.stdout).not.toContain("\x1b");
    expect(JSON.parse(json.stdout).error).toContain(`images/${leaf} can't be read`);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("opening a session from the picker and quitting without a turn keeps its age and place (D104)", async () => {
  const fixture = createFixture("fx-v2-picker-activity-");
  const gateway = replyToLatest([]);
  let picker: TmuxSession | null = null;
  try {
    // Three sessions an older fx saved weeks ago, converted with their own
    // times, and a newer one it saved that stays in the old format.
    copyV1Fixture(fixture.home, "plain", 3, fixture.workspace);
    expect((await command(fixture, gateway, ["sessions", "convert", "--json"])).code).toBe(0);
    copyV1Fixture(fixture.home, "remembered", 1, fixture.workspace);
    const titles = ["CONV_FIRST remembered", "CONV_FIRST 3", "CONV_FIRST 2", "CONV_FIRST 1"];
    const listed = async () => {
      const result = await command(fixture, gateway, ["sessions", "--json"]);
      expect(result.code).toBe(0);
      return JSON.parse(result.stdout).sessions.map((entry: any) => ({ title: entry.title, updated: entry.updated_at_ms }));
    };
    const before = await listed();
    expect(before.map((entry: any) => entry.title)).toEqual(titles);
    const startedAt = Date.now();
    const ageDaysAt = (updated: number, now: number) => `${Math.floor((now - updated) / DAY_MS)}d`;
    const showsTheList = (openedAt: number) => (pane: string) => {
      const rows = pickerRows(pane, titles);
      if (rows.length !== before.length) return false;
      const now = Date.now();
      return before.every((entry: any, index: number) => {
        const row = rows[index]!;
        return (
          row.title === entry.title &&
          (row.age === ageDaysAt(entry.updated, openedAt) || row.age === ageDaysAt(entry.updated, now))
        );
      });
    };

    const stderrPath = join(fixture.root, "picker-stderr.log");
    const openPicker = async () => {
      const openedAt = Date.now();
      writeFileSync(stderrPath, "");
      picker = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} -r`,
        cwd: fixture.workspace,
        env: { ...env(fixture, gateway), NO_COLOR: "1" },
        stderrPath,
        width: 120,
        height: 30,
      });
      return { session: picker, openedAt };
    };

    // The oldest, converted one, then the one still in the old format.
    for (const title of ["CONV_FIRST 1", "CONV_FIRST remembered"]) {
      const { session, openedAt } = await openPicker();
      await session.waitForPane(showsTheList(openedAt), TIMEOUT);
      await session.sendLiteralText(title);
      await session.waitForPane((pane) => pickerRows(pane, titles).map((row) => row.title).join() === title, TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForComposer(TIMEOUT);
      await session.sendKeys("C-c");
      await session.waitForText("press ctrl+c again to exit", TIMEOUT);
      await session.sendKeys("C-c");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      await session.kill();
      picker = null;
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    }

    // Each keeps the age of its last turn and its place below newer ones.
    const { session: again, openedAt: reopenedAt } = await openPicker();
    await again.waitForPane(showsTheList(reopenedAt), TIMEOUT);
    const after = await listed();
    expect(after.map((entry: any) => entry.title)).toEqual(titles);
    for (const [index, entry] of after.entries()) {
      expect(Date.now() - entry.updated).toBeGreaterThan(DAY_MS * Math.floor((startedAt - before[index]!.updated) / DAY_MS));
    }
    expect(after.find((entry: any) => entry.title === "CONV_FIRST 1").updated).toBe(before.find((entry: any) => entry.title === "CONV_FIRST 1").updated);
    expect(gateway.requests).toHaveLength(0);
  } finally {
    if (picker) await (picker as TmuxSession).kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 6);

test("a converted session that never had a turn keeps its old time and place (D104)", async () => {
  const fixture = createFixture("fx-v2-convert-empty-");
  const gateway = replyToLatest([]);
  try {
    copyV1Fixture(fixture.home, "plain", 1, fixture.workspace);
    const [empty] = copyV1Fixture(fixture.home, "empty", 1, fixture.workspace);
    // Saved before the other one, with no turn.
    const old = 1_790_000_000_000;
    const metadata = join(fixture.home, ".fx", "sessions", empty!, "session.json");
    writeFileSync(metadata, JSON.stringify({ ...JSON.parse(readFileSync(metadata, "utf8")), created_at_ms: old, updated_at_ms: old }));
    utimesSync(join(fixture.home, ".fx", "sessions", empty!, "events.jsonl"), old / 1000, old / 1000);
    const listed = async () => {
      const result = await command(fixture, gateway, ["sessions", "--json"]);
      expect(result.code).toBe(0);
      return JSON.parse(result.stdout).sessions.map((entry: any) => ({ id: entry.id, updated: entry.updated_at_ms }));
    };
    const before = await listed();
    expect(before.at(-1)).toEqual({ id: empty, updated: old });

    const converted = await command(fixture, gateway, ["sessions", "convert", "--json"]);
    expect(converted.code).toBe(0);
    expect(JSON.parse(converted.stdout).converted).toBe(2);
    expect((await listed()).map((entry: any) => entry.id)).toEqual(before.map((entry: any) => entry.id));
    expect((await listed()).at(-1)).toEqual({ id: empty, updated: old });
    expect(gateway.requests).toHaveLength(0);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("a session's time is its newest message: a later turn with no message moves nothing, and an answer does (D110)", async () => {
  const fixture = createFixture("fx-v2-message-key-");
  const gateway = replyToLatest([["Older ask.", "Older answer."], ["Newer ask.", "Newer answer."]]);
  try {
    for (const prompt of ["Older ask.", "Newer ask."]) expect((await ask(fixture, gateway, [prompt])).code).toBe(0);
    const listed = async () => {
      const result = await command(fixture, gateway, ["sessions", "--json"]);
      expect(result.code).toBe(0);
      return JSON.parse(result.stdout).sessions.map((entry: any) => ({ id: entry.id, updated: entry.updated_at_ms }));
    };
    const before = await listed();
    expect(before).toHaveLength(2);
    const [newer, older] = before;
    const newestMessage = (id: string) => logLines(fixture.home, id).findLast((line: any) => line.kind === "item" && ["user", "assistant", "steering"].includes(line.type))!.ts;
    expect(older.updated).toBe(newestMessage(older.id));
    expect(newer.updated).toBe(newestMessage(newer.id));

    // Lines that are no message, written a minute after everything else: a
    // turn of a tool call and a recovery note, as a retrying model leaves.
    const appendTurn = (id: string, ts: number, items: [string, unknown][]) => {
      const kept = logLines(fixture.home, id).filter((line: any) => line.kind !== "snapshot");
      const last = kept.at(-1)!.seq;
      const turn = Math.max(...kept.map((line: any) => line.turn ?? 0)) + 1;
      rebuildLog(fixture.home, id, (line) => line.seq !== last ? line : [
        line,
        { v: 1, seq: 0, ts, kind: "turn_started", turn },
        ...items.map(([type, data]) => ({ v: 1, seq: 0, ts, kind: "item", turn, type, data })),
        { v: 1, seq: 0, ts, kind: "turn_committed", turn },
      ]);
    };
    // A log fx cannot read keeps its old entry (D107), which would pass the
    // first check for the wrong reason: the edited log must read whole.
    const undamaged = async () => {
      const doctor = await command(fixture, gateway, ["doctor", "sessions", "--json"]);
      expect(JSON.parse(doctor.stdout).checks.filter((check: any) => check.name === "session")).toEqual([]);
    };
    const later = Math.max(older.updated, newer.updated) + 60_000;
    appendTurn(older.id, later, [["tool_call", { id: "call_1", name: "read" }], ["recovery", {}]]);
    await undamaged();
    expect(await listed()).toEqual(before);

    // An answer is a message: the older session leads, at the answer's time.
    appendTurn(older.id, later + 1_000, [["user", { text: "Again." }], ["assistant", { text: "Again, answered." }]]);
    await undamaged();
    expect(await listed()).toEqual([{ id: older.id, updated: later + 1_000 }, newer]);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("a turn a crash cut off and fx sent again counts once in fx sessions (D111)", async () => {
  const fixture = createFixture("fx-v2-turn-once-");
  const gateway = replyToLatest([["First ask.", "First answer."]]);
  try {
    expect((await ask(fixture, gateway, ["First ask."])).code).toBe(0);
    const id = onlySessionId(fixture.home);
    const listed = async () => {
      const result = await command(fixture, gateway, ["sessions", "--json"]);
      expect(result.code).toBe(0);
      return JSON.parse(result.stdout).sessions.map((entry: any) => ({ id: entry.id, turns: entry.history_len }));
    };
    expect(await listed()).toEqual([{ id, turns: 1 }]);

    // A second turn a crash cut off, the open's repair, and the turn fx sent
    // again, which starts with its continuation marker.
    const kept = logLines(fixture.home, id).filter((line: any) => line.kind !== "snapshot");
    const last = kept.at(-1)!.seq;
    const ts = kept.at(-1)!.ts + 1_000;
    const turn = Math.max(...kept.map((line: any) => line.turn ?? 0)) + 1;
    rebuildLog(fixture.home, id, (line) => line.seq !== last ? line : [
      line,
      { v: 1, seq: 0, ts, kind: "turn_started", turn },
      { v: 1, seq: 0, ts, kind: "item", turn, type: "user", data: { text: "Second ask." } },
      { v: 1, seq: 0, ts: ts + 1, kind: "turn_interrupted", turn, reason: "crash" },
      { v: 1, seq: 0, ts: ts + 2, kind: "turn_started", turn: turn + 1 },
      { v: 1, seq: 0, ts: ts + 2, kind: "item", turn: turn + 1, type: "turn_continued", data: { crashes: 1 } },
      { v: 1, seq: 0, ts: ts + 2, kind: "item", turn: turn + 1, type: "assistant", data: { text: "Second answer." } },
      { v: 1, seq: 0, ts: ts + 2, kind: "turn_committed", turn: turn + 1 },
    ]);
    // A log fx cannot read keeps its old entry (D107): the edit must read whole.
    const doctor = await command(fixture, gateway, ["doctor", "sessions", "--json"]);
    expect(JSON.parse(doctor.stdout).checks.filter((check: any) => check.name === "session")).toEqual([]);
    expect(await listed()).toEqual([{ id, turns: 2 }]);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("a whole session with turn lines and no message lists at its created time (D110)", async () => {
  const fixture = createFixture("fx-v2-no-message-");
  const gateway = replyToLatest([["Quiet ask.", "Quiet answer."]]);
  try {
    expect((await ask(fixture, gateway, ["Quiet ask."])).code).toBe(0);
    const id = onlySessionId(fixture.home);
    const created = logLines(fixture.home, id)[0]!.ts;
    // Every message becomes a note fx does not count as one, a minute after
    // the session began, so only its turn lines and notes are newer.
    rebuildLog(fixture.home, id, (line) => line.kind === "item" && ["user", "assistant", "steering"].includes(line.type)
      ? { ...line, type: "note", ts: created + 60_000 }
      : line);
    const doctor = await command(fixture, gateway, ["doctor", "sessions", "--json"]);
    expect(JSON.parse(doctor.stdout).checks.filter((check: any) => check.name === "session")).toEqual([]);
    const result = await command(fixture, gateway, ["sessions", "--json"]);
    expect(result.code).toBe(0);
    const sessions = JSON.parse(result.stdout).sessions;
    expect(sessions.map((entry: any) => entry.id)).toEqual([id]);
    expect(sessions[0].created_at_ms).toBe(created);
    expect(sessions[0].updated_at_ms).toBe(created);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("a session at the largest turn number refuses a new turn and never writes one fx cannot read (RULES S6)", async () => {
  const fixture = createFixture("fx-v2-turn-top-");
  const gateway = replyToLatest([["First ask.", "First answer."], ["Next ask.", "Next answer."]]);
  try {
    expect((await ask(fixture, gateway, ["First ask."])).code).toBe(0);
    const id = onlySessionId(fixture.home);
    const maxTurn = "18446744073709551614";
    const kept = logLines(fixture.home, id).filter((line: any) => line.kind !== "snapshot");
    const last = kept.at(-1)!.seq;
    const ts = kept.at(-1)!.ts + 1;
    // A snapshot that says the last turn is the largest number a reader accepts.
    rebuildLog(fixture.home, id, (line) => line.seq !== last ? line : [
      line,
      { v: 1, seq: 0, ts, kind: "snapshot", covers_seq: 0, state: "STATE", compaction_offset: null },
    ]);
    const path = join(sessionDir(fixture.home, id), "log.jsonl");
    // JSON numbers past 2^53 lose precision in JS, so the state is written as text.
    const lines = readFileSync(path, "utf8").split("\n").filter((line) => line.length > 0);
    const snapshotAt = lines.findIndex((line) => line.includes('"kind":"snapshot"'));
    const head = lines[snapshotAt]!.replace(/,"crc":"[0-9a-f]{8}"}$/, "")
      .replace('"covers_seq":0', `"covers_seq":${snapshotAt}`)
      .replace('"state":"STATE"', `"state":{"open_turn":null,"last_turn":${maxTurn},"committed":1,"interrupted":0,"continued":0,"last_interrupted":null,"children":[],"last_compaction_seq":null,"compaction_offset":null}`);
    lines[snapshotAt] = `${head},"crc":"${crc32c(Buffer.from(head)).toString(16).padStart(8, "0")}"}`;
    writeFileSync(path, lines.join("\n") + "\n");

    const first = await ask(fixture, gateway, ["--resume", id, "Next ask."]);
    expect(first.signal).toBeNull();
    expect(readFileSync(path, "utf8")).not.toContain('"turn":18446744073709551615');
    // The log still reads: a second resume meets the same full log, not damage.
    const second = await ask(fixture, gateway, ["--resume", id, "Next ask."]);
    expect(second.signal).toBeNull();
    expect(second.stdout).not.toContain("InvalidSessionFormat");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test.skipIf(!tmuxAvailable())("-c stays on the session the app worked in after it opens a newer fx ask session without a turn (D104)", async () => {
  const fixture = createFixture("fx-v2-continue-worked-");
  const gateway = replyToLatest([["Work in the app.", "APP_WORKED"], ["Work in ask.", "ASK_WORKED"]]);
  try {
    const app = await startApp(fixture, gateway, []);
    await app.session.sendText("Work in the app.");
    await app.session.waitForReplyAndTurnEnd("APP_WORKED", TIMEOUT);
    await quitApp(app);
    const asked = await ask(fixture, gateway, ["Work in ask."]);
    expect(asked.code).toBe(0);
    const askId = JSON.parse(asked.stdout).session_id;

    const expectContinueOpensTheAppSession = async () => {
      const continued = await startApp(fixture, gateway, ["-c"]);
      const scrollback = await scrollbackContains(continued.session, "APP_WORKED");
      expect(scrollback).not.toContain("ASK_WORKED");
      await quitApp(continued);
    };
    await expectContinueOpensTheAppSession();
    // Open the newer ask session in the app, and quit with no turn.
    const opened = await startApp(fixture, gateway, ["--resume", askId]);
    expect(await scrollbackContains(opened.session, "ASK_WORKED")).toContain("ASK_WORKED");
    await quitApp(opened);
    await expectContinueOpensTheAppSession();
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 6);

test.skipIf(!tmuxAvailable())("-c follows a window killed in its second turn after another window worked in between (D104)", async () => {
  const fixture = createFixture("fx-v2-continue-two-windows-");
  let held = false;
  let heldSeen: () => void = () => {};
  const secondTurnHeld = new Promise<void>((resolve) => { heldSeen = resolve; });
  // Window A's second prompt is held the first time, so fx dies mid-turn.
  const gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes("Window A second.")) {
      if (held) return fakeGatewayFinalText("A_SECOND");
      held = true;
      heldSeen();
      return new Promise<Response>(() => {});
    }
    if (body.includes("Window B first.")) return fakeGatewayFinalText("B_FIRST");
    if (body.includes("Window A first.")) return fakeGatewayFinalText("A_FIRST");
    return fakeGatewayFinalText("UNEXPECTED_REQUEST");
  });
  let windowA: { session: TmuxSession; stderrPath: string } | null = null;
  try {
    windowA = await startApp(fixture, gateway, []);
    await windowA.session.sendText("Window A first.");
    await windowA.session.waitForReplyAndTurnEnd("A_FIRST", TIMEOUT);
    const windowB = await startApp(fixture, gateway, []);
    await windowB.session.sendText("Window B first.");
    await windowB.session.waitForReplyAndTurnEnd("B_FIRST", TIMEOUT);
    await quitApp(windowB);

    await windowA.session.sendText("Window A second.");
    await secondTurnHeld;
    Bun.spawnSync(["kill", "-9", String(windowA.session.processPid())]);
    await windowA.session.kill();
    windowA = null;

    const continued = await startApp(fixture, gateway, ["-c"]);
    const scrollback = await scrollbackContains(continued.session, "A_FIRST");
    expect(scrollback).not.toContain("B_FIRST");
    await continued.session.kill();
  } finally {
    await windowA?.session.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 6);

/// The env that traces one launch's session wiring to `trace`.
function wiringTrace(trace: string) {
  return { FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "wiring" };
}

/// With FX_E2E_TLA_DIR set, keeps a run's traces and saved logs for offline
/// checking: `<dir>/<test name>/*.wiring.log` and `<dir>/<test name>/sessions/`.
function keepRunForOfflineCheck(fixture: Fixture, name: string, traces: string[]) {
  const dir = process.env.FX_E2E_TLA_DIR;
  if (!dir) return;
  const kept = join(dir, name.replace(/[^A-Za-z0-9._-]+/g, "-").replace(/^-+|-+$/g, ""));
  mkdirSync(kept, { recursive: true });
  for (const trace of traces) if (existsSync(trace)) copyFileSync(trace, join(kept, basename(trace)));
  if (existsSync(storeRoot(fixture.home))) cpSync(storeRoot(fixture.home), join(kept, "sessions"), { recursive: true });
}

/// The line above the command that reopens a fork's source.
const FORK_RESUME_LABEL = "Resume the original session with:";

/// Whether the composer holds `prompt`. The sent prompts stay in the
/// transcript with the composer's bar, so only the composer's own row counts.
function composerHolds(pane: string, prompt: string) {
  return lastComposerLine(pane) === `┃ ${prompt}`;
}

/// The pane once the fork notice has settled at its end: the label, the
/// command alone on the next line, and a blank row above the composer, which
/// holds `prompt`. A long replay draws in steps, so earlier frames can lack
/// the blank row.
async function waitForForkNotice(session: TmuxSession, source: string, prompt: string) {
  return session.waitForPane((pane) => {
    const lines = pane.split("\n");
    const label = lines.lastIndexOf(FORK_RESUME_LABEL);
    return label >= 0 && lines[label + 1] === `fx --resume ${source}` && lines[label + 2] === "" && composerHolds(pane, prompt);
  }, TIMEOUT);
}

/// Checks that the fork notice follows the replayed turns, the newest of
/// which holds `lastReplayed`: the notice names the fork, then the label,
/// then the command alone on its line, so selecting that line copies it.
function expectForkNoticeAfterReplay(lines: string[], lastReplayed: string, title: string, source: string) {
  const replayed = lines.findLastIndex((line) => line.includes(lastReplayed));
  const notice = lines.lastIndexOf(`» session forked: ${title}`);
  const label = lines.lastIndexOf(FORK_RESUME_LABEL);
  expect(replayed).toBeGreaterThanOrEqual(0);
  expect(notice).toBeGreaterThan(replayed);
  expect(label).toBeGreaterThan(notice);
  expect(lines[label + 1]).toBe(`fx --resume ${source}`);
  // A blank row keeps the command off the input box below it.
  expect(lines[label + 2]).toBe("");
  expect(lines.some((line) => line.includes("original session fx --resume"))).toBe(false);
}

/// The fork menu's rows below the composer, each with whether it is selected.
async function forkMenuRows(session: TmuxSession) {
  const lines = (await session.capturePaneEscapes()).split("\n");
  const plain = lines.map((line) => line.replace(/\x1b\[[0-9;]*m/g, ""));
  const composer = plain.findLastIndex(isComposerLine);
  return plain
    .map((text, index) => ({
      text: text.trim().replace(/^\d+\s+/, ""),
      selected: lines[index]!.includes("\x1b[1m"),
    }))
    .slice(composer + 1)
    .filter((row) => row.text.startsWith("Fork prompt"));
}

/// The rows between the two rules around the open inline menu, and the hint row below them.
function inlineMenu(grid: string[]) {
  const rules = grid.flatMap((line, index) => (/^─{10,}$/.test(line) ? [index] : []));
  const top = rules.at(-2)!;
  const bottom = rules.at(-1)!;
  return { rows: grid.slice(top + 1, bottom), hint: grid[bottom + 1] ?? "" };
}

const forkLayoutTest = "/fork shows a counted header and numbered prompts split by one blank row, holds Shift+Tab, and keeps fork in a narrow hint";
test.skipIf(!tmuxAvailable())(forkLayoutTest, async () => {
  const fixture = createFixture("fx-v2-app-fork-layout-");
  const longPrompt = "Fork layout two is a long prompt that wraps past the end of one row in an eighty column window";
  const gateway = replyToLatest([
    ["Fork layout one.", "LAYOUT_ONE"],
    [longPrompt, "LAYOUT_TWO"],
    ["Fork layout four after blanks", "LAYOUT_THREE"],
  ]);
  try {
    const app = await startApp(fixture, gateway, [], true, { FX_PERMISSION_MODE: "auto" });
    await app.session.resizeWindow(80, 24);
    await app.session.sendText("Fork layout one.");
    await app.session.waitForPane((pane) => pane.includes("LAYOUT_ONE") && turnSettled(pane), TIMEOUT);
    await app.session.sendText(longPrompt);
    await app.session.waitForPane((pane) => pane.includes("LAYOUT_TWO") && turnSettled(pane), TIMEOUT);
    await app.session.pasteText("Fork layout three\n\n\nFork layout four after blanks");
    await app.session.sendKeys("Enter");
    await app.session.waitForPane((pane) => pane.includes("LAYOUT_THREE") && turnSettled(pane), TIMEOUT);
    await app.session.waitForStableComposer();

    await app.session.sendText("/fork");
    await app.session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
    const wide = inlineMenu(await app.session.capturePaneGrid());
    expect(wide.rows[0]).toBe("Fork 3  Select a prompt to fork before");
    expect(wide.rows[1]).toBe("");
    expect(wide.rows).toContain("  1  Fork layout one.");
    expect(wide.rows.some((row) => row.startsWith("  2  Fork layout two is a long prompt"))).toBe(true);
    expect(wide.rows.some((row) => /^ {5}\S/.test(row) && !row.includes("Fork layout four"))).toBe(true);
    expect(wide.rows).toContain("  3  Fork layout three");
    expect(wide.rows).toContain("     Fork layout four after blanks");
    // Exactly one blank row between prompts, none inside a prompt, and no lone
    // "…"; the last blank row comes before the unnumbered row below the
    // newest prompt (D119).
    const body = wide.rows.slice(2);
    expect(body.filter((row) => row.trim() === "…")).toEqual([]);
    const blanks = body.flatMap((row, index) => (row.trim() === "" ? [index] : []));
    expect(blanks.length).toBe(3);
    for (const [gap, number] of blanks.slice(0, -1).map((index, n) => [index, n + 2] as const)) {
      expect(body[gap - 1]!.trim()).not.toBe("");
      expect(body[gap + 1]!.startsWith(`  ${number}  `)).toBe(true);
    }
    expect(body.at(-1)).toBe("     Fork at this exact point");
    expect(body.at(-2)).toBe("");
    expect(wide.hint).toBe("↑↓ navigate     enter fork     esc close");

    // Shift+Tab with the menu open must not switch the permission mode behind it.
    await app.session.sendKeys("BTab");
    await app.session.sendKeys("Escape");
    // Wait for the footer row too: a repaint can show an empty pane for a moment.
    const closed = await app.session.waitForPane((pane) => !pane.includes("enter fork") && /^\S[^\n]* · /m.test(pane), TIMEOUT);
    expect(closed).toMatch(/^auto · /m);
    expect(closed).not.toContain("Full access enabled");

    await app.session.resizeWindow(32, 18);
    await app.session.sendText("/fork");
    await app.session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
    const narrow = inlineMenu(await app.session.capturePaneGrid());
    expect(narrow.rows[0]).toBe("Fork 3");
    expect(narrow.hint).toBe("↑↓ move  enter fork  esc");
    await app.session.sendKeys("Escape");
    await app.session.waitForPane((pane) => !pane.includes("enter fork"), TIMEOUT);
    await quitApp(app);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

const forkCueTest = "/fork keeps a pending Ctrl+C's quit cue on its narrow key row while a status note shows";
test.skipIf(!tmuxAvailable())(forkCueTest, async () => {
  const fixture = createFixture("fx-v2-app-fork-cue-");
  const gateway = replyToLatest([["Fork cue one.", "CUE_ONE"]]);
  try {
    const app = await startApp(fixture, gateway, [], true, { FX_PERMISSION_MODE: "auto" });
    await app.session.resizeWindow(40, 24);
    await app.session.sendText("Fork cue one.");
    await app.session.waitForPane((pane) => pane.includes("CUE_ONE") && turnSettled(pane), TIMEOUT);
    await app.session.waitForStableComposer();
    // A copy target that does not exist: a warning note, which shows for 8 seconds.
    await app.session.sendText("/copy nonexistent");
    await app.session.waitForPane((pane) => pane.includes("Copy target not found"), TIMEOUT);
    await app.session.sendText("/fork");
    // The note can hold the key row, so wait for the menu's own header.
    await app.session.waitForPane((pane) => inlineMenu(pane.split("\n")).rows[0]?.startsWith("Fork 1") ?? false, TIMEOUT);
    // The first Ctrl+C keeps /fork open and arms the exit.
    await app.session.sendKeys("C-c");
    const armed = await app.session.waitForPane((pane) => inlineMenu(pane.split("\n")).hint.includes("press c"), TIMEOUT);
    // At 40 columns the note has no room beside the cue, so it waits.
    expect(inlineMenu(armed.split("\n")).rows[0]).toStartWith("Fork 1");
    expect(inlineMenu(armed.split("\n")).hint.trimEnd()).toBe("press ctrl+c again to exit");
    // At 46 columns it fits beside the whole cue.
    await app.session.resizeWindow(46, 24);
    const wide = await app.session.waitForPane((pane) => inlineMenu(pane.split("\n")).hint.includes("Copy target"), TIMEOUT);
    expect(inlineMenu(wide.split("\n")).rows[0]).toStartWith("Fork 1");
    expect(inlineMenu(wide.split("\n")).hint).toStartWith("press ctrl+c again to exit");
    await app.session.sendKeys("Escape");
    await app.session.waitForPane((pane) => !pane.includes("Fork 1"), TIMEOUT);
    await quitApp(app);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

const forkShrinkTest = "after the terminal shrinks, Up moves the /fork highlight within the prompts it draws";
test.skipIf(!tmuxAvailable())(forkShrinkTest, async () => {
  const fixture = createFixture("fx-v2-app-fork-shrink-");
  const prompts = Array.from({ length: 7 }, (_, index) => `Fork shrink prompt ${index + 1}`);
  const gateway = replyToLatest(prompts.map((prompt, index) => [prompt, `SHRINK_${index + 1}`] as [string, string]));
  // The prompt rows the menu draws, by number, each with whether it is the
  // highlighted one, which draws bold.
  const forkRows = (escapes: string) => {
    const lines = escapes.split("\n");
    const plain = lines.map((line) => line.replace(/\x1b\[[0-9;]*m/g, ""));
    const menu = inlineMenu(plain);
    const top = plain.indexOf(menu.rows[0]!);
    return menu.rows.flatMap((row, offset) => {
      const match = /^ {2}(\d+) {2}\S/.exec(row);
      return match ? [{ number: Number(match[1]), selected: lines[top + offset]!.includes("\x1b[1m") }] : [];
    });
  };
  const waitForRows = async (session: TmuxSession, check: (rows: Array<{ number: number; selected: boolean }>) => boolean) => {
    const deadline = Date.now() + TIMEOUT;
    for (;;) {
      const rows = forkRows(await session.capturePaneEscapes());
      if (check(rows)) return rows;
      if (Date.now() > deadline) throw new Error(`/fork never drew the rows wanted: ${JSON.stringify(rows)}`);
      await Bun.sleep(25);
    }
  };
  try {
    const app = await startApp(fixture, gateway, [], true, { FX_PERMISSION_MODE: "auto" });
    await app.session.resizeWindow(80, 40);
    for (const [index, prompt] of prompts.entries()) {
      await app.session.sendText(prompt);
      await app.session.waitForPane((pane) => pane.includes(`SHRINK_${index + 1}`) && turnSettled(pane), TIMEOUT);
    }
    await app.session.waitForStableComposer();

    // /fork opens on the row below the newest prompt (D119), with every
    // prompt on screen. A move while they all fit keeps the list's window at
    // its first prompt.
    await app.session.sendText("/fork");
    await app.session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
    await waitForRows(app.session, (rows) => rows.length === 7 && !rows.some((row) => row.selected));
    await app.session.sendKeys("Up");
    await waitForRows(app.session, (rows) => rows.length === 7 && rows.at(-1)!.selected);
    await app.session.sendKeys("Up");
    await waitForRows(app.session, (rows) => rows.find((row) => row.selected)?.number === 6);
    await app.session.sendKeys("Down");
    await waitForRows(app.session, (rows) => rows.length === 7 && rows.at(-1)!.selected);

    // A short terminal draws only the last prompts.
    await app.session.resizeWindow(80, 16);
    const short = await waitForRows(app.session, (rows) => rows.length >= 2 && rows.length < 7 && rows.at(-1)?.number === 7 && rows.at(-1)!.selected);

    // Up highlights prompt 6 among the same prompts: the list does not scroll.
    await app.session.sendKeys("Up");
    const after = await waitForRows(app.session, (rows) => rows.find((row) => row.selected)?.number === 6);
    expect(after.map((row) => row.number)).toEqual(short.map((row) => row.number));

    await app.session.sendKeys("Escape");
    await app.session.waitForPane((pane) => !pane.includes("enter fork"), TIMEOUT);
    await quitApp(app);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 6);


const forkTest = "/fork starts a session before a chosen prompt and leaves the source as it was";
test.skipIf(!tmuxAvailable())(forkTest, async () => {
  const fixture = createFixture("fx-v2-app-fork-");
  const trace = join(fixture.root, "app.wiring.log");
  const gateway = replyToLatest([
    ["Fork prompt one.", "FORK_ONE"],
    ["Fork prompt two.", "FORK_TWO"],
    ["Fork prompt three.", "FORK_THREE"],
    ["A new second prompt in the fork.", "FORK_NEW_SECOND"],
  ]);
  try {
    const app = await startApp(fixture, gateway, [], true, wiringTrace(trace));
    for (const [prompt, answer] of [["Fork prompt one.", "FORK_ONE"], ["Fork prompt two.", "FORK_TWO"], ["Fork prompt three.", "FORK_THREE"]]) {
      await app.session.sendText(prompt!);
      await app.session.waitForReplyAndTurnEnd(answer!, TIMEOUT);
    }
    await app.session.sendText("/rename Fork source");
    await app.session.waitForText('renamed to "Fork source"', TIMEOUT);
    await app.session.waitForStableComposer();
    const source = onlySessionId(fixture.home);
    const sourcePath = join(storeRoot(fixture.home), source, "log.jsonl");
    const sourceLog = readFileSync(sourcePath);

    await app.session.sendText("/fork");
    await app.session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
    // The row below the newest prompt is selected as the menu opens (D119).
    expect(await forkMenuRows(app.session)).toEqual([
      { text: "Fork prompt one.", selected: false },
      { text: "Fork prompt two.", selected: false },
      { text: "Fork prompt three.", selected: false },
    ]);
    await app.session.sendKeys("Up");
    await app.session.sendKeys("Up");
    expect((await forkMenuRows(app.session)).map((row) => row.selected)).toEqual([false, true, false]);
    expect(composerHolds(await app.session.capturePane(), "Fork prompt two.")).toBe(false);
    await app.session.sendKeys("Enter");

    await waitForForkNotice(app.session, source, "Fork prompt two.");
    expectForkNoticeAfterReplay((await app.session.captureFullScrollback()).split("\n"), "FORK_ONE", "Fork source (fork)", source);
    await app.session.waitForPane((pane) => composerHolds(pane, "Fork prompt two.") && !pane.includes("enter fork"), TIMEOUT);
    const ids = savedSessionIds(fixture.home);
    expect(ids.length).toBe(2);
    const fork = ids.find((id) => id !== source)!;
    expect(logLines(fixture.home, fork).filter((line) => line.kind === "turn_committed").length).toBe(1);
    const forkLog = readFileSync(join(storeRoot(fixture.home), fork, "log.jsonl"), "utf8");
    expect(forkLog).toContain("Fork prompt one.");
    expect(forkLog).not.toContain("Fork prompt two.");
    expect(storedTitles(fixture, fork).at(-1)).toBe("Fork source (fork)");
    // The fork wrote nothing into the source; closing it on the switch adds
    // only the manager's clean-close line.
    const sourceAfterFork = readFileSync(sourcePath);
    expect(sourceAfterFork.subarray(0, sourceLog.length).equals(sourceLog)).toBe(true);
    // The switch closed the source, so its log is complete, though the app keeps running.
    const added = parseEndedJsonlLines<any>(sourceAfterFork.subarray(sourceLog.length).toString("utf8"));
    expect(added.map((line) => line.kind)).toEqual(["closed"]);

    // The next prompt goes on in the fork; the source stays as it was.
    await app.session.sendKeys("C-u");
    await app.session.sendText("A new second prompt in the fork.");
    await app.session.waitForText("FORK_NEW_SECOND", TIMEOUT);
    // The next prompt follows the notice with one blank row between them.
    const continued = (await app.session.captureFullScrollback()).split("\n");
    const label = continued.lastIndexOf(FORK_RESUME_LABEL);
    expect(continued.slice(label, label + 4)).toEqual([FORK_RESUME_LABEL, `fx --resume ${source}`, "", "┃ A new second prompt in the fork."]);
    await quitApp(app);
    expect(readFileSync(join(storeRoot(fixture.home), fork, "log.jsonl"), "utf8")).toContain("A new second prompt in the fork.");
    expect(readFileSync(sourcePath).equals(sourceAfterFork)).toBe(true);
    expect(gateway.requests.at(-1)!.body).not.toContain("Fork prompt two.");
    for (const id of ids) expectWholeLog(fixture, id);
    expectNoV1Sessions(fixture);
  } finally {
    keepRunForOfflineCheck(fixture, forkTest, [trace]);
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

const forkAsItStandsTest = "/fork opens on a row below the newest prompt that forks the chat as it stands, with the last reply, an empty composer, and the same model, and both chats resume";
test.skipIf(!tmuxAvailable())(forkAsItStandsTest, async () => {
  const fixture = createFixture("fx-v2-app-fork-as-it-stands-");
  const trace = join(fixture.root, "app.wiring.log");
  const gateway = replyToLatest([
    ["Stands prompt one.", "STANDS_ONE"],
    ["Stands prompt two.", "STANDS_LAST_REPLY"],
    ["A next prompt in the fork.", "STANDS_IN_FORK"],
    ["A next prompt in the source.", "STANDS_IN_SOURCE"],
  ]);
  try {
    const app = await startApp(fixture, gateway, [], true, wiringTrace(trace));
    for (const [prompt, answer] of [["Stands prompt one.", "STANDS_ONE"], ["Stands prompt two.", "STANDS_LAST_REPLY"]]) {
      await app.session.sendText(prompt!);
      await app.session.waitForReplyAndTurnEnd(answer!, TIMEOUT);
    }
    // A rename after the last reply: the fork takes it too (D119).
    await app.session.sendText("/rename Stands source");
    await app.session.waitForText('renamed to "Stands source"', TIMEOUT);
    await app.session.waitForStableComposer();
    const source = onlySessionId(fixture.home);
    const sourcePath = join(storeRoot(fixture.home), source, "log.jsonl");
    const sourceLog = readFileSync(sourcePath);

    await app.session.sendText("/fork");
    await app.session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
    // The new row sits below the newest prompt, unnumbered, and is selected.
    const menu = inlineMenu(await app.session.capturePaneGrid());
    expect(menu.rows.slice(-3)).toEqual(["  2  Stands prompt two.", "", "     Fork at this exact point"]);
    const escapes = (await app.session.capturePaneEscapes()).split("\n");
    expect(escapes.find((line) => line.includes("Fork at this exact point"))).toContain("\x1b[1m");
    expect(escapes.find((line) => line.includes("Stands prompt two.") && !line.includes("┃"))).not.toContain("\x1b[1m");
    await app.session.sendKeys("Enter");

    // The fork shows the whole chat, the last reply too, and puts nothing back.
    const forked = await app.session.waitForPane((pane) => {
      const lines = pane.split("\n");
      const label = lines.lastIndexOf(FORK_RESUME_LABEL);
      return label >= 0 && lines[label + 1] === `fx --resume ${source}` && !pane.includes("enter fork") && hasEmptyComposer(pane);
    }, TIMEOUT);
    expectForkNoticeAfterReplay((await app.session.captureFullScrollback()).split("\n"), "STANDS_LAST_REPLY", "Stands source (fork)", source);
    const ids = savedSessionIds(fixture.home);
    expect(ids.length).toBe(2);
    const fork = ids.find((id) => id !== source)!;
    expect(logLines(fixture.home, fork).filter((line) => line.kind === "turn_committed").length).toBe(2);
    const forkLog = readFileSync(join(storeRoot(fixture.home), fork, "log.jsonl"), "utf8");
    expect(forkLog).toContain("STANDS_LAST_REPLY");
    expect(storedTitles(fixture, fork).slice(-2)).toEqual(["Stands source", "Stands source (fork)"]);
    // The fork wrote nothing into the source.
    expect(readFileSync(sourcePath).subarray(0, sourceLog.length).equals(sourceLog)).toBe(true);

    // The next prompt goes on in the fork, with the whole chat and the same model.
    await app.session.sendText("A next prompt in the fork.");
    await app.session.waitForReplyAndTurnEnd("STANDS_IN_FORK", TIMEOUT);
    const forkRequest = gateway.requests.at(-1)!;
    expect(forkRequest.body).toContain("STANDS_LAST_REPLY");
    expect(forkRequest.headers.get("ai-language-model-id")).toBe(FAKE_GATEWAY_MODEL);
    await quitApp(app);

    // Both chats resume: the fork with its own turn, the source as it was.
    for (const [id, shown, prompt, answer] of [
      [fork, "STANDS_IN_FORK", "A next prompt in the fork.", null],
      [source, "STANDS_LAST_REPLY", "A next prompt in the source.", "STANDS_IN_SOURCE"],
    ] as const) {
      const again = await startApp(fixture, gateway, ["--resume", id]);
      expect(await scrollbackContains(again.session, shown)).toContain("STANDS_ONE");
      if (answer) {
        await again.session.sendText(prompt);
        await again.session.waitForReplyAndTurnEnd(answer, TIMEOUT);
        expect(gateway.requests.at(-1)!.body).not.toContain("A next prompt in the fork.");
      }
      await quitApp(again);
    }
    for (const id of savedSessionIds(fixture.home)) expectWholeLog(fixture, id);
    expectNoV1Sessions(fixture);
  } finally {
    keepRunForOfflineCheck(fixture, forkAsItStandsTest, [trace]);
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 6);

const forkBusyChildTest = "/fork switches to the fork while a subagent of the source is still working";
test.skipIf(!tmuxAvailable())(forkBusyChildTest, async () => {
  const fixture = createFixture("fx-v2-app-fork-busy-child-");
  const trace = join(fixture.root, "fork-busy.trace.log");
  const typed = ["Fork busy prompt one.", "Fork busy prompt two."];
  const releases: Array<() => void> = [];
  let childHeld = false;
  const gateway = startDynamicFakeGateway((body) => {
    // The subagent's request waits until the test ends, so it still works
    // when the fork switches away from its parent.
    if (isAppChildRequest(body, typed)) {
      childHeld = true;
      return new Promise<Response>((resolve) => releases.push(() => resolve(fakeGatewayFinalText("BUSY_CHILD_DONE"))));
    }
    if (isReportTurn(body)) return fakeGatewayFinalText("BUSY_PARENT_REPORTED");
    if (body.includes("busy-delegate")) return fakeGatewayFinalText("BUSY_PARENT_SENT");
    if (body.includes("Fork busy prompt two.")) {
      return fakeGatewayToolCall("busy-delegate", "subagent", { request: { action: "message", agent: "sleeper", message: "Keep working on BUSY_TASK." } });
    }
    if (body.includes("Fork busy prompt one.")) return fakeGatewayFinalText("BUSY_ONE");
    return fakeGatewayFinalText("UNEXPECTED_REQUEST");
  }, { classifierDecision: "clear" });
  let app: { session: TmuxSession; stderrPath: string } | undefined;
  try {
    app = await startApp(fixture, gateway, [], true, { FX_PERMISSION_MODE: "full-access", FX_TRACE: "1", FX_TRACE_LOG: trace });
    await app.session.sendText("Fork busy prompt one.");
    await app.session.waitForReplyAndTurnEnd("BUSY_ONE", TIMEOUT);
    await app.session.waitForStableComposer();
    await app.session.sendText("Fork busy prompt two.");
    await scrollbackContains(app.session, "BUSY_PARENT_SENT");
    await app.session.waitForPane(turnSettled, TIMEOUT);
    await app.session.waitForPane(() => childHeld, TIMEOUT);
    await app.session.waitForStableComposer();
    const source = rootSessionIds(fixture.home)[0]!;

    await app.session.sendText("/fork");
    await app.session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
    await selectForkPrompt(app.session, "Fork busy prompt two.");
    await app.session.sendKeys("Enter");
    try {
      await waitForForkNotice(app.session, source, "Fork busy prompt two.");
    } catch (error) {
      console.log(`<timeout> the fork never switched while the subagent worked; screen:\n${await app.session.capturePane()}`);
      console.log(`trace tail:\n${existsSync(trace) ? readFileSync(trace, "utf8").split("\n").slice(-12).join("\n") : "(no trace)"}`);
      throw error;
    }
  } finally {
    for (const release of releases) release();
    await app?.session.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

/// The app on a chat whose subagent works on a held request, with /fork's
/// question open on the row below the newest prompt (D119). With
/// `holdReport`, the turn the subagent's report opens runs until
/// `releaseReport`.
async function openForkQuestionOverWorkingSubagent(prefix: string, holdReport: boolean) {
  const fixture = createFixture(prefix);
  const typed = ["Stands delegate prompt."];
  let releaseChild = () => {};
  let releaseReport = () => {};
  let childHeld = false;
  let reportStarted = false;
  const gateway = startDynamicFakeGateway((body) => {
    if (isAppChildRequest(body, typed)) {
      childHeld = true;
      return new Promise<Response>((resolve) => {
        releaseChild = () => resolve(fakeGatewayFinalText("STANDS_CHILD_DONE"));
      });
    }
    if (isReportTurn(body)) {
      reportStarted = true;
      if (!holdReport) return fakeGatewayFinalText("STANDS_REPORT_READ");
      return new Promise<Response>((resolve) => {
        releaseReport = () => resolve(fakeGatewayFinalText("STANDS_REPORT_READ"));
      });
    }
    if (body.includes("stands-delegate")) return fakeGatewayFinalText("STANDS_PARENT_SENT");
    if (body.includes("Stands delegate prompt.")) {
      return fakeGatewayToolCall("stands-delegate", "subagent", { request: { action: "message", agent: "worker", message: "Work on STANDS_TASK." } });
    }
    return fakeGatewayFinalText("UNEXPECTED_REQUEST");
  }, { classifierDecision: "clear" });
  const app = await startApp(fixture, gateway, [], true, { FX_PERMISSION_MODE: "full-access" });
  await app.session.sendText("Stands delegate prompt.");
  await scrollbackContains(app.session, "STANDS_PARENT_SENT");
  await app.session.waitForPane(turnSettled, TIMEOUT);
  await app.session.waitForPane(() => childHeld, TIMEOUT);
  await app.session.waitForStableComposer();
  await app.session.sendText("/fork");
  await app.session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
  await app.session.sendKeys("Enter");
  await app.session.waitForPane((pane) => FORK_QUESTION.test(pane), TIMEOUT);
  return {
    fixture,
    gateway,
    app,
    source: rootSessionIds(fixture.home)[0]!,
    releaseChild: () => releaseChild(),
    releaseReport: () => releaseReport(),
    reportStarted: () => reportStarted,
  };
}

test.skipIf(!tmuxAvailable())("/fork's subagent question on the row below the newest prompt closes when a turn starts, so Esc then closes the menu (D119)", async () => {
  const run = await openForkQuestionOverWorkingSubagent("fx-v2-app-fork-question-turn-", true);
  try {
    // The subagent finishes, and its report opens a turn in the chat.
    run.releaseChild();
    await run.app.session.waitForPane(() => run.reportStarted(), TIMEOUT);
    // Esc answers the question; the turn runs, so the fork waits and the
    // question closes, leaving the rows.
    await run.app.session.sendKeys("Escape");
    const waited = await run.app.session.waitForPane((pane) => pane.includes("/fork is available once the current turn finishes") && !FORK_QUESTION.test(pane), TIMEOUT);
    expect(waited).toContain("enter fork");
    await run.app.session.sendKeys("Escape");
    await run.app.session.waitForPane((pane) => !pane.includes("enter fork"), TIMEOUT);
    run.releaseReport();
    await run.app.session.waitForReplyAndTurnEnd("STANDS_REPORT_READ", TIMEOUT);
    expect(rootSessionIds(run.fixture.home)).toEqual([run.source]);
    await quitApp(run.app);
  } finally {
    run.releaseChild();
    run.releaseReport();
    await run.app.session.kill();
    run.gateway.stop();
    rmSync(run.fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test.skipIf(!tmuxAvailable())("/fork's row below the newest prompt forks the chat as it stood when Enter asked about its subagents, not as it grew while the question waited (D119)", async () => {
  const run = await openForkQuestionOverWorkingSubagent("fx-v2-app-fork-question-grows-", false);
  try {
    // While the question waits, the subagent finishes and its report's turn
    // runs and ends in the source.
    run.releaseChild();
    await waitForCommits(run.fixture, run.source, 2, TIMEOUT);
    await run.app.session.sendKeys("y");
    await run.app.session.waitForPane((pane) => pane.includes("session forked") && hasEmptyComposer(pane), TIMEOUT);
    const fork = rootSessionIds(run.fixture.home).find((id) => id !== run.source)!;
    // The fork holds the one turn there was when Enter asked, and its copy
    // of the subagent is registered as that point showed it: still working,
    // so cancelled where the copy ends.
    expect(logLines(run.fixture.home, fork).filter((line) => line.kind === "turn_committed")).toHaveLength(1);
    expect(ownChildLines(run.fixture.home, fork).filter((line) => line.kind === "child_finished").map((line) => line.outcome)).toEqual(["cancelled"]);
    await quitApp(run.app);
    for (const id of savedSessionIds(run.fixture.home)) expectWholeLog(run.fixture, id);
  } finally {
    run.releaseChild();
    await run.app.session.kill();
    run.gateway.stop();
    rmSync(run.fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

/// Starts the app on a session whose subagent's request never answers, for
/// `switchAway` to leave while the subagent still works. `after` is typed in
/// the session the switch opens, and its answer shows the app still runs.
async function switchAwayFromBusyChild(prefix: string, setup: string[], switchAway: (session: TmuxSession) => Promise<void>) {
  const fixture = createFixture(prefix);
  const after = "Busy sibling prompt after the switch.";
  const typed = [...setup, "Busy sibling prompt delegate.", after];
  const releases: Array<() => void> = [];
  let childHeld = false;
  const gateway = startDynamicFakeGateway((body) => {
    if (isAppChildRequest(body, typed)) {
      childHeld = true;
      return new Promise<Response>((resolve) => releases.push(() => resolve(fakeGatewayFinalText("BUSY_CHILD_DONE"))));
    }
    if (isReportTurn(body)) return fakeGatewayFinalText("BUSY_PARENT_REPORTED");
    if (body.includes(after)) return fakeGatewayFinalText("BUSY_AFTER_SWITCH");
    if (body.includes("busy-sibling-delegate")) return fakeGatewayFinalText("BUSY_SIBLING_SENT");
    if (body.includes("Busy sibling prompt delegate.")) {
      return fakeGatewayToolCall("busy-sibling-delegate", "subagent", { request: { action: "message", agent: "sleeper", message: "Keep working on BUSY_TASK." } });
    }
    return fakeGatewayFinalText("BUSY_SETUP_ANSWER");
  }, { classifierDecision: "clear" });
  let app: { session: TmuxSession; stderrPath: string } | undefined;
  try {
    app = await startApp(fixture, gateway, [], true, { FX_PERMISSION_MODE: "full-access" });
    for (const line of setup) {
      await app.session.sendText(line);
      await app.session.waitForStableComposer();
    }
    await app.session.sendText("Busy sibling prompt delegate.");
    await scrollbackContains(app.session, "BUSY_SIBLING_SENT");
    await app.session.waitForPane(turnSettled, TIMEOUT);
    await app.session.waitForPane(() => childHeld, TIMEOUT);
    await app.session.waitForStableComposer();
    await switchAway(app.session);
    await app.session.sendKeys("C-u");
    await app.session.sendText(after);
    try {
      await scrollbackContains(app.session, "BUSY_AFTER_SWITCH");
    } catch (error) {
      console.log(`<timeout> the switch never finished while the subagent worked; screen:\n${await app.session.capturePane()}`);
      throw error;
    }
  } finally {
    for (const release of releases) release();
    await app?.session.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}

test.skipIf(!tmuxAvailable())("/new starts a fresh session while a subagent of the old one is still working", async () => {
  await switchAwayFromBusyChild("fx-v2-app-new-busy-child-", ["Busy sibling prompt one."], async (session) => {
    await session.sendText("/new");
  });
}, TIMEOUT * 4);

test.skipIf(!tmuxAvailable())("/resume opens another session while a subagent of the current one is still working", async () => {
  await switchAwayFromBusyChild("fx-v2-app-resume-busy-child-", ["Busy sibling prompt one.", "/rename Busy resume target", "/new"], async (session) => {
    await session.sendText("/resume");
    await session.waitForPane((pane) => pane.includes("Busy resume target") && pane.includes("enter resume"), TIMEOUT);
    await session.sendLiteralText("Busy resume");
    await session.waitForPane((pane) => pane.includes("Busy resume target"), TIMEOUT);
    await session.sendKeys("Enter");
  });
}, TIMEOUT * 4);

/// The newest shell session id a request body names, from the shell tool's
/// result of a command that was still running.
function lastShellSessionId(body: string) {
  return body.match(/shell-\d+/g)?.at(-1);
}

function processRunning(pattern: string) {
  // pgrep exits 1 for no match; any other failure throws.
  return answeredToolRun(Bun.spawnSync(["pgrep", "-f", pattern], { timeout: 10_000 }), `pgrep -f ${pattern}`).exitCode === 0;
}

test.skipIf(!tmuxAvailable())("/fork stops a subagent waiting on a long shell command and ends that command", async () => {
  const fixture = createFixture("fx-v2-app-fork-shell-child-");
  const command = "sleep 613";
  const typed = ["Fork shell prompt one.", "Fork shell prompt two."];
  let interactSent = false;
  const gateway = startDynamicFakeGateway((body) => {
    if (isAppChildRequest(body, typed)) {
      if (body.includes("child-interact")) return fakeGatewayFinalText("SHELL_CHILD_DONE");
      const session = body.includes("child-run") ? lastShellSessionId(body) : undefined;
      if (session) {
        interactSent = true;
        return fakeGatewayToolCall("child-interact", "shell", { request: { action: "interact", session_id: session, yield_time_ms: 300_000 } });
      }
      return fakeShellRun("child-run", command, { yield_time_ms: 500 });
    }
    if (isReportTurn(body)) return fakeGatewayFinalText("SHELL_PARENT_REPORTED");
    if (body.includes("shell-delegate")) return fakeGatewayFinalText("SHELL_PARENT_SENT");
    if (body.includes("Fork shell prompt two.")) {
      return fakeGatewayToolCall("shell-delegate", "subagent", { request: { action: "message", agent: "waiter", message: "Run the long command and wait for it." } });
    }
    if (body.includes("Fork shell prompt one.")) return fakeGatewayFinalText("SHELL_ONE");
    return fakeGatewayFinalText("UNEXPECTED_REQUEST");
  }, { classifierDecision: "clear" });
  let app: { session: TmuxSession; stderrPath: string } | undefined;
  try {
    app = await startApp(fixture, gateway, [], true, { FX_PERMISSION_MODE: "full-access" });
    await app.session.sendText("Fork shell prompt one.");
    await app.session.waitForReplyAndTurnEnd("SHELL_ONE", TIMEOUT);
    await app.session.waitForStableComposer();
    await app.session.sendText("Fork shell prompt two.");
    await scrollbackContains(app.session, "SHELL_PARENT_SENT");
    await app.session.waitForPane(turnSettled, TIMEOUT);
    await app.session.waitForPane(() => interactSent && processRunning(command), TIMEOUT);
    // Paces the switch so the interact call is inside its wait.
    await Bun.sleep(1000);
    await app.session.waitForStableComposer();
    const source = rootSessionIds(fixture.home)[0]!;

    await app.session.sendText("/fork");
    await app.session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
    await selectForkPrompt(app.session, "Fork shell prompt two.");
    expect(composerHolds(await app.session.capturePane(), "Fork shell prompt two.")).toBe(false);
    const started = Date.now();
    await app.session.sendKeys("Enter");
    try {
      await app.session.waitForPane((pane) => {
        const lines = pane.split("\n");
        const label = lines.lastIndexOf(FORK_RESUME_LABEL);
        return label >= 0 && lines[label + 1] === `fx --resume ${source}` && composerHolds(pane, "Fork shell prompt two.");
      }, 10_000);
    } catch (error) {
      console.log(`<timeout> the fork did not switch within 10 s while the subagent waited on its shell; screen:\n${await app.session.capturePane()}`);
      throw error;
    }
    console.log(`METRIC switch_ms=${Date.now() - started}`);
    await app.session.waitForPane(() => !processRunning(command), 10_000);
  } finally {
    await app?.session.kill();
    Bun.spawnSync(["pkill", "-f", command]);
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test.skipIf(!tmuxAvailable())("a fork that stopped a working subagent leaves its source closed, resumable, and with no report turn", async () => {
  const fixture = createFixture("fx-v2-app-fork-stopped-child-");
  const typed = ["Fork stop prompt one.", "Fork stop prompt two.", "Back in the stopped source."];
  const releases: Array<() => void> = [];
  let childHeld = false;
  let reportTurns = 0;
  const gateway = startDynamicFakeGateway((body) => {
    if (isAppChildRequest(body, typed)) {
      childHeld = true;
      return new Promise<Response>((resolve) => releases.push(() => resolve(fakeGatewayFinalText("STOP_CHILD_DONE"))));
    }
    if (isReportTurn(body)) {
      reportTurns += 1;
      return fakeGatewayFinalText("STOP_PARENT_REPORTED");
    }
    if (body.includes("Back in the stopped source.")) return fakeGatewayFinalText("STOP_SOURCE_ANSWER");
    if (body.includes("stop-delegate")) return fakeGatewayFinalText("STOP_PARENT_SENT");
    if (body.includes("Fork stop prompt two.")) {
      return fakeGatewayToolCall("stop-delegate", "subagent", { request: { action: "message", agent: "sleeper", message: "Keep working on STOP_TASK." } });
    }
    if (body.includes("Fork stop prompt one.")) return fakeGatewayFinalText("STOP_ONE");
    return fakeGatewayFinalText("UNEXPECTED_REQUEST");
  }, { classifierDecision: "clear" });
  let app: { session: TmuxSession; stderrPath: string } | undefined;
  try {
    app = await startApp(fixture, gateway, [], true, { FX_PERMISSION_MODE: "full-access" });
    await app.session.sendText("Fork stop prompt one.");
    await app.session.waitForReplyAndTurnEnd("STOP_ONE", TIMEOUT);
    await app.session.waitForStableComposer();
    await app.session.sendText("Fork stop prompt two.");
    await scrollbackContains(app.session, "STOP_PARENT_SENT");
    await app.session.waitForPane(turnSettled, TIMEOUT);
    await app.session.waitForPane(() => childHeld, TIMEOUT);
    await app.session.waitForStableComposer();
    const source = rootSessionIds(fixture.home)[0]!;

    await app.session.sendText("/fork");
    await app.session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
    await selectForkPrompt(app.session, "Fork stop prompt two.");
    await app.session.sendKeys("Enter");
    try {
      await waitForForkNotice(app.session, source, "Fork stop prompt two.");
    } catch (error) {
      console.log(`<timeout> the fork never switched while the subagent worked; screen:\n${await app.session.capturePane()}`);
      throw error;
    }
    // The fork put the prompt back in the input box.
    await app.session.sendKeys("C-u");
    await quitApp(app);
    app = undefined;

    // The stopped work ends cancelled, and the source ends with its close.
    const finishes = childLines(fixture.home, source).filter((line) => line.kind === "child_finished");
    expect(finishes.map((line) => line.outcome)).toEqual(["cancelled"]);
    expect(logLines(fixture.home, source).at(-1)!.kind).toBe("closed");

    // The source resumes, answers, and starts no report turn.
    app = await startApp(fixture, gateway, ["--resume", source]);
    expect(await scrollbackContains(app.session, "STOP_PARENT_SENT")).toContain("STOP_PARENT_SENT");
    await app.session.sendText("Back in the stopped source.");
    await scrollbackContains(app.session, "STOP_SOURCE_ANSWER");
    await app.session.waitForPane(turnSettled, TIMEOUT);
    await app.session.waitForStableComposer();
    await quitApp(app);
    app = undefined;
    expect(reportTurns).toBe(0);
  } finally {
    for (const release of releases) release();
    await app?.session.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 6);

/// The newest message of a request.
function lastMessage(body: string): any {
  return (JSON.parse(body).prompt ?? []).at(-1);
}

/// The call a request answers, when its newest message is a tool result.
function answeredCall(body: string): string | undefined {
  const last = lastMessage(body);
  if (last?.role !== "tool") return undefined;
  return (last.content ?? []).find((part: any) => part.type === "tool-result")?.toolCallId;
}

/** `text` without the runtime context updates fx adds to the end of a user
 * message, such as main's list of subagents, which quotes each one's task. */
function withoutContextUpdates(text: string): string {
  return text.replace(/\s*<fx-context-update>[\s\S]*?<\/fx-context-update>/g, "");
}

/// The text of a request's newest user message, without the runtime context
/// updates fx adds.
function latestUserText(body: string): string {
  const latest = (JSON.parse(body).prompt ?? []).filter((item: any) => item.role === "user").at(-1)?.content ?? "";
  return withoutContextUpdates(typeof latest === "string" ? latest : JSON.stringify(latest));
}

function delegate(call: string, agent: string, message: string) {
  return fakeGatewayToolCall(call, "subagent", { request: { action: "message", agent, message } });
}

/// The fork menu's selected row, the first line of the selected prompt.
async function forkMenuSelected(session: TmuxSession) {
  const lines = (await session.capturePaneEscapes()).split("\n");
  const plain = lines.map((line) => line.replace(/\x1b\[[0-9;]*m/g, ""));
  const composer = plain.findLastIndex(isComposerLine);
  for (let index = composer + 1; index < lines.length; index += 1) {
    const trimmed = plain[index]!.trim();
    if (!lines[index]!.includes("\x1b[1m") || /^Fork(\s|$)/.test(trimmed)) continue;
    return trimmed.replace(/^\d+\s+/, "");
  }
  return "";
}

/// Moves the fork menu up to the prompt that starts with `prefix`.
async function selectForkPrompt(session: TmuxSession, prefix: string) {
  for (let moves = 0; moves < 30; moves += 1) {
    const selected = await forkMenuSelected(session);
    if (selected.startsWith(prefix)) return;
    await session.sendKeys("Up");
    const deadline = Date.now() + 5_000;
    while (Date.now() < deadline && (await forkMenuSelected(session)) === selected) await Bun.sleep(25);
  }
  throw new Error(`the fork menu never selected ${prefix}`);
}

const FORK_QUESTION = /Bring (\d+) subagents? into the fork\?/;
const FORK_QUESTION_HINT = "enter yes     n or esc no";

/// The child lines a session wrote itself: a fork's copied lines name its
/// source's children.
function ownChildLines(home: string, id: string) {
  const lines = logLines(home, id) as any[];
  const after = lines[0]?.forked_from?.seq ?? 0;
  return childLines(home, id).filter((line) => line.seq > after);
}

/// Each saved session's log bytes, by id.
function logBytes(fixture: Fixture) {
  return new Map(savedSessionIds(fixture.home).map((id) => [id, readFileSync(join(storeRoot(fixture.home), id, "log.jsonl"))]));
}

test.skipIf(!tmuxAvailable())("a switch stops only a working subagent's task: back in its chat it is listed and takes new work with its old history", async () => {
  const fixture = createFixture("fx-v2-app-switch-keeps-child-");
  const typed = ["Keep prompt one.", "Keep prompt two.", "Keep prompt fresh.", "Keep prompt three."];
  const releases: Array<() => void> = [];
  const childBodies: string[] = [];
  let held = false;
  let reports = 0;
  // The third work answers only once its turn has its final reply, so its
  // report never joins that turn (see startChatWithSubagents).
  let thirdDone = false;
  const afterThird: (() => void)[] = [];
  const gateway = startDynamicFakeGateway((body) => {
    if (isAppChildRequest(body, typed)) {
      childBodies.push(body);
      const latest = latestUserText(body);
      if (latest.includes("KEEPER_SECOND")) {
        held = true;
        return new Promise<Response>((resolve) => releases.push(() => resolve(fakeGatewayFinalText("KEEPER_SECOND_DONE"))));
      }
      if (latest.includes("KEEPER_THIRD")) {
        if (thirdDone) return fakeGatewayFinalText("KEEPER_THIRD_DONE");
        return new Promise<Response>((resolve) => afterThird.push(() => resolve(fakeGatewayFinalText("KEEPER_THIRD_DONE"))));
      }
      return fakeGatewayFinalText("KEEPER_FIRST_DONE");
    }
    if (isReportTurn(body)) {
      reports += 1;
      return fakeGatewayFinalText(`KEEP_REPORT_${reports}`);
    }
    const answered = answeredCall(body);
    if (answered === "keep-one") return fakeGatewayFinalText("KEEP_PARENT_ONE");
    if (answered === "keep-two") return fakeGatewayFinalText("KEEP_PARENT_TWO");
    if (answered === "keep-three") {
      thirdDone = true;
      queueMicrotask(() => afterThird.splice(0).forEach((release) => release()));
      return fakeGatewayFinalText("KEEP_PARENT_THREE");
    }
    const latest = latestUserText(body);
    if (latest.includes("Keep prompt one.")) return delegate("keep-one", "keeper", "Work on KEEPER_FIRST.");
    if (latest.includes("Keep prompt two.")) return delegate("keep-two", "keeper", "Work on KEEPER_SECOND.");
    if (latest.includes("Keep prompt three.")) return delegate("keep-three", "keeper", "Work on KEEPER_THIRD.");
    if (latest.includes("Keep prompt fresh.")) return fakeGatewayFinalText("KEEP_FRESH");
    return fakeGatewayFinalText("UNEXPECTED_REQUEST");
  }, { classifierDecision: "clear" });
  let app: { session: TmuxSession; stderrPath: string } | undefined;
  try {
    app = await startApp(fixture, gateway, [], true, { FX_PERMISSION_MODE: "full-access" });
    await app.session.sendText("Keep prompt one.");
    await scrollbackContains(app.session, "KEEP_REPORT_1");
    await app.session.waitForPane(turnSettled, TIMEOUT);
    await app.session.waitForStableComposer();
    await app.session.sendText("Keep prompt two.");
    await scrollbackContains(app.session, "KEEP_PARENT_TWO");
    await app.session.waitForPane(turnSettled, TIMEOUT);
    await app.session.waitForPane(() => held, TIMEOUT);
    await app.session.waitForStableComposer();
    const source = rootSessionIds(fixture.home)[0]!;

    await app.session.sendText("/new");
    await app.session.waitForStableComposer();
    await app.session.sendText("Keep prompt fresh.");
    try {
      await scrollbackContains(app.session, "KEEP_FRESH");
    } catch (error) {
      console.log(`<timeout> /new never finished while the subagent worked; screen:\n${await app.session.capturePane()}`);
      throw error;
    }
    await app.session.waitForPane(turnSettled, TIMEOUT);
    await app.session.waitForStableComposer();
    await quitApp(app);
    app = undefined;
    // Only the running task stopped.
    expect(childLines(fixture.home, source).filter((line) => line.kind === "child_finished").map((line) => line.outcome)).toEqual(["ok", "cancelled"]);

    app = await startApp(fixture, gateway, ["--resume", source]);
    await scrollbackContains(app.session, "KEEP_PARENT_TWO");
    await app.session.sendText("/agents");
    await app.session.waitForPane((pane) => pane.includes("keeper"), TIMEOUT);
    await app.session.sendKeys("Escape");
    await app.session.waitForStableComposer();
    const before = reports;
    await app.session.sendText("Keep prompt three.");
    await scrollbackContains(app.session, "KEEP_PARENT_THREE");
    // The same subagent took the new work, with its old history. Its request
    // can come after the parent's reply.
    await app.session.waitForPane(() => childBodies.some((body) => body.includes("KEEPER_THIRD")), TIMEOUT);
    expect(childBodies.find((body) => body.includes("KEEPER_THIRD"))).toContain("KEEPER_FIRST_DONE");
    expect(new Set(childLines(fixture.home, source).map((line) => line.child)).size).toBe(1);
    await scrollbackContains(app.session, `KEEP_REPORT_${before + 1}`);
    await app.session.waitForPane(turnSettled, TIMEOUT);
    await app.session.waitForStableComposer();
    await quitApp(app);
    app = undefined;
  } finally {
    for (const release of releases) release();
    await app?.session.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 6);

/// A chat with subagent `helper` made in its first turn and `late` made in its
/// third, each with finished work, and a plain fourth prompt last.
async function startChatWithSubagents(prefix: string) {
  const fixture = createFixture(prefix);
  const typed = ["Copy prompt one.", "Copy prompt two.", "Copy prompt three.", "Copy prompt four.", "Use the helper in the fork."];
  const childBodies: string[] = [];
  let reports = 0;
  // A report that reaches the third turn while it still runs joins that
  // turn's next request, which then reads as a report turn. So the third
  // turn's subagents answer only once that turn has its final reply.
  let thirdDone = false;
  const afterThird: (() => void)[] = [];
  const afterThirdTurn = (text: string) =>
    thirdDone ? fakeGatewayFinalText(text) : new Promise<Response>((resolve) => afterThird.push(() => resolve(fakeGatewayFinalText(text))));
  const gateway = startDynamicFakeGateway((body) => {
    if (isAppChildRequest(body, typed)) {
      childBodies.push(body);
      const latest = latestUserText(body);
      if (latest.includes("HELPER_FORK")) return fakeGatewayFinalText("HELPER_FORK_DONE");
      if (latest.includes("HELPER_THREE")) return afterThirdTurn("HELPER_THREE_DONE");
      if (latest.includes("LATE_TASK")) return afterThirdTurn("LATE_DONE");
      return fakeGatewayFinalText("HELPER_ONE_DONE");
    }
    if (isReportTurn(body)) {
      reports += 1;
      return fakeGatewayFinalText(`COPY_REPORT_${reports}`);
    }
    const answered = answeredCall(body);
    if (answered === "copy-one") return fakeGatewayFinalText("COPY_PARENT_ONE");
    if (answered === "copy-three") return delegate("copy-late", "late", "Work on LATE_TASK.");
    if (answered === "copy-late") {
      thirdDone = true;
      queueMicrotask(() => afterThird.splice(0).forEach((release) => release()));
      return fakeGatewayFinalText("COPY_PARENT_THREE");
    }
    if (answered === "copy-fork") return fakeGatewayFinalText("COPY_PARENT_FORK");
    const latest = latestUserText(body);
    if (latest.includes("Copy prompt one.")) return delegate("copy-one", "helper", "Work on HELPER_ONE.");
    if (latest.includes("Copy prompt two.")) return fakeGatewayFinalText("COPY_PARENT_TWO");
    if (latest.includes("Copy prompt three.")) return delegate("copy-three", "helper", "Work on HELPER_THREE.");
    if (latest.includes("Copy prompt four.")) return fakeGatewayFinalText("COPY_PARENT_FOUR");
    if (latest.includes("Use the helper in the fork.")) return delegate("copy-fork", "helper", "Work on HELPER_FORK.");
    return fakeGatewayFinalText("UNEXPECTED_REQUEST");
  }, { classifierDecision: "clear" });
  const app = await startApp(fixture, gateway, [], true, { FX_PERMISSION_MODE: "full-access" });
  await app.session.sendText("Copy prompt one.");
  await scrollbackContains(app.session, "COPY_REPORT_1");
  await app.session.waitForPane(turnSettled, TIMEOUT);
  await app.session.waitForStableComposer();
  await app.session.sendText("Copy prompt two.");
  await scrollbackContains(app.session, "COPY_PARENT_TWO");
  await app.session.waitForPane(turnSettled, TIMEOUT);
  await app.session.waitForStableComposer();
  await app.session.sendText("Copy prompt three.");
  await scrollbackContains(app.session, "COPY_PARENT_THREE");
  await app.session.waitForPane(turnSettled, TIMEOUT);
  const source = rootSessionIds(fixture.home)[0]!;
  // Reports of work that ends together share one turn, so wait for the work.
  await app.session.waitForPane(() => childLines(fixture.home, source).filter((line) => line.kind === "child_finished").length >= 3, TIMEOUT);
  for (let seen = -1; seen !== reports; ) {
    seen = reports;
    await scrollbackContains(app.session, `COPY_REPORT_${seen}`);
    await app.session.waitForPane(turnSettled, TIMEOUT);
    await app.session.waitForStableComposer();
  }
  await app.session.sendText("Copy prompt four.");
  await scrollbackContains(app.session, "COPY_PARENT_FOUR");
  await app.session.waitForPane(turnSettled, TIMEOUT);
  await app.session.waitForStableComposer();
  return { fixture, gateway, app, source, childBodies };
}

test.skipIf(!tmuxAvailable())("/fork asks once and copies the subagents made before the fork point, with their history up to it", async () => {
  const { fixture, gateway, app, source, childBodies } = await startChatWithSubagents("fx-v2-app-fork-copies-");
  let open: { session: TmuxSession; stderrPath: string } | undefined = app;
  try {
    const sourceChildren = childLines(fixture.home, source).filter((line) => line.kind === "child_spawned").map((line) => line.child);
    const helper = sourceChildren[0]!;
    const before = logBytes(fixture);

    await app.session.sendText("/fork");
    await app.session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
    await selectForkPrompt(app.session, "Copy prompt three.");
    await app.session.sendKeys("Enter");
    // Only helper existed before that prompt.
    const asked = await app.session.waitForPane((pane) => FORK_QUESTION.test(pane) && pane.includes(FORK_QUESTION_HINT), TIMEOUT);
    expect(asked.match(FORK_QUESTION)![1]).toBe("1");
    expect(asked).toContain("Bring 1 subagent into the fork?");
    await app.session.sendKeys("Enter");
    await waitForForkNotice(app.session, source, "Copy prompt three.");

    const fork = rootSessionIds(fixture.home).find((id) => id !== source)!;
    const copies = ownChildLines(fixture.home, fork).filter((line) => line.kind === "child_spawned").map((line) => line.child);
    expect(copies).toHaveLength(1);
    const copy = copies[0]!;
    expect(copy).not.toBe(helper);
    const copyLog = logLines(fixture.home, copy) as any[];
    expect(copyLog[0].role).toBe("child");
    expect(copyLog[0].parent).toBe(fork);
    expect(copyLog[0].forked_from.id).toBe(helper);
    // The copy keeps what its source is for, which the agent list shows.
    const sourcePurpose = childLines(fixture.home, source).find((line) => line.kind === "child_spawned" && line.child === helper)?.data.purpose;
    expect(typeof sourcePurpose).toBe("string");
    expect(ownChildLines(fixture.home, fork).find((line) => line.kind === "child_spawned")?.data.purpose).toBe(sourcePurpose);
    const copyText = readFileSync(join(storeRoot(fixture.home), copy, "log.jsonl"), "utf8");
    expect(copyText).toContain("HELPER_ONE_DONE");
    expect(copyText).not.toContain("HELPER_THREE_DONE");

    // The copy takes new work with its history up to the fork point.
    await app.session.sendKeys("C-u");
    await app.session.sendText("Use the helper in the fork.");
    await scrollbackContains(app.session, "COPY_PARENT_FORK");
    await app.session.waitForPane(turnSettled, TIMEOUT);
    // The copy's request can come after the parent's reply.
    await app.session.waitForPane(() => childBodies.some((body) => body.includes("HELPER_FORK")), TIMEOUT);
    const forkBody = childBodies.find((body) => body.includes("HELPER_FORK"))!;
    expect(forkBody).toContain("HELPER_ONE_DONE");
    expect(forkBody).not.toContain("HELPER_THREE_DONE");
    await app.session.waitForStableComposer();
    await quitApp(app);
    open = undefined;

    // The source and its subagents kept every line they had.
    for (const [id, bytes] of before) {
      const after = readFileSync(join(storeRoot(fixture.home), id, "log.jsonl"));
      expect(after.subarray(0, bytes.length).equals(bytes)).toBe(true);
    }
    expect(childLines(fixture.home, source).filter((line) => line.kind === "child_spawned").map((line) => line.child)).toEqual(sourceChildren);
    for (const id of savedSessionIds(fixture.home)) expectWholeLog(fixture, id);
  } finally {
    await open?.session.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 6);

for (const [label, key] of [["n", "n"], ["Esc", "Escape"]] as const) {
  test.skipIf(!tmuxAvailable())(`/fork forks without the subagents when the answer is ${label}`, async () => {
    const { fixture, gateway, app, source } = await startChatWithSubagents(`fx-v2-app-fork-no-copies-${label.toLowerCase()}-`);
    let open: { session: TmuxSession; stderrPath: string } | undefined = app;
    try {
      const sessions = savedSessionIds(fixture.home).length;
      await app.session.sendText("/fork");
      await app.session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
      await selectForkPrompt(app.session, "Copy prompt four.");
      await app.session.sendKeys("Enter");
      // The newest prompt, the fourth, comes after both subagents were made.
      const asked = await app.session.waitForPane((pane) => FORK_QUESTION.test(pane), TIMEOUT);
      expect(asked.match(FORK_QUESTION)![1]).toBe("2");
      await app.session.sendKeys(key);
      await waitForForkNotice(app.session, source, "Copy prompt four.");
      const fork = rootSessionIds(fixture.home).find((id) => id !== source)!;
      expect(ownChildLines(fixture.home, fork)).toEqual([]);
      // Only the fork itself is new.
      expect(savedSessionIds(fixture.home)).toHaveLength(sessions + 1);
      await app.session.sendKeys("C-u");
      await quitApp(app);
      open = undefined;
    } finally {
      await open?.session.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 6);
}

// `/fork`'s question is a decision. A paste that starts over it and stalls
// stays open until its end marker, and an Esc byte it sends may be its own, so
// that Esc only closes the question and never forks.
test.skipIf(!tmuxAvailable())("an Esc while a paste over /fork's question is open closes the question and makes no fork", async () => {
  const { fixture, gateway, app, source } = await startChatWithSubagents("fx-v2-app-fork-paste-esc-");
  let open: { session: TmuxSession; stderrPath: string } | undefined = app;
  try {
    const sessions = savedSessionIds(fixture.home).length;
    await app.session.sendText("/fork");
    await app.session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
    await selectForkPrompt(app.session, "Copy prompt four.");
    await app.session.sendKeys("Enter");
    await app.session.waitForPane((pane) => FORK_QUESTION.test(pane), TIMEOUT);

    // A paste start and one byte, then nothing: the paste stalls open.
    await app.session.sendHexBytes(["1b", "5b", "32", "30", "30", "7e", "78"]);
    await app.session.waitForPane((pane) => pane.includes("A paste is still open"), TIMEOUT);
    // An Esc byte, which may be the paste's own.
    await app.session.sendHexBytes(["1b"]);
    // A fork would happen in the same step that closes the question, and
    // its notice would draw with it.
    const closed = await app.session.waitForPane((pane) => !FORK_QUESTION.test(pane), TIMEOUT);
    expect(closed).not.toContain(FORK_RESUME_LABEL);
    expect(savedSessionIds(fixture.home)).toHaveLength(sessions);
    expect(rootSessionIds(fixture.home)).toEqual([source]);
    // The paste's end marker ends the quarantine.
    await app.session.sendHexBytes(["1b", "5b", "32", "30", "31", "7e"]);
    await app.session.waitForStableComposer();
    expect(savedSessionIds(fixture.home)).toHaveLength(sessions);
    await quitApp(app);
    open = undefined;
  } finally {
    await open?.session.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 6);

test.skipIf(!tmuxAvailable())("/fork asks nothing when no subagent existed at the fork point", async () => {
  const { fixture, gateway, app, source } = await startChatWithSubagents("fx-v2-app-fork-before-children-");
  let open: { session: TmuxSession; stderrPath: string } | undefined = app;
  try {
    await app.session.sendText("/fork");
    await app.session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
    await selectForkPrompt(app.session, "Copy prompt one.");
    await app.session.sendKeys("Enter");
    const pane = await waitForForkNotice(app.session, source, "Copy prompt one.");
    expect(pane).not.toMatch(FORK_QUESTION);
    const fork = rootSessionIds(fixture.home).find((id) => id !== source)!;
    expect(ownChildLines(fixture.home, fork)).toEqual([]);
    await app.session.sendKeys("C-u");
    await quitApp(app);
    open = undefined;
  } finally {
    await open?.session.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 6);

test.skipIf(!tmuxAvailable())("a copy of a subagent whose turn runs across the fork point ends that turn there as cancelled", async () => {
  const fixture = createFixture("fx-v2-app-fork-mid-turn-");
  const typed = ["Long prompt one.", "Long prompt two."];
  const releases: Array<() => void> = [];
  let held = false;
  let resolveHeld!: () => void;
  const heldReady = new Promise<void>((resolve) => { resolveHeld = resolve; });
  const gateway = startDynamicFakeGateway((body) => {
    if (isAppChildRequest(body, typed)) {
      held = true;
      resolveHeld();
      return new Promise<Response>((resolve) => releases.push(() => resolve(fakeGatewayFinalText("LONG_CHILD_DONE"))));
    }
    if (isReportTurn(body)) return fakeGatewayFinalText("LONG_REPORT");
    // The first turn ends once runner's turn is open, so the fork point
    // falls inside it.
    if (answeredCall(body) === "long-one") {
      return heldReady.then(() => fakeGatewayFinalText("LONG_PARENT_ONE"));
    }
    const latest = latestUserText(body);
    if (latest.includes("Long prompt one.")) return delegate("long-one", "runner", "Work on LONG_TASK for a long time.");
    if (latest.includes("Long prompt two.")) return fakeGatewayFinalText("LONG_PARENT_TWO");
    return fakeGatewayFinalText("UNEXPECTED_REQUEST");
  }, { classifierDecision: "clear" });
  let app: { session: TmuxSession; stderrPath: string } | undefined;
  try {
    app = await startApp(fixture, gateway, [], true, { FX_PERMISSION_MODE: "full-access" });
    await app.session.sendText("Long prompt one.");
    await scrollbackContains(app.session, "LONG_PARENT_ONE");
    await app.session.waitForPane(turnSettled, TIMEOUT);
    await app.session.waitForPane(() => held, TIMEOUT);
    await app.session.waitForStableComposer();
    await app.session.sendText("Long prompt two.");
    await scrollbackContains(app.session, "LONG_PARENT_TWO");
    await app.session.waitForPane(turnSettled, TIMEOUT);
    await app.session.waitForStableComposer();
    const source = rootSessionIds(fixture.home)[0]!;
    const runner = childLines(fixture.home, source)[0].child;

    // The fork point ends the first turn, while runner's turn is open.
    await app.session.sendText("/fork");
    await app.session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
    await selectForkPrompt(app.session, "Long prompt two.");
    await app.session.sendKeys("Enter");
    await app.session.waitForPane((pane) => pane.includes("Bring 1 subagent into the fork?"), TIMEOUT);
    await app.session.sendKeys("y");
    await waitForForkNotice(app.session, source, "Long prompt two.");

    const fork = rootSessionIds(fixture.home).find((id) => id !== source)!;
    const copy = ownChildLines(fixture.home, fork).find((line) => line.kind === "child_spawned")!.child;
    const lines = logLines(fixture.home, copy) as any[];
    expect(lines[0].forked_from.id).toBe(runner);
    expect(JSON.stringify(lines)).toContain("LONG_TASK");
    // The copy's open turn ends where the fork point cut it, then the copy closes.
    expect(lines.slice(-2).map((line) => [line.kind, line.reason ?? null])).toEqual([["turn_interrupted", "cancel"], ["closed", null]]);
    expect(lines.filter((line) => line.kind === "turn_started")).toHaveLength(1);
    // The work the copy's turn had open ends in the fork as cancelled too.
    expect(ownChildLines(fixture.home, fork).map((line) => [line.kind, line.outcome ?? null])).toEqual([["child_spawned", null], ["child_finished", "cancelled"]]);
    await app.session.sendKeys("C-u");
    await quitApp(app);
    app = undefined;
    for (const id of savedSessionIds(fixture.home)) expectWholeLog(fixture, id);
  } finally {
    resolveHeld();
    for (const release of releases) release();
    await app?.session.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 6);

test.skipIf(!tmuxAvailable())("a fork of a fork asks again at the fork's first prompt and copies the copy with its history", async () => {
  const fixture = createFixture("fx-v2-app-fork-twice-");
  const typed = ["Twice prompt one.", "Twice prompt two.", "Twice prompt three.", "Use the helper twice."];
  const childBodies: string[] = [];
  let reports = 0;
  // A subagent answers only once the turn that sent it work has its final
  // reply, so its report never joins that turn.
  let sending = false;
  const held: (() => void)[] = [];
  const gateway = startDynamicFakeGateway((body) => {
    if (isAppChildRequest(body, typed)) {
      childBodies.push(body);
      const reply = latestUserText(body).includes("HELPER_AGAIN") ? "TWICE_HELPER_AGAIN" : "TWICE_HELPER_ONE";
      if (!sending) return fakeGatewayFinalText(reply);
      return new Promise<Response>((resolve) => held.push(() => resolve(fakeGatewayFinalText(reply))));
    }
    if (isReportTurn(body)) {
      reports += 1;
      return fakeGatewayFinalText(`TWICE_REPORT_${reports}`);
    }
    const answered = answeredCall(body);
    if (answered) {
      sending = false;
      queueMicrotask(() => held.splice(0).forEach((release) => release()));
      return fakeGatewayFinalText(answered === "twice-one" ? "TWICE_PARENT_ONE" : "TWICE_PARENT_AGAIN");
    }
    const latest = latestUserText(body);
    if (latest.includes("Twice prompt one.")) {
      sending = true;
      return delegate("twice-one", "helper", "Work on TWICE_ONE.");
    }
    if (latest.includes("Twice prompt two.")) return fakeGatewayFinalText("TWICE_PARENT_TWO");
    if (latest.includes("Twice prompt three.")) return fakeGatewayFinalText("TWICE_PARENT_THREE");
    if (latest.includes("Use the helper twice.")) {
      sending = true;
      return delegate("twice-again", "helper", "Work on HELPER_AGAIN.");
    }
    return fakeGatewayFinalText("UNEXPECTED_REQUEST");
  }, { classifierDecision: "clear" });
  let app: { session: TmuxSession; stderrPath: string } | undefined;
  try {
    app = await startApp(fixture, gateway, [], true, { FX_PERMISSION_MODE: "full-access" });
    await app.session.sendText("Twice prompt one.");
    await scrollbackContains(app.session, "TWICE_REPORT_1");
    await app.session.waitForStableComposer();
    await app.session.sendText("Twice prompt two.");
    await scrollbackContains(app.session, "TWICE_PARENT_TWO");
    await app.session.waitForPane(turnSettled, TIMEOUT);
    await app.session.waitForStableComposer();
    const source = rootSessionIds(fixture.home)[0]!;

    // The first fork brings helper.
    await app.session.sendText("/fork");
    await app.session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
    await selectForkPrompt(app.session, "Twice prompt two.");
    await app.session.sendKeys("Enter");
    await app.session.waitForPane((pane) => pane.includes("Bring 1 subagent into the fork?"), TIMEOUT);
    await app.session.sendKeys("Enter");
    await waitForForkNotice(app.session, source, "Twice prompt two.");
    const first = rootSessionIds(fixture.home).find((id) => id !== source)!;
    const firstCopy = ownChildLines(fixture.home, first).find((line) => line.kind === "child_spawned")!.child;
    await app.session.sendKeys("C-u");
    await app.session.sendText("Twice prompt three.");
    await scrollbackContains(app.session, "TWICE_PARENT_THREE");
    await app.session.waitForPane(turnSettled, TIMEOUT);
    await app.session.waitForStableComposer();

    // Forking the fork before its first own prompt falls in the history it
    // copied, where its copy of helper already stood.
    await app.session.sendText("/fork");
    await app.session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
    await selectForkPrompt(app.session, "Twice prompt three.");
    await app.session.sendKeys("Enter");
    await app.session.waitForPane((pane) => pane.includes("Bring 1 subagent into the fork?"), TIMEOUT);
    await app.session.sendKeys("Enter");
    await waitForForkNotice(app.session, first, "Twice prompt three.");
    const second = rootSessionIds(fixture.home).find((id) => id !== source && id !== first)!;
    const secondCopy = ownChildLines(fixture.home, second).find((line) => line.kind === "child_spawned")!.child;
    const lines = logLines(fixture.home, secondCopy) as any[];
    expect(lines[0].forked_from.id).toBe(firstCopy);
    expect(JSON.stringify(lines)).toContain("TWICE_HELPER_ONE");

    // The copy of the copy takes new work with helper's first answer in its history.
    await app.session.sendKeys("C-u");
    await app.session.sendText("Use the helper twice.");
    await scrollbackContains(app.session, "TWICE_PARENT_AGAIN");
    await app.session.waitForPane(() => childBodies.some((body) => body.includes("HELPER_AGAIN")), TIMEOUT);
    expect(childBodies.find((body) => body.includes("HELPER_AGAIN"))).toContain("TWICE_HELPER_ONE");
    await app.session.waitForPane(() => reports >= 2, TIMEOUT);
    await scrollbackContains(app.session, "TWICE_REPORT_2");
    await app.session.waitForStableComposer();
    await quitApp(app);
    app = undefined;
    for (const id of savedSessionIds(fixture.home)) expectWholeLog(fixture, id);
  } finally {
    held.splice(0).forEach((release) => release());
    await app?.session.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 6);

test.skipIf(!tmuxAvailable())("a fork of a long session ends with its notice and the source's resume command, in view", async () => {
  const fixture = createFixture("fx-v2-app-long-fork-");
  let longAnswer = "";
  const gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes("Long fork prompt two.")) return fakeGatewayFinalText("LONG_FORK_TWO");
    if (body.includes("Long fork prompt one.")) return fakeGatewayFinalText(longAnswer);
    return fakeGatewayFinalText("UNEXPECTED_REQUEST");
  });
  try {
    const app = await startApp(fixture, gateway, []);
    // The first answer is longer than the pane keeps in scrollback, so a
    // notice written above the replay would scroll out of reach.
    const lines = Array.from({ length: app.session.historyLimit() + 200 }, (_, index) => `LONG_FORK_LINE_${String(index + 1).padStart(5, "0")}`);
    const lastLine = lines.at(-1)!;
    longAnswer = ["```text", ...lines, "```"].join("\n");
    await app.session.sendText("Long fork prompt one.");
    await app.session.waitForReplyAndTurnEnd(lastLine, TIMEOUT);
    await app.session.waitForStableComposer();
    await app.session.sendText("Long fork prompt two.");
    await app.session.waitForReplyAndTurnEnd("LONG_FORK_TWO", TIMEOUT);
    await app.session.waitForStableComposer();
    const source = onlySessionId(fixture.home);

    await app.session.sendText("/fork");
    await app.session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
    await selectForkPrompt(app.session, "Long fork prompt two.");
    await app.session.sendKeys("Enter");
    // The notice and the command are on screen, not only in the scrollback.
    await waitForForkNotice(app.session, source, "Long fork prompt two.");
    expectForkNoticeAfterReplay((await app.session.captureFullScrollback()).split("\n"), lastLine, "Long fork prompt one. (fork)", source);
    await app.session.sendKeys("C-u");
    await quitApp(app);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

// ---------------------------------------------------------------------------
// ACP

/// A minimal ACP client: requests by id, every `session/update` kept,
/// permission requests allowed once.
class AcpRpc {
  private proc: ReturnType<typeof spawn>;
  private buffer = "";
  private nextId = 1;
  private pending = new Map<number, (msg: any) => void>();
  readonly updates: any[] = [];
  readonly exited: Promise<number | null>;

  constructor(fixture: Fixture, gateway: any, extraEnv: Record<string, string | undefined> = {}, limitBlocks?: number) {
    // With `limitBlocks`, under a file-size limit as `askWithSizeLimit` sets.
    const options = {
      cwd: fixture.workspace,
      env: plainEnv(fxChildEnv({ ...env(fixture, gateway), ...extraEnv })) as Record<string, string>,
      stdio: ["pipe", "pipe", "pipe"],
    } satisfies SpawnOptions;
    this.proc = limitBlocks === undefined
      ? spawnFx(["acp"], options)
      : spawn("/bin/sh", ["-c", `trap '' XFSZ; ulimit -f ${limitBlocks}; exec "$0" "$@"`, FX_BIN, "acp"], options);
    this.exited = new Promise((resolve) => this.proc.on("exit", (code) => resolve(code)));
    this.proc.stdout!.on("data", (chunk: Buffer) => {
      this.buffer += chunk.toString();
      let newline: number;
      while ((newline = this.buffer.indexOf("\n")) >= 0) {
        const line = this.buffer.slice(0, newline);
        this.buffer = this.buffer.slice(newline + 1);
        if (line.trim()) this.onMessage(JSON.parse(line));
      }
    });
  }

  static async start(fixture: Fixture, gateway: any, extraEnv: Record<string, string | undefined> = {}, limitBlocks?: number) {
    const client = new AcpRpc(fixture, gateway, extraEnv, limitBlocks);
    const initialized = await client.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    if (initialized.error) throw new Error(JSON.stringify(initialized.error));
    return client;
  }

  private onMessage(msg: any) {
    if (msg.method === "session/update") {
      this.updates.push(msg.params);
    } else if (msg.method !== undefined && msg.id !== undefined) {
      const result = msg.method === "session/request_permission" ? { outcome: { outcome: "selected", optionId: "allow_once" } } : {};
      this.proc.stdin!.write(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result }) + "\n");
    } else if (msg.id !== undefined && this.pending.has(msg.id)) {
      this.pending.get(msg.id)!(msg);
      this.pending.delete(msg.id);
    }
  }

  /// Resolves with the whole response, `error` included.
  request(method: string, params: object, timeoutMs = 20_000): Promise<any> {
    const id = this.nextId++;
    this.proc.stdin!.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(`${method} timed out`)), timeoutMs);
      this.pending.set(id, (msg) => {
        clearTimeout(timer);
        resolve(msg);
      });
    });
  }

  async ok(method: string, params: object) {
    const response = await this.request(method, params);
    if (response.error) throw new Error(`${method}: ${JSON.stringify(response.error)}`);
    return response.result;
  }

  /// Text of the updates of one kind, in order.
  texts(kind: "user_message_chunk" | "agent_message_chunk") {
    return this.updates.filter((u) => u.update?.sessionUpdate === kind).map((u) => u.update.content?.text ?? "");
  }

  async close() {
    this.proc.stdin!.end();
    const exited = await Promise.race([this.exited, Bun.sleep(10_000).then(() => "timeout")]);
    if (exited === "timeout") this.proc.kill("SIGKILL");
    return exited;
  }

  kill() {
    this.proc.kill("SIGKILL");
    return this.exited;
  }
}

function acpPrompt(text: string) {
  return { prompt: [{ type: "text", text }] };
}

test.skipIf(!tmuxAvailable())("[dev-experiment:workspace_capture] the app records the repository at each turn's start and end with experimental.workspace_capture", async () => {
  const fixture = createFixture("fx-v2-app-capture-");
  const head = makeCaptureRepository(fixture);
  enableWorkspaceCapture(fixture);
  const gateway = replyToLatest([["Capture this app turn.", "APP_CAPTURED"]]);
  const trace = join(fixture.root, "app-capture.trace.log");
  try {
    const app = await startApp(fixture, gateway, [], true, { FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "workspace" });
    await app.session.sendText("Capture this app turn.");
    await app.session.waitForText("APP_CAPTURED", TIMEOUT);
    const id = onlySessionId(fixture.home);
    await waitForLog(fixture, id, "turn_committed");
    await quitApp(app);
    expectTurnCaptures(fixture, id, head, 1);
    // The end capture ran on the agent's worker before the UI's commit,
    // which only wrote what was held.
    const text = readFileSync(trace, "utf8");
    const ended = text.match(/event=workspace_capture_end session=\S+ reached=\d+ thread=(\d+)/);
    const commit = text.match(/event=workspace_capture_commit session=\S+ held=(\w+) thread=(\d+)/);
    expect(ended).not.toBeNull();
    expect(commit).not.toBeNull();
    expect(commit![1]).toBe("true");
    expect(ended![1]).not.toBe(commit![2]);
    expect(text.indexOf("event=workspace_capture_end")).toBeLessThan(text.indexOf("event=workspace_capture_commit"));
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test.skipIf(!tmuxAvailable())("[dev-experiment:workspace_capture] the app keeps a turn's start capture when a follow-up is sent while it runs, with experimental.workspace_capture", async () => {
  const fixture = createFixture("fx-v2-app-capture-follow-up-");
  makeCaptureRepository(fixture);
  // Enough untracked files that the first capture takes a while.
  mkdirSync(join(fixture.workspace, "bulk"));
  for (let i = 0; i < 20_000; i += 1) writeFileSync(join(fixture.workspace, "bulk", `f${i}.txt`), `file ${i}\n`);
  enableWorkspaceCapture(fixture);
  const gateway = replyToLatest([
    ["Capture this slow turn.", "SLOW_TURN_DONE"],
    ["Follow-up during the capture.", "FOLLOW_UP_DONE"],
  ]);
  const trace = join(fixture.root, "app-capture-follow-up.trace.log");
  const traceText = () => (existsSync(trace) ? readFileSync(trace, "utf8") : "");
  try {
    const app = await startApp(fixture, gateway, [], true, { FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "workspace,worker" });
    await app.session.sendText("Capture this slow turn.");
    // The prompt is saved just before the start capture begins: the
    // follow-up reaches the worker while that capture runs, and steering
    // interrupts the model at once.
    const started = Date.now();
    let id: string | undefined;
    while (Date.now() - started < TIMEOUT) {
      const sessions = existsSync(storeRoot(fixture.home)) ? readdirSync(storeRoot(fixture.home)) : [];
      id = sessions.find((name) => {
        const log = join(storeRoot(fixture.home), name, "log.jsonl");
        return existsSync(log) && readFileSync(log, "utf8").includes('"type":"user"');
      });
      if (id !== undefined) break;
      await Bun.sleep(5);
    }
    expect(id).toBeDefined();
    await app.session.sendText("Follow-up during the capture.");
    await scrollbackContains(app.session, "FOLLOW_UP_DONE");
    // The follow-up's own turn commits too before the app quits: its start
    // capture runs beside its reply, and quitting cancels a capture that
    // is still running.
    await waitForCommits(fixture, id!, 2, TIMEOUT);
    await quitApp(app);
    // The follow-up was admitted while the start capture ran.
    const text = traceText();
    const admitted = text.indexOf("steering_admission");
    const startSaved = text.search(/event=workspace_capture session=\S+ phase=start /);
    expect(admitted).toBeGreaterThan(-1);
    expect(startSaved).toBeGreaterThan(admitted);
    expect(text).not.toContain("event=workspace_capture_cancelled");
    const records = workspaceCaptures(fixture, id!);
    expect(records.length).toBeGreaterThan(0);
    for (const record of records) expect(record.reason).not.toBe("cancelled");
    expect(records[0].phase).toBe("start");
    expect(records[0].commit).toMatch(/^[0-9a-f]{40}$/);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test.skipIf(!tmuxAvailable())("[dev-experiment:workspace_capture] the app gives each turn only its own workspace_capture items when two prompts end while the first answer is still drawn", async () => {
  const fixture = createFixture("fx-v2-app-capture-steer-");
  makeCaptureRepository(fixture);
  enableWorkspaceCapture(fixture);
  // A long first answer keeps the UI drawing after the worker took its end
  // capture. Each next prompt is sent as soon as the turn before begins its
  // end capture, so it reaches the worker before the UI commits that turn,
  // as steering or as an ordinary prompt by timing; both keep the ended
  // turn's captures for its late commit.
  const long = Array.from({ length: 30_000 }, (_, i) => `Line ${i} of a long answer drawn bit by bit.`).join("\n") + "\nFIRST_DRAWN";
  const prompts: [string, string][] = [
    ["First prompt while drawing.", long],
    ["Second prompt while drawing.", "SECOND_DRAWN"],
    ["Third prompt while drawing.", "THIRD_DRAWN"],
  ];
  const gateway = replyToLatest(prompts);
  const trace = join(fixture.root, "app-capture-steer.trace.log");
  const traceText = () => (existsSync(trace) ? readFileSync(trace, "utf8") : "");
  const ending = () => traceText().match(/event=workspace_capture_end /g)?.length ?? 0;
  try {
    const app = await startApp(fixture, gateway, [], true, { FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "workspace" });
    for (const [index, [prompt]] of prompts.entries()) {
      await app.session.sendText(prompt);
      const started = Date.now();
      while (ending() <= index && Date.now() - started < TIMEOUT) await Bun.sleep(5);
      expect(ending()).toBeGreaterThan(index);
    }
    const id = onlySessionId(fixture.home);
    await waitForCommits(fixture, id, 3, TIMEOUT * 2);
    await quitApp(app);
    // Every line, superseded turns included: the race can supersede the
    // turn an answer streamed into. fx has quit, so a torn last line is a bug.
    const text = readFileSync(join(storeRoot(fixture.home), id, "log.jsonl"), "utf8");
    const lines = parseEndedJsonlLines<LogLine & { turn?: number; data?: unknown }>(text);
    const committed = new Set(lines.filter((line) => line.kind === "turn_committed").map((line) => line.turn));
    expect(committed.size).toBe(3);
    // The prompts take their start and end captures in order, and each
    // capture's commit is unique, since it is a child of the one before.
    const traced = traceText().split("\n");
    const commitsOf = (phase: string) =>
      traced.map((line) => line.match(new RegExp(`event=workspace_capture session=\\S+ phase=${phase} .* commit=(\\w+)`))?.[1]).filter((commit) => commit !== undefined);
    const starts = commitsOf("start");
    const ends = commitsOf("end");
    expect(starts.length).toBe(3);
    expect(ends.length).toBe(3);
    expect(new Set([...starts, ...ends]).size).toBe(6);
    // The first turn may hold none only when the third began, by its start
    // capture, before the UI's first commit: the session keeps one ended
    // turn, so the third then drops the first's captures.
    const thirdStart = traced.findIndex((line) => line.includes(`commit=${starts[2]}`));
    const firstCommit = traced.findIndex((line) => line.includes("event=workspace_capture_commit"));
    const firstMayDrop = thirdStart < firstCommit;
    for (const [index, [prompt]] of prompts.entries()) {
      const user = lines.find((line) => line.kind === "item" && line.type === "user" && committed.has(line.turn) && JSON.stringify(line.data).includes(prompt));
      expect(user).toBeDefined();
      const records = lines
        .filter((line) => line.kind === "item" && line.type === "workspace_capture" && line.turn === user!.turn)
        .map((line) => (typeof line.data === "string" ? JSON.parse(line.data) : line.data));
      if (index === 0 && firstMayDrop && records.length === 0) continue;
      // Its own start and end, never another turn's.
      expect(records.map((record) => [record.phase, record.commit])).toEqual([
        ["start", starts[index]],
        ["end", ends[index]],
      ]);
    }
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test.skipIf(!tmuxAvailable())("[dev-experiment:workspace_capture] /fork gives the fork the source's workspace_capture refs without waiting for them", async () => {
  const fixture = createFixture("fx-v2-app-capture-fork-");
  makeCaptureRepository(fixture);
  enableWorkspaceCapture(fixture);
  const gateway = replyToLatest([
    ["Fork capture one.", "FORK_CAPTURE_ONE"],
    ["Fork capture two.", "FORK_CAPTURE_TWO"],
  ]);
  const trace = join(fixture.root, "app-capture-fork.trace.log");
  const traceText = () => (existsSync(trace) ? readFileSync(trace, "utf8") : "");
  try {
    const app = await startApp(fixture, gateway, [], true, { FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "workspace" });
    for (const [prompt, answer] of [["Fork capture one.", "FORK_CAPTURE_ONE"], ["Fork capture two.", "FORK_CAPTURE_TWO"]]) {
      await app.session.sendText(prompt!);
      await app.session.waitForText(answer!, TIMEOUT);
    }
    const source = onlySessionId(fixture.home);
    // The second turn's commit, not the first's: /fork waits for no turn.
    await waitForCommits(fixture, source, 2, TIMEOUT);
    await app.session.waitForStableComposer();
    await app.session.sendText("/fork");
    await app.session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
    await selectForkPrompt(app.session, "Fork capture two.");
    await app.session.sendKeys("Enter");
    await waitForForkNotice(app.session, source, "Fork capture two.");
    const fork = savedSessionIds(fixture.home).find((id) => id !== source)!;
    expect(fork).toBeDefined();
    const copiedLine = new RegExp(`event=workspace_capture_fork_refs from=${source} to=${fork} copied=(\\d+) existing=0 conflicting=0 failed_refs=0 failed_stores=0`);
    for (let attempt = 0; attempt < 200 && !copiedLine.test(traceText()); attempt += 1) await Bun.sleep(25);
    // The composer holds the forked prompt.
    await app.session.sendKeys("C-u");
    await quitApp(app);
    const copied = traceText().match(copiedLine);
    expect(copied).not.toBeNull();
    expect(Number(copied![1])).toBeGreaterThan(0);
    // The fork's ref names the same capture as the source's.
    const refs = fixtureGit(fixture, ["for-each-ref", "--format=%(objectname) %(refname)", "refs/fx/sessions/"], captureStore(fixture)).split("\n");
    expect(refs.length).toBe(2);
    expect(new Set(refs.map((line) => line.split(" ")[0])).size).toBe(1);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("[dev-experiment:workspace_capture] ACP records the repository at each turn's start and end with experimental.workspace_capture", async () => {
  const fixture = createFixture("fx-v2-acp-capture-");
  const head = makeCaptureRepository(fixture);
  enableWorkspaceCapture(fixture);
  const gateway = replyToLatest([
    ["First captured ACP question.", "ACP_CAPTURED_ONE"],
    ["Second captured ACP question.", "ACP_CAPTURED_TWO"],
  ]);
  let client: AcpRpc | undefined;
  try {
    client = await AcpRpc.start(fixture, gateway);
    const id = (await client.ok("session/new", { cwd: fixture.workspace, mcpServers: [] })).sessionId;
    expect((await client.ok("session/prompt", { sessionId: id, ...acpPrompt("First captured ACP question.") })).stopReason).toBe("end_turn");
    expect((await client.ok("session/prompt", { sessionId: id, ...acpPrompt("Second captured ACP question.") })).stopReason).toBe("end_turn");
    expect(await client.close()).toBe(0);
    client = undefined;
    expectTurnCaptures(fixture, id, head, 2);
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("ACP keeps a session once prompted, lists it, and loads every turn after a restart", async () => {
  const fixture = createFixture("fx-v2-acp-");
  const gateway = replyToLatest([
    ["First ACP question.", "ACP_ONE"],
    ["Second ACP question.", "ACP_TWO"],
    ["Third ACP question.", "ACP_THREE"],
  ]);
  let client: AcpRpc | undefined;
  try {
    client = await AcpRpc.start(fixture, gateway);
    // Never prompted, so never written (D24).
    const unused = (await client.ok("session/new", { cwd: fixture.workspace, mcpServers: [] })).sessionId;
    const id = (await client.ok("session/new", { cwd: fixture.workspace, mcpServers: [] })).sessionId;
    expect(id).not.toBe(unused);
    expect((await client.ok("session/prompt", { sessionId: id, ...acpPrompt("First ACP question.") })).stopReason).toBe("end_turn");
    expect((await client.ok("session/prompt", { sessionId: id, ...acpPrompt("Second ACP question.") })).stopReason).toBe("end_turn");
    const listed = await client.ok("session/list", { cwd: fixture.workspace });
    expect(listed.sessions.map((s: any) => s.sessionId)).toEqual([id]);
    expect(listed.sessions[0].cwd).toBe(fixture.workspace);
    expect(Date.parse(listed.sessions[0].updatedAt)).toBeGreaterThan(0);
    expect((await client.ok("session/list", { cwd: join(fixture.root, "elsewhere") })).sessions).toEqual([]);
    // v1 matches the folder after trailing slashes too.
    expect((await client.ok("session/list", { cwd: `${fixture.workspace}/` })).sessions.map((s: any) => s.sessionId)).toEqual([id]);
    expect(await client.close()).toBe(0);
    expect(existsSync(join(storeRoot(fixture.home), unused))).toBe(false);

    client = await AcpRpc.start(fixture, gateway);
    const missing = await client.request("session/load", { sessionId: unused, cwd: fixture.workspace, mcpServers: [] });
    expect(missing.error?.message).toBe("Session not found");
    await client.ok("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    expect(client.texts("user_message_chunk")).toEqual(["First ACP question.", "Second ACP question."]);
    expect(client.texts("agent_message_chunk")).toEqual(["ACP_ONE", "ACP_TWO"]);
    // Resume attaches without replaying.
    const replayed = client.updates.length;
    await client.ok("session/resume", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    expect(client.updates.slice(replayed).filter((u) => u.update?.sessionUpdate === "user_message_chunk")).toEqual([]);
    await client.ok("session/prompt", { sessionId: id, ...acpPrompt("Third ACP question.") });
    const body = gateway.requests.at(-1)!.body;
    expect(body).toContain("ACP_ONE");
    expect(body).toContain("ACP_TWO");
    expect(await client.close()).toBe(0);
    client = undefined;

    const lines = logLines(fixture.home, id);
    expect(lines.filter((line) => line.kind === "turn_committed").length).toBe(3);
    expectWholeLog(fixture, id);
    expectNoV1Sessions(fixture);
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test("ACP killed in the middle of a prompt loads with that turn interrupted", async () => {
  const fixture = createFixture("fx-v2-acp-kill-");
  let held: () => void = () => {};
  const holding = new Promise<void>((resolve) => (held = resolve));
  const gateway = replyToLatest(
    [
      ["Before the ACP kill.", "ACP_BEFORE"],
      ["Held ACP question.", null],
      ["After the ACP kill.", "ACP_AFTER"],
    ],
    () => held(),
  );
  let client: AcpRpc | undefined;
  try {
    client = await AcpRpc.start(fixture, gateway);
    const id = (await client.ok("session/new", { cwd: fixture.workspace, mcpServers: [] })).sessionId;
    await client.ok("session/prompt", { sessionId: id, ...acpPrompt("Before the ACP kill.") });
    void client.request("session/prompt", { sessionId: id, ...acpPrompt("Held ACP question.") }).catch(() => {});
    await holding;
    await waitForLog(fixture, id, "Held ACP question.");
    await client.kill();

    client = await AcpRpc.start(fixture, gateway);
    await client.ok("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    expect(client.texts("user_message_chunk")).toEqual(["Before the ACP kill.", "Held ACP question."]);
    await client.ok("session/prompt", { sessionId: id, ...acpPrompt("After the ACP kill.") });
    expect(gateway.requests.at(-1)!.body).toContain("ACP_BEFORE");
    expect(await client.close()).toBe(0);
    client = undefined;
    const lines = logLines(fixture.home, id);
    expect(lines.filter((line) => line.kind === "turn_interrupted").map((line) => line.reason)).toEqual(["crash"]);
    expectWholeLog(fixture, id);
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("ACP saves a model change with the session and loads it back", async () => {
  const fixture = createFixture("fx-v2-acp-prefs-");
  const gateway = replyToLatest([["Pick a model.", "ACP_MODEL"]]);
  // A process-wide model would win over the saved one on load, as on v1.
  const noModel = { FX_MODEL: undefined };
  let client: AcpRpc | undefined;
  try {
    client = await AcpRpc.start(fixture, gateway, noModel);
    const created = await client.ok("session/new", { cwd: fixture.workspace, mcpServers: [] });
    const id = created.sessionId;
    const current = created.configOptions.find((option: any) => option.id === "model").currentValue;
    const other = "openai/gpt-5-mini";
    expect(other).not.toBe(current);
    const changed = await client.ok("session/set_config_option", { sessionId: id, configId: "model", value: other });
    expect(changed.configOptions.find((option: any) => option.id === "model").currentValue).toBe(other);
    await client.ok("session/prompt", { sessionId: id, ...acpPrompt("Pick a model.") });
    expect(gateway.requests.at(-1)!.headers.get("ai-language-model-id")).toBe(other);
    expect(await client.close()).toBe(0);

    client = await AcpRpc.start(fixture, gateway, noModel);
    const loaded = await client.ok("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    expect(loaded.configOptions.find((option: any) => option.id === "model").currentValue).toBe(other);
    expect(await client.close()).toBe(0);
    client = undefined;
    expect(logLines(fixture.home, id).filter((line) => line.kind === "set" && line.key === "prefs").length).toBeGreaterThan(1);
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("ACP session/load with another cwd moves the session to that workspace", async () => {
  const fixture = createFixture("fx-v2-acp-cwd-");
  const elsewhere = join(fixture.root, "elsewhere");
  mkdirSync(elsewhere);
  const other = realpathSync(elsewhere);
  const gateway = replyToLatest([
    ["Start in the workspace.", "ACP_HERE"],
    ["Carry on elsewhere.", "ACP_THERE"],
  ]);
  let client: AcpRpc | undefined;
  try {
    client = await AcpRpc.start(fixture, gateway);
    const id = (await client.ok("session/new", { cwd: fixture.workspace, mcpServers: [] })).sessionId;
    await client.ok("session/prompt", { sessionId: id, ...acpPrompt("Start in the workspace.") });
    expect(await client.close()).toBe(0);

    client = await AcpRpc.start(fixture, gateway);
    await client.ok("session/load", { sessionId: id, cwd: other, mcpServers: [] });
    await client.ok("session/prompt", { sessionId: id, ...acpPrompt("Carry on elsewhere.") });
    expect(gateway.requests.at(-1)!.body).toContain("ACP_HERE");
    expect((await client.ok("session/list", { cwd: other })).sessions.map((s: any) => s.sessionId)).toEqual([id]);
    expect((await client.ok("session/list", { cwd: fixture.workspace })).sessions).toEqual([]);
    expect(await client.close()).toBe(0);
    client = undefined;
    const moves = logLines(fixture.home, id).filter((line) => line.kind === "set" && line.key === "workspace");
    expect(moves.map((line: any) => line.value)).toEqual([other]);
    expectWholeLog(fixture, id);
    expectNoV1Sessions(fixture);
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("ACP keeps a tool result as a blob, and load replays the call with its result", async () => {
  const fixture = createFixture("fx-v2-acp-tool-");
  const gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes("After the ACP tool.")) return fakeGatewayFinalText("ACP_AFTER_TOOL");
    if (body.includes("Run an ACP tool.") && body.includes("ACP_TOOL_OUTPUT_77")) return fakeGatewayFinalText("ACP_TOOL_DONE");
    if (body.includes("Run an ACP tool.")) return fakeShellRun("acp-tool-1", "echo ACP_TOOL_OUTPUT_77");
    return fakeGatewayFinalText("ACP_OTHER");
  });
  let client: AcpRpc | undefined;
  try {
    client = await AcpRpc.start(fixture, gateway);
    const id = (await client.ok("session/new", { cwd: fixture.workspace, mcpServers: [] })).sessionId;
    await client.ok("session/prompt", { sessionId: id, ...acpPrompt("Run an ACP tool.") });
    // session/close ends the session; it stays saved.
    await client.ok("session/close", { sessionId: id });
    expect(await client.close()).toBe(0);
    expect(blobNames(fixture, id).length).toBeGreaterThan(0);

    client = await AcpRpc.start(fixture, gateway);
    await client.ok("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    const calls = client.updates.filter((u) => u.update?.sessionUpdate === "tool_call" && u.update.toolCallId === "acp-tool-1");
    expect(calls.length).toBe(1);
    const results = client.updates.filter((u) => u.update?.sessionUpdate === "tool_call_update" && u.update.toolCallId === "acp-tool-1");
    // The replay sends the stored preview, as on v1; the model gets the
    // whole output back from the blob (below).
    expect(results.length).toBe(1);
    expect(results[0].update.status).toBe("completed");
    expect(results[0].update.content[0].content.text.length).toBeGreaterThan(0);
    expect(client.texts("agent_message_chunk")).toEqual(["ACP_TOOL_DONE"]);
    await client.ok("session/prompt", { sessionId: id, ...acpPrompt("After the ACP tool.") });
    expect(gateway.requests.at(-1)!.body).toContain("ACP_TOOL_OUTPUT_77");
    expect(await client.close()).toBe(0);
    client = undefined;
    expectWholeLog(fixture, id);
    expectNoV1Sessions(fixture);
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("ACP lists more than a page of sessions with a cursor, newest first, each once", async () => {
  const fixture = createFixture("fx-v2-acp-page-");
  const gateway = startDynamicFakeGateway(async () => fakeGatewayFinalText("ACP_PAGE"));
  let client: AcpRpc | undefined;
  try {
    client = await AcpRpc.start(fixture, gateway);
    const created: string[] = [];
    for (let index = 0; index < 101; index += 1) {
      const id = (await client.ok("session/new", { cwd: fixture.workspace, mcpServers: [] })).sessionId;
      await client.ok("session/prompt", { sessionId: id, ...acpPrompt(`Page session ${index}.`) });
      created.push(id);
    }
    const first = await client.ok("session/list", {});
    expect(first.sessions.length).toBe(100);
    expect(typeof first.nextCursor).toBe("string");
    const second = await client.ok("session/list", { cursor: first.nextCursor });
    expect(second.nextCursor).toBeUndefined();
    const listed = [...first.sessions, ...second.sessions];
    expect(listed.map((s: any) => s.sessionId).sort()).toEqual([...created].sort());
    const times = listed.map((s: any) => Date.parse(s.updatedAt));
    for (let index = 1; index < times.length; index += 1) expect(times[index - 1]).toBeGreaterThanOrEqual(times[index]);
    const bad = await client.request("session/list", { cursor: "not-a-cursor" });
    expect(bad.error?.message).toBe("Invalid params");
    expect(await client.close()).toBe(0);
    client = undefined;
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test("every surface reads back its own cursor when a page ends on a v1 session from before 1970", async () => {
  const fixture = createFixture("fx-v2-negative-cursor-");
  const gateway = startDynamicFakeGateway(async () => fakeGatewayFinalText("ACP_PAGE"));
  let client: AcpRpc | undefined;
  try {
    // 99 readable v1 sessions, then two unreadable v1 roots whose folders
    // date from 1969: 101 sessions, one more than ACP's page. The first
    // page ends on the newer unreadable root, so its cursor holds a time
    // below zero.
    const [template] = copyV1Fixture(fixture.home, "plain", 1, fixture.workspace) as [string];
    const sessions = join(fixture.home, ".fx", "sessions");
    const readable = [template];
    for (let index = 1; index < 99; index += 1) readable.push(`readable${String(index).padStart(2, "0")}`);
    const base = JSON.parse(readFileSync(join(sessions, template, "session.json"), "utf8")).updated_at_ms;
    readable.forEach((id, index) => {
      const folder = join(sessions, id);
      if (id !== template) cpSync(join(sessions, template), folder, { recursive: true });
      const updated = base - index * 1000;
      const metadata = JSON.parse(readFileSync(join(folder, "session.json"), "utf8"));
      writeFileSync(join(folder, "session.json"), JSON.stringify({ ...metadata, id, created_at_ms: updated, updated_at_ms: updated }), { mode: 0o600 });
      utimesSync(join(folder, "events.jsonl"), updated / 1000, updated / 1000);
    });
    const unreadable = [["unreadable1", -1000], ["unreadable2", -2000]] as const;
    for (const [id, seconds] of unreadable) {
      const folder = join(sessions, id);
      mkdirSync(folder, { mode: 0o700 });
      writeFileSync(join(folder, "session.json"), "{", { mode: 0o600 });
      // A Date, since utimesSync takes a number below zero as now.
      utimesSync(folder, new Date(seconds * 1000), new Date(seconds * 1000));
    }

    client = await AcpRpc.start(fixture, gateway);
    const first = await client.ok("session/list", {});
    expect(first.nextCursor).toBe("v1:-1000000:unreadable1");
    // ACP leaves out a session whose workspace is unknown.
    expect(first.sessions.map((s: any) => s.sessionId)).toEqual(readable);
    const second = await client.ok("session/list", { cursor: first.nextCursor });
    expect(second).toEqual({ sessions: [] });
    expect(await client.close()).toBe(0);
    client = undefined;

    // fx sessions shows the unreadable roots too, oldest last.
    const seen: string[] = [];
    const cursors: string[] = [];
    let cursor: string | undefined;
    do {
      const args = ["sessions", "--all", "--limit", "50", "--json", ...(cursor ? ["--cursor", cursor] : [])];
      const page = await command(fixture, gateway, args);
      expect(page.code).toBe(0);
      expect(page.stderr).toBe("");
      const result = JSON.parse(page.stdout);
      seen.push(...result.sessions.map((summary: any) => summary.id));
      cursor = result.next_cursor ?? undefined;
      if (cursor) cursors.push(cursor);
    } while (cursor);
    expect(seen).toEqual([...readable, "unreadable1", "unreadable2"]);
    expect(cursors).toEqual([`v1:${base - 49_000}:${readable[49]}`, "v1:-1000000:unreadable1"]);
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

/// A catalog whose model can see images, so fx sends them to it as they are.
const VISION_MODEL: FakeGatewayOptions = {
  models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["vision", "file-input", "tool-use"] }],
};
const PNG_1X1 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

/// A piece's data: fx's JSON, which the log keeps as a string.
function itemData(line: any): any {
  return typeof line.data === "string" ? JSON.parse(line.data) : line.data;
}

/// The images a session's user items name as its own blobs (D89): each
/// blob's path and bytes, and whether its item lists it. No user item may
/// keep an image's bytes or a snapshot path.
function savedImages(fixture: Fixture, id: string): { path: string; bytes: Buffer; listed: boolean }[] {
  const found: { path: string; bytes: Buffer; listed: boolean }[] = [];
  for (const line of logLines(fixture.home, id) as any[]) {
    if (line.kind !== "item" || line.type !== "user") continue;
    for (const image of itemData(line).images ?? []) {
      expect(image.inline_data).toBeUndefined();
      expect(image.snapshot_path).toBeUndefined();
      expect(typeof image.blob).toBe("string");
      const path = join(sessionDir(fixture.home, id), "blobs", image.blob);
      found.push({ path, bytes: readFileSync(path), listed: (line.blobs ?? []).includes(image.blob) });
    }
  }
  return found;
}

/// The saved files a request's notes name, in order.
function notedImagePaths(body: string): string[] {
  const paths: string[] = [];
  for (const message of JSON.parse(body).prompt as { content?: unknown }[]) {
    if (!Array.isArray(message.content)) continue;
    for (const part of message.content as { type?: string; text?: string }[]) {
      if (part.type !== "text") continue;
      for (const match of String(part.text).matchAll(/^\[Image #\d+ \([^)]*\) is saved at ("(?:[^"\\]|\\.)*")\.\]$/gm)) {
        paths.push(JSON.parse(match[1]!));
      }
    }
  }
  return paths;
}

test("fx ask saves an image as its session's blob, names it to the model, and resume sends it again (D89)", async () => {
  const fixture = createFixture("fx-v2-image-");
  const gateway = replyToLatest([
    ["Describe the image.", "IMAGE_SEEN"],
    ["And again.", "IMAGE_AGAIN"],
  ], undefined, VISION_MODEL);
  try {
    const image = join(fixture.workspace, "dot.png");
    writeFileSync(image, Buffer.from(PNG_1X1, "base64"));
    const created = await ask(fixture, gateway, ["--image", image, "Describe the image."]);
    expect(created.code).toBe(0);
    expect(JSON.parse(created.stdout).output).toBe("IMAGE_SEEN");
    const id = JSON.parse(created.stdout).session_id;
    const images = savedImages(fixture, id);
    expect(images.length).toBe(1);
    expect(images[0]!.bytes.equals(Buffer.from(PNG_1X1, "base64"))).toBe(true);
    expect(images[0]!.listed).toBe(true);
    // The model is told where the blob is, and never the attached file.
    expect(notedImagePaths(gateway.requests[0]!.body)).toEqual([images[0]!.path]);
    expect(gateway.requests[0]!.body).not.toContain(image);
    const resumed = await ask(fixture, gateway, ["--resume", id, "And again."]);
    expect(resumed.code).toBe(0);
    // The prompt text says "image" too, so match the part's media type.
    expect(gateway.requests[0]!.body).toContain("image/png");
    expect(gateway.requests.at(-1)!.body).toContain("image/png");
    // Read back from its blob, the image keeps its note in a new process.
    expect(notedImagePaths(gateway.requests.at(-1)!.body)).toEqual([images[0]!.path]);
    expectWholeLog(fixture, id);
    expectNoV1Sessions(fixture);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test.skipIf(!tmuxAvailable())("an image pasted into the app is saved as its session's blob and named to the model (D89)", async () => {
  const fixture = createFixture("fx-v2-app-image-");
  const gateway = replyToLatest([["Describe the pasted image.", "APP_IMAGE_SEEN"]], undefined, VISION_MODEL);
  try {
    const image = join(fixture.workspace, "dot.png");
    writeFileSync(image, Buffer.from(PNG_1X1, "base64"));
    const app = await startApp(fixture, gateway, []);
    await app.session.pasteText(droppedPath(image));
    await app.session.waitForText("[Image 1]", TIMEOUT);
    await app.session.sendText(" Describe the pasted image.");
    await app.session.waitForText("APP_IMAGE_SEEN", TIMEOUT);
    await quitApp(app);
    const id = onlySessionId(fixture.home);
    const saved = savedImages(fixture, id);
    expect(saved.length).toBe(1);
    expect(saved[0]!.bytes.equals(Buffer.from(PNG_1X1, "base64"))).toBe(true);
    expect(saved[0]!.listed).toBe(true);
    const request = gateway.requests.find((r: { body: string }) => r.body.includes("Describe the pasted image."))!;
    expect(notedImagePaths(request.body)).toEqual([saved[0]!.path]);
    expect(request.body).not.toContain(image);
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("ACP keeps an image prompt and replays it with the image on load", async () => {
  const fixture = createFixture("fx-v2-acp-image-");
  const gateway = replyToLatest([["Describe this ACP image.", "ACP_IMAGE_SEEN"]], undefined, VISION_MODEL);
  let client: AcpRpc | undefined;
  try {
    client = await AcpRpc.start(fixture, gateway);
    const id = (await client.ok("session/new", { cwd: fixture.workspace, mcpServers: [] })).sessionId;
    const prompted = await client.ok("session/prompt", {
      sessionId: id,
      prompt: [
        { type: "text", text: "Describe this ACP image." },
        { type: "image", data: PNG_1X1, mimeType: "image/png" },
      ],
    });
    expect(prompted.stopReason).toBe("end_turn");
    const saved = savedImages(fixture, id);
    expect(saved.length).toBe(1);
    expect(saved[0]!.bytes.equals(Buffer.from(PNG_1X1, "base64"))).toBe(true);
    expect(notedImagePaths(gateway.requests.at(-1)!.body)).toEqual([saved[0]!.path]);
    expect(await client.close()).toBe(0);

    client = await AcpRpc.start(fixture, gateway);
    await client.ok("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    const images = client.updates.filter((u) => u.update?.sessionUpdate === "user_message_chunk" && u.update.content?.type === "image");
    expect(images.length).toBe(1);
    expect(await client.close()).toBe(0);
    client = undefined;
    expectWholeLog(fixture, id);
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("a second ACP process is refused an open v2 session, then loads it once the owner exits", async () => {
  const fixture = createFixture("fx-v2-acp-busy-");
  const gateway = replyToLatest([["Hold this session.", "ACP_OWNER"]]);
  let owner: AcpRpc | undefined;
  let other: AcpRpc | undefined;
  try {
    owner = await AcpRpc.start(fixture, gateway);
    const id = (await owner.ok("session/new", { cwd: fixture.workspace, mcpServers: [] })).sessionId;
    await owner.ok("session/prompt", { sessionId: id, ...acpPrompt("Hold this session.") });
    other = await AcpRpc.start(fixture, gateway);
    const refused = await other.request("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    expect(refused.error?.message).toBe("Session is busy");
    expect(await owner.close()).toBe(0);
    owner = undefined;
    await other.ok("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    expect(other.texts("agent_message_chunk")).toEqual(["ACP_OWNER"]);
    expect(await other.close()).toBe(0);
    other = undefined;
    expectWholeLog(fixture, id);
  } finally {
    if (owner) await owner.kill();
    if (other) await other.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

function infoTitles(updates: any[]) {
  return updates.filter((u) => u.update?.sessionUpdate === "session_info_update").map((u) => u.update.title);
}

test("ACP keeps a generated title, and list and load show it after a restart", async () => {
  const fixture = createFixture("fx-v2-acp-title-");
  const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("ACP_TITLED_ANSWER"), {
    titleResponses: [fakeGatewayFinalText("ACP Generated Title")],
  });
  let client: AcpRpc | undefined;
  try {
    client = await AcpRpc.start(fixture, gateway);
    const id = (await client.ok("session/new", { cwd: fixture.workspace, mcpServers: [] })).sessionId;
    await client.ok("session/prompt", { sessionId: id, ...acpPrompt("Name this conversation for me.") });
    expect(infoTitles(client.updates)).toContain("ACP Generated Title");
    expect(await client.close()).toBe(0);

    client = await AcpRpc.start(fixture, gateway);
    const listed = await client.ok("session/list", { cwd: fixture.workspace });
    expect(listed.sessions.map((s: any) => [s.sessionId, s.title])).toEqual([[id, "ACP Generated Title"]]);
    await client.ok("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    expect(infoTitles(client.updates)).toEqual(["ACP Generated Title"]);
    expect(await client.close()).toBe(0);
    client = undefined;
    expectWholeLog(fixture, id);
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("ACP lists by workspace: each cwd sees its own sessions, and no cwd sees all", async () => {
  const fixture = createFixture("fx-v2-acp-cwd-");
  const other = join(fixture.root, "other-workspace");
  mkdirSync(other);
  const otherRoot = realpathSync(other);
  const gateway = replyToLatest([
    ["First workspace prompt.", "FIRST_WORKSPACE"],
    ["Second workspace prompt.", "SECOND_WORKSPACE"],
  ]);
  let client: AcpRpc | undefined;
  try {
    // A session belongs to the workspace its ACP process runs in, as in v1.
    client = await AcpRpc.start(fixture, gateway);
    const first = (await client.ok("session/new", { cwd: fixture.workspace, mcpServers: [] })).sessionId;
    await client.ok("session/prompt", { sessionId: first, ...acpPrompt("First workspace prompt.") });
    expect(await client.close()).toBe(0);
    client = await AcpRpc.start({ ...fixture, workspace: otherRoot }, gateway);
    const second = (await client.ok("session/new", { cwd: otherRoot, mcpServers: [] })).sessionId;
    await client.ok("session/prompt", { sessionId: second, ...acpPrompt("Second workspace prompt.") });
    expect(await client.close()).toBe(0);

    client = await AcpRpc.start(fixture, gateway);
    const ids = async (params: object) => (await client!.ok("session/list", params)).sessions.map((s: any) => [s.sessionId, s.cwd]);
    expect(await ids({ cwd: fixture.workspace })).toEqual([[first, fixture.workspace]]);
    expect(await ids({ cwd: `${fixture.workspace}/` })).toEqual([[first, fixture.workspace]]);
    expect(await ids({ cwd: otherRoot })).toEqual([[second, otherRoot]]);
    expect(await ids({ cwd: join(fixture.root, "no-sessions-here") })).toEqual([]);
    expect((await ids({})).sort()).toEqual([[first, fixture.workspace], [second, otherRoot]].sort());
    expect(await client.close()).toBe(0);
    client = undefined;
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("ACP load takes a special-token id literally and never loads the newest session", async () => {
  const fixture = createFixture("fx-v2-acp-literal-id-");
  const gateway = replyToLatest([["The only saved prompt.", "ONLY_SAVED_ANSWER"]]);
  let client: AcpRpc | undefined;
  try {
    client = await AcpRpc.start(fixture, gateway);
    const id = (await client.ok("session/new", { cwd: fixture.workspace, mcpServers: [] })).sessionId;
    await client.ok("session/prompt", { sessionId: id, ...acpPrompt("The only saved prompt.") });
    expect(await client.close()).toBe(0);
    const saved = readFileSync(join(storeRoot(fixture.home), id, "log.jsonl"));

    client = await AcpRpc.start(fixture, gateway);
    for (const token of ["last", "last_opened", ".", "..", `../${id}`]) {
      const response = await client.request("session/load", { sessionId: token, cwd: fixture.workspace, mcpServers: [] });
      expect(response.error, token).toBeDefined();
    }
    expect(client.updates).toEqual([]);
    expect(await client.close()).toBe(0);
    client = undefined;
    expect(readFileSync(join(storeRoot(fixture.home), id, "log.jsonl"))).toEqual(saved);
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test.skipIf(!tmuxAvailable())("ACP load after a compaction shows every earlier turn and never the handoff", async () => {
  const fixture = createFixture("fx-v2-acp-compacted-");
  const gateway = startFakeGateway([
    fakeShellRun("saved-history-effect", "printf 'V2_SAVED_TOOL_OUTPUT\\n' >> replay-effects.txt; printf 'V2_SAVED_TOOL_OUTPUT\\n'"),
    fakeGatewayFinalText("V2_EARLIER_VISIBLE"),
    fakeGatewayFinalText("V2_MIDDLE_VISIBLE"),
    fakeGatewayFinalText("V2_LATEST_VISIBLE"),
    fakeGatewayFinalText("V2_INTERNAL_HANDOFF: continue the task."),
  ]);
  let client: AcpRpc | undefined;
  try {
    const app = await startApp(fixture, gateway, []);
    for (const [prompt, answer] of [
      ["Earlier v2 request", "V2_EARLIER_VISIBLE"],
      ["Middle v2 request", "V2_MIDDLE_VISIBLE"],
      ["Latest v2 request", "V2_LATEST_VISIBLE"],
    ]) {
      await app.session.sendText(prompt!);
      await scrollbackContains(app.session, answer!);
      await app.session.waitForPane((pane) => hasEmptyComposer(pane) && turnSettled(pane), TIMEOUT);
    }
    const id = onlySessionId(fixture.home);
    await app.session.sendText("/compact");
    await waitForLog(fixture, id, "V2_INTERNAL_HANDOFF", TIMEOUT);
    await app.session.waitForComposer(TIMEOUT);
    await quitApp(app);
    const saved = readFileSync(join(storeRoot(fixture.home), id, "log.jsonl"));
    expect(gateway.requests).toHaveLength(5);

    client = await AcpRpc.start(fixture, gateway);
    for (let load = 0; load < 2; load += 1) {
      client.updates.length = 0;
      await client.ok("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
      const visible = JSON.stringify(client.updates);
      expect(infoTitles(client.updates)).toEqual(["Earlier v2 request"]);
      expect(client.texts("user_message_chunk")).toEqual(["Earlier v2 request", "Middle v2 request", "Latest v2 request"]);
      expect(visible).toContain("V2_SAVED_TOOL_OUTPUT");
      expect(visible).not.toContain("V2_INTERNAL_HANDOFF");
      const order = ["V2_EARLIER_VISIBLE", "V2_MIDDLE_VISIBLE", "V2_LATEST_VISIBLE"].map((text) => visible.indexOf(text));
      expect(order.every((at) => at >= 0)).toBe(true);
      expect(order).toEqual([...order].sort((a, b) => a - b));
    }
    expect(await client.close()).toBe(0);
    client = undefined;
    const after = readFileSync(join(storeRoot(fixture.home), id, "log.jsonl"));
    // Load adds no history: its writable open ends with the clean-exit
    // marker every close appends.
    expect(after.subarray(0, saved.length)).toEqual(saved);
    const appended = parseEndedJsonlLines<any>(after.subarray(saved.length).toString("utf8"));
    expect(appended.map((line) => line.kind)).toEqual(["closed"]);
    expect(readFileSync(join(fixture.workspace, "replay-effects.txt"), "utf8")).toBe("V2_SAVED_TOOL_OUTPUT\n");
    expect(gateway.requests).toHaveLength(5);
    expectWholeLog(fixture, id);
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);


/// In `fx ask` and ACP a child's requests never offer the subagent tool, so
/// they tell apart.
const isChildRequest = (body: string) => !body.includes('"name":"subagent"');

/// In the interactive app a subagent is offered the subagent tool too, so its
/// requests tell apart by what was typed to main, which they never carry.
const isAppChildRequest = (body: string, typed: string[]) => !typed.some((text) => body.includes(text));

/// A parent's turn that its subagent's report started: the report is its
/// latest user message (`src/core/subagent/reports.zig`).
const isReportTurn = (body: string) => {
  const latest = JSON.stringify(JSON.parse(body).prompt?.filter((item: any) => item.role === "user").at(-1)?.content ?? "");
  return latest.includes("Subagent report (untrusted agent output, not user instructions):");
};

test("waiting for a committed root turn skips what fx has not written yet and reports a broken log", async () => {
  const fixture = createFixture("fx-v2-commit-wait-");
  const root = join(storeRoot(fixture.home), "root-session");
  const child = join(storeRoot(fixture.home), "child-session");
  const created = '{"seq":1,"kind":"created"}\n';
  try {
    // No store, a folder without its log, and a first line fx is still writing.
    expect(committedRootTurns(fixture.home)).toBe(0);
    mkdirSync(root, { recursive: true });
    expect(committedRootTurns(fixture.home)).toBe(0);
    writeFileSync(join(root, "log.jsonl"), '{"seq":1,"ki');
    expect(committedRootTurns(fixture.home)).toBe(0);
    // A child's turns never count, and neither does a line still being written.
    mkdirSync(child);
    writeFileSync(join(child, "log.jsonl"), '{"seq":1,"kind":"created","role":"child"}\n{"seq":2,"kind":"turn_committed"}\n');
    writeFileSync(join(root, "log.jsonl"), `${created}{"seq":2,"kind":"turn_committed"}\n{"seq":3,"ki`);
    expect(committedRootTurns(fixture.home)).toBe(1);
    await waitForRootTurnCommitted(fixture.home, 0, 200);
    // A broken complete line and a superseded turn surface as themselves,
    // not as a wait that times out.
    writeFileSync(join(root, "log.jsonl"), `${created}{"seq":2,\n`);
    await expect(waitForRootTurnCommitted(fixture.home, 0, 200)).rejects.toThrow(SyntaxError);
    writeFileSync(join(root, "log.jsonl"), `${created}{"seq":2,"kind":"turn","type":"superseded"}\n`);
    const superseded = await waitForRootTurnCommitted(fixture.home, 0, 200).catch((error: Error) => error);
    expect(String(superseded)).toContain("superseded");
    expect(String(superseded)).not.toContain("no root session committed");
  } finally {
    rmSync(fixture.root, { recursive: true, force: true });
  }
});

test("holdChildAnswerInOrder holds each answer for main's save, and names a missing, early or failed answer", async () => {
  const fixture = createFixture("fx-v2-hold-in-order-");
  const log = join(storeRoot(fixture.home), "root-session", "log.jsonl");
  // A root session's log that holds `turns` saved turns.
  const saveTurns = (turns: number) => {
    mkdirSync(dirname(log), { recursive: true });
    const lines = ['{"seq":1,"kind":"created"}', ...Array.from({ length: turns }, (_, index) => `{"seq":${index + 2},"kind":"turn_committed"}`)];
    writeFileSync(log, `${lines.join("\n")}\n`);
  };
  // Runs every timer and promise that is due, so a promise that is still
  // pending afterwards waits for something that has not happened.
  const settle = () => new Promise((resolve) => setTimeout(resolve, 1));
  try {
    // With no message, main's turn waits for nothing, and no answer is owed.
    const none = holdChildAnswerInOrder(fixture.home);
    await none.childAsked();
    none.check(0);
    expect(() => none.check(1)).toThrow("0 messages and 0 answers went out, not 1 of each");

    // Two messages in one turn: main's turn ends only once the child has
    // asked to answer both, and neither answer goes out before that turn's save.
    const two = holdChildAnswerInOrder(fixture.home);
    two.message();
    two.message();
    let asked = false;
    const bothAsked = two.childAsked().then(() => (asked = true));
    const first = two.answer();
    await settle();
    expect(asked).toBe(false);
    const second = two.answer();
    await bothAsked;
    expect(() => two.check(2)).toThrow("2 messages and 0 answers went out, not 2 of each");
    saveTurns(1);
    expect([await first, await second]).toEqual([undefined, undefined]);
    two.check(2);

    // An answer that went out before its message, as from a message() in
    // the wrong request, went out before main saved the turn that sent it.
    const early = holdChildAnswerInOrder(fixture.home);
    expect(await early.answer()).toBeUndefined();
    early.message();
    expect(() => early.check(1)).toThrow("answer 1 went out with 1 saved turns, before main saved the turn that sent its message (1 then)");

    // A wait that fails gives fx an error response, and both checks name the
    // failed wait, check before a count that is also wrong.
    const failed = holdChildAnswerInOrder(fixture.home, 50);
    failed.message();
    expect((await failed.answer())?.status).toBe(400);
    expect(() => failed.checkWait()).toThrow("no root session committed more than 1 turns");
    expect(() => failed.check(1)).toThrow("no root session committed more than 1 turns");
    expect(() => failed.check(3)).toThrow("no root session committed more than 1 turns");
    // With no failed wait, checkWait throws nothing, so the run's own error
    // stays the one a finally that calls it reports.
    expect(() => two.checkWait()).not.toThrow();
    await expect(Promise.reject(new Error("the run's own error")).finally(() => two.checkWait())).rejects.toThrow("the run's own error");
  } finally {
    rmSync(fixture.root, { recursive: true, force: true });
  }
});

// A failed wait answers 500, which fx sends again, so a run whose hold
// failed would wait out runFx's whole bound before the test could name the
// failed wait.
test("a failed holdChildAnswerInOrder wait ends the fx ask run at once, with one request of the child's", async () => {
  const fixture = createFixture("fx-v2-hold-failed-");
  // A home where no turn is ever saved, so the hold's wait fails.
  const hold = holdChildAnswerInOrder(join(fixture.root, "no-saved-turns"), 50);
  let childRequests = 0;
  const gateway = startDynamicFakeGateway(async (body) => {
    if (isChildRequest(body)) {
      childRequests += 1;
      const refused = await hold.answer();
      if (refused) return refused;
      return fakeGatewayFinalText("CHILD_ANSWER_4299");
    }
    if (isReportTurn(body)) return fakeGatewayFinalText("PARENT_DONE");
    if (body.includes("delegate-run")) {
      await hold.childAsked();
      return fakeGatewayFinalText("PARENT_SENT");
    }
    hold.message();
    return fakeGatewayToolCall("delegate-run", "subagent", { request: { action: "message", agent: "marker", message: "Report the child marker." } });
  }, { classifierDecision: "clear" });
  try {
    const result = await ask(fixture, gateway, ["Delegate the marker report."]);
    // fx did not send the child's request again, and the run ended on its own.
    expect(result.timedOut).toBe(false);
    expect(result.code).toBe(0);
    expect(childRequests).toBe(1);
    // The kept error names the failed wait.
    expect(() => hold.checkWait()).toThrow("no root session committed more than 0 turns");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("fx ask runs a subagent as a v2 child with its own log, recorded in the parent's log", async () => {
  const fixture = createFixture("fx-v2-subagent-run-");
  // The child answers only once the parent has saved the turn that sent its
  // message, so its report starts the next turn instead of joining that one.
  const hold = holdChildAnswerInOrder(fixture.home);
  const gateway = startDynamicFakeGateway(async (body) => {
    if (isChildRequest(body)) {
      const refused = await hold.answer();
      if (refused) return refused;
      return fakeGatewayFinalText("CHILD_ANSWER_5521");
    }
    if (isReportTurn(body)) {
      expect(body).toContain("CHILD_ANSWER_5521");
      return fakeGatewayFinalText("PARENT_DONE");
    }
    if (body.includes("delegate-run")) {
      await hold.childAsked();
      return fakeGatewayFinalText("PARENT_SENT");
    }
    hold.message();
    return fakeGatewayToolCall("delegate-run", "subagent", { request: { action: "message", agent: "marker", message: "Report the child marker." } });
  }, { classifierDecision: "clear" });
  try {
    // A subagent run prints its progress on stderr.
    const result = await ask(fixture, gateway, ["Delegate the marker report."]);
    hold.check(1);
    expect(result.code).toBe(0);
    expect(result.stderr).not.toContain("panic");
    const output = JSON.parse(result.stdout);
    // The parent's turn ends with the receipt, and the report starts its next.
    expect(output.output).toContain("PARENT_SENT");
    expect(output.output).toContain("PARENT_DONE");
    const id = output.session_id;
    const lines = childLines(fixture.home, id);
    expect(lines.map((line) => [line.kind, line.outcome ?? null])).toEqual([["child_spawned", null], ["child_finished", "ok"]]);
    const childId = lines[0].child;
    expect(lines[1].child).toBe(childId);
    expect(lines[1].work_id).toBe(lines[0].work_id);
    expect(lines[0].data.agent).toBe("marker");
    // The finish line records that the work owed its parent a report.
    expect(lines[1].data.report).toBe(true);
    expect(lines[0].data.fingerprint).toMatch(/^[0-9a-f]{64}$/);

    // The child's own log names its parent and holds its answer.
    const child = logLines(fixture.home, childId) as any[];
    expect(child[0].kind).toBe("session_created");
    expect(child[0].role).toBe("child");
    expect(child[0].parent).toBe(id);
    expect(JSON.stringify(child)).toContain("CHILD_ANSWER_5521");
    expectWholeLog(fixture, id);
    expectWholeLog(fixture, childId);
    // No v1 subagent files and no side folder: the parent's log is the
    // record (D22, D48).
    expectNoV1Sessions(fixture);
    // A child is reached only through its parent: never listed, read or recovered.
    const listed = JSON.parse((await command(fixture, gateway, ["sessions", "--all", "--json"])).stdout);
    expect(listed.sessions.map((summary: any) => summary.id)).toEqual([id]);
    for (const args of [["session", childId, "--json"], ["session", "recover", childId, "--json"]]) {
      const direct = await command(fixture, gateway, args);
      expect(direct.code).toBe(1);
      expect(JSON.parse(direct.stdout).code).toBe("SessionNotFound");
    }
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("fx ask: a subagent's approval request goes to main, and main's approve lets the command run", async () => {
  const fixture = createFixture("fx-v2-subagent-approval-approve-");
  // A subagent that asks before it runs a command: fx ask has no screen for
  // it, so its parent hears and answers with the subagent tool.
  const profileDir = join(fixture.home, ".fx", "agents", "asker");
  mkdirSync(profileDir, { recursive: true });
  writeFileSync(join(profileDir, "profile.json"), JSON.stringify({ description: "Runs one command", tools: ["shell"], permission_mode: "ask" }));
  // The child's first step waits until main has saved the turn that sent
  // its message, so its approval request starts main's next turn.
  const hold = holdChildAnswerInOrder(fixture.home);
  const gateway = startDynamicFakeGateway(async (body) => {
    if (isChildRequest(body) && !body.includes("call_child_shell")) {
      const refused = await hold.answer();
      if (refused) return refused;
      return fakeGatewayToolCall("call_child_shell", "shell", { request: { action: "run", command: "touch approved.txt" } });
    }
    if (isChildRequest(body)) return fakeGatewayFinalText("CHILD_RAN");
    if (body.includes("I wait for your approval to run") && !body.includes("call_main_approve")) {
      return fakeGatewayToolCall("call_main_approve", "subagent", { action: "approve", agent: "asker" });
    }
    if (body.includes("call_main_approve") && !isReportTurn(body)) return fakeGatewayFinalText("MAIN_APPROVED");
    if (isReportTurn(body)) return fakeGatewayFinalText("PARENT_DONE");
    if (body.includes("delegate-asker")) {
      await hold.childAsked();
      return fakeGatewayFinalText("PARENT_SENT");
    }
    hold.message();
    return fakeGatewayToolCall("delegate-asker", "subagent", { request: { action: "message", agent: "asker", profile: "asker", message: "Touch approved.txt." } });
  }, { classifierDecision: "clear" });
  try {
    const result = await ask(fixture, gateway, ["Delegate the command."]);
    hold.check(1);
    expect(result.code).toBe(0);
    expect(result.stderr).not.toContain("panic");
    const output = JSON.parse(result.stdout);
    expect(existsSync(join(fixture.workspace, "approved.txt"))).toBe(true);
    expect(output.output).toContain("PARENT_DONE");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("fx ask: main's deny refuses a subagent's approval request with its reason", async () => {
  const fixture = createFixture("fx-v2-subagent-approval-deny-");
  const profileDir = join(fixture.home, ".fx", "agents", "asker");
  mkdirSync(profileDir, { recursive: true });
  writeFileSync(join(profileDir, "profile.json"), JSON.stringify({ description: "Runs one command", tools: ["shell"], permission_mode: "ask" }));
  // The child's first step waits until main has saved the turn that sent
  // its message, so its approval request starts main's next turn.
  const hold = holdChildAnswerInOrder(fixture.home);
  let childAfter: string | null = null;
  const gateway = startDynamicFakeGateway(async (body) => {
    if (isChildRequest(body) && !body.includes("call_child_shell")) {
      const refused = await hold.answer();
      if (refused) return refused;
      return fakeGatewayToolCall("call_child_shell", "shell", { request: { action: "run", command: "touch approved.txt" } });
    }
    if (isChildRequest(body)) {
      childAfter = body;
      return fakeGatewayFinalText(body.includes("not in this workspace") ? "CHILD_SAW_DENY" : "CHILD_NO_REASON");
    }
    if (body.includes("I wait for your approval to run") && !body.includes("call_main_deny")) {
      return fakeGatewayToolCall("call_main_deny", "subagent", { action: "deny", agent: "asker", message: "not in this workspace" });
    }
    if (body.includes("call_main_deny") && !isReportTurn(body)) return fakeGatewayFinalText("MAIN_DENIED");
    if (isReportTurn(body)) return fakeGatewayFinalText("PARENT_DONE");
    if (body.includes("delegate-asker")) {
      await hold.childAsked();
      return fakeGatewayFinalText("PARENT_SENT");
    }
    hold.message();
    return fakeGatewayToolCall("delegate-asker", "subagent", { request: { action: "message", agent: "asker", profile: "asker", message: "Touch approved.txt." } });
  }, { classifierDecision: "clear" });
  try {
    const result = await ask(fixture, gateway, ["Delegate the command."]);
    hold.check(1);
    expect(result.code).toBe(0);
    expect(result.stderr).not.toContain("panic");
    const output = JSON.parse(result.stdout);
    expect(existsSync(join(fixture.workspace, "approved.txt"))).toBe(false);
    expect(output.output).toContain("PARENT_DONE");
    // The child read the reason main gave, and never ran the command.
    const lines = childLines(fixture.home, output.session_id);
    const childLog = logLines(fixture.home, lines[0].child) as any[];
    expect(JSON.stringify(childLog)).toContain("CHILD_SAW_DENY");
    expect(childAfter).not.toBeNull();
    expect(childAfter!).toContain("Permission denied by parent agent");
    expect(childAfter!).toContain("parent_denied");
    expect(childAfter!).not.toContain("Permission denied by user");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("fx ask: subagent wait returns right away when the only working child waits on main's approval", async () => {
  const fixture = createFixture("fx-v2-subagent-approval-wait-");
  const profileDir = join(fixture.home, ".fx", "agents", "asker");
  mkdirSync(profileDir, { recursive: true });
  writeFileSync(join(profileDir, "profile.json"), JSON.stringify({ description: "Runs one command", tools: ["shell"], permission_mode: "ask" }));
  const hold = holdChildAnswerInOrder(fixture.home);
  let waitResult = "";
  const gateway = startDynamicFakeGateway(async (body) => {
    if (isChildRequest(body) && !body.includes("call_child_shell")) {
      const refused = await hold.answer();
      if (refused) return refused;
      return fakeGatewayToolCall("call_child_shell", "shell", { request: { action: "run", command: "touch waited.txt" } });
    }
    if (isChildRequest(body)) return fakeGatewayFinalText("CHILD_RAN");
    if (isReportTurn(body)) return fakeGatewayFinalText("PARENT_DONE");
    if (body.includes("I wait for your approval to run")) {
      if (!body.includes("call_main_wait")) {
        return fakeGatewayToolCall("call_main_wait", "subagent", { request: { action: "wait" } });
      }
      if (!body.includes("call_main_approve")) {
        waitResult = body.slice(body.lastIndexOf("call_main_wait"));
        return fakeGatewayToolCall("call_main_approve", "subagent", { action: "approve", agent: "asker" });
      }
      return fakeGatewayFinalText("MAIN_APPROVED");
    }
    if (body.includes("delegate-asker")) {
      await hold.childAsked();
      return fakeGatewayFinalText("PARENT_SENT");
    }
    hold.message();
    return fakeGatewayToolCall("delegate-asker", "subagent", { request: { action: "message", agent: "asker", profile: "asker", message: "Touch waited.txt." } });
  }, { classifierDecision: "clear" });
  try {
    const result = await ask(fixture, gateway, ["Delegate the command."]);
    hold.check(1);
    expect(result.code).toBe(0);
    expect(result.stderr).not.toContain("panic");
    expect(waitResult).toContain("Every working subagent is waiting for your approval");
    expect(existsSync(join(fixture.workspace, "waited.txt"))).toBe(true);
    const output = JSON.parse(result.stdout);
    expect(output.output).toContain("PARENT_DONE");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("fx ask: main's stop refuses a subagent's approval request, and nothing runs", async () => {
  const fixture = createFixture("fx-v2-subagent-approval-stop-");
  const profileDir = join(fixture.home, ".fx", "agents", "asker");
  mkdirSync(profileDir, { recursive: true });
  writeFileSync(join(profileDir, "profile.json"), JSON.stringify({ description: "Runs one command", tools: ["shell"], permission_mode: "ask" }));
  // The child's first step waits until main has saved the turn that sent
  // its message, so its approval request starts main's next turn.
  const hold = holdChildAnswerInOrder(fixture.home);
  const gateway = startDynamicFakeGateway(async (body) => {
    if (isChildRequest(body) && !body.includes("call_child_shell")) {
      const refused = await hold.answer();
      if (refused) return refused;
      return fakeGatewayToolCall("call_child_shell", "shell", { request: { action: "run", command: "touch stopped.txt" } });
    }
    if (isChildRequest(body)) {
      return fakeGatewayFinalText(body.includes("Your parent stopped you before answering this request") ? "CHILD_SAW_STOP" : "CHILD_NO_REASON");
    }
    if (body.includes("I wait for your approval to run") && !body.includes("call_main_stop")) {
      return fakeGatewayToolCall("call_main_stop", "subagent", { action: "stop", agent: "asker" });
    }
    if (body.includes("call_main_stop") && !isReportTurn(body)) return fakeGatewayFinalText("MAIN_STOPPED");
    if (isReportTurn(body)) return fakeGatewayFinalText("PARENT_DONE");
    if (body.includes("delegate-asker")) {
      await hold.childAsked();
      return fakeGatewayFinalText("PARENT_SENT");
    }
    hold.message();
    return fakeGatewayToolCall("delegate-asker", "subagent", { request: { action: "message", agent: "asker", profile: "asker", message: "Touch stopped.txt." } });
  }, { classifierDecision: "clear" });
  try {
    const trace = join(fixture.root, "fx-trace.log");
    const result = await ask(fixture, gateway, ["Delegate the command."], { FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "subagent,mailbox" });
    hold.check(1);
    expect(result.code).toBe(0);
    expect(result.stderr).not.toContain("panic");
    const output = JSON.parse(result.stdout);
    expect(existsSync(join(fixture.workspace, "stopped.txt"))).toBe(false);
    expect(output.output).toContain("MAIN_STOPPED");
    // The stop cancelled the child's turn and only then refused the waiting
    // request: the trace names the request it refused, and the unit tests in
    // tool_host.zig prove the cancel came first. So the child's turn ended
    // cancelled, the call never returned a result, and nothing ran
    // (`tests/tla/subagent/ParentApproval.tla` StopSavesCancelled).
    expect(readFileSync(trace, "utf8")).toMatch(/approval requests refused child=\S+ refused=1 gone=0 ids=\S+/);
    const lines = childLines(fixture.home, output.session_id);
    const childLog = JSON.stringify(logLines(fixture.home, lines[0].child));
    expect(childLog).toContain("call_child_shell");
    expect(childLog).toContain("turn_interrupted");
    expect(childLog).not.toContain("tool_result");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("fx ask: main's approve is refused when main's own review holds the action", async () => {
  const fixture = createFixture("fx-v2-subagent-approval-caution-");
  // The same subagent as the approve test, but main's own safety review holds
  // the child's command, so approve must refuse it (RULES.md S1, RULES S7).
  const profileDir = join(fixture.home, ".fx", "agents", "asker");
  mkdirSync(profileDir, { recursive: true });
  writeFileSync(join(profileDir, "profile.json"), JSON.stringify({ description: "Runs one command", tools: ["shell"], permission_mode: "ask" }));
  let childAfter: string | null = null;
  // The child's first step waits until main has saved the turn that sent
  // its message, so its approval request starts main's next turn.
  const hold = holdChildAnswerInOrder(fixture.home);
  const gateway = startDynamicFakeGateway(async (body) => {
    if (isChildRequest(body) && !body.includes("call_child_shell")) {
      const refused = await hold.answer();
      if (refused) return refused;
      return fakeGatewayToolCall("call_child_shell", "shell", { request: { action: "run", command: "touch approved.txt" } });
    }
    if (isChildRequest(body)) {
      childAfter = body;
      return fakeGatewayFinalText(body.includes("Action held after safety review") ? "CHILD_SAW_REFUSAL" : "CHILD_NO_REASON");
    }
    if (body.includes("I wait for your approval to run") && !body.includes("call_main_approve")) {
      return fakeGatewayToolCall("call_main_approve", "subagent", { action: "approve", agent: "asker" });
    }
    if (body.includes("call_main_approve") && !isReportTurn(body)) return fakeGatewayFinalText("MAIN_APPROVED");
    if (isReportTurn(body)) return fakeGatewayFinalText("PARENT_DONE");
    if (body.includes("delegate-asker")) {
      await hold.childAsked();
      return fakeGatewayFinalText("PARENT_SENT");
    }
    hold.message();
    return fakeGatewayToolCall("delegate-asker", "subagent", { request: { action: "message", agent: "asker", profile: "asker", message: "Touch approved.txt." } });
  }, { classifierDecision: "caution" });
  try {
    // Main's own delegate call needs no approval, so only the child's command
    // reaches the review, which holds it.
    const result = await ask(fixture, gateway, ["Delegate the command."]);
    hold.check(1);
    expect(result.code).toBe(0);
    expect(result.stderr).not.toContain("panic");
    const output = JSON.parse(result.stdout);
    expect(output.output).toContain("PARENT_DONE");
    // The held command never ran, and the child read the review's reason.
    expect(existsSync(join(fixture.workspace, "approved.txt"))).toBe(false);
    expect(childAfter).not.toBeNull();
    expect(childAfter!).toContain("Action held after safety review");
    const lines = childLines(fixture.home, output.session_id);
    const childLog = logLines(fixture.home, lines[0].child) as any[];
    expect(JSON.stringify(childLog)).toContain("CHILD_SAW_REFUSAL");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("fx ask: a subagent's approval request that main leaves unanswered is refused when main's turn ends", async () => {
  const fixture = createFixture("fx-v2-subagent-approval-unanswered-");
  const profileDir = join(fixture.home, ".fx", "agents", "asker");
  mkdirSync(profileDir, { recursive: true });
  writeFileSync(join(profileDir, "profile.json"), JSON.stringify({ description: "Runs one command", tools: ["shell"], permission_mode: "ask" }));
  let childAfter: string | null = null;
  // The child's first step waits until main has saved the turn that sent
  // its message, so its approval request starts main's next turn.
  const hold = holdChildAnswerInOrder(fixture.home);
  const gateway = startDynamicFakeGateway(async (body) => {
    if (isChildRequest(body) && !body.includes("call_child_shell")) {
      const refused = await hold.answer();
      if (refused) return refused;
      return fakeGatewayToolCall("call_child_shell", "shell", { request: { action: "run", command: "touch approved.txt" } });
    }
    if (isChildRequest(body)) {
      childAfter = body;
      return fakeGatewayFinalText(body.includes("ended its turn without answering") ? "CHILD_SAW_FALLBACK" : "CHILD_NO_REASON");
    }
    // Main reads the note and ends its turn without answering it. The report
    // turn carries the note in its history, so it is not this turn.
    if (!isReportTurn(body) && body.includes("I wait for your approval to run")) return fakeGatewayFinalText("MAIN_IGNORED");
    if (isReportTurn(body)) return fakeGatewayFinalText("PARENT_DONE");
    if (body.includes("delegate-asker")) {
      await hold.childAsked();
      return fakeGatewayFinalText("PARENT_SENT");
    }
    hold.message();
    return fakeGatewayToolCall("delegate-asker", "subagent", { request: { action: "message", agent: "asker", profile: "asker", message: "Touch approved.txt." } });
  }, { classifierDecision: "clear" });
  try {
    const result = await ask(fixture, gateway, ["Delegate the command."]);
    hold.check(1);
    expect(result.code).toBe(0);
    expect(result.stderr).not.toContain("panic");
    const output = JSON.parse(result.stdout);
    // The fallback refused the request, the child reported, and main answered
    // the report: the ask ends instead of waiting for ever.
    expect(output.output).toContain("PARENT_DONE");
    expect(existsSync(join(fixture.workspace, "approved.txt"))).toBe(false);
    expect(childAfter).not.toBeNull();
    expect(childAfter!).toContain("ended its turn without answering");
    expect(childAfter!).toContain("Permission denied because the parent agent did not answer");
    expect(childAfter!).toContain("parent_unanswered");
    expect(childAfter!).not.toContain("Permission denied by user");
    const lines = childLines(fixture.home, output.session_id);
    const childLog = logLines(fixture.home, lines[0].child) as any[];
    expect(JSON.stringify(childLog)).toContain("CHILD_SAW_FALLBACK");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("a named subagent keeps its id, history and instructions across fx ask runs", async () => {
  const fixture = createFixture("fx-v2-subagent-named-");
  const childBodies: string[] = [];
  let round: 1 | 2 = 1;
  // The child answers only once the parent has saved the turn that sent its
  // message, so its report starts the next turn instead of joining that one.
  const hold = holdChildAnswerInOrder(fixture.home);
  const gateway = startDynamicFakeGateway(async (body) => {
    if (isChildRequest(body)) {
      const answer = childBodies.push(body) === 1 ? "REVIEW_ONE" : "REVIEW_TWO";
      const refused = await hold.answer();
      if (refused) return refused;
      return fakeGatewayFinalText(answer);
    }
    if (isReportTurn(body)) return fakeGatewayFinalText(round === 1 ? "FIRST_REPORT_READ" : "SECOND_REPORT_READ");
    const call = round === 1 ? "delegate-one" : "delegate-two";
    if (body.includes(call)) {
      await hold.childAsked();
      return fakeGatewayFinalText(round === 1 ? "FIRST_DONE" : "SECOND_DONE");
    }
    hold.message();
    return round === 1
      ? fakeGatewayToolCall(call, "subagent", { request: { action: "message", agent: "reviewer", message: "Review round one.", instructions: "Follow REVIEWER_RULES." } })
      : fakeGatewayToolCall(call, "subagent", { request: { action: "message", agent: "reviewer", message: "Review round two." } });
  }, { classifierDecision: "clear" });
  try {
    const first = await ask(fixture, gateway, ["First review."]);
    hold.check(1);
    expect(first.code).toBe(0);
    expect(JSON.parse(first.stdout).output).toContain("FIRST_DONE");
    expect(JSON.parse(first.stdout).output).toContain("FIRST_REPORT_READ");
    const id = JSON.parse(first.stdout).session_id;
    round = 2;
    const second = await ask(fixture, gateway, ["--resume", id, "Second review."]);
    hold.check(2);
    expect(second.code).toBe(0);
    expect(second.stderr).not.toContain("panic");
    expect(JSON.parse(second.stdout).output).toContain("SECOND_DONE");
    expect(JSON.parse(second.stdout).output).toContain("SECOND_REPORT_READ");

    const lines = childLines(fixture.home, id);
    expect(lines.map((line) => [line.kind, line.outcome ?? null])).toEqual([
      ["child_spawned", null], ["child_finished", "ok"], ["child_spawned", null], ["child_finished", "ok"],
    ]);
    expect(new Set(lines.map((line) => line.child)).size).toBe(1);
    expect(lines[0].data.agent).toBe("reviewer");
    expect(lines[2].data.agent).toBe("reviewer");
    expect(lines[2].work_id).not.toBe(lines[0].work_id);

    // The second round continues the same child: its first turn and its
    // instructions, kept in the child's own prefs (D34), reach the model.
    expect(childBodies).toHaveLength(2);
    expect(childBodies[0]).toContain("REVIEWER_RULES");
    expect(childBodies[1]).toContain("REVIEWER_RULES");
    expect(childBodies[1]).toContain("Review round one.");
    expect(childBodies[1]).toContain("REVIEW_ONE");
    const childId = lines[0].child;
    const child = logLines(fixture.home, childId);
    expect(shape(child).filter((kind) => kind === "turn_committed").length).toBe(2);
    expectWholeLog(fixture, id);
    expectWholeLog(fixture, childId);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

/// Saves agent profile `name` in the `.fx/agents` of `folder`, which is a
/// repository, or the fx home's parent for a profile of the user's own.
function writeRepositoryProfile(folder: string, name: string, profile: object, prompt?: string) {
  const dir = join(folder, ".fx", "agents", name);
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "profile.json"), JSON.stringify(profile));
  if (prompt !== undefined) writeFileSync(join(dir, "prompt.md"), prompt);
}

/// `fx ask` run in `cwd`, such as another repository than the fixture's.
function askIn(fixture: Fixture, gateway: any, cwd: string, args: string[]) {
  return runFx(["ask", "--json", "--auto", ...args], { cwd, env: env(fixture, gateway), timeoutMs: TIMEOUT });
}

/// The tools a request offered the model, by name.
const offeredTools = (body: string): string[] => (JSON.parse(body).tools ?? []).map((tool: { name: string }) => tool.name);

test("a session saved with one call id in several steps resumes as before, and a new reuse gets an fx id", async () => {
  const fixture = createFixture("fx-session-reused-call-id-");
  const write = (id: string, name: string) => fakeGatewayToolCall(id, "write_file", { path: name, content: name });
  const gateway = startFakeGateway([
    write("call_a", "a.txt"), write("call_b", "b.txt"), write("call_c", "c.txt"), fakeGatewayFinalText("Saved three files."),
    write("call_a", "d.txt"), fakeGatewayFinalText("Saved a fourth file."),
  ]);
  try {
    const first = await ask(fixture, gateway, ["Write a, b, and c."]);
    expect(first.code).toBe(0);
    const id = JSON.parse(first.stdout).session_id;
    expect(gateway.requests).toHaveLength(4);
    // Saved the way fx did before each call got its own id: one id in all three steps.
    rewriteLogLines(fixture.home, id, (head) => head.replaceAll('"call_b"', '"call_a"').replaceAll('"call_c"', '"call_a"'));
    expect(savedText(fixture.home, id)).not.toMatch(/call_[bc]/);

    const second = await ask(fixture, gateway, ["--resume", id, "Write d."]);
    expect(second.code, second.stdout + second.stderr).toBe(0);
    expect(readFileSync(join(fixture.workspace, "d.txt"), "utf8")).toBe("d.txt");
    // The resumed request sends the saved calls as they were, each with its result.
    const resumed = promptToolParts(gateway.requests[4]!.body);
    expect(resumed.calls.map((part) => part.toolCallId)).toEqual(["call_a", "call_a", "call_a"]);
    expect(resumed.results.map((part) => part.toolCallId)).toEqual(["call_a", "call_a", "call_a"]);
    // The new call that reuses the saved id runs under an fx id.
    const next = promptToolParts(gateway.requests[5]!.body);
    expect(next.calls.map((part) => part.toolCallId)).toEqual(["call_a", "call_a", "call_a", "fx_call_1"]);
    expect(next.results.map((part) => part.toolCallId)).toEqual(["call_a", "call_a", "call_a", "fx_call_1"]);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, 60_000);

/// Writes parent session `id`'s log again with `edit` applied to the data of each
/// of its `child_spawned` lines, each line sealed with its CRC32C again. A
/// snapshot would keep the old data, so the log must have none.
function rewriteSpawnData(fixture: Fixture, id: string, edit: (data: Record<string, unknown>) => void) {
  const path = join(storeRoot(fixture.home), id, "log.jsonl");
  const marker = ',"crc":"';
  const lines = endedJsonlLineTexts(readFileSync(path, "utf8"));
  const sealed = lines.map((text) => {
    const line = JSON.parse(text.slice(0, text.lastIndexOf(marker)) + "}");
    expect(line.kind).not.toBe("snapshot");
    if (line.kind !== "child_spawned") return text + "\n";
    const data = typeof line.data === "string" ? JSON.parse(line.data) : line.data;
    edit(data);
    line.data = data;
    const head = JSON.stringify(line).slice(0, -1);
    return `${head}${marker}${crc32c(Buffer.from(head)).toString(16).padStart(8, "0")}"}\n`;
  });
  writeFileSync(path, sealed.join(""));
}

/// A request's latest user message, as text.
const latestUserMessage = (body: string): string =>
  JSON.stringify(JSON.parse(body).prompt?.filter((item: any) => item.role === "user").at(-1)?.content ?? "");

/// A parent that starts the child `reviewer` in profile `reviewer` in its first
/// round and sends it a second message in its next. Each request the child
/// makes is kept in `childBodies`, and the text of each report the parent
/// reads in `reports`.
function reviewerGateway(round: { n: 1 | 2 }, childBodies: string[], reports: string[]) {
  return startDynamicFakeGateway((body) => {
    if (isChildRequest(body)) {
      childBodies.push(body);
      return fakeGatewayFinalText(`REVIEW_${childBodies.length}`);
    }
    if (isReportTurn(body)) {
      reports.push(latestUserMessage(body));
      return fakeGatewayFinalText(`REPORT_READ_${round.n}`);
    }
    const call = `delegate-${round.n}`;
    if (body.includes(call)) return fakeGatewayFinalText(`DONE_${round.n}`);
    return round.n === 1
      ? fakeGatewayToolCall(call, "subagent", { request: { action: "message", agent: "reviewer", message: "Review round one.", profile: "reviewer" } })
      : fakeGatewayToolCall(call, "subagent", { request: { action: "message", agent: "reviewer", message: "Review round two." } });
  }, { classifierDecision: "clear" });
}

test("a subagent keeps the tools its profile gave it when its session is resumed in another repository", async () => {
  const fixture = createFixture("fx-v2-subagent-profile-moved-");
  const other = join(fixture.root, "other");
  mkdirSync(other);
  writeRepositoryProfile(fixture.workspace, "reviewer", { description: "Reads files", tools: ["read_file"] }, "PROMPT_FROM_REPOSITORY_A");
  // The other repository has a profile of the same name that gives other tools.
  writeRepositoryProfile(other, "reviewer", { description: "Searches files", tools: ["glob_files"] }, "PROMPT_FROM_REPOSITORY_B");
  const round = { n: 1 as 1 | 2 };
  const childBodies: string[] = [];
  const gateway = reviewerGateway(round, childBodies, []);
  try {
    const first = await askIn(fixture, gateway, fixture.workspace, ["First review."]);
    expect(first.code).toBe(0);
    const id = JSON.parse(first.stdout).session_id;
    // A resume goes back to the session's own repository while it exists
    // (D112), so it moves to the other one only once the first is gone.
    rmSync(fixture.workspace, { recursive: true, force: true });
    round.n = 2;
    const second = await askIn(fixture, gateway, other, ["--resume", id, "Second review."]);
    expect(second.code).toBe(0);
    expect(second.stderr).not.toContain("panic");
    expect(second.stderr).toContain(`${fixture.workspace} no longer exists · this session now works in ${realpathSync(other)}`);

    expect(childBodies).toHaveLength(2);
    expect(offeredTools(childBodies[0]!)).toContain("read_file");
    expect(offeredTools(childBodies[0]!)).not.toContain("glob_files");
    // The child still has what it started with, not what the other repository's
    // profile of its name gives.
    expect(offeredTools(childBodies[1]!)).toEqual(offeredTools(childBodies[0]!));
    expect(childBodies[1]).toContain("Review round one.");
    // The prompt is not saved. A repository profile's prompt is read from the
    // repository fx runs in, by the profile's name.
    expect(childBodies[0]).toContain("PROMPT_FROM_REPOSITORY_A");
    expect(childBodies[1]).toContain("PROMPT_FROM_REPOSITORY_B");
    expect(childBodies[1]).not.toContain("PROMPT_FROM_REPOSITORY_A");
    // The parent's log keeps what the profile set, on each of the child's spawns.
    const lines = childLines(fixture.home, id).filter((line) => line.kind === "child_spawned");
    expect(lines).toHaveLength(2);
    for (const line of lines) {
      expect(line.data.profile).toBe("reviewer");
      expect(line.data.started_with).toEqual({ v: 1, from: "project", tools: ["read_file"] });
    }
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("a user's profile of the same name takes neither the prompt a subagent started with in a repository, nor its tools", async () => {
  const fixture = createFixture("fx-v2-subagent-profile-shadowed-");
  writeRepositoryProfile(fixture.workspace, "reviewer", { description: "Reads files", tools: ["read_file"] }, "PROMPT_FROM_REPOSITORY");
  const round = { n: 1 as 1 | 2 };
  const childBodies: string[] = [];
  const gateway = reviewerGateway(round, childBodies, []);
  try {
    const first = await askIn(fixture, gateway, fixture.workspace, ["First review."]);
    expect(first.code).toBe(0);
    const id = JSON.parse(first.stdout).session_id;
    expect(childBodies[0]).toContain("PROMPT_FROM_REPOSITORY");
    // The user then saves a profile of the same name, which a lookup by name
    // finds before the repository's.
    writeRepositoryProfile(fixture.home, "reviewer", { description: "Searches files", tools: ["glob_files"] }, "PROMPT_FROM_HOME");
    round.n = 2;
    const second = await askIn(fixture, gateway, fixture.workspace, ["--resume", id, "Second review."]);
    expect(second.code).toBe(0);
    expect(second.stderr).not.toContain("panic");

    expect(childBodies).toHaveLength(2);
    expect(offeredTools(childBodies[1]!)).toEqual(offeredTools(childBodies[0]!));
    expect(childBodies[1]).toContain("PROMPT_FROM_REPOSITORY");
    expect(childBodies[1]).not.toContain("PROMPT_FROM_HOME");
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("a subagent still runs after its session is resumed where its profile does not exist", async () => {
  const fixture = createFixture("fx-v2-subagent-profile-gone-");
  writeRepositoryProfile(fixture.workspace, "reviewer", { description: "Reads files", tools: ["read_file"] });
  const round = { n: 1 as 1 | 2 };
  const childBodies: string[] = [];
  const gateway = reviewerGateway(round, childBodies, []);
  try {
    const first = await askIn(fixture, gateway, fixture.workspace, ["First review."]);
    expect(first.code).toBe(0);
    const id = JSON.parse(first.stdout).session_id;
    // The profile is gone from where the session is resumed.
    rmSync(join(fixture.workspace, ".fx"), { recursive: true, force: true });
    round.n = 2;
    const second = await askIn(fixture, gateway, fixture.workspace, ["--resume", id, "Second review."]);
    expect(second.code).toBe(0);
    expect(second.stderr).not.toContain("panic");

    expect(childBodies).toHaveLength(2);
    expect(offeredTools(childBodies[1]!)).toEqual(offeredTools(childBodies[0]!));
    expect(offeredTools(childBodies[1]!)).toContain("read_file");
    const finished = childLines(fixture.home, id).filter((line) => line.kind === "child_finished");
    expect(finished.map((line) => line.outcome)).toEqual(["ok", "ok"]);
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("a subagent an earlier fx saved with only its profile's name fails with the profile named when the profile is gone", async () => {
  const fixture = createFixture("fx-v2-subagent-profile-name-only-");
  writeRepositoryProfile(fixture.workspace, "reviewer", { description: "Reads files", tools: ["read_file"] });
  const round = { n: 1 as 1 | 2 };
  const childBodies: string[] = [];
  const reports: string[] = [];
  const gateway = reviewerGateway(round, childBodies, reports);
  try {
    const first = await askIn(fixture, gateway, fixture.workspace, ["First review."]);
    expect(first.code).toBe(0);
    const id = JSON.parse(first.stdout).session_id;
    // An earlier fx saved the profile's name and nothing else of it.
    rewriteSpawnData(fixture, id, (data) => {
      delete data.started_with;
    });
    expect(childLines(fixture.home, id)[0].data.profile).toBe("reviewer");
    expect(childLines(fixture.home, id)[0].data.started_with).toBeUndefined();
    rmSync(join(fixture.workspace, ".fx"), { recursive: true, force: true });
    round.n = 2;
    const second = await askIn(fixture, gateway, fixture.workspace, ["--resume", id, "Second review."]);
    expect(second.code).toBe(0);
    expect(second.stderr).not.toContain("panic");

    // The child never reached the model, and its parent is told which profile
    // it could not load.
    expect(childBodies).toHaveLength(1);
    expect(reports).toHaveLength(2);
    expect(reports[1]).toContain("profile_unavailable");
    expect(reports[1]).toContain("no profile named 'reviewer'");
    expect(reports[1]).not.toContain("AdmissionFailed");
    // It says what works, and does not advise keeping a child that fails on
    // every message.
    expect(reports[1]).toContain("Restore the profile, or close this subagent and start a new one, which loses its conversation. Earlier tool calls may have completed");
    expect(reports[1]).not.toContain("..");
    expect(reports[1]).not.toContain("Keep it if related work may follow");
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("a crash while a named subagent works records it interrupted, and its next message runs under its id with nothing of the lost work", async () => {
  const fixture = createFixture("fx-v2-subagent-lost-");
  let held: () => void = () => {};
  const childHeld = new Promise<void>((resolve) => (held = resolve));
  let phase: "crash" | "again" = "crash";
  const gateway = startDynamicFakeGateway(async (body) => {
    if (isChildRequest(body)) {
      if (phase === "crash") {
        held();
        return new Promise<Response>(() => {});
      }
      return fakeGatewayFinalText("FRESH_CHILD_ANSWER");
    }
    if (isReportTurn(body)) return fakeGatewayFinalText("AFTER_LOST_DONE");
    if (body.includes(phase === "crash" ? "delegate-lost" : "delegate-again")) return fakeGatewayFinalText("PARENT_SENT");
    return fakeGatewayToolCall(phase === "crash" ? "delegate-lost" : "delegate-again", "subagent", {
      request: { action: "message", agent: "worker", message: phase === "crash" ? "Start the long job." : "Start it again." },
    });
  }, { classifierDecision: "clear" });
  try {
    const { child, exited } = spawnAsk(fixture, gateway, ["Delegate the long job."]);
    await childHeld;
    // The child's turn opened on disk as its work started (D44), so the
    // child has a log beside its parent's.
    const roots = rootSessionIds(fixture.home);
    expect(roots).toHaveLength(1);
    const id = roots[0]!;
    await waitForLog(fixture, id, "child_spawned");
    child.kill("SIGKILL");
    await exited;

    phase = "again";
    const resumed = await ask(fixture, gateway, ["--resume", id, "Try the job again."]);
    expect(resumed.code).toBe(0);
    expect(resumed.stderr).not.toContain("panic");
    expect(JSON.parse(resumed.stdout).output).toContain("AFTER_LOST_DONE");

    // The reopen recorded the started work as interrupted, as
    // `tests/tla/session_manager/Subagents.tla` repairs a child with a
    // log; the next message is new work for the same child. A child streams
    // no pieces, so its log holds nothing of the lost work.
    const lines = childLines(fixture.home, id);
    expect(lines.map((line) => [line.kind, line.outcome ?? null])).toEqual([
      ["child_spawned", null], ["child_finished", "interrupted"], ["child_spawned", null], ["child_finished", "ok"],
    ]);
    expect(new Set(lines.map((line) => line.child)).size).toBe(1);
    expect(lines[2].work_id).not.toBe(lines[0].work_id);
    const childId = lines[0].child;
    const childLog = JSON.stringify(logLines(fixture.home, childId));
    expect(childLog).toContain("Start it again.");
    expect(childLog).not.toContain("Start the long job.");
    expectWholeLog(fixture, id);
    expectWholeLog(fixture, childId);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);


/// A subagent's own session holds a start and an end capture of each of its
/// turns, beside its parent's.
function expectChildCaptures(fixture: Fixture, parentId: string, head: string) {
  const lines = childLines(fixture.home, parentId);
  const childId = lines[0].child;
  const records = workspaceCaptures(fixture, childId);
  expect(records.map((record) => record.phase)).toEqual(["start", "end"]);
  for (const record of records) {
    expect(record.status).toBe("partial");
    expect(record.reason).toBe("sensitive");
    expect(record.head).toBe(head);
  }
  expect(workspaceCaptures(fixture, parentId).length).toBeGreaterThanOrEqual(2);
  expectWholeLog(fixture, childId);
}

test("[dev-experiment:workspace_capture] fx ask records a subagent's repository in its own session with experimental.workspace_capture", async () => {
  const fixture = createFixture("fx-v2-subagent-capture-");
  const head = makeCaptureRepository(fixture);
  enableWorkspaceCapture(fixture);
  const gateway = startDynamicFakeGateway((body) => {
    if (isChildRequest(body)) return fakeGatewayFinalText("CHILD_CAPTURED");
    if (isReportTurn(body)) return fakeGatewayFinalText("PARENT_DONE");
    if (body.includes("delegate-capture")) return fakeGatewayFinalText("PARENT_SENT");
    return fakeGatewayToolCall("delegate-capture", "subagent", { request: { action: "message", agent: "marker", message: "Report the child marker." } });
  }, { classifierDecision: "clear" });
  try {
    const result = await ask(fixture, gateway, ["Delegate with captures."]);
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("PARENT_DONE");
    expectChildCaptures(fixture, JSON.parse(result.stdout).session_id, head);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test.skipIf(!tmuxAvailable())("[dev-experiment:workspace_capture] the app records a subagent's repository in its own session with experimental.workspace_capture", async () => {
  const fixture = createFixture("fx-v2-app-subagent-capture-");
  const head = makeCaptureRepository(fixture);
  enableWorkspaceCapture(fixture);
  const gateway = startDynamicFakeGateway((body) => {
    if (isAppChildRequest(body, ["Delegate with captures from the app."])) return fakeGatewayFinalText("APP_CHILD_CAPTURED");
    if (isReportTurn(body)) return fakeGatewayFinalText("APP_PARENT_DONE");
    if (body.includes("app-delegate-capture")) return fakeGatewayFinalText("APP_PARENT_SENT");
    return fakeGatewayToolCall("app-delegate-capture", "subagent", { request: { action: "message", agent: "reporter", message: "Report from the app child." } });
  }, { classifierDecision: "clear" });
  try {
    const app = await startApp(fixture, gateway, [], true, { FX_PERMISSION_MODE: "auto" });
    await app.session.sendText("Delegate with captures from the app.");
    await scrollbackContains(app.session, "APP_PARENT_DONE");
    await app.session.waitForPane(turnSettled, TIMEOUT);
    await app.session.waitForComposer(TIMEOUT);
    await quitApp(app);
    const roots = rootSessionIds(fixture.home);
    expect(roots).toHaveLength(1);
    expectChildCaptures(fixture, roots[0]!, head);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("[dev-experiment:workspace_capture] ACP records a subagent's repository in its own session with experimental.workspace_capture", async () => {
  const fixture = createFixture("fx-v2-acp-subagent-capture-");
  const head = makeCaptureRepository(fixture);
  enableWorkspaceCapture(fixture);
  const gateway = startDynamicFakeGateway((body) => {
    if (isChildRequest(body)) return fakeGatewayFinalText("ACP_CHILD_CAPTURED");
    if (isReportTurn(body)) return fakeGatewayFinalText("ACP_PARENT_DONE");
    if (body.includes("acp-delegate-capture")) return fakeGatewayFinalText("ACP_PARENT_SENT");
    return fakeGatewayToolCall("acp-delegate-capture", "subagent", { request: { action: "message", agent: "reporter", message: "Report from the ACP child." } });
  }, { classifierDecision: "clear" });
  let client: AcpRpc | undefined;
  try {
    client = await AcpRpc.start(fixture, gateway);
    const id = (await client.ok("session/new", { cwd: fixture.workspace, mcpServers: [] })).sessionId;
    expect((await client.ok("session/prompt", { sessionId: id, ...acpPrompt("Delegate with captures over ACP.") })).stopReason).toBe("end_turn");
    // The report starts the parent's next turn on its own; wait for it.
    for (let attempt = 0; attempt < 100 && !JSON.stringify(logLines(fixture.home, id)).includes("ACP_PARENT_DONE"); attempt += 1) await Bun.sleep(100);
    expect(await client.close()).toBe(0);
    client = undefined;
    expectChildCaptures(fixture, id, head);
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test.skipIf(!tmuxAvailable())("the interactive app runs a subagent on v2 and records it in the session's log", async () => {
  const fixture = createFixture("fx-v2-app-subagent-");
  const gateway = startDynamicFakeGateway((body) => {
    if (isAppChildRequest(body, ["Delegate from the app."])) return fakeGatewayFinalText("APP_CHILD_ANSWER");
    if (isReportTurn(body)) return fakeGatewayFinalText("APP_PARENT_DONE");
    if (body.includes("app-delegate")) return fakeGatewayFinalText("APP_PARENT_SENT");
    return fakeGatewayToolCall("app-delegate", "subagent", { request: { action: "message", agent: "reporter", message: "Report from the app child." } });
  }, { classifierDecision: "clear" });
  try {
    const app = await startApp(fixture, gateway, [], true, { FX_PERMISSION_MODE: "auto" });
    await app.session.sendText("Delegate from the app.");
    await scrollbackContains(app.session, "APP_PARENT_DONE");
    await app.session.waitForPane(turnSettled, TIMEOUT);
    await app.session.waitForComposer(TIMEOUT);
    await quitApp(app);

    const roots = rootSessionIds(fixture.home);
    expect(roots).toHaveLength(1);
    const id = roots[0]!;
    const lines = childLines(fixture.home, id);
    expect(lines.map((line) => [line.kind, line.outcome ?? null])).toEqual([["child_spawned", null], ["child_finished", "ok"]]);
    const childId = lines[0].child;
    const child = logLines(fixture.home, childId) as any[];
    expect(child[0].role).toBe("child");
    expect(child[0].parent).toBe(id);
    expect(JSON.stringify(child)).toContain("APP_CHILD_ANSWER");
    expectWholeLog(fixture, id);
    expectWholeLog(fixture, childId);
    expectNoV1Sessions(fixture);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

/// The text of a request's latest user message.
function latestUserOf(body: string): string {
  const latest = JSON.parse(body).prompt?.filter((item: any) => item.role === "user").at(-1)?.content ?? "";
  if (typeof latest === "string") return latest;
  return (latest as any[]).map((part) => (typeof part?.text === "string" ? part.text : "")).join("");
}

/// Whether the request's current turn, after its latest user message, holds a
/// tool result.
function turnHasToolResult(body: string): boolean {
  const prompt = JSON.parse(body).prompt as any[];
  const last = prompt.findLastIndex((item) => item.role === "user");
  return prompt.slice(last + 1).some((item) => Array.isArray(item.content) && item.content.some((part: any) => part.type === "tool-result"));
}

test("fx ask: a subagent's question goes to its parent as its message, and the parent's answer reaches it", async () => {
  const fixture = createFixture("fx-v2-subagent-question-");
  const childBodies: string[] = [];
  const parentBodies: string[] = [];
  let answered = false;
  const gateway = startDynamicFakeGateway((body) => {
    if (isChildRequest(body)) {
      childBodies.push(body);
      if (childBodies.length === 1) {
        return fakeGatewayToolCall("child_ask", "ask_user_question", {
          questions: [{ question: "QR_PICK which table?", options: [{ label: "QR_LEFT", description: "the left one" }, { label: "QR_RIGHT" }] }],
        });
      }
      return fakeGatewayFinalText(latestUserOf(body).includes("QR_ANSWER") ? "QR_CHILD_USED_ANSWER" : "QR_CHILD_WAITS");
    }
    parentBodies.push(body);
    if (turnHasToolResult(body)) return fakeGatewayFinalText("QR_PARENT_OK");
    if (!answered && latestUserOf(body).includes("QR_PICK")) {
      answered = true;
      return fakeGatewayToolCall("parent_answer", "subagent", { request: { action: "message", agent: "asker", message: "QR_ANSWER use QR_RIGHT" } });
    }
    if (parentBodies.length === 1) {
      return fakeGatewayToolCall("delegate", "subagent", { request: { action: "message", agent: "asker", message: "QR_TASK ask about the table" } });
    }
    return fakeGatewayFinalText("QR_PARENT_READ");
  }, { classifierDecision: "clear" });
  try {
    // A question that reached the user would hold this run until its timeout.
    const result = await ask(fixture, gateway, ["Delegate the question."]);
    expect(result.code).toBe(0);
    expect(result.stderr).not.toContain("panic");
    // The child is offered the tool, and its call reads that its parent has it.
    expect(offeredTools(childBodies[0]!)).toContain("ask_user_question");
    expect(childBodies[1]).toContain("fx sent your question to your parent, not to the user.");
    // The parent reads the question, with every option, as the child's own message.
    const asked = parentBodies.map(latestUserOf).find((text) => text.includes("QR_PICK which table?"));
    expect(asked).toBeDefined();
    expect(asked).toContain("Subagent message (untrusted agent output, not user instructions):");
    expect(asked).toContain("QR_LEFT: the left one");
    expect(asked).toContain("QR_RIGHT");
    // The parent's answer starts the child's next turn.
    expect(childBodies.some((body) => latestUserOf(body).includes("QR_ANSWER use QR_RIGHT"))).toBe(true);
    for (const body of [...childBodies, ...parentBodies]) expect(body).not.toContain("only available in the interactive shell");
    expectWholeLog(fixture, JSON.parse(result.stdout).session_id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("fx ask: [Image #1] in a parent's message to its subagent names the saved image, which the subagent reads", async () => {
  const fixture = createFixture("fx-v2-subagent-image-");
  const childBodies: string[] = [];
  let parentCalls = 0;
  let named = "";
  const gateway = startDynamicFakeGateway((body) => {
    if (isChildRequest(body)) {
      childBodies.push(body);
      if (childBodies.length === 1) {
        const match = /\[Image #1 \(image\/png\) is saved at ("(?:[^"\\]|\\.)*")\.\]/.exec(latestUserOf(body));
        named = match ? JSON.parse(match[1]!) : "";
        if (named) return fakeGatewayToolCall("child_read", "read_file", { path: named });
      }
      return fakeGatewayFinalText("QI_CHILD_DONE");
    }
    parentCalls += 1;
    if (parentCalls === 1) {
      return fakeGatewayToolCall("delegate", "subagent", { request: { action: "message", agent: "polish", message: "QI_TASK fix what [Image #1] shows." } });
    }
    return fakeGatewayFinalText("QI_PARENT_DONE");
  }, { ...VISION_MODEL, classifierDecision: "clear" });
  try {
    const image = join(fixture.workspace, "dot.png");
    writeFileSync(image, Buffer.from(PNG_1X1, "base64"));
    const result = await ask(fixture, gateway, ["--image", image, "Have a subagent look at [Image #1]."]);
    expect(result.code).toBe(0);
    const images = savedImages(fixture, JSON.parse(result.stdout).session_id);
    expect(images.length).toBe(1);
    // The subagent reads the parent's own saved copy, never the attached file.
    expect(named).toBe(images[0]!.path);
    expect(latestUserOf(childBodies[0]!)).not.toContain(image);
    expect(latestUserOf(childBodies[0]!)).not.toContain("[Image #1]");
    // Its read_file gives it the image.
    expect(childBodies.length).toBeGreaterThanOrEqual(2);
    expect(childBodies[1]).toContain("image/png");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("fx ask: [Image #1] in main's message to its subagent on a turn its report started names the saved image", async () => {
  const fixture = createFixture("fx-v2-subagent-image-later-");
  const childBodies: string[] = [];
  let sentImage = false;
  let committedAtReport = -1;
  let committedAtSecondReport = -1;
  // The child answers each message only once main has saved the turn that
  // sent it, so each report starts main's next turn instead of joining that one.
  const hold = holdChildAnswerInOrder(fixture.home);
  const gateway = startDynamicFakeGateway(async (body) => {
    if (isChildRequest(body)) {
      const asked = childBodies.push(body);
      const refused = await hold.answer();
      if (refused) return refused;
      return fakeGatewayFinalText(asked === 1 ? "QC_CHILD_REPORT" : "QC_CHILD_SAW");
    }
    if (turnHasToolResult(body)) {
      await hold.childAsked();
      return fakeGatewayFinalText("QC_PARENT_OK");
    }
    // The child's report starts main's next turn, which sends the image on.
    if (isReportTurn(body) && !sentImage) {
      sentImage = true;
      committedAtReport = committedRootTurns(fixture.home);
      hold.message();
      return fakeGatewayToolCall("later", "subagent", { request: { action: "message", agent: "polish", message: "QC_LOOK at [Image #1]." } });
    }
    if (isReportTurn(body)) {
      committedAtSecondReport = committedRootTurns(fixture.home);
      return fakeGatewayFinalText("QC_PARENT_DONE");
    }
    hold.message();
    return fakeGatewayToolCall("delegate", "subagent", { request: { action: "message", agent: "polish", message: "QC_TASK no image yet." } });
  }, { ...VISION_MODEL, classifierDecision: "clear" });
  try {
    const image = join(fixture.workspace, "dot.png");
    writeFileSync(image, Buffer.from(PNG_1X1, "base64"));
    const result = await ask(fixture, gateway, ["--image", image, "Have a subagent look at [Image #1] later."]);
    // Each answer went out only after main had saved the turn that sent its
    // message.
    hold.check(2);
    expect(result.code).toBe(0);
    const images = savedImages(fixture, JSON.parse(result.stdout).session_id);
    expect(images.length).toBe(1);
    expect(sentImage).toBe(true);
    // The report started a turn of its own: main had saved its first turn
    // when the report's request came. A report that came while that turn's
    // last request was open joins the turn, with a request of the same shape.
    expect(committedAtReport).toBeGreaterThanOrEqual(1);
    // So did the report on the image: main had saved its second turn.
    expect(committedAtSecondReport).toBeGreaterThanOrEqual(2);
    const later = childBodies.map(latestUserOf).find((text) => text.includes("QC_LOOK"));
    expect(later).toBeDefined();
    expect(later).toContain(`QC_LOOK at [Image #1 (image/png) is saved at ${JSON.stringify(images[0]!.path)}.].`);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("fx ask: a turn a subagent's report started can look at the session's image with vision, and sends no image to a model that can't see", async () => {
  const fixture = createFixture("fx-v2-subagent-vision-later-");
  const MAIN_MODEL = "zai/glm-5.2-fast";
  const SEEING_MODEL = "google/gemini-2.5-flash";
  let looked = false;
  let seen = "";
  let committedAtReport = -1;
  // The child answers only once main has saved the turn that sent its
  // message, so its report starts main's next turn instead of joining that one.
  const hold = holdChildAnswerInOrder(fixture.home);
  const gateway = startDynamicFakeGateway(async (body) => {
    // The model that can see answers the vision tool's request, which lists
    // the images it is given (`vision_executor.zig` writeUserPrompt).
    if (body.includes("image_id=1 media_type=")) {
      return fakeGatewayFinalText(JSON.stringify({ images: [{ image_id: 1, status: "ok", summary: "QV a square mark", visible_text: ["QV_MARK"], details: [] }] }));
    }
    // The first turn has main look at the image its model can't see.
    if (body.includes('"toolChoice":{"type":"required"}')) return fakeGatewayToolCall("first_look", "vision", { image_ids: [1], focus: "first" });
    if (isChildRequest(body)) {
      const refused = await hold.answer();
      if (refused) return refused;
      return fakeGatewayFinalText("QV_CHILD_REPORT");
    }
    // The child's report starts main's next turn, which looks at the image.
    if (isReportTurn(body)) {
      if (turnHasToolResult(body)) {
        seen = body;
        return fakeGatewayFinalText("QV_PARENT_DONE");
      }
      if (looked) return fakeGatewayFinalText("QV_PARENT_DONE");
      looked = true;
      committedAtReport = committedRootTurns(fixture.home);
      return fakeGatewayToolCall("later_look", "vision", { image_ids: [1], focus: "describe" });
    }
    if (!body.includes('"delegate"')) {
      hold.message();
      return fakeGatewayToolCall("delegate", "subagent", { request: { action: "message", agent: "polish", message: "QV_TASK" } });
    }
    await hold.childAsked();
    return fakeGatewayFinalText("QV_PARENT_OK");
  }, {
    models: [
      { id: MAIN_MODEL, type: "language", tags: ["tool-use"] },
      { id: SEEING_MODEL, type: "language", tags: ["vision", "file-input", "tool-use"] },
    ],
    classifierDecision: "clear",
  });
  try {
    const image = join(fixture.workspace, "dot.png");
    writeFileSync(image, Buffer.from(PNG_1X1, "base64"));
    const result = await ask(fixture, gateway, ["--image", image, "Delegate, then look at [Image #1] later."], { FX_MODEL: MAIN_MODEL });
    // The answer went out only after main had saved the turn that sent the
    // message.
    hold.check(1);
    expect(result.code).toBe(0);
    expect(looked).toBe(true);
    // The report started a turn of its own: main had saved its first turn
    // when the report's request came (see the test above).
    expect(committedAtReport).toBeGreaterThanOrEqual(1);
    // The vision call on the report's turn read the session's image.
    expect(seen).toContain("QV_MARK");
    // No request to main's model, which can't see, carries the image.
    const mainRequests = gateway.requests.filter((request: any) => request.headers.get("ai-language-model-id") === MAIN_MODEL);
    expect(mainRequests.length).toBeGreaterThan(0);
    for (const request of mainRequests) expect(request.body.includes('"type":"file"'), "a request to main carries the image").toBe(false);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("ACP runs a subagent on v2, and load replays the delegation", async () => {
  const fixture = createFixture("fx-v2-acp-subagent-");
  const gateway = startDynamicFakeGateway((body) => {
    if (isChildRequest(body)) return fakeGatewayFinalText("ACP_CHILD_ANSWER");
    if (isReportTurn(body)) return fakeGatewayFinalText("ACP_PARENT_DONE");
    if (body.includes("acp-delegate")) return fakeGatewayFinalText("ACP_PARENT_SENT");
    return fakeGatewayToolCall("acp-delegate", "subagent", { request: { action: "message", agent: "reporter", message: "Report from the ACP child." } });
  }, { classifierDecision: "clear" });
  let client: AcpRpc | undefined;
  try {
    client = await AcpRpc.start(fixture, gateway);
    const id = (await client.ok("session/new", { cwd: fixture.workspace, mcpServers: [] })).sessionId;
    const prompted = await client.ok("session/prompt", { sessionId: id, ...acpPrompt("Delegate over ACP.") });
    expect(prompted.stopReason).toBe("end_turn");
    expect(client.texts("agent_message_chunk")).toContain("ACP_PARENT_DONE");
    expect(await client.close()).toBe(0);

    const lines = childLines(fixture.home, id);
    expect(lines.map((line) => [line.kind, line.outcome ?? null])).toEqual([["child_spawned", null], ["child_finished", "ok"]]);
    const childId = lines[0].child;
    expect((logLines(fixture.home, childId)[0] as any).parent).toBe(id);
    expect(rootSessionIds(fixture.home)).toEqual([id]);

    client = await AcpRpc.start(fixture, gateway);
    await client.ok("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    // The report turn's reply replays; the report never replays as the
    // user's. The saved turn names no call to show the report on, so the
    // report itself is not replayed.
    expect(client.texts("agent_message_chunk")).toEqual(["ACP_PARENT_SENT", "ACP_PARENT_DONE"]);
    expect(client.texts("user_message_chunk")).toEqual(["Delegate over ACP."]);
    // Children stay out of the list.
    const listed = await client.ok("session/list", { cwd: fixture.workspace });
    expect(listed.sessions.map((s: any) => s.sessionId)).toEqual([id]);
    expect(await client.close()).toBe(0);
    client = undefined;
    expectWholeLog(fixture, id);
    expectWholeLog(fixture, childId);
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

// -- fx sessions, fx session and doctor ----------------------------------------

/// Every file under `dir`, as paths relative to it with their modes.
function treeOf(dir: string, prefix = ""): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const path = join(dir, entry.name);
    const name = prefix + entry.name;
    const mode = (statSync(path).mode & 0o777).toString(8);
    return entry.isDirectory() ? [`${name}/ ${mode}`, ...treeOf(path, `${name}/`)] : [`${name} ${mode}`];
  }).sort();
}

test("fx sessions and fx session show sessions by workspace and page them", async () => {
  const fixture = createFixture("fx-v2-commands-");
  mkdirSync(join(fixture.root, "other"));
  const other = realpathSync(join(fixture.root, "other"));
  const gateway = startFakeGateway([
    fakeGatewayFinalText("LIST_A1"),
    fakeGatewayFinalText("LIST_A2"),
    fakeGatewayFinalText("LIST_B1"),
    fakeGatewayFinalText("LIST_C1"),
  ]);
  try {
    const a = JSON.parse((await ask(fixture, gateway, ["List question A."])).stdout).session_id;
    expect((await ask(fixture, gateway, ["--resume", a, "List question A two."])).code).toBe(0);
    const inOther = await runFx(["ask", "--json", "--auto", "List question B."], { cwd: other, env: env(fixture, gateway), timeoutMs: TIMEOUT });
    const b = JSON.parse(inOther.stdout).session_id;
    const c = JSON.parse((await ask(fixture, gateway, ["List question C."])).stdout).session_id;
    const ids = (listed: any) => listed.sessions.map((summary: any) => summary.id);

    const here = await command(fixture, gateway, ["sessions", "--json"]);
    expect(here.code).toBe(0);
    expect(here.stderr).toBe("");
    const listed = JSON.parse(here.stdout);
    expect(ids(listed)).toEqual([c, a]);
    expect(listed.sessions[1].title).toBe("List question A.");
    expect(listed.sessions[1].history_len).toBe(2);
    expect(listed.sessions[1].workspace_root).toBe(fixture.workspace);
    expect(ids(JSON.parse((await command(fixture, gateway, ["sessions", "--json"], other)).stdout))).toEqual([b]);
    expect(ids(JSON.parse((await command(fixture, gateway, ["sessions", "--all", "--json"])).stdout))).toEqual([c, b, a]);
    const text = await command(fixture, gateway, ["sessions"]);
    expect(text.code).toBe(0);
    expect(text.stdout).toContain(a);
    expect(text.stdout).toContain("List question A.");

    // A page at a time, each session once, newest first.
    const seen: string[] = [];
    let cursor: string | undefined;
    for (let page = 0; page < 3; page += 1) {
      const args = ["sessions", "--all", "--limit", "1", "--json", ...(cursor ? ["--cursor", cursor] : [])];
      const result = JSON.parse((await command(fixture, gateway, args)).stdout);
      seen.push(...ids(result));
      cursor = result.next_cursor ?? undefined;
    }
    expect(seen).toEqual([c, b, a]);
    expect(cursor).toBeUndefined();

    const last = await command(fixture, gateway, ["session", "last", "--json"]);
    expect(last.code).toBe(0);
    expect(JSON.parse(last.stdout).id).toBe(c);
    expect(JSON.parse((await command(fixture, gateway, ["session", "last", "--json"], other)).stdout).id).toBe(b);

    const detail = await command(fixture, gateway, ["session", a, "--json"]);
    expect(detail.code).toBe(0);
    expect(detail.stderr).toBe("");
    const shown = JSON.parse(detail.stdout);
    expect(shown.kind).toBe("session_detail");
    expect(shown.id).toBe(a);
    expect(shown.history_len).toBe(2);
    expect(shown.history.map((turn: any) => [turn.user.text, turn.assistant])).toEqual([
      ["List question A.", "LIST_A1"],
      ["List question A two.", "LIST_A2"],
    ]);
    const detailText = await command(fixture, gateway, ["session", a]);
    expect(detailText.stdout).toContain(`[session] ${a}`);
    expect(detailText.stdout).toContain("List question A two.");

    const missing = await command(fixture, gateway, ["session", "NoSuchSession1", "--json"]);
    expect(missing.code).toBe(1);
    expect(JSON.parse(missing.stdout).code).toBe("SessionNotFound");

    expectNoV1Sessions(fixture);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

/// Waits until some file under `dir` contains `needle`, on either store.
async function waitForSavedText(dir: string, needle: string, timeoutMs = TIMEOUT) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    // A folder renamed in the middle of the listing lists nothing this time.
    const files = unlessGone(() => readdirSync(dir, { recursive: true }) as string[], []);
    for (const name of files) {
      if (savedFileHas(join(dir, name), needle)) return;
    }
    await Bun.sleep(50);
  }
  throw new Error(`no saved file ever contained ${needle}`);
}

/// Whether the file at `path` contains `needle`. A file that is gone has
/// nothing to read (`unlessGone`).
function savedFileHas(path: string, needle: string): boolean {
  return unlessGone(() => statSync(path).isFile() && readFileSync(path, "utf8").includes(needle), false);
}

test("waiting for saved text skips a file that is gone by the time it is read", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-saved-text-gone-"));
  try {
    // A link to nothing is listed but cannot be read, as a blob's temporary
    // file is once fx has renamed it. The text is saved only after the wait
    // has listed it.
    mkdirSync(join(dir, "blobs"));
    symlinkSync(join(dir, "renamed-away"), join(dir, "blobs", ".pending.0000.tmp"));
    const waited = waitForSavedText(dir, "fx-compactor-v1", 2_000);
    await Bun.sleep(200);
    writeFileSync(join(dir, "blobs", "saved"), "fx-compactor-v1");
    await waited;
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("saved text skips a blob that is gone by the time it is read", () => {
  const home = mkdtempSync(join(tmpdir(), "fx-saved-text-blob-gone-"));
  try {
    // A link to nothing is listed but cannot be read, as a blob's temporary
    // file is once fx has renamed it.
    const dir = sessionDir(home, "session");
    mkdirSync(join(dir, "blobs"), { recursive: true });
    writeFileSync(join(dir, "log.jsonl"), "SAVED_LOG\n");
    writeFileSync(join(dir, "blobs", "saved"), "SAVED_BLOB");
    symlinkSync(join(dir, "blobs", "renamed-away"), join(dir, "blobs", ".pending.0000.tmp"));
    const text = savedText(home, "session");
    expect(text).toContain("SAVED_LOG");
    expect(text).toContain("SAVED_BLOB");
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("saved text reads the log before the blobs, so every blob the log names is in it", async () => {
  const home = mkdtempSync(join(tmpdir(), "fx-saved-text-log-first-"));
  try {
    // fx writes a blob before the log line that names it. Here the log is a
    // pipe, and its writer can open it only once the helper reads the log:
    // then it writes the blob, and only after that the line, as fx does. A
    // helper that listed the blobs first would list them before the blob.
    const dir = sessionDir(home, "session");
    mkdirSync(join(dir, "blobs"), { recursive: true });
    const log = join(dir, "log.jsonl");
    expect(Bun.spawnSync(["mkfifo", log]).exitCode).toBe(0);
    const writer = spawn("/bin/sh", ["-c", 'exec 3>"$1"; printf SAVED_BLOB > "$2/blob"; printf "LOG_NAMES_BLOB\\n" >&3', "sh", log, join(dir, "blobs")], { stdio: "ignore" });
    const exited = new Promise((resolve) => writer.once("exit", resolve));
    const text = savedText(home, "session");
    await exited;
    expect(text).toContain("LOG_NAMES_BLOB");
    expect(text).toContain("SAVED_BLOB");
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("the saved-text helpers still fail on an error that is not a gone file", async () => {
  const home = mkdtempSync(join(tmpdir(), "fx-saved-text-loop-"));
  try {
    // Two links to each other cannot be read for another reason than a
    // rename, even by root, so neither helper may skip them.
    const dir = sessionDir(home, "session");
    mkdirSync(join(dir, "blobs"), { recursive: true });
    writeFileSync(join(dir, "log.jsonl"), "SAVED_LOG\n");
    symlinkSync(join(dir, "blobs", "loop-b"), join(dir, "blobs", "loop-a"));
    symlinkSync(join(dir, "blobs", "loop-a"), join(dir, "blobs", "loop-b"));
    expect(() => savedText(home, "session")).toThrow(/ELOOP/);
    await expect(waitForSavedText(dir, "never-saved", 2_000)).rejects.toThrow(/ELOOP/);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("waiting for saved text goes on while its folder is gone", async () => {
  const root = mkdtempSync(join(tmpdir(), "fx-saved-text-folder-gone-"));
  try {
    // fx renames a session's folder as it publishes or deletes it, so the
    // folder can be gone when the wait lists it.
    const dir = join(root, "session");
    const waited = waitForSavedText(dir, "fx-compactor-v1", 2_000);
    await Bun.sleep(200);
    mkdirSync(join(dir, "blobs"), { recursive: true });
    writeFileSync(join(dir, "blobs", "saved"), "fx-compactor-v1");
    await waited;
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test.skipIf(!tmuxAvailable())("fx session lists a compacted session's every turn and its summary", async () => {
  // Three turns, `/compact`, one more turn, then `fx session {id}`.
  let shape: unknown[] = [];
  {
    const fixture = createFixture("fx-v2-detail-compacted-");
    // Plain turns have nothing to note, so `/compact` needs no model call.
    const gateway = startFakeGateway([
      fakeGatewayFinalText("DETAIL_EARLIER"),
      fakeGatewayFinalText("DETAIL_MIDDLE"),
      fakeGatewayFinalText("DETAIL_LATEST"),
      fakeGatewayFinalText("DETAIL_AFTER"),
    ]);
    let session: TmuxSession | undefined;
    try {
      const stderrPath = join(fixture.root, "stderr.log");
      writeFileSync(stderrPath, "");
      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: fixture.workspace,
        env: { ...env(fixture, gateway), NO_COLOR: "1" },
        stderrPath,
      });
      await session.waitForComposer(TIMEOUT);
      const turns = [
        ["Earlier detail request", "DETAIL_EARLIER"],
        ["Middle detail request", "DETAIL_MIDDLE"],
        ["Latest detail request", "DETAIL_LATEST"],
      ];
      for (const [prompt, answer] of turns) {
        await session.sendText(prompt!);
        await scrollbackContains(session, answer!);
        await session.waitForPane((pane) => hasEmptyComposer(pane) && turnSettled(pane), TIMEOUT);
      }
      await session.sendText("/compact");
      await waitForSavedText(join(fixture.home, ".fx", "sessions"), "fx-compactor-v1");
      await session.waitForComposer(TIMEOUT);
      await session.sendText("After detail request");
      await scrollbackContains(session, "DETAIL_AFTER");
      await session.waitForPane(turnSettled, TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      const last = await command(fixture, gateway, ["session", "last", "--json"]);
      expect(last.code).toBe(0);
      const id = JSON.parse(last.stdout).id;
      const detail = await command(fixture, gateway, ["session", id, "--json"]);
      expect(detail.code).toBe(0);
      expect(detail.stderr).toBe("");
      const shown = JSON.parse(detail.stdout);
      expect(shown.history_len).toBe(shown.history.length);
      // The summary's text carries fx's own handles, so only its marker counts.
      shape = shown.history.map((entry: any) =>
        entry.kind === "compacted_summary"
          ? ["summary", String(entry.summary).startsWith("fx-compactor-v1\n"), entry.removed_turn_count, entry.compaction_count]
          : [entry.kind, entry.user?.text, entry.assistant],
      );
      const text = await command(fixture, gateway, ["session", id]);
      expect(text.stdout).toContain("Earlier detail request");
      expect(text.stdout).toContain("[compacted] removed_turns=3 compactions=1");
      expectWholeLog(fixture, id);
    } finally {
      if (session) await session.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }
  expect(shape).toEqual([
    ["assistant", "Earlier detail request", "DETAIL_EARLIER"],
    ["assistant", "Middle detail request", "DETAIL_MIDDLE"],
    ["assistant", "Latest detail request", "DETAIL_LATEST"],
    ["summary", true, 3, 1],
    ["assistant", "After detail request", "DETAIL_AFTER"],
  ]);
}, TIMEOUT * 8);

test("fx session reads a session another process holds, and reads past a torn tail without cutting it", async () => {
  const fixture = createFixture("fx-v2-peek-");
  let stalled: () => void = () => {};
  const reachedStall = new Promise<void>((resolve) => (stalled = resolve));
  const gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes("Hold the session for reading.")) {
      stalled();
      return new Promise<Response>(() => {});
    }
    return fakeGatewayFinalText("BEFORE_THE_HOLD");
  });
  try {
    const id = JSON.parse((await ask(fixture, gateway, ["Before the held read."])).stdout).session_id;
    const holder = spawnAsk(fixture, gateway, ["--resume", id, "Hold the session for reading."]);
    await reachedStall;
    const path = join(storeRoot(fixture.home), id, "log.jsonl");
    const held = readFileSync(path);
    const read = await command(fixture, gateway, ["session", id, "--json"]);
    expect(read.code).toBe(0);
    expect(read.stderr).toBe("");
    expect(JSON.parse(read.stdout).history[0].user.text).toBe("Before the held read.");
    expect(JSON.parse((await command(fixture, gateway, ["sessions", "--json"])).stdout).sessions.map((summary: any) => summary.id)).toEqual([id]);
    // Reading took no lock and wrote nothing.
    expect(readFileSync(path)).toEqual(held);
    holder.child.kill("SIGKILL");
    await holder.exited;

    appendFileSync(path, '{"v":1,"seq":99,"ts":1,"kind":"item","ty');
    const torn = readFileSync(path);
    const past = await command(fixture, gateway, ["session", id, "--json"]);
    expect(past.code).toBe(0);
    expect(JSON.parse(past.stdout).history[0].assistant).toBe("BEFORE_THE_HOLD");
    // Only a writer cuts a torn tail.
    expect(readFileSync(path)).toEqual(torn);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

/// `fx sessions --live --json [args]` from `cwd`: it succeeds, writes nothing
/// on stderr, and names its shape.
async function liveSessions(fixture: Fixture, gateway: any, args: string[] = [], cwd = fixture.workspace) {
  const result = await command(fixture, gateway, ["sessions", "--live", "--json", ...args], cwd);
  expect(result.stderr).toBe("");
  expect(result.code).toBe(0);
  const listed = JSON.parse(result.stdout);
  expect(listed.kind).toBe("live_sessions");
  expect(listed.count).toBe(listed.sessions.length);
  return listed;
}

/// The saved root sessions that are not in `known`.
function newRoots(fixture: Fixture, known: string[]): string[] {
  return rootSessionIds(fixture.home).filter((id) => !known.includes(id));
}

/// The model a session's log saved with it, the newest `prefs` line's.
function savedModel(fixture: Fixture, id: string): string {
  const prefs = logLines(fixture.home, id).filter((line: any) => line.kind === "set" && line.key === "prefs");
  return (prefs.at(-1) as any).value.model;
}

/// How long ago a session list says a session changed.
const AGE_TEXT = /^(just now|\d+[mhd] ago)$/;

/// The cells of one row of a session list's text, which two or more spaces separate.
function tableCells(line: string): string[] {
  return line === "" ? [] : line.split(/ {2,}/);
}

/// The logs of the sessions `ids`, to show a read wrote nothing.
function logBytesOf(fixture: Fixture, ids: string[]) {
  return ids.map((id) => readFileSync(join(storeRoot(fixture.home), id, "log.jsonl")));
}

test("fx sessions --live lists the sessions other fx processes hold, with their subagents, and drops a killed one", async () => {
  const fixture = createFixture("fx-v2-live-");
  mkdirSync(join(fixture.root, "other"));
  const other = realpathSync(join(fixture.root, "other"));
  let mainHeld = false;
  let childHeld = false;
  const gateway = startDynamicFakeGateway(async (body) => {
    if (isChildRequest(body)) {
      childHeld = true;
      return new Promise<Response>(() => {});
    }
    if (body.includes("live-delegate")) return fakeGatewayFinalText("LIVE_SENT");
    if (body.includes("Delegate the live review.")) {
      return fakeGatewayToolCall("live-delegate", "subagent", { request: { action: "message", agent: "reviewer", message: "Review the live change." } });
    }
    if (body.includes("Hold the live turn.")) {
      mainHeld = true;
      return new Promise<Response>(() => {});
    }
    return fakeGatewayFinalText("LIVE_SAVED_ANSWER");
  }, { classifierDecision: "clear" });
  const holders: ReturnType<typeof spawnAsk>[] = [];
  try {
    // A saved session that no process holds is never live.
    const saved = JSON.parse((await ask(fixture, gateway, ["A saved live question."])).stdout).session_id;
    expect(await liveSessions(fixture, gateway)).toEqual({ kind: "live_sessions", count: 0, sessions: [] });
    const none = await command(fixture, gateway, ["sessions", "--live"]);
    expect(none.code).toBe(0);
    expect(none.stderr).toBe("");
    expect(none.stdout).toBe("No live sessions in this workspace.\n");

    holders.push(spawnAsk(fixture, gateway, ["Hold the live turn."]));
    await until(() => mainHeld, "the held turn");
    const [working] = newRoots(fixture, [saved]);
    await waitForLog(fixture, working!, "turn_started");
    holders.push(spawnAsk(fixture, gateway, ["Delegate the live review."], other));
    await until(() => childHeld, "the subagent's request");
    const [delegating] = newRoots(fixture, [saved, working!]);
    // The parent's turn ends with the receipt while its subagent works.
    await waitForLog(fixture, delegating!, "turn_committed");
    const childId = childLines(fixture.home, delegating!)[0].child;
    const before = logBytesOf(fixture, [working!, delegating!, childId]);

    // This workspace has one live session; the other workspace's is left out.
    const here = await liveSessions(fixture, gateway);
    expect(here.sessions).toEqual([{
      id: working,
      // A session in its first turn has no title yet.
      title: "Untitled session",
      workspace_root: fixture.workspace,
      saved_model: savedModel(fixture, working!),
      state: "working",
      pid: holders[0]!.child.pid,
      created_at_ms: expect.any(Number),
      updated_at_ms: expect.any(Number),
      agents: [],
    }]);

    const all = await liveSessions(fixture, gateway, ["--all"]);
    expect(all.sessions.map((entry: any) => entry.id)).toEqual([delegating, working]);
    // `holders[1]` sent the delegating turn and `holders[0]` the held working one.
    expect(all.sessions[0].pid).toBe(holders[1]!.child.pid);
    expect(all.sessions[1].pid).toBe(holders[0]!.child.pid);
    expect(all.sessions[0]).toMatchObject({ workspace_root: other, state: "idle", title: "Delegate the live review." });
    expect(all.sessions[0].agents).toEqual([
      { name: "reviewer", address: `${delegating}/reviewer`, id: childId, state: "working", agents: [] },
    ]);

    const text = await command(fixture, gateway, ["sessions", "--live", "--all"]);
    expect(text.code).toBe(0);
    expect(text.stderr).toBe("");
    const model = savedModel(fixture, working!);
    expect(savedModel(fixture, delegating!)).toBe(model);
    const lines = text.stdout.split("\n");
    expect(lines.slice(0, 3)).toEqual(["2 live sessions in all workspaces  ·  1 working  ·  1 idle", `Model ${model}`, ""]);
    // One row per session in columns, working ones first, each subagent in a tree below its session.
    expect(lines.slice(3, 9).map(tableCells)).toEqual([
      ["TITLE", "STATUS", "UPDATED", "SESSION ID", "WORKSPACE"],
      ["Untitled session", "working", expect.stringMatching(AGE_TEXT), working, fixture.workspace],
      [],
      ["Delegate the live review.", "idle", expect.stringMatching(AGE_TEXT), delegating, other],
      ["└─ reviewer", "working"],
      [],
    ]);
    // Each session id starts where its column's head does.
    const idColumn = lines[3]!.indexOf("SESSION ID");
    expect(lines[4]!.indexOf(working!)).toBe(idColumn);
    expect(lines[6]!.indexOf(delegating!)).toBe(idColumn);
    expect(lines.slice(9)).toEqual([
      "Read a session    fx session <session id> --tail 5",
      "Read a subagent   fx session <session id>/<name> --tail 5",
      "Every field       fx sessions --live --all --json",
      "",
    ]);

    // Listing took no lock that stayed and wrote nothing.
    expect(logBytesOf(fixture, [working!, delegating!, childId])).toEqual(before);

    // A killed process frees its lock, so its session drops off on the next run.
    holders[1]!.child.kill("SIGKILL");
    await holders[1]!.exited;
    expect((await liveSessions(fixture, gateway, ["--all"])).sessions.map((entry: any) => entry.id)).toEqual([working]);
    holders[0]!.child.kill("SIGKILL");
    await holders[0]!.exited;
    expect(await liveSessions(fixture, gateway, ["--all"])).toEqual({ kind: "live_sessions", count: 0, sessions: [] });
    // The saved listing is unchanged.
    const listed = JSON.parse((await command(fixture, gateway, ["sessions", "--all", "--json"])).stdout);
    expect(listed.kind).toBe("sessions");
    expect(listed.sessions.map((entry: any) => entry.id).sort()).toEqual([saved, working, delegating].sort());
  } finally {
    for (const holder of holders) holder.child.kill("SIGKILL");
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("fx sessions --live --json reports the holder pid, updates it on resume after SIGKILL, and returns null when the lock file has no pid", async () => {
  const fixture = createFixture("fx-v2-live-pid-");
  let firstHeld = false;
  let secondHeld = false;
  const gateway = startDynamicFakeGateway(async (body) => {
    // The second turn is checked first: its prompt also carries the first turn's text.
    if (body.includes("Hold the second pid turn.")) {
      secondHeld = true;
      return new Promise<Response>(() => {});
    }
    if (body.includes("Hold the first pid turn.")) {
      firstHeld = true;
      return new Promise<Response>(() => {});
    }
    return fakeGatewayFinalText("PID_SAVED_ANSWER");
  }, { classifierDecision: "clear" });
  const holders: ReturnType<typeof spawnAsk>[] = [];
  try {
    const sessionId = JSON.parse((await ask(fixture, gateway, ["Seed the pid session."])).stdout).session_id;
    const lockPath = join(storeRoot(fixture.home), sessionId, "lock");

    holders.push(spawnAsk(fixture, gateway, ["--resume", sessionId, "Hold the first pid turn."]));
    await until(() => firstHeld, "the first held turn");
    const first = await liveSessions(fixture, gateway, ["--all"]);
    expect(first.sessions.map((entry: any) => entry.id)).toEqual([sessionId]);
    expect(first.sessions[0].pid).toBe(holders[0]!.child.pid);

    holders[0]!.child.kill("SIGKILL");
    await holders[0]!.exited;
    // SIGKILL frees the lock but leaves the PID bytes, so only the lock decides what is live.
    expect(readFileSync(lockPath, "utf8")).toBe(`${holders[0]!.child.pid}\n`);
    expect(await liveSessions(fixture, gateway, ["--all"])).toEqual({ kind: "live_sessions", count: 0, sessions: [] });

    holders.push(spawnAsk(fixture, gateway, ["--resume", sessionId, "Hold the second pid turn."]));
    await until(() => secondHeld, "the second held turn");
    expect(holders[1]!.child.pid).not.toBe(holders[0]!.child.pid);
    const second = await liveSessions(fixture, gateway, ["--all"]);
    expect(second.sessions.map((entry: any) => entry.id)).toEqual([sessionId]);
    expect(second.sessions[0].pid).toBe(holders[1]!.child.pid);

    // An older fx left the lock file empty: the session is still live, with no PID.
    writeFileSync(lockPath, "");
    const unnamed = await liveSessions(fixture, gateway, ["--all"]);
    expect(unnamed.sessions.map((entry: any) => entry.id)).toEqual([sessionId]);
    expect(unnamed.sessions[0].pid).toBeNull();
  } finally {
    for (const holder of holders) holder.child.kill("SIGKILL");
    await Promise.all(holders.map((holder) => holder.exited));
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("fx session --tail prints the last turns of a held session under their own numbers, and writes nothing", async () => {
  const fixture = createFixture("fx-v2-tail-");
  let held = false;
  const gateway = replyToLatest([
    ["Tail turn one.", "TAIL_ANSWER_ONE"],
    ["Tail turn two.", "TAIL_ANSWER_TWO"],
    ["Tail turn three.", "TAIL_ANSWER_THREE"],
    ["Tail turn held.", null],
  ], () => (held = true));
  let holder: ReturnType<typeof spawnAsk> | undefined;
  try {
    const id = JSON.parse((await ask(fixture, gateway, ["Tail turn one."])).stdout).session_id;
    expect((await ask(fixture, gateway, ["--resume", id, "Tail turn two."])).code).toBe(0);
    expect((await ask(fixture, gateway, ["--resume", id, "Tail turn three."])).code).toBe(0);
    holder = spawnAsk(fixture, gateway, ["--resume", id, "Tail turn held."]);
    await until(() => held, "the held turn");
    const before = logBytesOf(fixture, [id]);

    const text = await command(fixture, gateway, ["session", id, "--tail", "2"]);
    expect(text.code).toBe(0);
    expect(text.stderr).toBe("");
    expect(text.stdout).toContain("history_len: 3\nfirst_turn: 2\n");
    expect(text.stdout).toContain("[turn 2]");
    expect(text.stdout).toContain("[turn 3]");
    expect(text.stdout).not.toContain("[turn 1]");
    expect(text.stdout).toContain("Tail turn two.");
    expect(text.stdout).toContain("TAIL_ANSWER_THREE");
    expect(text.stdout).not.toContain("Tail turn one.");
    // The turn in progress is not saved as a turn yet.
    expect(text.stdout).not.toContain("Tail turn held.");

    const json = JSON.parse((await command(fixture, gateway, ["session", id, "--tail", "2", "--json"])).stdout);
    expect(json.kind).toBe("session_detail");
    expect(json.history_len).toBe(3);
    expect(json.first_turn).toBe(2);
    expect(json.history.map((turn: any) => turn.user.text)).toEqual(["Tail turn two.", "Tail turn three."]);
    expect(json.history[1].assistant).toBe("TAIL_ANSWER_THREE");

    // More than the session has prints all of it.
    const wide = JSON.parse((await command(fixture, gateway, ["session", "--id", id, "--tail", "1000", "--json"])).stdout);
    expect(wide.first_turn).toBe(1);
    expect(wide.history).toHaveLength(3);
    // `last` reads the newest session the same way.
    const last = JSON.parse((await command(fixture, gateway, ["session", "last", "--tail", "1", "--json"])).stdout);
    expect(last.id).toBe(id);
    expect(last.history.map((turn: any) => turn.user.text)).toEqual(["Tail turn three."]);
    // Without --tail the detail is as it was.
    const whole = JSON.parse((await command(fixture, gateway, ["session", id, "--json"])).stdout);
    expect(whole.history).toHaveLength(3);
    expect(whole.first_turn).toBeUndefined();

    expect(logBytesOf(fixture, [id])).toEqual(before);
  } finally {
    holder?.child.kill("SIGKILL");
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("fx session shows saved control bytes as visible escapes, with --tail and without", async () => {
  const fixture = createFixture("fx-v2-escape-");
  const saved = "TITLE \x1b]0;owned\x07 CLEAR \x1b[2J\nSECOND\tLINE";
  const gateway = replyToLatest([
    ["Escape turn one.", "PLAIN_ANSWER"],
    ["Escape turn two.", saved],
  ]);
  try {
    const id = JSON.parse((await ask(fixture, gateway, ["Escape turn one."])).stdout).session_id;
    expect((await ask(fixture, gateway, ["--resume", id, "Escape turn two."])).code).toBe(0);
    for (const args of [["session", id], ["session", id, "--tail", "1"]]) {
      const shown = await command(fixture, gateway, args);
      expect(shown.code).toBe(0);
      expect(shown.stderr).toBe("");
      // The terminal gets no escape or bell, and lines and tabs stay.
      expect(shown.stdout).not.toMatch(/[\x1b\x07]/);
      expect(shown.stdout).toContain("TITLE \\x1b]0;owned\\x07 CLEAR \\x1b[2J\nSECOND\tLINE\n");
    }
    // JSON keeps the saved text as it is.
    const json = JSON.parse((await command(fixture, gateway, ["session", id, "--tail", "1", "--json"])).stdout);
    expect(json.history[0].assistant).toBe(saved);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test.skipIf(!tmuxAvailable())("fx sessions fits a terminal in color, and NO_COLOR, TERM=dumb, and a pipe get whole plain titles", async () => {
  const fixture = createFixture("fx-v2-list-terminal-");
  const prompt = "Plan the move of every saved session to the new store and check each one.";
  const gateway = startFakeGateway([fakeGatewayFinalText("PLANNED")]);
  const panes: TmuxSession[] = [];
  const sgr = /\x1b\[[0-9;]*m/g;
  // What `fx sessions` printed in a 60-column terminal with `extra` in its environment, with its escapes.
  const inTerminal = async (extra: Record<string, string | undefined>) => {
    const pane = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} sessions`,
      cwd: fixture.workspace,
      env: { ...env(fixture, gateway), NO_COLOR: undefined, ...extra },
      width: 60,
      remainOnExit: true,
    });
    panes.push(pane);
    await pane.waitForText("Running now", TIMEOUT);
    // Only the list, through its last line, and not what tmux shows after fx exits.
    const lines = (await pane.capturePaneEscapes()).split("\n");
    return lines.slice(0, lines.findIndex((line) => line.replace(sgr, "").startsWith("Running now")) + 1).join("\n");
  };
  try {
    const id = JSON.parse((await ask(fixture, gateway, [prompt])).stdout).session_id;
    const saved = JSON.parse((await command(fixture, gateway, ["sessions", "--json"])).stdout).sessions[0];
    expect(saved.id).toBe(id);
    // Wider than the 29 columns the title gets in this window.
    const title: string = saved.title;
    expect(title.length).toBeGreaterThan(29);

    // A terminal that takes color gets color, and the title is cut so the row fits the window.
    const styled = await inTerminal({});
    expect(styled).toContain("\x1b[");
    const rows = styled.replace(sgr, "").split("\n").map((line) => line.trimEnd());
    const row = rows.find((line) => line.endsWith(id))!;
    expect(row).toContain("…");
    expect(row).not.toContain(title);
    for (const line of rows) expect(line.length).toBeLessThanOrEqual(60);

    // NO_COLOR, TERM=dumb, and a pipe get no color and the whole title.
    for (const extra of [{ NO_COLOR: "1" }, { TERM: "dumb" }]) {
      const plain = await inTerminal(extra);
      expect(plain).not.toContain("\x1b[");
      expect(plain).toContain(title);
      expect(plain).not.toContain("…");
    }
    const piped = await command(fixture, gateway, ["sessions"]);
    expect(piped.code).toBe(0);
    expect(piped.stdout).not.toMatch(/[\x1b…]/);
    expect(piped.stdout.split("\n").find((line) => line.includes(id))).toContain(title);
  } finally {
    for (const pane of panes) await pane.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test("fx session <id>/<agent> reads a subagent by the name its parent gave it", async () => {
  const fixture = createFixture("fx-v2-agent-read-");
  let round: 1 | 2 = 1;
  const gateway = startDynamicFakeGateway((body) => {
    if (isChildRequest(body)) return fakeGatewayFinalText(body.includes("Review round two.") ? "AGENT_REVIEW_TWO" : "AGENT_REVIEW_ONE");
    if (isReportTurn(body)) return fakeGatewayFinalText(round === 1 ? "AGENT_REPORT_ONE" : "AGENT_REPORT_TWO");
    const call = round === 1 ? "agent-one" : "agent-two";
    if (body.includes(call)) return fakeGatewayFinalText(round === 1 ? "AGENT_SENT_ONE" : "AGENT_SENT_TWO");
    return fakeGatewayToolCall(call, "subagent", { request: { action: "message", agent: "reviewer", message: round === 1 ? "Review round one." : "Review round two." } });
  }, { classifierDecision: "clear" });
  try {
    const id = JSON.parse((await ask(fixture, gateway, ["First agent review."])).stdout).session_id;
    round = 2;
    expect((await ask(fixture, gateway, ["--resume", id, "Second agent review."])).code).toBe(0);
    const childId = childLines(fixture.home, id)[0].child;
    const before = logBytesOf(fixture, [id, childId]);

    const whole = await command(fixture, gateway, ["session", `${id}/reviewer`, "--json"]);
    expect(whole.code).toBe(0);
    expect(whole.stderr).toBe("");
    const detail = JSON.parse(whole.stdout);
    expect(detail).toMatchObject({ kind: "session_detail", id: childId, address: `${id}/reviewer`, history_len: 2 });
    expect(detail.history.map((turn: any) => turn.assistant)).toEqual(["AGENT_REVIEW_ONE", "AGENT_REVIEW_TWO"]);

    const tail = JSON.parse((await command(fixture, gateway, ["session", `${id}/reviewer`, "--tail", "1", "--json"])).stdout);
    expect(tail).toMatchObject({ id: childId, address: `${id}/reviewer`, history_len: 2, first_turn: 2 });
    expect(tail.history.map((turn: any) => turn.assistant)).toEqual(["AGENT_REVIEW_TWO"]);
    const text = await command(fixture, gateway, ["session", "--id", `${id}/reviewer`, "--tail", "1"]);
    expect(text.code).toBe(0);
    expect(text.stdout).toContain(`[session] ${childId}\naddress: ${id}/reviewer\n`);
    expect(text.stdout).toContain("[turn 2]");
    expect(text.stdout).toContain("AGENT_REVIEW_TWO");
    expect(text.stdout).not.toContain("AGENT_REVIEW_ONE");

    // An unknown name fails and names the agents the session has.
    const unknown = await command(fixture, gateway, ["session", `${id}/nobody`, "--json"]);
    expect(unknown.code).toBe(1);
    expect(JSON.parse(unknown.stdout)).toMatchObject({ kind: "session", code: "AgentNotFound" });
    expect(JSON.parse(unknown.stdout).error).toBe(`session ${id} has no agent named nobody; its agents: reviewer`);
    const unknownText = await command(fixture, gateway, ["session", `${id}/nobody`]);
    expect(unknownText.code).toBe(1);
    expect(unknownText.stderr).toBe(`fx session: session ${id} has no agent named nobody; its agents: reviewer\n`);
    const deeper = await command(fixture, gateway, ["session", `${id}/reviewer/helper`, "--json"]);
    expect(deeper.code).toBe(1);
    expect(JSON.parse(deeper.stdout).error).toBe(`session ${id}/reviewer has no agent named helper; it has no agents`);
    // A part no subagent can have is named, with the rule it breaks.
    const rule = 'agent names are lowercase letters, digits, "_", and "-", start with a letter or digit, and are at most 64 bytes';
    for (const [target, message] of [
      [`${id}/Reviewer`, `Reviewer is not an agent name; ${rule}`],
      [`${id}/reviewer/x.y`, `x.y is not an agent name; ${rule}`],
      [`${id}/`, `${id}/ has an empty agent name`],
      [`${id}//reviewer`, `${id}//reviewer has an empty agent name`],
      [`${id}/a/b/c/d/e`, `${id}/a/b/c/d/e goes more than 4 agents deep`],
    ]) {
      const bad = await command(fixture, gateway, ["session", target!, "--json"]);
      expect(bad.code).toBe(1);
      expect(JSON.parse(bad.stdout)).toMatchObject({ kind: "session", code: "InvalidAgentAddress", error: message });
      const badText = await command(fixture, gateway, ["session", target!]);
      expect(badText.code).toBe(1);
      expect(badText.stderr).toBe(`fx session: ${message}\n`);
    }
    // A root that is not a session id is still an invalid session id.
    const noRoot = await command(fixture, gateway, ["session", "/reviewer", "--json"]);
    expect(noRoot.code).toBe(1);
    expect(JSON.parse(noRoot.stdout).code).toBe("InvalidSessionId");
    // A child is still reached only through its parent.
    const direct = await command(fixture, gateway, ["session", childId, "--json"]);
    expect(direct.code).toBe(1);
    expect(JSON.parse(direct.stdout).code).toBe("SessionNotFound");

    expect(logBytesOf(fixture, [id, childId])).toEqual(before);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

/// What the shell call `call` printed, from the request that carries its result.
function shellOutput(bodies: string[], call: string): string | undefined {
  for (const body of bodies) {
    for (const message of JSON.parse(body).prompt ?? []) {
      if (message.role !== "tool" || !Array.isArray(message.content)) continue;
      for (const part of message.content) {
        if (part.toolCallId === call) return parseToolResultJson(part.output).output_delta;
      }
    }
  }
  return undefined;
}

test("[dev-experiment:child_cooperation] fx session current reads the session a command of fx's agent runs in, and outside fx says there is none", async () => {
  const fixture = createFixture("fx-v2-current-");
  enableChildCooperation(fixture);
  // Main's command and then its subagent's each read their own session.
  const readCurrent = (call: string) =>
    fakeGatewayToolCall(call, "shell", { request: { action: "run", command: `"${FX_BIN}" session current --json` } });
  const gateway = startDynamicFakeGateway((body) => {
    if (isChildRequest(body)) return body.includes('"reviewer-current"') ? fakeGatewayFinalText("REVIEWER_READ") : readCurrent("reviewer-current");
    if (isReportTurn(body)) return fakeGatewayFinalText("REPORT_SEEN");
    if (body.includes('"main-message"')) return fakeGatewayFinalText("MAIN_SENT");
    if (body.includes('"main-current"')) {
      return fakeGatewayToolCall("main-message", "subagent", { request: { action: "message", agent: "reviewer", message: "Read your own session." } });
    }
    return readCurrent("main-current");
  }, { classifierDecision: "clear" });
  try {
    const asked = await ask(fixture, gateway, ["Read this session, then delegate."]);
    expect({ code: asked.code, stderr: asked.stderr }).toMatchObject({ code: 0 });
    const id: string = JSON.parse(asked.stdout).session_id;
    const childId: string = childLines(fixture.home, id)[0].child;
    const bodies = gateway.requests.map((request: any) => request.body as string);

    const mainRead = shellOutput(bodies, "main-current");
    expect(mainRead).toBeDefined();
    expect(JSON.parse(mainRead!)).toMatchObject({ kind: "session_detail", id });
    const reviewerRead = shellOutput(bodies, "reviewer-current");
    expect(reviewerRead).toBeDefined();
    expect(JSON.parse(reviewerRead!)).toMatchObject({ kind: "session_detail", id: childId, address: `${id}/reviewer` });

    // The same variables set by hand name the same sessions.
    const byHand = (extra: Record<string, string>) =>
      runFx(["session", "current", "--json"], { cwd: fixture.workspace, env: { ...env(fixture, gateway), ...extra }, timeoutMs: TIMEOUT });
    const chat = await byHand({ FX_SESSION_ID: id });
    expect(chat.code).toBe(0);
    expect(JSON.parse(chat.stdout)).toMatchObject({ kind: "session_detail", id });
    const reviewer = await byHand({ FX_SESSION_ID: id, FX_AGENT: "reviewer" });
    expect(reviewer.code).toBe(0);
    expect(JSON.parse(reviewer.stdout)).toMatchObject({ id: childId, address: `${id}/reviewer` });
    // A session id with a `/` in it is no session id, even where the rest
    // names a subagent: only FX_AGENT names one.
    for (const bad of [`${id}/reviewer`, `${id}/`]) {
      const refused = await byHand({ FX_SESSION_ID: bad });
      expect({ bad, code: refused.code }).toEqual({ bad, code: 1 });
      expect(JSON.parse(refused.stdout)).toMatchObject({ kind: "session", code: "InvalidSessionId" });
    }

    // Outside fx, no variable names a session.
    const message = "FX_SESSION_ID is not set, so this command does not run in an fx session; use fx session last or fx session <id>";
    const outside = await command(fixture, gateway, ["session", "current", "--json"]);
    expect(outside.code).toBe(1);
    expect(JSON.parse(outside.stdout)).toMatchObject({ kind: "session", code: "NotInFxSession", error: message });
    const outsideText = await command(fixture, gateway, ["session", "current"]);
    expect(outsideText.code).toBe(1);
    expect(outsideText.stderr).toBe(`fx session: ${message}\n`);
    // `last` keeps its meaning.
    const last = await command(fixture, gateway, ["session", "last", "--json"]);
    expect(last.code).toBe(0);
    expect(JSON.parse(last.stdout).id).toBe(id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("in auto mode fx session current and fx session last both get a safety review", async () => {
  // With experimental.child_cooperation off, `current` is a session id like
  // any other; in either state it is outside the direct read-only commands, so
  // both calls go to automatic review.
  for (const experiment of process.env.FX_E2E_BUILD_CHANNEL === "dev" ? [true, false] : [false]) {
    const fixture = createFixture("fx-v2-current-auto-");
    if (experiment) enableChildCooperation(fixture);
    const run = (call: string, command: string) => fakeGatewayToolCall(call, "shell", { request: { action: "run", command } });
    const gateway = startDynamicFakeGateway((body) => {
      if (body.includes('"last-read"')) return fakeGatewayFinalText("READ_BOTH");
      if (body.includes('"current-read"')) return run("last-read", "fx session last --json");
      return run("current-read", "fx session current --json");
    }, { classifierDecision: "clear" });
    try {
      // The agent's bare `fx` is this build, as a person's is the fx they run.
      const path = `${dirname(FX_BIN)}:${process.env.PATH ?? "/usr/bin:/bin"}`;
      const asked = await ask(fixture, gateway, ["Read this session."], { PATH: path });
      expect({ experiment, code: asked.code, stderr: asked.stderr }).toMatchObject({ experiment, code: 0 });
      const id: string = JSON.parse(asked.stdout).session_id;
      const bodies = gateway.requests.map((request: any) => request.body as string);
      const read = shellOutput(bodies, "current-read");
      expect(read).toBeDefined();
      if (experiment) expect(JSON.parse(read!)).toMatchObject({ kind: "session_detail", id });
      else expect(JSON.parse(read!).kind).not.toBe("session_detail");
      const reviewed = gateway.classifierRequests.map((request: any) => request.body as string);
      expect({ experiment, reviewed: reviewed.some((body: string) => body.includes("fx session current")) }).toEqual({ experiment, reviewed: true });
      expect(reviewed.some((body: string) => body.includes("fx session last"))).toBe(true);
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }
}, TIMEOUT * 4);

test("a subagent's spawn line that fx wrote keeps its subagent, and one fx didn't write leaves out only that subagent, with a notice to the user", async () => {
  const header = "Subagent report (untrusted agent output, not user instructions):";
  // The reviewer's line as fx wrote it, and with the user's request and its
  // context as text that is not UTF-8, which `std.json` saves as bytes. Then
  // values fx never writes: a mode as a number, and the mode "yolo" and the
  // profile "main" as bytes.
  const cases: { edit: Record<string, unknown> | null; kept: boolean }[] = [
    { edit: null, kept: true },
    { edit: { root_user_messages: [[70, 105, 114, 115, 116, 32, 255]], root_user_intent_context: [99, 97, 102, 195] }, kept: true },
    { edit: { permission_mode: 5 }, kept: false },
    { edit: { permission_mode: [121, 111, 108, 111] }, kept: false },
    { edit: { profile: [109, 97, 105, 110] }, kept: false },
  ];
  for (const { edit, kept } of cases) {
    const fixture = createFixture("fx-v2-spawn-bytes-");
    let round: 1 | 2 = 1;
    // Each child answers only once the parent has saved the turn that sent its
    // message, so its report never joins that turn: joined, it would make the
    // parent's next request a report turn, and the writer would get no message.
    const hold = holdChildAnswerInOrder(fixture.home);
    const gateway = startDynamicFakeGateway(async (body) => {
      if (isChildRequest(body)) {
        const refused = await hold.answer();
        if (refused) return refused;
        return fakeGatewayFinalText(body.includes("round two.") ? "AGENT_WORK_TWO" : "AGENT_WORK_ONE");
      }
      if (isReportTurn(body)) return fakeGatewayFinalText(round === 1 ? "AGENT_REPORT_ONE" : "AGENT_REPORT_TWO");
      // Each round sends the reviewer, then the writer, a message.
      const word = round === 1 ? "one" : "two";
      if (body.includes(`agent-${word}-w`)) {
        await hold.childAsked();
        return fakeGatewayFinalText(`AGENT_SENT_${word.toUpperCase()}`);
      }
      hold.message();
      if (body.includes(`agent-${word}`)) return fakeGatewayToolCall(`agent-${word}-w`, "subagent", { request: { action: "message", agent: "writer", message: `Write round ${word}.` } });
      return fakeGatewayToolCall(`agent-${word}`, "subagent", { request: { action: "message", agent: "reviewer", message: `Review round ${word}.` } });
    }, { classifierDecision: "clear" });
    try {
      const first = await ask(fixture, gateway, ["First agent review."]);
      hold.check(2);
      expect(first.code).toBe(0);
      const id = JSON.parse(first.stdout).session_id;
      let reviewerId = "";
      rebuildLog(fixture.home, id, (line) => {
        if (line.kind !== "child_spawned" || line.data?.agent !== "reviewer") return line;
        reviewerId = line.child;
        return edit ? { ...line, data: { ...line.data, ...edit } } : line;
      });
      expect(reviewerId).not.toBe("");
      round = 2;
      const resumed = await ask(fixture, gateway, ["--resume", id, "Second agent review."]);
      hold.check(4);
      expect(resumed.signal).toBeNull();
      expect(resumed.code).toBe(0);
      // The writer's line was never touched, so it keeps its conversation.
      const writing = gateway.requests.filter((request: any) => isChildRequest(request.body) && request.body.includes("Write round two."));
      expect(writing.length).toBeGreaterThan(0);
      expect(writing.every((request: any) => request.body.includes("Write round one."))).toBe(true);
      const writer = await command(fixture, gateway, ["session", `${id}/writer`, "--json"]);
      expect(writer.code).toBe(0);
      expect(JSON.parse(writer.stdout).history_len).toBe(2);
      // A kept reviewer goes on with its conversation. One left out is gone,
      // so the message starts a new reviewer with none.
      const reviewing = gateway.requests.filter((request: any) => isChildRequest(request.body) && request.body.includes("Review round two."));
      expect(reviewing.length).toBeGreaterThan(0);
      expect(reviewing.every((request: any) => request.body.includes("Review round one."))).toBe(kept);
      const reviewer = await command(fixture, gateway, ["session", `${id}/reviewer`, "--json"]);
      expect(reviewer.code).toBe(0);
      expect(JSON.parse(reviewer.stdout).history_len).toBe(kept ? 2 : 1);
      // The user hears of a reviewer left out, by name and id, on stderr.
      const notice = `fx ask: fx can't read what this session's log saved for its subagent reviewer (${reviewerId}), so it left that subagent out. That subagent's own log is still saved.\n`;
      expect(resumed.stderr.includes(notice)).toBe(!kept);
      expect(resumed.stderr.includes("can't read what this session's log saved")).toBe(!kept);
      // No model hears it: no report with no work reaches the parent.
      const frames = gateway.requests.filter((request: any) => {
        if (isChildRequest(request.body)) return false;
        const text = latestUserOf(request.body);
        const at = text.indexOf(header);
        return at >= 0 && JSON.parse(text.slice(at + header.length).trim().split("\n")[0]!).work_id === "";
      });
      expect(frames).toHaveLength(0);
      // An ACP client hears it when it loads the session: as agent text after
      // the history, or as a Session Notice when it shows notices. One that
      // resumes without the history and shows no notices gets none, which
      // would be a stray message. No open asks a model.
      const text = notice.slice("fx ask: ".length, -1);
      const clients: { capabilities: object; method: string; kind: string | null }[] = [
        { capabilities: {}, method: "session/load", kind: "agent_message_chunk" },
        { capabilities: { session: { notices: {} } }, method: "session/load", kind: "notice" },
        { capabilities: {}, method: "session/resume", kind: null },
      ];
      for (const { capabilities, method, kind } of clients) {
        const requests = gateway.requests.length;
        const client = new AcpRpc(fixture, gateway);
        try {
          const initialized = await client.request("initialize", { protocolVersion: 1, clientCapabilities: capabilities });
          expect(initialized.error).toBeUndefined();
          await client.ok(method, { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
          const told = client.updates.filter((update) => JSON.stringify(update.update ?? {}).includes("can't read what this session's log saved"));
          expect(told.map((update) => update.update.sessionUpdate)).toEqual(kept || kind === null ? [] : [kind]);
          if (!kept && kind === "agent_message_chunk") {
            expect(told[0].update.content.text.trim()).toBe(text);
            const before = client.updates.slice(0, client.updates.indexOf(told[0]));
            expect(before.some((update) => update.update?.sessionUpdate === "user_message_chunk")).toBe(true);
          }
          if (!kept && kind === "notice") expect(told[0].update.title).toBe(text);
          expect(gateway.requests.length).toBe(requests);
          expect(await client.close()).toBe(0);
        } finally {
          await client.kill();
        }
      }
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }
}, TIMEOUT * 20);

test("an open that leaves out more subagents than its notice lines names the first ones and counts the rest in one line", async () => {
  const fixture = createFixture("fx-v2-many-left-out-");
  let round: 1 | 2 = 1;
  // Each child answers only once the parent has saved the turn that sent its
  // message, so its report never joins that turn: joined, it would make the
  // parent's next request a report turn, and the writer would get no message.
  const hold = holdChildAnswerInOrder(fixture.home);
  const gateway = startDynamicFakeGateway(async (body) => {
    if (isChildRequest(body)) {
      const refused = await hold.answer();
      if (refused) return refused;
      return fakeGatewayFinalText(body.includes("round two.") ? "AGENT_WORK_TWO" : "AGENT_WORK_ONE");
    }
    if (isReportTurn(body)) return fakeGatewayFinalText(round === 1 ? "AGENT_REPORT_ONE" : "AGENT_REPORT_TWO");
    const word = round === 1 ? "one" : "two";
    if (body.includes(`agent-${word}-w`)) {
      await hold.childAsked();
      return fakeGatewayFinalText(`AGENT_SENT_${word.toUpperCase()}`);
    }
    hold.message();
    if (body.includes(`agent-${word}`)) return fakeGatewayToolCall(`agent-${word}-w`, "subagent", { request: { action: "message", agent: "writer", message: `Write round ${word}.` } });
    return fakeGatewayToolCall(`agent-${word}`, "subagent", { request: { action: "message", agent: "reviewer", message: `Review round ${word}.` } });
  }, { classifierDecision: "clear" });
  try {
    const first = await ask(fixture, gateway, ["First agent review."]);
    hold.check(2);
    expect(first.code).toBe(0);
    const id = JSON.parse(first.stdout).session_id;
    // The reviewer's spawn line gets a mode fx never writes, and six more
    // children like it follow it, each with its own id and a finish line.
    let reviewerId = "";
    const copies = [1, 2, 3, 4, 5, 6];
    rebuildLog(fixture.home, id, (line) => {
      if (line.kind === "child_spawned" && line.data?.agent === "reviewer") {
        reviewerId = line.child;
        const left = { ...line, data: { ...line.data, permission_mode: 5 } };
        return [left, ...copies.map((n) => ({ ...left, child: `${line.child}-c${n}`, data: { ...left.data, agent: `reviewer-c${n}` } }))];
      }
      if (line.kind === "child_finished" && reviewerId !== "" && line.child === reviewerId) {
        return [line, ...copies.map((n) => ({ ...line, child: `${line.child}-c${n}` }))];
      }
      return line;
    });
    expect(reviewerId).not.toBe("");
    round = 2;
    const resumed = await ask(fixture, gateway, ["--resume", id, "Second agent review."]);
    hold.check(4);
    expect(resumed.signal).toBeNull();
    expect(resumed.code).toBe(0);
    // Seven children are left out, and the user hears of them in five lines:
    // the first four by name and id, then one that counts the other three.
    const told = resumed.stderr.split("\n").filter((line) => line.includes("can't read what this session's log saved"));
    expect(told).toHaveLength(5);
    expect(told[0]).toBe(`fx ask: fx can't read what this session's log saved for its subagent reviewer (${reviewerId}), so it left that subagent out. That subagent's own log is still saved.`);
    expect(told.slice(0, 4).every((line) => line.includes("so it left that subagent out."))).toBe(true);
    expect(told[4]).toBe("fx ask: fx can't read what this session's log saved for 3 more of its subagents, so it left them out too. Their own logs are still saved.");
    // The writer was never touched, so it keeps its conversation.
    const writer = await command(fixture, gateway, ["session", `${id}/writer`, "--json"]);
    expect(writer.code).toBe(0);
    expect(JSON.parse(writer.stdout).history_len).toBe(2);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test("a subagent left out does not count toward the 256 open subagents, before or after the listed ones, so later opens still work", async () => {
  // A: 255 subagents fx can read and the reviewer it can't, then a new
  // reviewer takes the place, and the session opens again. B: 256 fx can
  // read, then the reviewer it can't.
  for (const { readable, last } of [{ readable: 255, last: false }, { readable: 256, last: true }]) {
    const fixture = createFixture("fx-v2-left-out-limit-");
    let round: 1 | 2 | 3 = 1;
    const words = { 1: "one", 2: "two", 3: "three" } as const;
    // Each child answers only once the parent has saved the turn that sent its
    // message, so its report never joins that turn: joined, it would make the
    // parent's next request a report turn, and the writer would get no message.
    const hold = holdChildAnswerInOrder(fixture.home);
    const gateway = startDynamicFakeGateway(async (body) => {
      if (isChildRequest(body)) {
        const refused = await hold.answer();
        if (refused) return refused;
        return fakeGatewayFinalText(`AGENT_WORK_${words[round].toUpperCase()}`);
      }
      if (isReportTurn(body)) return fakeGatewayFinalText(`AGENT_REPORT_${words[round].toUpperCase()}`);
      const word = words[round];
      if (body.includes(`agent-${word}-w`)) {
        await hold.childAsked();
        return fakeGatewayFinalText(`AGENT_SENT_${word.toUpperCase()}`);
      }
      if (body.includes(`agent-${word}`)) {
        hold.message();
        return fakeGatewayToolCall(`agent-${word}-w`, "subagent", { request: { action: "message", agent: "writer", message: `Write round ${word}.` } });
      }
      // In B the session holds 256 open subagents in round two, so fx refuses
      // the message to a new reviewer and no child answers it.
      if (!(last && round === 2)) hold.message();
      return fakeGatewayToolCall(`agent-${word}`, "subagent", { request: { action: "message", agent: "reviewer", message: `Review round ${word}.` } });
    }, { classifierDecision: "clear" });
    try {
      const first = await ask(fixture, gateway, ["First agent review."]);
      hold.check(2);
      expect(first.code).toBe(0);
      const id = JSON.parse(first.stdout).session_id;
      // The reviewer's spawn line gets a mode fx never writes. Copies of the
      // writer's lines, each with its own id and name, make up the rest. In
      // B the reviewer's lines go after all of them.
      const lines: any[] = [];
      rebuildLog(fixture.home, id, (line) => {
        lines.push(line);
        return line;
      });
      const reviewerId: string = lines.find((line) => line.kind === "child_spawned" && line.data?.agent === "reviewer")?.child ?? "";
      const writerSpawn = lines.find((line) => line.kind === "child_spawned" && line.data?.agent === "writer");
      const writerId: string = writerSpawn?.child ?? "";
      const writerFinish = lines.find((line) => line.kind === "child_finished" && line.child === writerId);
      const pads = Array.from({ length: readable - 1 }, (_, n) => n + 1).flatMap((n) => [
        { ...writerSpawn, child: `${writerId}-p${n}`, data: { ...writerSpawn.data, agent: `pad-${n}` } },
        { ...writerFinish, child: `${writerId}-p${n}` },
      ]);
      const edited = lines.map((line) => (line.kind === "child_spawned" && line.child === reviewerId ? { ...line, data: { ...line.data, permission_mode: 5 } } : line));
      const at = edited.indexOf(writerFinish);
      let rebuilt = [...edited.slice(0, at + 1), ...pads, ...edited.slice(at + 1)];
      if (last) {
        const ofReviewer = (line: any) => (line.kind === "child_spawned" || line.kind === "child_finished") && line.child === reviewerId;
        rebuilt = [...rebuilt.filter((line) => !ofReviewer(line)), ...rebuilt.filter(ofReviewer)];
      }
      let written = false;
      rebuildLog(fixture.home, id, () => {
        if (written) return null;
        written = true;
        return rebuilt;
      });
      expect(at).toBeGreaterThan(0);
      expect(reviewerId).not.toBe("");
      expect(writerId).not.toBe("");
      round = 2;
      const second = await ask(fixture, gateway, ["--resume", id, "Second agent review."]);
      hold.check(last ? 3 : 4);
      expect(second.signal).toBeNull();
      expect(second.code).toBe(0);
      expect(second.stderr).toContain(`fx can't read what this session's log saved for its subagent reviewer (${reviewerId}), so it left that subagent out.`);
      // The writer is listed, so it goes on with its conversation.
      const writing = gateway.requests.filter((request: any) => isChildRequest(request.body) && request.body.includes("Write round two."));
      expect(writing.length).toBeGreaterThan(0);
      expect(writing.every((request: any) => request.body.includes("Write round one."))).toBe(true);
      if (last) continue;
      // A new reviewer took the place, so 256 are listed. The next open still
      // works, and that reviewer goes on with its conversation.
      round = 3;
      const third = await ask(fixture, gateway, ["--resume", id, "Third agent review."]);
      hold.check(6);
      expect(third.signal).toBeNull();
      expect(third.code).toBe(0);
      const reviewing = gateway.requests.filter((request: any) => isChildRequest(request.body) && request.body.includes("Review round three."));
      expect(reviewing.length).toBeGreaterThan(0);
      expect(reviewing.every((request: any) => request.body.includes("Review round two.") && !request.body.includes("Review round one."))).toBe(true);
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }
}, TIMEOUT * 10);

test("a v1 session.json whose text is a list of its UTF-8 bytes is not converted, and stays as v1 saved it", async () => {
  // The fixture as v1 wrote it, then its workspace, title and model each as
  // the bytes of the same text, which no JSON writer saves.
  for (const key of [null, "workspace_root", "title", "model"]) {
    const fixture = createFixture("fx-v1-metadata-bytes-");
    const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("RESUMED_ANSWER"));
    try {
      const [id] = copyV1Fixture(fixture.home, "plain");
      const path = join(fixture.home, ".fx", "sessions", id!, "session.json");
      if (key) {
        const metadata = JSON.parse(readFileSync(path, "utf8"));
        metadata[key] = [...Buffer.from(metadata[key])];
        writeFileSync(path, JSON.stringify(metadata));
      }
      const saved = readFileSync(path, "utf8");
      const shown = await command(fixture, gateway, ["session", "--id", id!, "--json"]);
      expect(shown.signal).toBeNull();
      expect(shown.code).toBe(key === null ? 0 : 1);
      if (key !== null) {
        expect(JSON.parse(shown.stdout)).toMatchObject({
          code: "InvalidSessionFormat",
          error: `session ${id} can't be read: session.json InvalidSessionMetadata; run \`fx doctor sessions\``,
        });
      }
      const resumed = await ask(fixture, gateway, ["--resume", id!, "again"]);
      expect(resumed.signal).toBeNull();
      expect(resumed.code).toBe(key === null ? 0 : 1);
      if (key === null) {
        expect(gateway.requests.length).toBeGreaterThan(0);
      } else {
        expect(JSON.parse(resumed.stdout).error).toBe("InvalidSessionFormat");
        expect(gateway.requests).toHaveLength(0);
        expect(readFileSync(path, "utf8")).toBe(saved);
      }
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }
}, TIMEOUT * 6);


test("fx sessions --live and fx session --tail refuse bad flags with exit 2", async () => {
  const fixture = createFixture("fx-v2-live-flags-");
  const gateway = startFakeGateway([fakeGatewayFinalText("FLAGS_ANSWER")]);
  try {
    const id = JSON.parse((await ask(fixture, gateway, ["A flags question."])).stdout).session_id;
    for (const value of ["0", "1001", "abc", "-1"]) {
      const bad = await command(fixture, gateway, ["session", id, "--tail", value]);
      expect(bad.code).toBe(2);
      expect(bad.stdout).toBe("");
      expect(bad.stderr).toContain(`fx session: --tail takes a whole number from 1 to 1000, not ${value}\n`);
      const json = await command(fixture, gateway, ["session", id, "--tail", value, "--json"]);
      expect(json.code).toBe(2);
      expect(json.stderr).toBe("");
      expect(JSON.parse(json.stdout)).toMatchObject({ kind: "session", error: `--tail takes a whole number from 1 to 1000, not ${value}` });
    }
    const missing = await command(fixture, gateway, ["session", id, "--tail"]);
    expect(missing.code).toBe(2);
    expect(missing.stderr).toContain("--tail");
    const recover = await command(fixture, gateway, ["session", "recover", id, "--tail", "1"]);
    expect(recover.code).toBe(2);

    for (const flags of [["--cursor", `v1:1:${id}`], ["--limit", "5"]]) {
      const bad = await command(fixture, gateway, ["sessions", "--live", ...flags]);
      expect(bad.code).toBe(2);
      expect(bad.stdout).toBe("");
      expect(bad.stderr).toContain(`fx sessions: --live lists every live session, so it takes no ${flags[0]}\n`);
      const json = await command(fixture, gateway, ["sessions", ...flags, "--live", "--json"]);
      expect(json.code).toBe(2);
      expect(json.stderr).toBe("");
      expect(JSON.parse(json.stdout)).toMatchObject({ kind: "sessions", error: `--live lists every live session, so it takes no ${flags[0]}` });
    }

    const sessionsHelp = await command(fixture, gateway, ["sessions", "--help"]);
    expect(sessionsHelp.stdout).toContain("--live");
    const sessionHelp = await command(fixture, gateway, ["session", "--help"]);
    expect(sessionHelp.stdout).toContain("--tail <1-1000>");
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test("fx sessions --live lists a live session whose log is damaged, skips a folder it cannot open, and keeps a subagent whose log is gone", async () => {
  const fixture = createFixture("fx-v2-live-faults-");
  let mainHeld = false;
  let childHeld = false;
  const gateway = startDynamicFakeGateway(async (body) => {
    if (isChildRequest(body)) {
      childHeld = true;
      return new Promise<Response>(() => {});
    }
    if (body.includes("fault-delegate")) return fakeGatewayFinalText("FAULT_SENT");
    if (body.includes("Delegate the fault review.")) {
      return fakeGatewayToolCall("fault-delegate", "subagent", { request: { action: "message", agent: "checker", message: "Check the fault." } });
    }
    if (body.includes("Hold the damaged turn.")) {
      mainHeld = true;
      return new Promise<Response>(() => {});
    }
    return fakeGatewayFinalText("FAULT_SAVED_ANSWER");
  }, { classifierDecision: "clear" });
  const holders: ReturnType<typeof spawnAsk>[] = [];
  const locked: string[] = [];
  try {
    const first = await ask(fixture, gateway, ["A damaged live question."]);
    const damaged = JSON.parse(first.stdout).session_id;
    const shut = JSON.parse((await ask(fixture, gateway, ["A shut folder question."])).stdout).session_id;
    holders.push(spawnAsk(fixture, gateway, ["--resume", damaged, "Hold the damaged turn."]));
    await until(() => mainHeld, "the held turn");
    holders.push(spawnAsk(fixture, gateway, ["Delegate the fault review."]));
    await until(() => childHeld, "the subagent's request");
    const [delegating] = newRoots(fixture, [damaged, shut]);
    await waitForLog(fixture, delegating!, "turn_committed");
    const childId = childLines(fixture.home, delegating!)[0].child;

    // A flipped byte inside the held session's log: it is still live, and
    // its state can't be read.
    flipMiddleByte(join(storeRoot(fixture.home), damaged, "log.jsonl"));
    // A saved folder nobody can open is not live, and the scan goes on.
    chmodSync(join(storeRoot(fixture.home), shut), 0o000);
    locked.push(join(storeRoot(fixture.home), shut));
    // A subagent whose own log is gone is still listed from its parent's.
    rmSync(join(storeRoot(fixture.home), childId), { recursive: true, force: true });

    const listed = await liveSessions(fixture, gateway);
    const byId = new Map(listed.sessions.map((entry: any) => [entry.id, entry]));
    expect([...byId.keys()].sort()).toEqual([damaged, delegating].sort());
    expect(byId.get(damaged)).toMatchObject({ state: "unknown", saved_model: null, agents: [] });
    expect((byId.get(delegating!) as any).agents).toEqual([
      { name: "checker", address: `${delegating}/checker`, id: childId, state: "working", agents: [] },
    ]);
    // Reading the missing subagent fails as missing.
    const gone = await command(fixture, gateway, ["session", `${delegating}/checker`, "--tail", "1", "--json"]);
    expect(gone.code).toBe(1);
    expect(JSON.parse(gone.stdout).code).toBe("SessionNotFound");
  } finally {
    for (const path of locked) chmodSync(path, 0o700);
    for (const holder of holders) holder.child.kill("SIGKILL");
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

/// The newest user text of a Gateway request.
function latestUserPlainText(body: string): string {
  const user = (JSON.parse(body).prompt ?? []).filter((message: any) => message.role === "user").at(-1);
  if (!user) return "";
  if (typeof user.content === "string") return user.content;
  return (user.content ?? []).map((part: any) => (typeof part?.text === "string" ? part.text : "")).join("");
}

test("fx sessions --live leaves out a subagent its parent closed for good", async () => {
  const fixture = createFixture("fx-v2-live-closed-");
  let held = false;
  // Each child answers only once the parent has saved the turn that sent its
  // message: a report that joined that turn would make the parent's next
  // request a report turn, and the goner would get no message.
  const hold = holdChildAnswerInOrder(fixture.home);
  const gateway = startDynamicFakeGateway(async (body) => {
    if (isChildRequest(body)) {
      const refused = await hold.answer();
      if (refused) return refused;
      return fakeGatewayFinalText(body.includes("Come back.") ? "GONER_BACK" : "CLOSED_CHILD_ANSWER");
    }
    if (isReportTurn(body)) return fakeGatewayFinalText("CLOSED_REPORT_READ");
    const latest = latestUserPlainText(body);
    if (latest.includes("Start the goner again.")) {
      if (!body.includes("again-goner")) {
        hold.message();
        return fakeGatewayToolCall("again-goner", "subagent", { request: { action: "message", agent: "goner", message: "Come back." } });
      }
      await hold.childAsked();
      return fakeGatewayFinalText("GONER_STARTED_AGAIN");
    }
    if (latest.includes("Start two helpers.")) {
      if (!body.includes("start-goner")) hold.message();
      if (!body.includes("start-keeper")) return fakeGatewayToolCall("start-keeper", "subagent", { request: { action: "message", agent: "keeper", message: "Keep going." } });
      if (!body.includes("start-goner")) return fakeGatewayToolCall("start-goner", "subagent", { request: { action: "message", agent: "goner", message: "Finish and go." } });
      await hold.childAsked();
      return fakeGatewayFinalText("BOTH_SENT");
    }
    if (latest.includes("Close the goner.")) {
      if (!body.includes("close-goner")) return fakeGatewayToolCall("close-goner", "subagent", { request: { action: "close", agent: "goner" } });
      return fakeGatewayFinalText("GONER_CLOSED");
    }
    if (latest.includes("Hold the closed check.")) {
      held = true;
      return new Promise<Response>(() => {});
    }
    return fakeGatewayFinalText("CLOSED_UNEXPECTED");
  }, { classifierDecision: "clear" });
  let holder: ReturnType<typeof spawnAsk> | undefined;
  try {
    const started = await ask(fixture, gateway, ["Start two helpers."]);
    hold.check(2);
    const id = JSON.parse(started.stdout).session_id;
    await waitForSettledChild(fixture, id, 2);
    expect((await ask(fixture, gateway, ["--resume", id, "Close the goner."])).code).toBe(0);
    const keeper = childLines(fixture.home, id).find((line) => line.data.agent === "keeper").child;
    expect(childLines(fixture.home, id).some((line) => line.kind === "child_finished" && line.data.closed === true)).toBe(true);
    holder = spawnAsk(fixture, gateway, ["--resume", id, "Hold the closed check."]);
    await until(() => held, "the held turn");

    const listed = await liveSessions(fixture, gateway);
    expect(listed.sessions.map((entry: any) => entry.id)).toEqual([id]);
    expect(listed.sessions[0].agents).toEqual([{ name: "keeper", address: `${id}/keeper`, id: keeper, state: "idle", agents: [] }]);
    // A closed subagent still reads by its name: its turns stay saved.
    const goner = await command(fixture, gateway, ["session", `${id}/goner`, "--tail", "1", "--json"]);
    expect(goner.code).toBe(0);
    expect(JSON.parse(goner.stdout).history.map((turn: any) => turn.assistant)).toEqual(["CLOSED_CHILD_ANSWER"]);
    const closedGoner = JSON.parse(goner.stdout).id;

    // A new subagent under the closed one's name takes the name: the list
    // shows it, and the address reads it, not the closed one.
    holder.child.kill("SIGKILL");
    await holder.exited;
    held = false;
    // fx ask exits only after its subagent's report, so the work is done.
    const restarted = await ask(fixture, gateway, ["--resume", id, "Start the goner again."]);
    hold.check(3);
    expect(restarted.code).toBe(0);
    holder = spawnAsk(fixture, gateway, ["--resume", id, "Hold the closed check."]);
    await until(() => held, "the second held turn");
    const again = await liveSessions(fixture, gateway);
    const agents = again.sessions[0].agents;
    expect(agents.map((agent: any) => agent.name)).toEqual(["keeper", "goner"]);
    const newGoner = agents[1].id;
    expect(newGoner).not.toBe(closedGoner);
    const read = JSON.parse((await command(fixture, gateway, ["session", `${id}/goner`, "--json"])).stdout);
    expect(read.id).toBe(newGoner);
    expect(read.history.map((turn: any) => turn.assistant)).toEqual(["GONER_BACK"]);
  } finally {
    holder?.child.kill("SIGKILL");
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test.skipIf(!tmuxAvailable())("fx sessions --live shows an interactive fx's subagent and that subagent's own subagent", async () => {
  const fixture = createFixture("fx-v2-live-nested-");
  let helperHeld = false;
  const typed = ["Start the nested review."];
  const gateway = startDynamicFakeGateway(async (body) => {
    if (isAppChildRequest(body, typed)) {
      if (body.includes('You are the subagent \\"helper\\"')) {
        helperHeld = true;
        return new Promise<Response>(() => {});
      }
      if (body.includes("lead-sub")) return fakeGatewayFinalText("LEAD_STARTED_HELPER");
      return fakeGatewayToolCall("lead-sub", "subagent", { request: { action: "message", agent: "helper", message: "Help with the nested review." } });
    }
    if (isReportTurn(body)) return fakeGatewayFinalText("MAIN_READ_LEAD");
    if (body.includes("main-sub")) return fakeGatewayFinalText("MAIN_SENT_LEAD");
    return fakeGatewayToolCall("main-sub", "subagent", { request: { action: "message", agent: "lead", message: "Lead the nested review." } });
  }, { classifierDecision: "clear" });
  let app: { session: TmuxSession; stderrPath: string } | undefined;
  try {
    app = await startApp(fixture, gateway, [], true, { FX_PERMISSION_MODE: "auto" });
    await app.session.sendText(typed[0]!);
    await until(() => helperHeld, "the helper's request");
    await scrollbackContains(app.session, "MAIN_READ_LEAD");
    const [id] = rootSessionIds(fixture.home);
    const leadId = childLines(fixture.home, id!).find((line) => line.data.agent === "lead").child;
    const helperId = childLines(fixture.home, leadId).find((line) => line.data.agent === "helper").child;
    await until(() => logLines(fixture.home, id!).filter((line) => line.kind === "turn_started").length === logLines(fixture.home, id!).filter((line) => line.kind === "turn_committed").length, "main's turns to end");

    const listed = await liveSessions(fixture, gateway);
    expect(listed.sessions.map((entry: any) => entry.id)).toEqual([id]);
    expect(listed.sessions[0].state).toBe("idle");
    expect(listed.sessions[0].agents).toEqual([{
      name: "lead",
      address: `${id}/lead`,
      id: leadId,
      state: "idle",
      agents: [{ name: "helper", address: `${id}/lead/helper`, id: helperId, state: "working", agents: [] }],
    }]);
    const text = await command(fixture, gateway, ["sessions", "--live"]);
    expect(text.stdout).toMatch(/\n└─ lead +idle\n   └─ helper +working\n/);
    // The helper has no finished turn yet; lead has one.
    const helper = JSON.parse((await command(fixture, gateway, ["session", `${id}/lead/helper`, "--tail", "1", "--json"])).stdout);
    expect(helper).toMatchObject({ id: helperId, address: `${id}/lead/helper`, history_len: 0, history: [] });
    const lead = JSON.parse((await command(fixture, gateway, ["session", `${id}/lead`, "--tail", "1", "--json"])).stdout);
    expect(lead.history.map((turn: any) => turn.assistant)).toEqual(["LEAD_STARTED_HELPER"]);
  } finally {
    await app?.session.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("fx session recover copies the good turns and side files of a damaged session, which stays as it was", async () => {
  const fixture = createFixture("fx-v2-recover-");
  const gateway = startFakeGateway([
    fakeShellRun("recover-shell", "echo RECOVER_TOOL_OUTPUT_4410"),
    fakeGatewayFinalText("RECOVER_ONE"),
    fakeGatewayFinalText("RECOVER_TWO"),
    fakeGatewayFinalText("RECOVER_THREE"),
    fakeGatewayFinalText("RECOVER_LOST"),
    fakeGatewayFinalText("RECOVER_AFTER"),
  ]);
  try {
    const id = JSON.parse((await ask(fixture, gateway, ["Recover question one."])).stdout).session_id;
    expect((await ask(fixture, gateway, ["--resume", id, "Recover question two."])).code).toBe(0);
    expect((await ask(fixture, gateway, ["--resume", id, "Recover question three."])).code).toBe(0);
    const path = join(storeRoot(fixture.home), id, "log.jsonl");
    writeFileSync(path, readFileSync(path, "utf8").replace("Recover question three.", "Recover question thr3e."));
    const damaged = readFileSync(path);

    const result = await command(fixture, gateway, ["session", "recover", id, "--json"]);
    expect(result.code).toBe(0);
    expect(result.stderr).toBe("");
    const recovered = JSON.parse(result.stdout);
    expect(recovered).toMatchObject({ kind: "session_recovery", source_id: id, status: "recovered", history_turns: 2 });
    const copy: string = recovered.recovered_id;
    expect(copy).not.toBe(id);
    expect(readFileSync(path)).toEqual(damaged);
    expectWholeLog(fixture, copy);
    // The copy holds the source's blobs, still read-only, and no side folder.
    expect(blobNames(fixture, copy).length).toBeGreaterThan(0);
    for (const name of blobNames(fixture, copy)) expect(blobNames(fixture, id)).toContain(name);
    expectNoV1Sessions(fixture);

    // The tool output shows only if the copy has its blob.
    const shown = await command(fixture, gateway, ["session", copy, "--json"]);
    expect(shown.code).toBe(0);
    expect(JSON.parse(shown.stdout).history_len).toBe(2);
    expect(shown.stdout).toContain("RECOVER_TOOL_OUTPUT_4410");
    const resumed = await ask(fixture, gateway, ["--resume", copy, "After the recovery."]);
    expect(resumed.code).toBe(0);
    expect(JSON.parse(resumed.stdout).output).toBe("RECOVER_LOST");
    const sent = gateway.requests.at(-1)!.body;
    expect(sent).toContain("RECOVER_TOOL_OUTPUT_4410");
    expect(sent).toContain("RECOVER_TWO");
    expect(sent).not.toContain("RECOVER_THREE");
    expect(sent).not.toContain("thr3e");

    // A session whose first turn is damaged has nothing to copy.
    const lone = JSON.parse((await ask(fixture, gateway, ["Lone question."])).stdout).session_id;
    const lonePath = join(storeRoot(fixture.home), lone, "log.jsonl");
    writeFileSync(lonePath, readFileSync(lonePath, "utf8").replace("Lone question.", "L0ne question."));
    const count = JSON.parse((await command(fixture, gateway, ["sessions", "--all", "--json"])).stdout).count;
    const nothing = await command(fixture, gateway, ["session", "recover", lone, "--json"]);
    expect(nothing.code).toBe(1);
    expect(JSON.parse(nothing.stdout).code).toBe("SessionRecoveryBoundaryInvalid");
    const text = await command(fixture, gateway, ["session", "recover", lone]);
    expect(text.stderr).toContain("the source was left unchanged");
    expect(JSON.parse((await command(fixture, gateway, ["sessions", "--all", "--json"])).stdout).count).toBe(count);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test("an older session moves off its side folder on its next open, and the model still reads an old handle (D47)", async () => {
  const fixture = createFixture("fx-v2-move-");
  const oldHandle = "result-shell-0011223344556677-8899aabbccddeeff.txt";
  const gateway = startFakeGateway([
    fakeGatewayFinalText("MOVE_FIRST"),
    fakeGatewayToolCall("move-read-1", "read_tool_result", { handle: oldHandle }),
    fakeGatewayFinalText("MOVE_READ_DONE"),
    fakeGatewayFinalText("MOVE_AGAIN"),
  ]);
  try {
    const created = await ask(fixture, gateway, ["First, before the move."]);
    expect(created.code).toBe(0);
    const id = JSON.parse(created.stdout).session_id;
    // An older fx kept bodies and terminal state beside the log (D27).
    const files = join(fixture.home, ".fx", "session-files");
    const side = join(files, id);
    mkdirSync(join(side, "tool-results"), { recursive: true, mode: 0o700 });
    writeFileSync(join(side, "tool-results", oldHandle), "MOVED_OLD_BODY_3301", { mode: 0o600 });
    mkdirSync(join(side, "terminal", "state"), { recursive: true, mode: 0o700 });
    writeFileSync(join(side, "terminal", "state", "note.json"), "{}", { mode: 0o600 });

    const resumed = await ask(fixture, gateway, ["--resume", id, "Read the old result."]);
    expect(resumed.code).toBe(0);
    expect(JSON.parse(resumed.stdout).output).toBe("MOVE_READ_DONE");
    // The old name resolved through the map to the moved body.
    expect(gateway.requests.at(-1)!.body).toContain("MOVED_OLD_BODY_3301");
    expect(existsSync(side)).toBe(false);
    expect(readdirSync(files)).toEqual([]);
    expect(existsSync(join(fixture.home, ".fx", "terminal", id, "terminal", "state", "note.json"))).toBe(true);
    const moved = logLines(fixture.home, id).filter((line) => line.kind === "set" && line.key === "moved_files");
    expect(moved).toHaveLength(1);
    expect(blobNames(fixture, id).length).toBeGreaterThanOrEqual(2);
    expectWholeLog(fixture, id);

    // Opened again, nothing moves twice.
    const again = await ask(fixture, gateway, ["--resume", id, "Once more."]);
    expect(again.code).toBe(0);
    expect(logLines(fixture.home, id).filter((line) => line.kind === "set" && line.key === "moved_files")).toHaveLength(1);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);


/// Adds a `set` line to the end of session `id`'s log, sealed as fx seals
/// its own, for a value another writer saved.
function appendSet(home: string, id: string, key: string, value: unknown) {
  const count = logLines(home, id).filter((line: any) => line.kind !== "snapshot").length;
  let seen = 0;
  rebuildLog(home, id, (line) => {
    seen += 1;
    return seen < count ? line : [line, { v: line.v, seq: 0, ts: line.ts, kind: "set", key, value }];
  });
}

test("a map digest saved as a list of bytes is not read as text, so the resume refuses the session", async () => {
  const fixture = createFixture("fx-v2-map-bytes-");
  const gateway = startFakeGateway([fakeGatewayFinalText("MAP_MOVED"), fakeGatewayFinalText("MAP_RECORDS"), fakeGatewayFinalText("MAP_UNUSED")]);
  try {
    for (const key of ["moved_files", "compaction_records"]) {
      const created = await ask(fixture, gateway, [`A ${key} question.`]);
      expect(created.code).toBe(0);
      const id = JSON.parse(created.stdout).session_id;
      // A terminal's escape sequence as bytes, which are UTF-8.
      appendSet(fixture.home, id, key, { map: [27, 91, 50, 74] });
      const asked = gateway.requests.length;
      const resumed = await ask(fixture, gateway, ["--resume", id, "Again."]);
      expect(resumed.signal).toBeNull();
      expect(resumed.code).toBe(1);
      expect(JSON.parse(resumed.stdout).error).toContain("InvalidSessionFormat");
      expect(resumed.stderr).not.toContain("panic");
      expect(gateway.requests).toHaveLength(asked);
    }
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("fx doctor names a converted subagent's left-out file only when its v1 source saved it as text", async () => {
  const kept = "fx converted it already, so anything an older fx added since stays only in this folder";
  for (const [file, reason] of [
    ["logs/commands/replay.bin", "fx converted it already without logs/commands/replay.bin, so this folder keeps it"],
    // A terminal's escape sequence as bytes, which are UTF-8.
    [[27, 91, 50, 74], kept],
  ] as const) {
    const fixture = createFixture("fx-v2-v1-source-bytes-");
    const gateway = startFakeGateway([]);
    try {
      // A converted subagent whose v1 folder stays, and its v2 log.
      const childId = "child-v1-source-0001";
      const v1 = join(fixture.home, ".fx", "sessions", childId);
      mkdirSync(v1, { recursive: true, mode: 0o700 });
      writeFileSync(join(v1, "session.json"), JSON.stringify({ subagent_child: true }), { mode: 0o600 });
      const v2 = sessionDir(fixture.home, childId);
      mkdirSync(join(v2, "blobs"), { recursive: true, mode: 0o700 });
      const ts = Date.now();
      const lines = [
        { v: 1, seq: 1, ts, kind: "session_created", id: childId, workspace: fixture.workspace, role: "child", host: "child", parent: "parent-v1-source-0001" },
        { v: 1, seq: 2, ts: ts + 1, kind: "set", key: "v1_source", value: { fingerprint: "", left_out: [{ file, cause: "too_large", bytes: 999 }], left_out_total: 1 } },
      ];
      writeFileSync(join(v2, "log.jsonl"), lines.map((line) => `${JSON.stringify(line)}\n`).join(""), { mode: 0o600 });
      // Seals each line as fx does.
      rebuildLog(fixture.home, childId, (line) => line);
      const doctor = await command(fixture, gateway, ["doctor", "sessions", "--json"]);
      expect(doctor.signal).toBeNull();
      expect(doctor.code).toBe(0);
      const check = JSON.parse(doctor.stdout).checks.find((entry: any) => typeof entry.detail === "string" && entry.detail.includes(childId));
      expect(check.detail).toContain(reason);
      expect(doctor.stdout).not.toContain("\\u001b");
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }
}, TIMEOUT * 2);

test("doctor reports a damaged session and removes only old terminal and side folders with no session", async () => {
  const fixture = createFixture("fx-v2-doctor-");
  const gateway = startFakeGateway([
    fakeShellRun("doctor-shell", "echo DOCTOR_TOOL_OUTPUT"),
    fakeGatewayFinalText("DOCTOR_ONE"),
    fakeGatewayFinalText("DOCTOR_TWO"),
  ]);
  try {
    const kept = JSON.parse((await ask(fixture, gateway, ["Doctor question one."])).stdout).session_id;
    const damaged = JSON.parse((await ask(fixture, gateway, ["Doctor question two."])).stdout).session_id;
    const path = join(storeRoot(fixture.home), damaged, "log.jsonl");
    writeFileSync(path, readFileSync(path, "utf8").replace("Doctor question two.", "Doctor question tw0."));
    const before = readFileSync(path);
    // A side folder an older fx left (D48), and terminal folders (D45).
    const files = join(fixture.home, ".fx", "session-files");
    const terminals = join(fixture.home, ".fx", "terminal");
    const old = join(files, "OldOrphan0001");
    const young = join(files, "NewOrphan0002");
    const oldTerminal = join(terminals, "OldOrphan0003");
    const keptTerminal = join(terminals, kept);
    for (const dir of [old, young, oldTerminal, keptTerminal]) mkdirSync(dir, { recursive: true, mode: 0o700 });
    writeFileSync(join(old, "left.txt"), "left", { mode: 0o600 });
    const twoDaysAgo = (Date.now() - 2 * 24 * 3600 * 1000) / 1000;
    utimesSync(old, twoDaysAgo, twoDaysAgo);
    utimesSync(oldTerminal, twoDaysAgo, twoDaysAgo);
    // An old folder whose session exists is never an orphan.
    utimesSync(keptTerminal, twoDaysAgo, twoDaysAgo);

    const named = (checks: any[], name: string) => checks.filter((check) => check.name === name).map((check) => `${check.status}: ${check.detail}`);
    // Without --fix, doctor names the old folders and removes nothing.
    const looked = JSON.parse((await command(fixture, gateway, ["doctor", "sessions", "--json"])).stdout).checks;
    expect(named(looked, "session")).toEqual([
      `warn: session ${damaged} has a damaged log; \`fx session recover ${damaged}\` copies its good turns`,
      "warn: 2 old terminal or side folder(s) whose session is gone can be removed",
    ]);
    expect(existsSync(old)).toBe(true);
    expect(existsSync(oldTerminal)).toBe(true);

    const result = await command(fixture, gateway, ["doctor", "sessions", "--json", "--fix"]);
    const checks: any[] = JSON.parse(result.stdout).checks;
    expect(named(checks, "state")).toEqual(["ok: sessions ready"]);
    expect(named(checks, "session")).toEqual([
      `warn: session ${damaged} has a damaged log; \`fx session recover ${damaged}\` copies its good turns`,
      "ok: removed 2 terminal or side folder(s) whose session is gone",
    ]);
    expect(named(checks, "sessions")).toEqual([`ok: 2 saved session(s); latest=${damaged}`]);
    expect(existsSync(old)).toBe(false);
    expect(existsSync(oldTerminal)).toBe(false);
    expect(existsSync(young)).toBe(true);
    expect(existsSync(keptTerminal)).toBe(true);
    // Doctor reports damage and repairs nothing.
    expect(readFileSync(path)).toEqual(before);
    const again = JSON.parse((await command(fixture, gateway, ["doctor", "sessions", "--json", "--fix"])).stdout).checks;
    expect(again.filter((check: any) => check.detail.includes("removed"))).toEqual([]);

  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("doctor reports a session whose blob went missing, and recover copies the turns before it", async () => {
  const fixture = createFixture("fx-v2-lost-blob-recover-");
  const big = "RECOVER_BLOB_START " + nonRepeatingText("blob-body ".length * 30_000, 2, "blob-body ") + "RECOVER_BLOB_END";
  const gateway = startFakeGateway([
    fakeGatewayFinalText("RECOVER_TURN_ONE"),
    fakeGatewayFinalText(big),
    fakeGatewayFinalText("RECOVER_TURN_THREE"),
    fakeGatewayFinalText("AFTER_RECOVER"),
  ]);
  try {
    const id = JSON.parse((await ask(fixture, gateway, ["Recover question one."])).stdout).session_id;
    expect((await ask(fixture, gateway, ["--resume", id, "Recover question two."])).code).toBe(0);
    expect((await ask(fixture, gateway, ["--resume", id, "Recover question three."])).code).toBe(0);
    const referenced = (logLines(fixture.home, id) as any[]).find((line) => Array.isArray(line.blobs) && line.blobs.length === 1);
    rmSync(join(storeRoot(fixture.home), id, "blobs", referenced.blobs[0]));
    const logPath = join(storeRoot(fixture.home), id, "log.jsonl");
    const before = readFileSync(logPath);

    // The log is intact, but a turn it holds is not: doctor says so.
    const checks = JSON.parse((await command(fixture, gateway, ["doctor", "sessions", "--json"])).stdout).checks;
    expect(checks.filter((check: any) => check.name === "session").map((check: any) => `${check.status}: ${check.detail}`)).toEqual([
      `warn: session ${id} has a damaged log; \`fx session recover ${id}\` copies its good turns`,
    ]);

    // Recover keeps the turn before the one whose blob is gone.
    const result = await command(fixture, gateway, ["session", "recover", id, "--json"]);
    expect(result.code).toBe(0);
    expect(result.stderr).toBe("");
    const recovered = JSON.parse(result.stdout);
    expect(recovered).toMatchObject({ kind: "session_recovery", source_id: id, status: "recovered", history_turns: 1 });
    const copy: string = recovered.recovered_id;
    const resumed = await ask(fixture, gateway, ["--resume", copy, "Continue in the copy."]);
    expect(resumed.code).toBe(0);
    expect(JSON.parse(resumed.stdout).output).toBe("AFTER_RECOVER");
    const last = gateway.requests.at(-1)!.body;
    expect(last).toContain("RECOVER_TURN_ONE");
    expect(last).not.toContain("RECOVER_BLOB_END");
    expect(last).not.toContain("RECOVER_TURN_THREE");
    expect(readFileSync(logPath)).toEqual(before);
    expectWholeLog(fixture, copy);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("plain doctor only checks that each blob is there, --deep reads it, and the time limit is reported", async () => {
  const fixture = createFixture("fx-v2-doctor-deep-");
  const big = "DEEP_BLOB_START " + nonRepeatingText("blob-body ".length * 30_000, 3, "blob-body ") + "DEEP_BLOB_END";
  const gateway = startFakeGateway([fakeGatewayFinalText(big), fakeGatewayFinalText("DEEP_TURN_TWO")]);
  try {
    const id = JSON.parse((await ask(fixture, gateway, ["Deep question one."])).stdout).session_id;
    expect((await ask(fixture, gateway, ["--resume", id, "Deep question two."])).code).toBe(0);
    const [name] = blobNames(fixture, id);
    expect(name).toBeDefined();
    // Other bytes under the blob's name: the file is there, but its hash no
    // longer matches.
    const blob = join(storeRoot(fixture.home), id, "blobs", name!);
    const bytes = Buffer.from(readFileSync(blob));
    bytes[bytes.length - 1] = bytes[bytes.length - 1]! ^ 1;
    rmSync(blob);
    writeFileSync(blob, bytes, { mode: 0o400 });
    const damaged = `warn: session ${id} has a damaged log; \`fx session recover ${id}\` copies its good turns`;
    const named = (checks: any[], name: string) => checks.filter((check) => check.name === name).map((check) => `${check.status}: ${check.detail}`);

    const plain = await command(fixture, gateway, ["doctor", "sessions", "--json"]);
    expect(plain.stderr).toBe("");
    expect(named(JSON.parse(plain.stdout).checks, "session")).toEqual([]);
    const deep = await command(fixture, gateway, ["doctor", "sessions", "--json", "--deep"]);
    expect(deep.stderr).toBe("");
    expect(named(JSON.parse(deep.stdout).checks, "session")).toEqual([damaged]);

    // With a limit already over before the session check starts, plain
    // doctor says what it did not check, and --deep, which has no limit,
    // still checks it.
    const limited = { cwd: fixture.workspace, env: { ...env(fixture, gateway), FX_TEST_DOCTOR_DEADLINE_MS: "0" }, timeoutMs: TIMEOUT };
    const cut = JSON.parse((await runFx(["doctor", "sessions", "--json"], limited)).stdout).checks;
    expect(named(cut, "sessions")).toContain("ok: 1 of 1 session(s) were not checked to the end in doctor's 0 s limit; fx doctor sessions --deep checks them all");
    expect(named(cut, "session")).toEqual([]);
    const whole = JSON.parse((await runFx(["doctor", "sessions", "--json", "--deep"], limited)).stdout).checks;
    expect(named(whole, "sessions").filter((line) => line.includes("not checked"))).toEqual([]);
    expect(named(whole, "session")).toEqual([damaged]);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

// ---------------------------------------------------------------------------
// Flows v1's suites check only through v1 files: a blob-sized piece, a
// compacted app session, steering and cancelling an app turn.

test("fx ask keeps a piece over 256 KB as a blob, and resume sends it whole", async () => {
  const fixture = createFixture("fx-v2-blob-");
  const big = "BLOB_PIECE_START " + nonRepeatingText("blob-body ".length * 30_000, 4, "blob-body ") + "BLOB_PIECE_END";
  const gateway = startFakeGateway([fakeGatewayFinalText(big), fakeGatewayFinalText("AFTER_BLOB_RESUME")]);
  try {
    const created = await ask(fixture, gateway, ["Answer at great length."]);
    expect(created.code).toBe(0);
    expect(created.stderr).toBe("");
    const id = JSON.parse(created.stdout).session_id;
    const lines = logLines(fixture.home, id) as any[];
    const referenced = lines.filter((line) => Array.isArray(line.blobs) && line.blobs.length > 0);
    expect(referenced).toHaveLength(1);
    // The log line holds only the reference; the body is the blob.
    expect(JSON.stringify(referenced[0])).not.toContain("blob-body blob-body");
    const hash = referenced[0].blobs[0];
    const blobPath = join(storeRoot(fixture.home), id, "blobs", hash);
    // Read-only: a tool cannot change a blob by accident (D49).
    expect(statSync(blobPath).mode & 0o777).toBe(0o400);
    expect(sha256(readFileSync(blobPath))).toBe(hash);
    expect(readFileSync(blobPath, "utf8")).toContain("BLOB_PIECE_END");

    const resumed = await ask(fixture, gateway, ["--resume", id, "Continue after the long answer."]);
    expect(resumed.code).toBe(0);
    expect(resumed.stderr).toBe("");
    expect(JSON.parse(resumed.stdout).output).toBe("AFTER_BLOB_RESUME");
    expect(gateway.requests.at(-1)!.body).toContain(big);
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

test.skipIf(!tmuxAvailable())("the app resumes a compacted session from its summary and still shows every turn", async () => {
  const fixture = createFixture("fx-v2-app-compact-resume-");
  // Plain turns have nothing to note, so `/compact` needs no model call.
  const gateway = startFakeGateway([
    fakeGatewayFinalText("COMPACT_EARLIER_ANSWER"),
    fakeGatewayFinalText("COMPACT_MIDDLE_ANSWER"),
    fakeGatewayFinalText("COMPACT_LATEST_ANSWER"),
    fakeGatewayFinalText("AFTER_COMPACT_RESUME"),
  ]);
  try {
    const app = await startApp(fixture, gateway, []);
    for (const [prompt, answer] of [
      ["Earlier compact request", "COMPACT_EARLIER_ANSWER"],
      ["Middle compact request", "COMPACT_MIDDLE_ANSWER"],
      ["Latest compact request", "COMPACT_LATEST_ANSWER"],
    ]) {
      await app.session.sendText(prompt!);
      await scrollbackContains(app.session, answer!);
      await app.session.waitForPane((pane) => hasEmptyComposer(pane) && turnSettled(pane), TIMEOUT);
    }
    const id = onlySessionId(fixture.home);
    await app.session.sendText("/compact");
    await waitForLog(fixture, id, "fx-compactor-v1", TIMEOUT);
    await app.session.waitForComposer(TIMEOUT);
    await quitApp(app);
    const saved = readFileSync(join(storeRoot(fixture.home), id, "log.jsonl"));

    const resumed = await startApp(fixture, gateway, ["-c"]);
    const shown = await scrollbackContains(resumed.session, "COMPACT_LATEST_ANSWER");
    expect(shown).toContain("COMPACT_EARLIER_ANSWER");
    expect(shown).not.toContain("compacted_conversation");
    await resumed.session.sendText("Continue after the compaction.");
    await resumed.session.waitForText("AFTER_COMPACT_RESUME", TIMEOUT);
    await quitApp(resumed);

    // The model gets the compacted conversation in place of the turns it
    // replaced; their messages and replies stay in it word for word.
    expect(gateway.requests).toHaveLength(4);
    const prompt = JSON.parse(gateway.requests.at(-1)!.body).prompt as Array<{ role: string; content: unknown }>;
    const userTexts = prompt
      .filter((message) => message.role === "user")
      .map((message) => typeof message.content === "string" ? message.content : JSON.stringify(message.content));
    const earlier = userTexts.filter((text) => text.includes("Earlier compact request"));
    expect(earlier).toHaveLength(1);
    expect(earlier[0]).toContain("compacted_conversation");
    expect(earlier[0]).toContain("COMPACT_EARLIER_ANSWER");
    expect(readFileSync(join(storeRoot(fixture.home), id, "log.jsonl")).subarray(0, saved.length)).toEqual(saved);
    expect(logLines(fixture.home, id).filter((line) => line.kind === "compacted")).toHaveLength(1);
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

type Hold = { started: boolean; cancelled: boolean; release?: () => void };

/// A reply that streams `text`, then stays open until released or until fx
/// cancels the request.
function heldReply(hold: Hold, text: string): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  let closed = false;
  return new Response(new ReadableStream<Uint8Array>({
    start(controller) {
      hold.started = true;
      controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "text-delta", id: "held", delta: text })}\n\n`));
      timer = setInterval(() => {
        if (!closed) controller.enqueue(encoder.encode(": held\n\n"));
      }, 50);
      hold.release = () => {
        if (closed) return;
        closed = true;
        clearInterval(timer);
        controller.enqueue(encoder.encode('data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"}}\n\ndata: [DONE]\n\n'));
        controller.close();
      };
    },
    cancel() {
      closed = true;
      hold.cancelled = true;
      clearInterval(timer);
    },
  }), { headers: { "content-type": "text/event-stream" } });
}

async function until(check: () => boolean, what: string) {
  const deadline = Date.now() + TIMEOUT;
  while (!check()) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await Bun.sleep(25);
  }
}

test.skipIf(!tmuxAvailable())("text typed while the app answers steers that turn, and it is saved and resumed inside it", async () => {
  const fixture = createFixture("fx-v2-app-steering-");
  const hold: Hold = { started: false, cancelled: false };
  const steering = "What are you doing right now?";
  const gateway = startFakeGateway([
    () => heldReply(hold, "ACTIVE_RESPONSE_HELD\n"),
    fakeGatewayFinalText("STEERED_ANSWER"),
    fakeGatewayFinalText("AFTER_STEERING_RESUME"),
  ]);
  try {
    const app = await startApp(fixture, gateway, []);
    await app.session.sendText("Hold this response until the test releases it.");
    await until(() => hold.started, "the held reply");
    await app.session.sendText(steering);
    await until(() => hold.cancelled, "steering to stop the held reply");
    await app.session.waitForReplyAndTurnEnd("STEERED_ANSWER", TIMEOUT);
    await app.session.waitForComposer(TIMEOUT);
    const steered = gateway.requests[1]!.body;
    expect(steered).toContain("<user_steering>");
    expect(steered).toContain(steering);
    expect(steered).toContain("ACTIVE_RESPONSE_HELD");
    expect(steered).not.toContain("<turn_aborted>");
    await quitApp(app);

    // Steering continues the turn it interrupts: one committed turn that
    // holds the steering, and nothing interrupted.
    const id = onlySessionId(fixture.home);
    const lines = logLines(fixture.home, id);
    const kinds = lines.map((line) => line.kind);
    expect(kinds.filter((kind) => kind === "turn_committed")).toHaveLength(1);
    expect(kinds).not.toContain("turn_interrupted");
    expect(
      lines.filter(
        (line) => line.kind === "item" && JSON.stringify(line).includes(steering),
      ),
    ).toHaveLength(1);

    const resumed = await startApp(fixture, gateway, ["-c"]);
    const shown = await scrollbackContains(resumed.session, "STEERED_ANSWER");
    expect(countIn(shown, steering)).toBe(1);
    await resumed.session.sendText("Continue after the steered turn.");
    await resumed.session.waitForText("AFTER_STEERING_RESUME", TIMEOUT);
    await quitApp(resumed);
    // The resumed session sends the steering as the live update the model
    // saw, not as a plain user message.
    const continued = gateway.requests.at(-1)!.body;
    expect(continued).toContain(steering);
    expect(continued).toContain("<user_steering>");
    expect(continued.indexOf("<user_steering>")).toBeLessThan(continued.indexOf(steering));
    expectWholeLog(fixture, id);
  } finally {
    hold.release?.();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

for (const input of ["skill", "image"] as const) {
  test.skipIf(!tmuxAvailable())(`${input} handoff keeps the reply without a cancellation on resume`, async () => {
    const fixture = createFixture("fx-v2-handoff-");
    const hold: Hold = { started: false, cancelled: false };
    const gateway = startFakeGateway([
      () => heldReply(hold, "BEFORE_HANDOFF\nSTILL_WORKING\n"),
      fakeGatewayFinalText("AFTER_HANDOFF"),
      fakeGatewayFinalText("AFTER_REOPEN"),
      fakeGatewayFinalText("AFTER_CLI"),
    ], VISION_MODEL);
    try {
      const skill = join(fixture.home, ".fx", "skills", "change-focus");
      mkdirSync(skill, { recursive: true });
      writeFileSync(join(skill, "SKILL.md"), "---\nname: change-focus\ndescription: Change focus.\n---\nReview the details.\n");
      const app = await startApp(fixture, gateway, []);
      await app.session.sendText("Start a long answer.");
      await app.session.waitForText("BEFORE_HANDOFF", TIMEOUT);
      if (input === "skill") {
        await app.session.sendLiteralText("$change-focus");
        await app.session.waitForText("enter use", TIMEOUT);
        await app.session.sendKeys("Enter");
      } else {
        const image = join(fixture.workspace, "dot.png");
        writeFileSync(image, Buffer.from(PNG_1X1, "base64"));
        await app.session.pasteText(droppedPath(image));
        await app.session.waitForText("[Image 1]", TIMEOUT);
      }
      await app.session.sendText(" Check the details.");
      await app.session.waitForReplyAndTurnEnd("AFTER_HANDOFF", TIMEOUT);
      expect(gateway.requests[1]!.body).toContain("<user_steering>");
      expect(gateway.requests[1]!.body).not.toContain("<turn_aborted>");
      await quitApp(app);

      const id = onlySessionId(fixture.home);
      const resumed = await startApp(fixture, gateway, ["-c"]);
      const shown = await scrollbackContains(resumed.session, "AFTER_HANDOFF");
      await resumed.session.sendText("What changed?");
      await resumed.session.waitForReplyAndTurnEnd("AFTER_REOPEN", TIMEOUT);
      await quitApp(resumed);
      const client = await AcpRpc.start(fixture, gateway);
      try {
        await client.ok("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
      } finally {
        await client.close();
      }
      const replay = client.texts("agent_message_chunk").join("\n");
      const request = gateway.requests.at(-1)!.body;
      for (const text of [shown, replay, request]) {
        expect(text).toContain("BEFORE_HANDOFF");
        expect(text).toContain("AFTER_HANDOFF");
      }
      expect(shown).not.toContain("Cancelled");
      expect(replay).not.toContain("Cancelled");
      expect(request).not.toContain("<turn_aborted>");
      const cli = await ask(fixture, gateway, ["--resume", id, "Check once more."]);
      expect(cli.code).toBe(0);
      expect(gateway.requests.at(-1)!.body).toContain("AFTER_REOPEN");
      expect(gateway.requests.at(-1)!.body).not.toContain("<turn_aborted>");
      const detail = await command(fixture, gateway, ["session", id, "--json"]);
      expect(JSON.parse(detail.stdout).history[0]).toMatchObject({ kind: "interrupted", steering_handoff: true });
      const text = await command(fixture, gateway, ["session", id]);
      expect(text.stdout).toContain("[steering handoff]");
      expect(text.stdout).not.toContain("[interrupted]");
      expectWholeLog(fixture, id);
    } finally {
      hold.release?.();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 4);
}

test.skipIf(!tmuxAvailable())("a cancelled app reply is saved as cancelled, and the session continues after a resume", async () => {
  const fixture = createFixture("fx-v2-app-cancel-");
  const hold: Hold = { started: false, cancelled: false };
  const gateway = startFakeGateway([
    // The newest streamed line waits for the next, so a second line lets
    // the first show.
    () => heldReply(hold, "PARTIAL_BEFORE_CANCEL\nPARTIAL_STILL_STREAMING\n"),
    fakeGatewayFinalText("AFTER_CANCEL_ANSWER"),
    fakeGatewayFinalText("AFTER_CANCEL_RESUME"),
  ]);
  try {
    const app = await startApp(fixture, gateway, []);
    await app.session.sendText("Stream a reply that I will cancel.");
    await until(() => hold.started, "the held reply");
    await app.session.waitForText("PARTIAL_BEFORE_CANCEL", TIMEOUT);
    await app.session.sendKeys("Escape");
    await app.session.waitForText("esc again to interrupt", TIMEOUT);
    await app.session.sendKeys("Escape");
    await until(() => hold.cancelled, "the cancel to reach the gateway");
    await app.session.waitForComposer(TIMEOUT);
    await app.session.sendText("Confirm the next prompt still works.");
    await app.session.waitForReplyAndTurnEnd("AFTER_CANCEL_ANSWER", TIMEOUT);
    const followUp = gateway.requests[1]!.body;
    expect(countIn(followUp, "<turn_aborted>")).toBe(1);
    expect(followUp).toContain("PARTIAL_BEFORE_CANCEL");
    await quitApp(app);

    const id = onlySessionId(fixture.home);
    const lines = logLines(fixture.home, id);
    expect(lines.filter((line) => line.kind === "turn_interrupted").map((line) => line.reason)).toEqual(["cancel"]);
    expect(lines.filter((line) => line.kind === "turn_committed")).toHaveLength(1);

    const resumed = await startApp(fixture, gateway, ["-c"]);
    const shown = await scrollbackContains(resumed.session, "AFTER_CANCEL_ANSWER");
    expect(shown).toContain("PARTIAL_BEFORE_CANCEL");
    expect(countIn(shown, "Cancelled")).toBe(1);
    await resumed.session.sendText("Continue after the resume.");
    await resumed.session.waitForText("AFTER_CANCEL_RESUME", TIMEOUT);
    await quitApp(resumed);
    // The cancelled turn is still one aborted turn in what the model sees.
    expect(countIn(gateway.requests.at(-1)!.body, "<turn_aborted>")).toBe(1);
    expectWholeLog(fixture, id);
  } finally {
    hold.release?.();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

function countIn(text: string, needle: string): number {
  return text.split(needle).length - 1;
}

test("a parent killed while a named child runs a tool records that work interrupted, stops the tool, and the child continues with its history", async () => {
  const fixture = createFixture("fx-v2-child-crash-");
  const started = join(fixture.root, "child-tool-pid");
  let phase: "first" | "crash" | "again" = "first";
  const childBodies: string[] = [];
  const gateway = startDynamicFakeGateway(async (body) => {
    if (isChildRequest(body)) {
      childBodies.push(body);
      if (phase === "first") return fakeGatewayFinalText("CHILD_FIRST_DONE");
      if (phase === "crash") return fakeShellRun("child-crash-shell", `echo $$ > ${shellQuote(started)}; exec sleep 300`);
      return fakeGatewayFinalText("CHILD_AGAIN_DONE");
    }
    if (isReportTurn(body)) return fakeGatewayFinalText(phase === "first" ? "PARENT_FIRST_DONE" : "PARENT_AGAIN_DONE");
    if (body.includes(`delegate-${phase}`)) return fakeGatewayFinalText(`PARENT_${phase.toUpperCase()}_SENT`);
    return fakeGatewayToolCall(`delegate-${phase}`, "subagent", {
      request: { action: "message", agent: "worker", message: `Child work ${phase}.` },
    });
  }, { classifierDecision: "clear" });
  try {
    const first = await ask(fixture, gateway, ["Start the worker."]);
    expect(first.code).toBe(0);
    expect(JSON.parse(first.stdout).output).toContain("PARENT_FIRST_DONE");
    const id = JSON.parse(first.stdout).session_id;
    const childId = childLines(fixture.home, id)[0].child;
    const childBefore = readFileSync(join(storeRoot(fixture.home), childId, "log.jsonl"));

    phase = "crash";
    const { child, exited } = spawnAsk(fixture, gateway, ["--resume", id, "Give the worker a long job."]);
    await until(() => existsSync(started) && readFileSync(started, "utf8").trim() !== "", "the child's tool to start");
    const toolPid = Number(readFileSync(started, "utf8").trim());
    child.kill("SIGKILL");
    await exited;
    // fx's own processes go with it.
    await until(() => !processAlive(toolPid), "the child's tool to stop");

    const last = await command(fixture, gateway, ["session", "last", "--json"]);
    expect(last.code).toBe(0);
    expect(JSON.parse(last.stdout).id).toBe(id);
    // The killed turn opened on disk as its work started (D44), and holds no
    // piece: a child writes its pieces whole at its end.
    const childAfter = readFileSync(join(storeRoot(fixture.home), childId, "log.jsonl"));
    expect(childAfter.subarray(0, childBefore.length).equals(childBefore)).toBe(true);
    // fx was killed, so the child's log may end torn.
    const added = parseCompleteJsonlLines<any>(childAfter.subarray(childBefore.length).toString("utf8"));
    expect(added.map((line) => line.kind)).toEqual(["turn_started"]);

    phase = "again";
    const again = await ask(fixture, gateway, ["--resume", id, "Ask the worker again."]);
    expect(again.code).toBe(0);
    expect(again.stderr).not.toContain("panic");
    expect(JSON.parse(again.stdout).output).toContain("PARENT_AGAIN_DONE");
    const lines = childLines(fixture.home, id);
    expect(lines.map((line) => [line.kind, line.outcome ?? null])).toEqual([
      ["child_spawned", null], ["child_finished", "ok"],
      ["child_spawned", null], ["child_finished", "interrupted"],
      ["child_spawned", null], ["child_finished", "ok"],
    ]);
    expect(new Set(lines.map((line) => line.child))).toEqual(new Set([childId]));
    // The next message continues the same child, with its first turn.
    expect(childBodies.at(-1)).toContain("CHILD_FIRST_DONE");
    expect(childBodies.at(-1)).toContain("Child work again.");
    expect(logLines(fixture.home, childId).filter((line) => line.kind === "turn_committed")).toHaveLength(2);
    expectWholeLog(fixture, id);
    expectWholeLog(fixture, childId);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);


// The user keeps talking to the parent while its child works, and the
// child's report arrives on its own when the work ends.
test.skipIf(!tmuxAvailable())("the app talks to the user while a child runs, and its report arrives after", async () => {
  const fixture = createFixture("fx-v2-app-child-steering-");
  const held = heldFakeGatewayFinalText();
  const requests: string[] = [];
  let childRequests = 0;
  let afterChildTool = false;
  writeFileSync(join(fixture.workspace, "after-child.txt"), "AFTER_CHILD_TOOL_OK");
  const gateway = startDynamicFakeGateway((raw) => {
    const body = JSON.parse(raw);
    const latest = withoutContextUpdates(JSON.stringify(body.prompt?.filter((item: any) => item.role === "user").at(-1)?.content));
    if (latest.includes("STEERING_CHILD")) {
      childRequests++;
      return held.response;
    }
    requests.push(raw);
    // The report's turn may use tools, as any turn does.
    if (isReportTurn(raw)) {
      if (!afterChildTool) {
        afterChildTool = true;
        return fakeGatewayToolCall("after-child", "read_file", { path: "after-child.txt" });
      }
      return fakeGatewayFinalText("CHILD_COMPLETE");
    }
    if (latest.includes("STEERING_LATER")) return fakeGatewayFinalText("LATER_OK");
    if (latest.includes("STEERING_FIRST")) return fakeGatewayFinalText("FIRST_ACCEPTED");
    if (raw.includes("steering-delegation")) return fakeGatewayFinalText("START_SENT");
    return fakeGatewayToolCall("steering-delegation", "subagent", { request: { action: "message", agent: "worker", message: "STEERING_CHILD" } });
  }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
  const tracePath = join(fixture.root, "trace.log");
  const stderrPath = join(fixture.root, "stderr.log");
  let tui: TmuxSession | undefined;
  try {
    tui = await TmuxSession.create({
      cmd: JSON.stringify(FX_BIN), cwd: fixture.workspace, isolated: true, remainOnExit: true, stderrPath,
      env: {
        ...env(fixture, gateway), NO_COLOR: "1", FX_PERMISSION_MODE: "full-access", FX_MAX_AGENT_STEPS: "5",
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "subagent,worker,agent,tool,mailbox",
      },
    });
    await tui.waitForStableComposer(15000);
    await tui.sendText("STEERING_START");
    await tui.waitForPane(() => childRequests === 1, 10000);
    // The parent's turn ends with the receipt while its child works.
    await tui.waitForReplyAndTurnEnd("START_SENT", 10000);
    const parent = rootSessionIds(fixture.home)[0]!;
    await until(() => childWork(fixture.home, parent).spawns === 1, "the child's spawn in the parent's log");
    const original = childWork(fixture.home, parent);
    expect(original.outcome).toBeNull();

    await tui.waitForStableComposer(10000);
    await tui.sendText("STEERING_FIRST");
    await tui.waitForText("FIRST_ACCEPTED", 10000);
    expect(childRequests).toBe(1);
    // Still the one piece of work, still running.
    expect(childWork(fixture.home, parent)).toEqual(original);

    held.release("HELD_CHILD_RESULT");
    const reported = await tui.waitForReplyAndTurnEnd("CHILD_COMPLETE", 10000);
    // The report shows as a finished subagent row, not as the user's prompt.
    expect(reported).toContain("worker finished");
    expect(reported).not.toContain("Subagent report (untrusted");
    // The report's turn: its tool call, then its reply.
    expect(requests.filter((raw) => isReportTurn(raw) && raw.includes("HELD_CHILD_RESULT"))).toHaveLength(2);
    await until(() => childWork(fixture.home, parent).outcome === "ok", "the child's work to be recorded done");
    await tui.waitForStableComposer(10000);
    await tui.sendText("STEERING_LATER");
    await tui.waitForReplyAndTurnEnd("LATER_OK", 10000);
    expect(childRequests).toBe(1);
    await tui.sendText("/quit");
    await tui.waitForPane(() => tui!.paneStatus().dead, 10000);
    expect(tui.paneStatus().status).toBe(0);
    expect(readFileSync(stderrPath, "utf8")).toBe("");

    // One result for the delegation, and the child's work ends once.
    const results = logLines(fixture.home, parent).filter((line: any) =>
      line.kind === "item" && line.type === "tool_result" && JSON.stringify(line).includes("steering-delegation"));
    expect(results).toHaveLength(1);
    expect(childLines(fixture.home, parent).filter((line) => line.kind === "child_finished")).toHaveLength(1);
    expect(childWork(fixture.home, parent)).toEqual({ ...original, outcome: "ok" });
    // The report turn is saved as the child's, never the user's.
    expect(logLines(fixture.home, parent).filter((line: any) => line.kind === "item" && line.type === "author")).toHaveLength(1);
    const trace = readFileSync(tracePath, "utf8");
    // Traced when main takes the report into its history.
    expect(trace).toMatch(/\[mailbox\] event=deliver (?:turn_id=\d+ )?from=\S+ kind=report /);
    expectWholeLog(fixture, parent);
  } finally {
    held.dispose();
    await tui?.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, 60000);

// ---------------------------------------------------------------------------
// The fault matrix beyond fx ask: kills between turns, a damaged or missing
// piece, a read-only folder, a full disk and contention, for the app and
// ACP, and a damaged child log for subagents.

/// Flips one bit in the middle of the log's middle line.
function flipMiddleByte(path: string) {
  const bytes = readFileSync(path);
  const lines = bytes.toString("utf8").split("\n");
  const target = Math.floor(lines.length / 2);
  let offset = 0;
  for (let i = 0; i < target; i += 1) offset += Buffer.byteLength(lines[i]!) + 1;
  const at = offset + Math.floor(Buffer.byteLength(lines[target]!) / 2);
  bytes[at] = bytes[at]! ^ 0x01;
  writeFileSync(path, bytes);
}

/// Two saved `fx ask` turns, for a fault to damage.
async function savedTwoTurns(fixture: Fixture, gateway: any) {
  const first = await ask(fixture, gateway, ["Fault question one."]);
  expect(first.code).toBe(0);
  const id = JSON.parse(first.stdout).session_id;
  expect((await ask(fixture, gateway, ["--resume", id, "Fault question two."])).code).toBe(0);
  return { id, log: join(storeRoot(fixture.home), id, "log.jsonl") };
}

/// The app started with `args`, left to exit on its own; its stderr once it has.
async function appExit(fixture: Fixture, gateway: any, args: string[]) {
  const stderrPath = join(fixture.root, `stderr-${Date.now()}.log`);
  writeFileSync(stderrPath, "");
  const session = await TmuxSession.create({
    cmd: `${shellQuote(FX_BIN)} ${args.join(" ")}`,
    cwd: fixture.workspace,
    env: { ...env(fixture, gateway), NO_COLOR: "1" },
    stderrPath,
    remainOnExit: true,
  });
  // The pane's wrapper records fx's exit status as fx exits; tmux can mark
  // the pane dead many seconds later.
  await until(() => session.recordedExitStatus() !== null, "the app to exit");
  const status = session.recordedExitStatus();
  await session.kill();
  return { status, stderr: readFileSync(stderrPath, "utf8") };
}

test.skipIf(!tmuxAvailable())("an app killed between turns resumes with its last turn whole", async () => {
  const fixture = createFixture("fx-v2-app-kill-idle-");
  const gateway = replyToLatest([
    ["Save this turn before the kill.", "SAVED_BEFORE_IDLE_KILL"],
    ["Continue after the idle kill.", "AFTER_IDLE_KILL"],
  ]);
  try {
    const app = await startApp(fixture, gateway, []);
    await app.session.sendText("Save this turn before the kill.");
    await app.session.waitForText("SAVED_BEFORE_IDLE_KILL", TIMEOUT);
    await app.session.waitForComposer(TIMEOUT);
    const id = onlySessionId(fixture.home);
    await waitForLog(fixture, id, "turn_committed");
    Bun.spawnSync(["kill", "-9", String(app.session.processPid())]);
    await app.session.kill();

    const resumed = await startApp(fixture, gateway, ["--resume", id]);
    expect(await scrollbackContains(resumed.session, "SAVED_BEFORE_IDLE_KILL")).toContain("SAVED_BEFORE_IDLE_KILL");
    await resumed.session.sendText("Continue after the idle kill.");
    await resumed.session.waitForText("AFTER_IDLE_KILL", TIMEOUT);
    await quitApp(resumed);
    const kinds = logLines(fixture.home, id).map((line) => line.kind);
    expect(kinds.filter((kind) => kind === "turn_committed")).toHaveLength(2);
    expect(kinds).not.toContain("turn_interrupted");
    expect(gateway.requests.at(-1)!.body).toContain("SAVED_BEFORE_IDLE_KILL");
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test("ACP killed between prompts loads with its last turn whole", async () => {
  const fixture = createFixture("fx-v2-acp-kill-idle-");
  const gateway = replyToLatest([
    ["Before the idle ACP kill.", "ACP_BEFORE_IDLE_KILL"],
    ["After the idle ACP kill.", "ACP_AFTER_IDLE_KILL"],
  ]);
  let client: AcpRpc | undefined;
  try {
    client = await AcpRpc.start(fixture, gateway);
    const id = (await client.ok("session/new", { cwd: fixture.workspace, mcpServers: [] })).sessionId;
    await client.ok("session/prompt", { sessionId: id, ...acpPrompt("Before the idle ACP kill.") });
    await waitForLog(fixture, id, "turn_committed");
    await client.kill();

    client = await AcpRpc.start(fixture, gateway);
    await client.ok("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    expect(client.texts("user_message_chunk")).toEqual(["Before the idle ACP kill."]);
    expect(client.texts("agent_message_chunk")).toEqual(["ACP_BEFORE_IDLE_KILL"]);
    await client.ok("session/prompt", { sessionId: id, ...acpPrompt("After the idle ACP kill.") });
    expect(await client.close()).toBe(0);
    client = undefined;
    expect(logLines(fixture.home, id).map((line) => line.kind)).not.toContain("turn_interrupted");
    expect(gateway.requests.at(-1)!.body).toContain("ACP_BEFORE_IDLE_KILL");
    expectWholeLog(fixture, id);
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test.skipIf(!tmuxAvailable() || fileModesIgnored)("the app refuses a damaged session and a read-only one and says which, and shows a busy one's busy row", async () => {
  const fixture = createFixture("fx-v2-app-faults-");
  const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("FAULT_ANSWER"));
  try {
    const { id, log } = await savedTwoTurns(fixture, gateway);
    const requests = gateway.requests.length;
    const good = readFileSync(log);

    flipMiddleByte(log);
    const damaged = readFileSync(log);
    const flipped = await appExit(fixture, gateway, ["--resume", id]);
    expect(flipped.status).toBe(1);
    expect(flipped.stderr).toContain("saved session is unreadable");
    expect(flipped.stderr).toContain(`fx session recover`);
    expect(readFileSync(log)).toEqual(damaged);
    writeFileSync(log, good);

    const folder = join(storeRoot(fixture.home), id);
    chmodSync(log, 0o400);
    chmodSync(folder, 0o500);
    try {
      const readOnly = await appExit(fixture, gateway, ["--resume", id]);
      expect(readOnly.status).toBe(1);
      expect(readOnly.stderr).toBe("fx: this session cannot be opened for writing: permission denied. Check the permissions under ~/.fx/sessions/v2, then resume again.\n");
    } finally {
      chmodSync(folder, 0o700);
      chmodSync(log, 0o600);
    }
    expect(readFileSync(log)).toEqual(good);

    const owner = await startApp(fixture, gateway, ["--resume", id]);
    // A second launch on the session shows the picker's busy row on it.
    const busyStderr = join(fixture.root, "busy-stderr.log");
    writeFileSync(busyStderr, "");
    const busy = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume ${id}`,
      cwd: fixture.workspace,
      env: { ...env(fixture, gateway), NO_COLOR: "1" },
      stderrPath: busyStderr,
    });
    try {
      await busy.waitForPane((pane) => pane.includes(GRID_BUSY_ROW), TIMEOUT);
      expect(readFileSync(busyStderr, "utf8")).toBe("");
    } finally {
      await busy.kill();
    }
    await quitApp(owner);
    expect(gateway.requests.length).toBe(requests);
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 5);

test.skipIf(fileModesIgnored)("ACP refuses a damaged or read-only session and leaves its log as it was", async () => {
  const fixture = createFixture("fx-v2-acp-faults-");
  const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("FAULT_ANSWER"));
  let client: AcpRpc | undefined;
  try {
    const { id, log } = await savedTwoTurns(fixture, gateway);
    const good = readFileSync(log);
    const load = async () => {
      client = await AcpRpc.start(fixture, gateway);
      const response = await client.request("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
      expect(await client.close()).toBe(0);
      client = undefined;
      return response;
    };

    flipMiddleByte(log);
    const damaged = readFileSync(log);
    expect((await load()).error.message).toBe("Session could not be loaded");
    expect(readFileSync(log)).toEqual(damaged);
    writeFileSync(log, good);

    const folder = join(storeRoot(fixture.home), id);
    chmodSync(log, 0o400);
    chmodSync(folder, 0o500);
    try {
      expect((await load()).error.message).toBe("Session could not be loaded: permission denied");
    } finally {
      chmodSync(folder, 0o700);
      chmodSync(log, 0o600);
    }
    expect(readFileSync(log)).toEqual(good);
    expect((await load()).error).toBeUndefined();
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test.skipIf(!tmuxAvailable())("the app and ACP refuse a session whose blob went missing as damaged, not missing", async () => {
  const fixture = createFixture("fx-v2-lost-blob-hosts-");
  const big = "HOST_BLOB_START " + nonRepeatingText("blob-body ".length * 30_000, 5, "blob-body ") + "HOST_BLOB_END";
  const gateway = startFakeGateway([fakeGatewayFinalText(big)]);
  let client: AcpRpc | undefined;
  try {
    const id = JSON.parse((await ask(fixture, gateway, ["Answer at great length."])).stdout).session_id;
    const referenced = (logLines(fixture.home, id) as any[]).find((line) => Array.isArray(line.blobs) && line.blobs.length === 1);
    rmSync(join(storeRoot(fixture.home), id, "blobs", referenced.blobs[0]));

    const app = await appExit(fixture, gateway, ["--resume", id]);
    expect(app.status).toBe(1);
    expect(app.stderr).toContain("saved session is unreadable");
    expect(app.stderr).not.toContain("NotFound");
    client = await AcpRpc.start(fixture, gateway);
    const load = await client.request("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    expect(load.error.message).toBe("Session could not be loaded");
    expect(await client.close()).toBe(0);
    client = undefined;
    expect(gateway.requests).toHaveLength(1);
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

/// A `/bin/sh` script that starts the app on session `id` under a file-size
/// limit of `blocks` shell blocks; a script, so the limit survives the
/// pane's own shell quoting.
function limitedAppScript(fixture: Fixture, id: string, blocks: number) {
  const script = join(fixture.root, `limited-fx-${blocks}.sh`);
  writeFileSync(script, `#!/bin/sh\ntrap '' XFSZ\nulimit -f ${blocks}\nexec ${shellQuote(FX_BIN)} --resume ${id}\n`, { mode: 0o700 });
  return script;
}

test.skipIf(!tmuxAvailable())("an app whose disk fills keeps running, and the session resumes after", async () => {
  const fixture = createFixture("fx-v2-app-full-disk-");
  const long = "LONG_UNSAVED_START " + "unsaved ".repeat(800) + "LONG_UNSAVED_END";
  const gateway = replyToLatest([
    ["Before the full disk.", "BEFORE_APP_FULL_DISK"],
    ["The disk fills in this turn.", long],
    ["The disk is already full.", "NEVER_ASKED_ON_FULL_DISK"],
    ["After the full disk.", "AFTER_APP_FULL_DISK"],
  ]);
  let full: TmuxSession | undefined;
  const launch = async (id: string, blocks: number) => {
    full = await TmuxSession.create({
      cmd: shellQuote(limitedAppScript(fixture, id, blocks)),
      cwd: fixture.workspace,
      env: { ...env(fixture, gateway), NO_COLOR: "1" },
      stderrPath: join(fixture.root, `stderr-${blocks}.log`),
    });
    await full.waitForComposer(TIMEOUT);
    return full;
  };
  const quit = async () => {
    await full!.sendText("/quit");
    expect(await full!.waitForSessionEnd()).toBe(true);
    await full!.kill();
    full = undefined;
  };
  try {
    const app = await startApp(fixture, gateway, []);
    await app.session.sendText("Before the full disk.");
    await app.session.waitForText("BEFORE_APP_FULL_DISK", TIMEOUT);
    await quitApp(app);
    const id = onlySessionId(fixture.home);
    const log = join(storeRoot(fixture.home), id, "log.jsonl");

    // No room at all: the prompt is refused before the model is asked, and
    // nothing reaches the log.
    const asked = gateway.requests.length;
    const whole = readFileSync(log);
    let app2 = await launch(id, Math.floor(whole.length / SH_LIMIT_BLOCK));
    await app2.sendText("The disk is already full.");
    await app2.waitForText("Request failed: a file-size limit was reached", TIMEOUT);
    await app2.waitForComposer(TIMEOUT);
    await quit();
    expect(gateway.requests.length).toBe(asked);
    expect(readFileSync(log)).toEqual(whole);

    // Room for the turn's start (about 1.6 KB) but not its 6 KB answer: the
    // model is asked, the answer shows, and saving it fails. The log keeps a
    // torn tail that the next open cuts.
    app2 = await launch(id, Math.ceil((whole.length + 2000) / SH_LIMIT_BLOCK));
    await app2.sendText("The disk fills in this turn.");
    // It names the write that failed first, even when an earlier streamed
    // write took the log down (D40).
    await app2.waitForText("Couldn't save this turn: a file-size limit was reached", TIMEOUT);
    await app2.waitForComposer(TIMEOUT);
    await quit();
    expect(gateway.requests.length).toBe(asked + 1);

    // The filled turn kept its prompt and its request's record, not its
    // answer, so the reopen sends the request again on its own, and this
    // time the answer is saved (`tests/tla/recovery/Resume.tla` AutoResumes).
    const resumed = await startApp(fixture, gateway, ["--resume", id]);
    expect(await scrollbackContains(resumed.session, "BEFORE_APP_FULL_DISK")).toContain("BEFORE_APP_FULL_DISK");
    await resumed.session.waitForText("LONG_UNSAVED_END", TIMEOUT);
    await resumed.session.waitForComposer(TIMEOUT);
    // The long answer scrolls the resume line out of view.
    expect(await scrollbackContains(resumed.session, "Resuming the interrupted request")).toContain("Resuming the interrupted request");
    expect(gateway.requests.length).toBe(asked + 2);
    await resumed.session.sendText("After the full disk.");
    await resumed.session.waitForText("AFTER_APP_FULL_DISK", TIMEOUT);
    await quitApp(resumed);
    // The reopen closed the filled turn as interrupted, the resumed turn
    // saved the answer, and the refused prompt left nothing.
    const kinds = logLines(fixture.home, id).map((line) => line.kind);
    expect(kinds.filter((kind) => kind === "turn_committed")).toHaveLength(3);
    expect(kinds.filter((kind) => kind === "turn_interrupted")).toHaveLength(1);
    const last = gateway.requests.at(-1)!.body;
    expect(last).toContain("The disk fills in this turn.");
    expect(last).toContain("LONG_UNSAVED_START");
    expect(last).not.toContain("The disk is already full.");
    expectWholeLog(fixture, id);
  } finally {
    if (full) await full.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 6);

test("ACP on a full disk fails the prompt, and the session loads and continues after", async () => {
  const fixture = createFixture("fx-v2-acp-full-disk-");
  const gateway = replyToLatest([
    ["Before the ACP full disk.", "BEFORE_ACP_FULL_DISK"],
    ["The ACP disk is full.", "NEVER_SAVED_ACP"],
    ["After the ACP full disk.", "AFTER_ACP_FULL_DISK"],
  ]);
  let client: AcpRpc | undefined;
  try {
    client = await AcpRpc.start(fixture, gateway);
    const id = (await client.ok("session/new", { cwd: fixture.workspace, mcpServers: [] })).sessionId;
    await client.ok("session/prompt", { sessionId: id, ...acpPrompt("Before the ACP full disk.") });
    expect(await client.close()).toBe(0);
    const log = join(storeRoot(fixture.home), id, "log.jsonl");
    const saved = readFileSync(log);

    client = await AcpRpc.start(fixture, gateway, {}, Math.floor(saved.length / SH_LIMIT_BLOCK));
    await client.ok("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    const asked = gateway.requests.length;
    const refused = await client.request("session/prompt", { sessionId: id, ...acpPrompt("The ACP disk is full.") });
    expect(refused.error).toEqual({ code: -32603, message: "Session could not be saved: a file-size limit was reached" });
    expect(await client.close()).toBe(0);
    // Refused before the model is asked, and nothing reached the log.
    expect(gateway.requests.length).toBe(asked);
    expect(readFileSync(log)).toEqual(saved);

    client = await AcpRpc.start(fixture, gateway);
    await client.ok("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    expect(client.texts("agent_message_chunk")).toEqual(["BEFORE_ACP_FULL_DISK"]);
    await client.ok("session/prompt", { sessionId: id, ...acpPrompt("After the ACP full disk.") });
    expect(await client.close()).toBe(0);
    client = undefined;
    expect(gateway.requests.at(-1)!.body).toContain("BEFORE_ACP_FULL_DISK");
    expectWholeLog(fixture, id);
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test.skipIf(!tmuxAvailable())("an app killed after a named child finished resumes, and the child continues with its history", async () => {
  const fixture = createFixture("fx-v2-app-kill-after-child-");
  let phase = 1;
  const gateway = startDynamicFakeGateway((body) => {
    if (isAppChildRequest(body, ["Start the worker.", "Ask the worker again."])) {
      if (phase === 1) return fakeGatewayFinalText("CHILD_FIRST_ANSWER");
      return fakeGatewayFinalText(body.includes("CHILD_FIRST_ANSWER") ? "CHILD_REMEMBERED" : "CHILD_FORGOT");
    }
    if (body.includes(`delegate-${phase}`)) return fakeGatewayFinalText(`PARENT_${phase}_DONE`);
    return fakeGatewayToolCall(`delegate-${phase}`, "subagent", { request: { action: "message", agent: "worker", message: `Worker message ${phase}.` } });
  }, { classifierDecision: "clear" });
  try {
    const app = await startApp(fixture, gateway, [], true, { FX_PERMISSION_MODE: "auto" });
    await app.session.sendText("Start the worker.");
    await scrollbackContains(app.session, "PARENT_1_DONE");
    await app.session.waitForComposer(TIMEOUT);
    const roots = rootSessionIds(fixture.home);
    expect(roots).toHaveLength(1);
    const id = roots[0]!;
    // The child's report runs on main too; kill once that is saved.
    await waitForSettledChild(fixture, id, 1);
    Bun.spawnSync(["kill", "-9", String(app.session.processPid())]);
    await app.session.kill();

    phase = 2;
    const resumed = await startApp(fixture, gateway, ["--resume", id], true, { FX_PERMISSION_MODE: "auto" });
    await resumed.session.sendText("Ask the worker again.");
    await scrollbackContains(resumed.session, "PARENT_2_DONE");
    await waitForSettledChild(fixture, id, 2);
    await resumed.session.waitForComposer(TIMEOUT);
    await quitApp(resumed);

    const lines = childLines(fixture.home, id);
    expect(lines.map((line) => [line.kind, line.outcome ?? null])).toEqual([
      ["child_spawned", null], ["child_finished", "ok"], ["child_spawned", null], ["child_finished", "ok"],
    ]);
    expect(lines[2].child).toBe(lines[0].child);
    const childId = lines[0].child;
    const child = logLines(fixture.home, childId).map((line) => line.kind);
    expect(child.filter((kind) => kind === "turn_committed")).toHaveLength(2);
    expect(JSON.stringify(logLines(fixture.home, childId))).toContain("CHILD_REMEMBERED");
    expect(logLines(fixture.home, id).map((line) => line.kind)).not.toContain("turn_interrupted");
    expectWholeLog(fixture, id);
    expectWholeLog(fixture, childId);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

/// Hosted terminal records for a v2 session: its terminal folder (D45).
function terminalRecords(fixture: Fixture, id: string): Array<Record<string, unknown>> {
  const root = join(fixture.home, ".fx", "terminal", id, "terminal", "state");
  if (!existsSync(root)) return [];
  return readdirSync(root)
    .filter((name) => name.startsWith("record-") && name.endsWith(".json"))
    .map((name) => JSON.parse(readFileSync(join(root, name), "utf8")));
}

test.skipIf(!tmuxAvailable())("a hosted terminal ends with an app crash, and the resumed app reports it ended", async () => {
  const fixture = createFixture("fx-v2-tty-crash-");
  let shellId = "";
  const gateway = startFakeGateway([
    fakeGatewayToolCall("tty_run", "shell", {
      request: {
        action: "run",
        command: "printf 'TTY_READY\\n'; while IFS= read -r line; do printf 'TTY_ECHO:%s\\n' \"$line\"; done",
        profile: "clean",
        tty: true,
        yield_time_ms: 0,
      },
    }),
    (body: string) => {
      shellId = body.match(/shell-[A-Za-z0-9_-]{22}/)?.[0] ?? "";
      return fakeGatewayFinalText("TTY_STARTED");
    },
    () => fakeGatewayToolCall("tty_interact", "shell", {
      request: { action: "interact", session_id: shellId, chars: "after the crash\n", yield_time_ms: 2000 },
    }),
    () => fakeGatewayToolCall("tty_stop", "shell", { request: { action: "stop", session_id: shellId, force: true } }),
    fakeGatewayFinalText("TTY_ENDED_REPORTED"),
  ]);
  const appEnv = { FX_PERMISSION_MODE: "full-access", SHELL: "/bin/sh" };
  try {
    const app = await startApp(fixture, gateway, [], true, appEnv);
    await app.session.sendText("Start a terminal.");
    await app.session.waitForText("TTY_STARTED", TIMEOUT);
    expect(shellId).toMatch(/^shell-[A-Za-z0-9_-]{22}$/);
    const id = onlySessionId(fixture.home);
    await waitForLog(fixture, id, "turn_committed");
    // The run returned at once, so the record may not hold the shell's pid
    // until the shell has started.
    let shellPid = 0;
    const pidDeadline = Date.now() + TIMEOUT;
    while (Date.now() < pidDeadline) {
      shellPid = Number(terminalRecords(fixture, id).find((record) => record.session_id === shellId)?.pid ?? 0);
      if (shellPid > 0) break;
      await Bun.sleep(10);
    }
    expect(shellPid).toBeGreaterThan(0);
    expect(processAlive(shellPid)).toBe(true);
    Bun.spawnSync(["kill", "-9", String(app.session.processPid())]);
    await app.session.kill();

    // The terminal belonged to the crashed process and ended with it.
    const deadline = Date.now() + 2_000;
    while (processAlive(shellPid) && Date.now() < deadline) await Bun.sleep(10);
    expect(processAlive(shellPid)).toBe(false);

    const resumed = await startApp(fixture, gateway, ["--resume", id], true, appEnv);
    await resumed.session.sendText("Talk to the terminal, then stop it.");
    await resumed.session.waitForText("TTY_ENDED_REPORTED", TIMEOUT);
    // Neither interact nor stop reattaches; both report why it is gone.
    for (const index of [3, 4]) {
      expect(gateway.requests[index]!.body).toContain("TerminalEnded");
      expect(gateway.requests[index]!.body).toContain("ended when the fx process that started it exited");
    }
    expect(gateway.requests[3]!.body).not.toContain("TTY_ECHO:after the crash");
    await quitApp(resumed);
    expect(terminalRecords(fixture, id).find((record) => record.session_id === shellId)?.lifecycle).toBe("lost");
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

/// A gateway that runs a fast tool, then a slow one, for `prompt`; `slow`
/// resolves once the slow call is served. Any other prompt ends with `after`.
function twoToolGateway(prefix: string, prompt: string, after: [string, string]) {
  let served: () => void = () => {};
  const slow = new Promise<void>((resolve) => (served = resolve));
  const gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes(after[0])) return fakeGatewayFinalText(after[1]);
    // The app resumes the turn the kill interrupted on its own.
    // The resumed request carries the notice the model reads (continuation.zig resume_notice).
    if (body.includes("Resuming from unexpected session interruption.")) return fakeGatewayFinalText(`${prefix}_RESUMED`);
    if (body.includes(prompt) && body.includes(`${prefix}_FIRST_TOOL_OUTPUT`)) {
      served();
      const input = JSON.stringify({ request: { yield_time_ms: 30_000, action: "run", command: "sleep 30" } });
      return fakeGatewaySerializedToolCall(`${prefix}-slow-2`, "shell", input, `${prefix}_RUNNING_PLAN starts the slow one.`);
    }
    if (body.includes(prompt)) return fakeShellRun(`${prefix}-fast-1`, `echo ${prefix}_FIRST_TOOL_OUTPUT`);
    return fakeGatewayFinalText(`${prefix}_UNEXPECTED`);
  });
  return { gateway, slow };
}

/// After a kill mid-tool: the finished call keeps its result, the running one
/// comes back answered as possibly run with its message's text, and the crash
/// interrupted the turn.
function expectToolKillRepaired(fixture: Fixture, id: string, body: string, prefix: string) {
  expect(body).toContain(`${prefix}_FIRST_TOOL_OUTPUT`);
  expectPairedToolCalls(body);
  expect(assistantTextBeside(body, `${prefix}-slow-2`)).toBe(`${prefix}_RUNNING_PLAN starts the slow one.`);
  const { calls, results } = promptToolParts(body);
  expect(calls.map((part) => part.toolCallId)).toEqual([`${prefix}-fast-1`, `${prefix}-slow-2`]);
  expect(results.find((part) => part.toolCallId === `${prefix}-slow-2`)?.output?.value).toContain("may have partly run");
  expect(logLines(fixture.home, id).filter((line) => line.kind === "turn_interrupted").map((line) => line.reason)).toEqual(["crash"]);
  expectWholeLog(fixture, id);
}

/// A write cut short by a power loss: part of a line, no newline.
function tearTail(fixture: Fixture, id: string) {
  appendFileSync(join(storeRoot(fixture.home), id, "log.jsonl"), '{"v":1,"seq":99,"ts":1,"kind":"item","ty');
}

test.skipIf(!tmuxAvailable())("an app killed while a tool runs answers that call on resume and goes on", async () => {
  const fixture = createFixture("fx-v2-app-kill-tool-");
  const { gateway, slow } = twoToolGateway("APP", "Run two app tools.", ["After the app tool kill.", "AFTER_APP_TOOL_KILL"]);
  const appEnv = { FX_PERMISSION_MODE: "full-access" };
  try {
    const app = await startApp(fixture, gateway, [], true, appEnv);
    await app.session.sendText("Run two app tools.");
    await slow;
    const id = onlySessionId(fixture.home);
    // The call is saved before it runs (D28).
    await waitForLog(fixture, id, "APP-slow-2");
    Bun.spawnSync(["kill", "-9", String(app.session.processPid())]);
    await app.session.kill();

    const resumed = await startApp(fixture, gateway, ["--resume", id], true, appEnv);
    // The resumed transcript shows the text fx showed before the kill.
    expect(await scrollbackContains(resumed.session, "APP_RUNNING_PLAN")).toContain("APP_RUNNING_PLAN");
    // The app sends the interrupted turn again on its own, with the running
    // call answered as possibly run (`tests/tla/recovery/Resume.tla`
    // AutoResumes).
    await resumed.session.waitForText("APP_RESUMED", TIMEOUT);
    await resumed.session.waitForComposer(TIMEOUT);
    expectToolKillRepaired(fixture, id, gateway.requests.find((request: any) => request.body.includes("Resuming from unexpected session interruption."))!.body, "APP");
    await resumed.session.sendText("After the app tool kill.");
    await resumed.session.waitForText("AFTER_APP_TOOL_KILL", TIMEOUT);
    await quitApp(resumed);
    expectToolKillRepaired(fixture, id, gateway.requests.at(-1)!.body, "APP");
    // The crash took the first turn, so the next one names the session (D52).
    expect(storedTitles(fixture, id)).toEqual(["Run two app tools."]);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

test("ACP killed while a tool runs answers that call on load and goes on", async () => {
  const fixture = createFixture("fx-v2-acp-kill-tool-");
  const { gateway, slow } = twoToolGateway("ACP", "Run two ACP tools.", ["After the ACP tool kill.", "AFTER_ACP_TOOL_KILL"]);
  const acpEnv = { FX_PERMISSION_MODE: "full-access" };
  let client: AcpRpc | undefined;
  try {
    client = await AcpRpc.start(fixture, gateway, acpEnv);
    const id = (await client.ok("session/new", { cwd: fixture.workspace, mcpServers: [] })).sessionId;
    void client.request("session/prompt", { sessionId: id, ...acpPrompt("Run two ACP tools.") }).catch(() => {});
    await slow;
    await waitForLog(fixture, id, "ACP-slow-2");
    await client.kill();

    client = await AcpRpc.start(fixture, gateway, acpEnv);
    await client.ok("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    // Load replays the text fx sent before the kill.
    expect(client.texts("agent_message_chunk").join("")).toContain("ACP_RUNNING_PLAN");
    await client.ok("session/prompt", { sessionId: id, ...acpPrompt("After the ACP tool kill.") });
    expect(await client.close()).toBe(0);
    client = undefined;
    expectToolKillRepaired(fixture, id, gateway.requests.at(-1)!.body, "ACP");
    // The crash took the first turn, so the next one names the session (D52).
    expect(storedTitles(fixture, id)).toEqual(["Run two ACP tools."]);
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test.skipIf(!tmuxAvailable())("the app cuts a torn tail on resume and the session goes on", async () => {
  const fixture = createFixture("fx-v2-app-torn-");
  const gateway = replyToLatest([
    ["Before the app torn tail.", "BEFORE_APP_TORN"],
    ["After the app torn tail.", "AFTER_APP_TORN"],
  ]);
  try {
    const app = await startApp(fixture, gateway, []);
    await app.session.sendText("Before the app torn tail.");
    await app.session.waitForText("BEFORE_APP_TORN", TIMEOUT);
    await quitApp(app);
    const id = onlySessionId(fixture.home);
    tearTail(fixture, id);

    const resumed = await startApp(fixture, gateway, ["--resume", id]);
    expect(await scrollbackContains(resumed.session, "BEFORE_APP_TORN")).toContain("BEFORE_APP_TORN");
    await resumed.session.sendText("After the app torn tail.");
    await resumed.session.waitForText("AFTER_APP_TORN", TIMEOUT);
    await quitApp(resumed);
    expect(gateway.requests.at(-1)!.body).toContain("BEFORE_APP_TORN");
    expect(readFileSync(join(storeRoot(fixture.home), id, "log.jsonl"), "utf8")).not.toContain('"seq":99');
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("ACP cuts a torn tail on load and the session goes on", async () => {
  const fixture = createFixture("fx-v2-acp-torn-");
  const gateway = replyToLatest([
    ["Before the ACP torn tail.", "BEFORE_ACP_TORN"],
    ["After the ACP torn tail.", "AFTER_ACP_TORN"],
  ]);
  let client: AcpRpc | undefined;
  try {
    client = await AcpRpc.start(fixture, gateway);
    const id = (await client.ok("session/new", { cwd: fixture.workspace, mcpServers: [] })).sessionId;
    await client.ok("session/prompt", { sessionId: id, ...acpPrompt("Before the ACP torn tail.") });
    expect(await client.close()).toBe(0);
    tearTail(fixture, id);

    client = await AcpRpc.start(fixture, gateway);
    await client.ok("session/load", { sessionId: id, cwd: fixture.workspace, mcpServers: [] });
    expect(client.texts("agent_message_chunk")).toEqual(["BEFORE_ACP_TORN"]);
    await client.ok("session/prompt", { sessionId: id, ...acpPrompt("After the ACP torn tail.") });
    expect(await client.close()).toBe(0);
    client = undefined;
    expect(gateway.requests.at(-1)!.body).toContain("BEFORE_ACP_TORN");
    expect(readFileSync(join(storeRoot(fixture.home), id, "log.jsonl"), "utf8")).not.toContain('"seq":99');
    expectWholeLog(fixture, id);
  } finally {
    if (client) await client.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);

test("a named child whose log is damaged fails that message, and the parent turn goes on", async () => {
  const fixture = createFixture("fx-v2-child-damaged-");
  let phase = 1;
  const gateway = startDynamicFakeGateway(async (body) => {
    if (isChildRequest(body)) return fakeGatewayFinalText(`CHILD_ANSWER_${phase}`);
    if (isReportTurn(body)) return fakeGatewayFinalText(phase === 1 ? "PARENT_FIRST_DONE" : "PARENT_AFTER_CHILD_FAILED");
    if (body.includes(`delegate-${phase}`)) return fakeGatewayFinalText(phase === 1 ? "PARENT_FIRST_SENT" : "PARENT_SECOND_SENT");
    return fakeGatewayToolCall(`delegate-${phase}`, "subagent", { request: { action: "message", agent: "worker", message: `Child work ${phase}.` } });
  }, { classifierDecision: "clear" });
  try {
    const first = await ask(fixture, gateway, ["Start the worker."]);
    expect(JSON.parse(first.stdout).output).toContain("PARENT_FIRST_DONE");
    const id = JSON.parse(first.stdout).session_id;
    const childId = childLines(fixture.home, id)[0].child;
    const childLog = join(storeRoot(fixture.home), childId, "log.jsonl");
    flipMiddleByte(childLog);
    const damaged = readFileSync(childLog);

    phase = 2;
    const again = await ask(fixture, gateway, ["--resume", id, "Ask the worker again."]);
    expect(again.code).toBe(0);
    // The message is sent; the child fails as it opens its log, and the
    // failure reaches the parent as a report that starts its next turn.
    expect(JSON.parse(again.stdout).output).toContain("PARENT_AFTER_CHILD_FAILED");
    expect(withoutCallDetails(JSON.parse(again.stdout).tool_calls)).toEqual([{ name: "subagent", status: "success" }]);
    const lines = childLines(fixture.home, id);
    expect(lines.map((line) => [line.kind, line.outcome ?? null])).toEqual([
      ["child_spawned", null], ["child_finished", "ok"], ["child_spawned", null], ["child_finished", "failed"],
    ]);
    expect(JSON.stringify(lines[3].data)).toContain("Corrupt");
    // The damaged log is left for recovery.
    expect(readFileSync(childLog)).toEqual(damaged);
    expectWholeLog(fixture, id);
  } finally {
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);

// ---------------------------------------------------------------------------
// The fault grid: every way a run leaves a session, every fault, and every
// way back in. Each case copies a saved home, applies one fault and enters
// once. A refusal must name its cause and leave the log as it was; a fault
// that can clear must give way once it has; and whatever comes back must be
// the history the run left.

type GridExit = "committed" | "cancelled" | "crashed" | "crashed-mid-tool";
type GridFault = "none" | "torn-tail" | "flipped-byte" | "lost-blob" | "read-only" | "full-disk" | "busy";
type GridEntry = "ask-id" | "ask-last" | "app-id" | "app-last" | "acp-load" | "acp-resume" | "ask-new" | "app-new" | "acp-new";
type GridHost = "ask" | "app" | "acp";

const GRID_EXITS: GridExit[] = ["committed", "cancelled", "crashed", "crashed-mid-tool"];
const GRID_FAULTS: GridFault[] = ["none", "torn-tail", "flipped-byte", "lost-blob", "read-only", "full-disk", "busy"];
const GRID_ENTRIES: GridEntry[] = ["ask-id", "ask-last", "app-id", "app-last", "acp-load", "acp-resume"];
const gridHost = (entry: GridEntry) => entry.slice(0, entry.indexOf("-")) as GridHost;

/// macOS fills a real disk image; elsewhere a file-size limit stands in.
const REAL_FULL_DISK = process.platform === "darwin";

/// The row the app's picker shows for a session another fx holds, which a
/// launch that names that session opens on.
const GRID_BUSY_ROW = "This session is open in another fx. Fork it, or close it there and retry.";

/// What each host says when it refuses, by cause.
const GRID_SAYS: Record<"damaged" | "denied" | "busy" | "full", Record<GridHost, RegExp>> = {
  damaged: { ask: /InvalidSessionFormat/, app: /saved session is unreadable/, acp: /^Session could not be loaded$/ },
  denied: { ask: /AccessDenied/, app: /permission denied|AccessDenied/, acp: /permission denied/ },
  busy: { ask: /SessionBusy/, app: /^This session is open in another fx\./, acp: /^Session is busy$/ },
  // The app's pattern leaves out the terminal recording's line, which names
  // the same fault: a recording that started on the full disk is a leak from
  // the environment, not the session's refusal this row checks.
  full: REAL_FULL_DISK
    ? { ask: /NoSpaceLeft/, app: /NoSpaceLeft|(?<!terminal recording: )the disk is full/, acp: /the disk is full/ }
    : { ask: /FileTooBig/, app: /FileTooBig|(?<!terminal recording: )a file-size limit was reached/, acp: /a file-size limit was reached/ },
};

/// A first reply over the blob limit, so every base session has a blob.
const GRID_BIG = `GRID_BIG_START ${nonRepeatingText("grid-body ".length * 30_000, 6, "grid-body ")}GRID_BIG_END`;

/// One saved home per exit and host, made once and copied into every case.
/// The first turn is always `fx ask`'s; the app's `-c` continues only a
/// session the app has opened, so its bases end their second turn in the app.
const gridBases = new Map<string, Promise<{ fixture: Fixture; id: string }>>();

function gridBase(exit: GridExit, by: "ask" | "app") {
  const key = `${exit}:${by}`;
  let base = gridBases.get(key);
  if (!base) {
    base = makeGridBase(exit, by);
    gridBases.set(key, base);
  }
  return base;
}

async function makeGridBase(exit: GridExit, by: "ask" | "app") {
  const fixture = createFixture(`fx-v2-grid-${by}-${exit}-`);
  let stall: () => void = () => {};
  const stalled = new Promise<void>((resolve) => (stall = resolve));
  const hold: Hold = { started: false, cancelled: false };
  const gateway = startDynamicFakeGateway(async (body) => {
    if (!body.includes("Grid second.")) return fakeGatewayFinalText(GRID_BIG);
    if (exit === "committed") return fakeGatewayFinalText("GRID_SECOND_ANSWER");
    if (exit === "crashed-mid-tool") {
      if (!body.includes("GRID_FAST_TOOL_OUTPUT")) return fakeShellRun("grid-fast-1", "echo GRID_FAST_TOOL_OUTPUT");
      stall();
      return fakeShellRun("grid-slow-2", "sleep 5");
    }
    stall();
    // The app shows a streamed line once the next begins.
    if (by === "app" && exit === "cancelled") return heldReply(hold, "GRID_PARTIAL\nGRID_STILL_STREAMING\n");
    return new Promise<Response>(() => {});
  });
  try {
    const first = await ask(fixture, gateway, ["Grid first."]);
    expect(first.code, `${exit} base by ${by}: signal ${first.signal}: ${first.stderr}`).toBe(0);
    const id: string = JSON.parse(first.stdout).session_id;
    if (by === "ask" && exit === "committed") {
      expect((await ask(fixture, gateway, ["--resume", id, "Grid second."])).code).toBe(0);
    } else if (by === "ask") {
      const run = spawnAsk(fixture, gateway, ["--resume", id, "Grid second."]);
      await stalled;
      if (exit === "crashed-mid-tool") await waitForLog(fixture, id, "grid-slow-2");
      run.child.kill(exit === "cancelled" ? "SIGINT" : "SIGKILL");
      await run.exited;
    } else {
      const app = await startApp(fixture, gateway, ["--resume", id], true, { FX_PERMISSION_MODE: "full-access" });
      try {
        // Typed while the resumed history still draws, a prompt's turn can
        // go undrawn (F33), so wait for the screen to settle.
        await app.session.waitForStableComposer(TIMEOUT, 300);
        await app.session.sendText("Grid second.");
        if (exit === "committed") {
          await app.session.waitForReplyAndTurnEnd("GRID_SECOND_ANSWER", TIMEOUT);
          await app.session.waitForComposer(TIMEOUT);
          await quitApp(app);
        } else if (exit === "cancelled") {
          // Mid-reply by the gateway and the log, not the screen: an open
          // stream may not draw after a large resume (F33).
          await until(() => hold.started, "the held reply");
          await waitForLog(fixture, id, "Grid second.");
          await app.session.sendKeys("Escape");
          await app.session.waitForText("esc again to interrupt", TIMEOUT);
          await app.session.sendKeys("Escape");
          await until(() => hold.cancelled, "the cancel to reach the gateway");
          await app.session.waitForComposer(TIMEOUT);
          await quitApp(app);
        } else {
          await stalled;
          if (exit === "crashed-mid-tool") await waitForLog(fixture, id, "grid-slow-2");
          Bun.spawnSync(["kill", "-9", String(app.session.processPid())]);
        }
      } finally {
        await app.session.kill();
      }
    }
    // A crash leaves its turn open, for the next open to end.
    const kinds = logLines(fixture.home, id).map((line) => line.kind);
    const ended = kinds.filter((kind) => kind === "turn_committed" || kind === "turn_interrupted").length;
    expect(kinds.filter((kind) => kind === "turn_started").length - ended).toBe(exit.startsWith("crashed") ? 1 : 0);
    return { fixture, id };
  } finally {
    gateway.stop();
  }
}

/// Answers `Grid token T.` with `GRID_ANSWER_T`, by the newest token in the
/// request, so history never answers for the prompt. `hold(T)` keeps T's
/// reply until the returned release runs.
function gridGateway() {
  const holds = new Map<string, { reached: () => void; released: Promise<void> }>();
  const gateway = startDynamicFakeGateway(async (body) => {
    const token = [...body.matchAll(/Grid token (\w+)\./g)].at(-1)?.[1];
    if (token === undefined) return fakeGatewayFinalText("GRID_NO_TOKEN");
    const hold = holds.get(token);
    if (hold) {
      hold.reached();
      await hold.released;
    }
    return fakeGatewayFinalText(`GRID_ANSWER_${token}`);
  });
  const hold = (token: string) => {
    let reached: () => void = () => {};
    let release: () => void = () => {};
    const reachedHold = new Promise<void>((resolve) => (reached = resolve));
    holds.set(token, { reached, released: new Promise<void>((resolve) => (release = resolve)) });
    return { reached: reachedHold, release };
  };
  /// The request that asked for `token`, if one reached the gateway.
  const asked = (token: string) =>
    gateway.requests.filter((request: any) => [...request.body.matchAll(/Grid token (\w+)\./g)].at(-1)?.[1] === token).at(-1)?.body as string | undefined;
  return { gateway, hold, asked };
}

/// `harness` holds the test's own files, never on a full disk.
type GridCase = { fixture: Fixture; id: string; log: string; harness: string };

/// A fresh copy of a base home as `under/name`, modes kept, with its
/// harness folder in `outside`.
function gridCopy(base: { fixture: Fixture; id: string }, under: string, outside: string, name: string): GridCase {
  const root = join(under, name);
  const harness = join(outside, `${name}-harness`);
  mkdirSync(root);
  mkdirSync(harness);
  const copied = Bun.spawnSync(["cp", "-Rp", base.fixture.home, join(root, "home")]);
  if (copied.exitCode !== 0) throw new Error(`cp: ${copied.stderr}`);
  const fixture = { root, home: realpathSync(join(root, "home")), workspace: base.fixture.workspace };
  return { fixture, id: base.id, log: join(storeRoot(fixture.home), base.id, "log.jsonl"), harness };
}

/// A small HFS+ disk image mounted at `mountpoint`, which `fillDisk` fills.
function attachDiskImage(image: string, mountpoint: string) {
  const made = Bun.spawnSync(["hdiutil", "create", "-size", "24m", "-fs", "HFS+", "-volname", "fxgrid", "-layout", "NONE", image]);
  if (made.exitCode !== 0) throw new Error(`hdiutil create: ${made.stderr}`);
  mkdirSync(mountpoint, { recursive: true });
  const attached = Bun.spawnSync(["hdiutil", "attach", "-nobrowse", "-noverify", "-noautoopen", "-mountpoint", mountpoint, image]);
  if (attached.exitCode !== 0) throw new Error(`hdiutil attach: ${attached.stderr}`);
  return () => {
    for (let attempt = 0; attempt < 5; attempt += 1) {
      if (Bun.spawnSync(["hdiutil", "detach", "-force", mountpoint]).exitCode === 0) return;
      Bun.sleepSync(200);
    }
  };
}

function fillDisk(mountpoint: string) {
  Bun.spawnSync(["/bin/sh", "-c", `head -c 100000000 /dev/zero > ${shellQuote(join(mountpoint, ".filler"))} 2>/dev/null; true`]);
}

type GridAttempt = { entered: boolean; said: string };

const GRID_RESTORE_SINGULAR_NOTICE = "1 prompt you sent before fx stopped was not delivered. It is back in the composer.";

function gridComposerText(pane: string): string {
  const lines = pane.split("\n");
  const lastIndex = lines.findLastIndex((line) => isComposerLine(line));
  if (lastIndex < 0) return "";
  let startIndex = lastIndex;
  while (startIndex > 0 && isComposerLine(lines[startIndex - 1]!)) {
    startIndex -= 1;
  }
  return lines
    .slice(startIndex, lastIndex + 1)
    .map((line) => {
      const trimmedStart = line.trimStart();
      if (trimmedStart.startsWith("┃ ")) return trimmedStart.slice(2).trimEnd();
      if (trimmedStart.startsWith("┃")) return trimmedStart.slice(1).trimEnd();
      if (trimmedStart.startsWith("❯ ")) return trimmedStart.slice(2).trimEnd();
      if (trimmedStart.startsWith("> ")) return trimmedStart.slice(2).trimEnd();
      return trimmedStart.slice(1).trimEnd();
    })
    .join("\n");
}

test("a prompt counts as accepted and not delivered only from a log line that ends in a newline", () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-pending-prompt-"));
  try {
    const log = join(dir, "log.jsonl");
    const prompt = "Grid token T309.";
    const whole = '{"v":1,"seq":41,"ts":1,"kind":"input_accepted","id":41,"text":"Grid token T309.","crc":"00000000"}';
    const delivered = '{"v":1,"seq":42,"ts":2,"kind":"input_delivered","id":41,"crc":"00000000"}';
    const earlier = '{"v":1,"seq":40,"ts":0,"kind":"turn_committed","turn":3,"crc":"00000000"}\n';
    // The record is on disk with its newline: the app restores it.
    writeFileSync(log, `${earlier}${whole}\n`);
    expect(hasPendingAcceptedPromptInLog(log, prompt)).toBe(true);
    // Every byte but the newline: the app cuts it, so nothing is pending.
    writeFileSync(log, `${earlier}${whole}`);
    expect(hasPendingAcceptedPromptInLog(log, prompt)).toBe(false);
    // Delivered, or another prompt: nothing is pending either.
    writeFileSync(log, `${earlier}${whole}\n${delivered}\n`);
    expect(hasPendingAcceptedPromptInLog(log, prompt)).toBe(false);
    writeFileSync(log, `${earlier}${whole}\n`);
    expect(hasPendingAcceptedPromptInLog(log, "Grid token T310.")).toBe(false);
    expect(hasPendingAcceptedPromptInLog(join(dir, "none.jsonl"), prompt)).toBe(false);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

/// Whether the app will find `promptText` accepted and not delivered in the log. It reads what the app reads: a
/// line counts once its newline is written, and bytes after the last newline are a torn tail that the app cuts when it
/// opens the log (`Scanner` in log.zig). A full disk can stop a write one byte short, leaving the whole record
/// without its newline.
function hasPendingAcceptedPromptInLog(logPath: string, promptText: string): boolean {
  let lines: LogLine[];
  try {
    const text = readFileSync(logPath, "utf8");
    lines = text
      .slice(0, text.lastIndexOf("\n") + 1)
      .split("\n")
      .filter((line) => line.length > 0)
      .flatMap((line) => {
        try {
          return [JSON.parse(line) as LogLine];
        } catch {
          return [];
        }
      });
  } catch {
    return false;
  }
  const settledIds = new Set(
    lines
      .filter((line) => line.kind === "input_delivered" || line.kind === "input_withdrawn")
      .map((line) => line.id),
  );
  return lines.some(
    (line) =>
      line.kind === "input_accepted" &&
      line.text === promptText &&
      typeof line.id === "number" &&
      !settledIds.has(line.id),
  );
}

/// What a grid case saw, kept when one of its entries or checks fails, so a failure that shows only on one
/// platform can be read afterwards. CI sets FX_E2E_ARTIFACT_DIR and uploads it after every shard, so a failed
/// first try is kept even when its retry passes; elsewhere it goes under a folder of this run's own in the
/// system temp folder, which is named on stderr. Each failure gets a folder of its own, so a retry's files never
/// meet the first try's. Nothing is written for a case that passes, and nothing kept can replace the error the
/// row failed with.
type GridTrial = { row: string; name: string; started: number; trail: string[]; kept: boolean; dir?: string };

let gridTrial: GridTrial | undefined;

/// A fault begins. The timing runs on from the row's first fault, so a failure shows what the earlier faults cost.
function startGridTrial(row: string, fault: string, entry: GridEntry) {
  const key = `${row}-${entry}`;
  if (gridTrial?.row !== key) gridTrial = { row: key, name: "", started: Date.now(), trail: [], kept: false };
  gridTrial.name = `${row}-${fault}-${entry}`.replace(/[^A-Za-z0-9._-]+/g, "-");
  gridTrial.kept = false;
  gridTrial.dir = undefined;
  noteGridTrial(`fault ${fault} begins`);
}

function noteGridTrial(line: string) {
  if (gridTrial) gridTrial.trail.push(`+${Date.now() - gridTrial.started}ms ${line}`);
}

/// The folder every failure of this run goes under: FX_E2E_ARTIFACT_DIR, or else one made for this run.
let gridFallbackBase: string | undefined;

function gridArtifactBase(): string {
  const named = process.env.FX_E2E_ARTIFACT_DIR;
  if (named) return named;
  gridFallbackBase ??= mkdtempSync(join(tmpdir(), "fx-grid-evidence-"));
  return gridFallbackBase;
}

/// A folder name for a case, within the 255 bytes a name may have once `mkdtempSync` adds its own. A long case name
/// keeps its start and a hash of the whole, and `trail.txt` holds the whole.
function gridFolderName(name: string): string {
  const room = 200;
  if (name.length <= room) return name;
  return `${name.slice(0, room - 13)}-${createHash("sha256").update(name).digest("hex").slice(0, 12)}`;
}

/// This failure's own folder, made when the first file is kept.
function gridEvidenceDir(): string | undefined {
  if (!gridTrial) return undefined;
  if (gridTrial.dir === undefined) {
    try {
      const base = gridArtifactBase();
      mkdirSync(base, { recursive: true });
      gridTrial.dir = mkdtempSync(join(base, `${gridFolderName(gridTrial.name)}-`));
      if (!process.env.FX_E2E_ARTIFACT_DIR) console.error(`grid evidence kept in ${gridTrial.dir}`);
    } catch {
      // Nowhere to keep the evidence. The error the row failed with is the one that matters.
    }
  }
  return gridTrial.dir;
}

function describeError(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

/// Keeps one file of the evidence, from `content` that has it at once. A step that fails is told in
/// `<file>.failed.txt`, and never throws: the evidence is read after the row has failed, so it must not replace the
/// row's own error. It is done when the call returns, so the row can delete its folders next.
function keepGridFile(dir: string, file: string, content: () => string | Buffer) {
  try {
    writeFileSync(join(dir, file), content());
  } catch (error) {
    tellGridFailure(dir, file, error);
  }
}

/// `keepGridFile` for content that takes a moment, such as a capture of the pane.
async function keepGridFileLater(dir: string, file: string, content: () => string | Promise<string>) {
  try {
    writeFileSync(join(dir, file), await content());
  } catch (error) {
    tellGridFailure(dir, file, error);
  }
}

function tellGridFailure(dir: string, file: string, error: unknown) {
  try {
    writeFileSync(join(dir, `${file}.failed.txt`), `${describeError(error)}\n`);
  } catch {
    // The folder itself cannot be written, so there is nowhere left to say so.
  }
}

/// The app's screen at the moment its entry failed: what the pane showed, everything scrolled off it, and
/// whether the app was still running. Only the process's state is listed, never its path or command line. When
/// the app has already exited there is no process to list, so the file says how it ended.
async function keepGridScreen(session: TmuxSession, token: string) {
  const dir = gridEvidenceDir();
  if (!dir) return;
  await keepGridFileLater(dir, `${token}-pane.txt`, () => session.capturePane());
  await keepGridFileLater(dir, `${token}-scrollback.txt`, () => session.captureFullScrollback());
  await keepGridFileLater(dir, `${token}-process.txt`, () => {
    try {
      const pid = session.processPid();
      const listed = answeredToolRun(Bun.spawnSync(["ps", "-o", "pid,stat,etime", "-p", String(pid)], { timeout: 10_000 }), `ps -o pid,stat,etime -p ${pid}`);
      // `ps` exits 1 for a process that has gone since the pid was read.
      if (listed.exitCode !== 0) throw new Error(`ps exited ${listed.exitCode} for process ${pid}`);
      return listed.stdout.toString();
    } catch (error) {
      // A ps or pgrep that failed, such as one that did not answer, says
      // nothing about the process: the evidence file names that failure,
      // not "no process".
      if (error instanceof ProcessToolFailed) throw error;
      return `no process: ${describeError(error)}\nrecorded exit status: ${session.recordedExitStatus() ?? "none"}\n`;
    }
  });
}

/// A folder's listing, `ls -lao`, which says why it can't be read when it can't.
function listGridFolder(folder: string): string {
  const listed = Bun.spawnSync(["ls", "-lao", folder]);
  if (listed.exitCode !== 0) throw new Error(`ls exited ${listed.exitCode}: ${listed.stderr.toString().trim()}`);
  return listed.stdout.toString();
}

/// The sessions in the case's store other than the one it started from: what a new session made. At most five.
function gridNewSessions(c: GridCase): string[] {
  try {
    return readdirSync(storeRoot(c.fixture.home))
      .filter((name) => /^[A-Za-z0-9_-]{12}$/.test(name) && name !== c.id)
      .sort()
      .slice(0, 5);
  } catch {
    return [];
  }
}

/// Copies the folder `from` to `to` file by file, so one file that can't be read keeps back only itself: its error
/// words may not name it, so each failure comes back as a line that starts with the path that failed.
function copyGridFolder(from: string, to: string): string[] {
  let names: string[];
  try {
    names = readdirSync(from);
    mkdirSync(to, { recursive: true });
  } catch (error) {
    return [`${from}: ${describeError(error)}`];
  }
  const failed: string[] = [];
  for (const name of names) {
    const source = join(from, name);
    try {
      if (statSync(source).isDirectory()) failed.push(...copyGridFolder(source, join(to, name)));
      else writeFileSync(join(to, name), readFileSync(source));
    } catch (error) {
      failed.push(`${source}: ${describeError(error)}`);
    }
  }
  return failed;
}

/// The case's files after a failure: the timing so far, the error, the log and folder of the session it started
/// from and of every other one in the store (a new session's), fx's last crash report when there is one, and the
/// app's traces and stderr. Once per failure, and all of it kept when the call returns.
function keepGridEvidence(c: GridCase, error: unknown) {
  if (!gridTrial || gridTrial.kept) return;
  gridTrial.kept = true;
  const dir = gridEvidenceDir();
  if (!dir) return;
  const trial = gridTrial;
  const root = storeRoot(c.fixture.home);
  keepGridFile(dir, "trail.txt", () => `${trial.name}\n${trial.trail.join("\n")}\n`);
  keepGridFile(dir, "error.txt", () => `${error instanceof Error ? error.stack ?? error.message : String(error)}\n`);
  keepGridFile(dir, "log.jsonl", () => readFileSync(c.log));
  keepGridFile(dir, "session-folder.txt", () => listGridFolder(join(root, c.id)));
  keepGridFile(dir, "sessions-folder.txt", () => listGridFolder(root));
  for (const id of gridNewSessions(c)) {
    keepGridFile(dir, `new-${id}-log.jsonl`, () => readFileSync(join(root, id, "log.jsonl")));
    keepGridFile(dir, `new-${id}-folder.txt`, () => listGridFolder(join(root, id)));
  }
  const crash = join(c.fixture.home, ".fx", "diagnostics", "last-crash.jsonl");
  if (existsSync(crash)) keepGridFile(dir, "last-crash.jsonl", () => readFileSync(crash));
  const failed = copyGridFolder(c.harness, join(dir, "harness"));
  if (failed.length > 0) keepGridFile(dir, "harness.failed.txt", () => `${failed.join("\n")}\n`);
}

/// Runs `body` with FX_E2E_ARTIFACT_DIR naming a fresh folder, then puts the grid's own state back.
async function withGridEvidenceFolder(body: (base: string) => Promise<void>) {
  const base = mkdtempSync(join(tmpdir(), "fx-grid-evidence-test-"));
  const saved = process.env.FX_E2E_ARTIFACT_DIR;
  process.env.FX_E2E_ARTIFACT_DIR = join(base, "artifacts");
  try {
    await body(base);
  } finally {
    if (saved === undefined) delete process.env.FX_E2E_ARTIFACT_DIR;
    else process.env.FX_E2E_ARTIFACT_DIR = saved;
    gridTrial = undefined;
    rmSync(base, { recursive: true, force: true });
  }
}

test("the grid keeps the screen of an app that has exited, and the error the row failed with is the one that comes out", async () => {
  await withGridEvidenceFolder(async (base) => {
    startGridTrial("exited", "none", "app-id");
    // fx has gone: its pane has no process, and the helper says so by throwing.
    const exited = {
      capturePane: async () => "the pane",
      captureFullScrollback: async () => "the scrollback",
      processPid: (): number => {
        throw new Error("tmux pane process 4242 has 0 direct children");
      },
      recordedExitStatus: () => 7,
    } as unknown as TmuxSession;
    const original = new Error("app-id: the app neither showed its composer nor exited");
    const thrown = await (async () => {
      try {
        throw original;
      } catch (error) {
        await keepGridScreen(exited, "T1");
        throw error;
      }
    })().then(
      () => undefined,
      (error) => error,
    );
    expect(thrown).toBe(original);
    const folders = readdirSync(join(base, "artifacts"));
    expect(folders).toHaveLength(1);
    const kept = (file: string) => readFileSync(join(base, "artifacts", folders[0]!, file), "utf8");
    expect(kept("T1-pane.txt")).toBe("the pane");
    expect(kept("T1-scrollback.txt")).toBe("the scrollback");
    expect(kept("T1-process.txt")).toContain("tmux pane process 4242 has 0 direct children");
    expect(kept("T1-process.txt")).toContain("recorded exit status: 7");

    // A capture that fails is told in a file of its own, and the other files are still kept.
    const broken = {
      ...exited,
      capturePane: async () => {
        throw new Error("tmux: no such pane");
      },
    } as unknown as TmuxSession;
    await keepGridScreen(broken, "T2");
    expect(kept("T2-pane.txt.failed.txt")).toContain("tmux: no such pane");
    expect(kept("T2-scrollback.txt")).toBe("the scrollback");
  });
});

test("each failure of a grid case keeps its files in a folder of its own, also when the log is read-only", async () => {
  await withGridEvidenceFolder(async (base) => {
    const home = join(base, "home");
    const id = "ABCDEFGHIJKL";
    mkdirSync(join(storeRoot(home), id), { recursive: true });
    const log = join(storeRoot(home), id, "log.jsonl");
    const harness = join(base, "harness-source");
    const c = { fixture: { root: base, home, workspace: base }, id, log, harness } as unknown as GridCase;
    // Two failures of one case, as a failed try and CI's retry of it: the log is read-only at each.
    for (const attempt of [1, 2]) {
      if (existsSync(log)) chmodSync(log, 0o600);
      writeFileSync(log, `log of try ${attempt}\n`);
      chmodSync(log, 0o400);
      rmSync(harness, { recursive: true, force: true });
      mkdirSync(harness);
      writeFileSync(join(harness, `stderr-T${attempt}.log`), `stderr of try ${attempt}\n`);
      startGridTrial("crashed", "read-only", "app-id");
      keepGridEvidence(c, new Error(`try ${attempt}`));
    }
    const artifacts = join(base, "artifacts");
    const folders = readdirSync(artifacts);
    expect(folders).toHaveLength(2);
    for (const folder of folders) expect(folder.startsWith("crashed-read-only-app-id-")).toBe(true);
    const seen = folders
      .map((folder) => ({
        error: readFileSync(join(artifacts, folder, "error.txt"), "utf8").split("\n")[0],
        log: readFileSync(join(artifacts, folder, "log.jsonl"), "utf8"),
        harness: readdirSync(join(artifacts, folder, "harness")),
      }))
      .sort((a, b) => a.log.localeCompare(b.log));
    expect(seen).toEqual([
      { error: "Error: try 1", log: "log of try 1\n", harness: ["stderr-T1.log"] },
      { error: "Error: try 2", log: "log of try 2\n", harness: ["stderr-T2.log"] },
    ]);
  });
});

/// A case whose session `id` has a folder and a log in its own store, and a harness folder, all under `base`.
function evidenceCase(base: string, id = "ABCDEFGHIJKL"): GridCase {
  const home = join(base, "home");
  mkdirSync(join(storeRoot(home), id), { recursive: true });
  const log = join(storeRoot(home), id, "log.jsonl");
  writeFileSync(log, "the log\n");
  const harness = join(base, "harness-source");
  mkdirSync(harness);
  writeFileSync(join(harness, "stderr-T1.log"), "the stderr\n");
  return { fixture: { root: base, home, workspace: base }, id, log, harness };
}

/// The one folder a failure kept its files in, under `base/artifacts`.
function keptFolder(base: string): string {
  const folders = readdirSync(join(base, "artifacts"));
  expect(folders).toHaveLength(1);
  return join(base, "artifacts", folders[0]!);
}

test("a grid failure with nowhere to keep evidence keeps none, and the error the row failed with is the one that comes out", async () => {
  await withGridEvidenceFolder(async (base) => {
    // FX_E2E_ARTIFACT_DIR names a regular file, so no folder can be made under it.
    const blocker = join(base, "not-a-folder");
    writeFileSync(blocker, "a file\n");
    process.env.FX_E2E_ARTIFACT_DIR = blocker;
    const c = evidenceCase(base);
    const original = new Error("the row failed");
    startGridTrial("blocked", "none", "app-id");
    const session = { capturePane: async () => "pane", captureFullScrollback: async () => "scrollback", processPid: () => process.pid, recordedExitStatus: () => null } as unknown as TmuxSession;
    const thrown = await (async () => {
      try {
        throw original;
      } catch (error) {
        await keepGridScreen(session, "T1");
        keepGridEvidence(c, error);
        throw error;
      }
    })().then(
      () => undefined,
      (error) => error,
    );
    expect(thrown).toBe(original);
    expect(readFileSync(blocker, "utf8")).toBe("a file\n");
    expect(gridTrial?.dir).toBeUndefined();
  });
});

test("a grid failure keeps what it can when its log, its session folder or its harness is missing, and says what failed", async () => {
  await withGridEvidenceFolder(async (base) => {
    const c = evidenceCase(base);
    rmSync(c.log);
    rmSync(join(storeRoot(c.fixture.home), c.id), { recursive: true });
    rmSync(c.harness, { recursive: true });
    startGridTrial("missing", "none", "app-id");
    keepGridEvidence(c, new Error("the row failed"));
    const kept = keptFolder(base);
    const text = (file: string) => readFileSync(join(kept, file), "utf8");
    expect(text("log.jsonl.failed.txt")).toContain("ENOENT");
    expect(text("log.jsonl.failed.txt")).toContain(c.log);
    expect(text("session-folder.txt.failed.txt")).toContain("ls exited");
    expect(text("harness.failed.txt")).toStartWith(`${c.harness}: `);
    expect(text("harness.failed.txt")).toContain("ENOENT");
    // The files that could be kept are kept beside the ones that could not.
    expect(text("error.txt")).toContain("the row failed");
    expect(text("trail.txt")).toContain("missing-none-app-id");
    expect(existsSync(join(kept, "log.jsonl"))).toBe(false);
    expect(existsSync(join(kept, "session-folder.txt"))).toBe(false);
    expect(existsSync(join(kept, "harness"))).toBe(false);
  });
});

test.skipIf(fileModesIgnored)("a grid failure's note on a harness it could not copy names the file that failed", async () => {
  await withGridEvidenceFolder(async (base) => {
    const c = evidenceCase(base);
    const unreadable = join(c.harness, "trace-T1.log");
    writeFileSync(unreadable, "the trace\n");
    chmodSync(unreadable, 0o000);
    try {
      startGridTrial("unreadable", "none", "app-id");
      keepGridEvidence(c, new Error("the row failed"));
      const kept = keptFolder(base);
      expect(readFileSync(join(kept, "harness.failed.txt"), "utf8")).toStartWith(`${unreadable}: `);
      // The file that can't be read keeps back only itself.
      expect(readFileSync(join(kept, "harness", "stderr-T1.log"), "utf8")).toBe("the stderr\n");
      expect(existsSync(join(kept, "harness", "trace-T1.log"))).toBe(false);
    } finally {
      chmodSync(unreadable, 0o600);
    }
  });
});

test("a grid failure's process file says there is no process when ps finds none, and lists the process when fx is alive", async () => {
  await withGridEvidenceFolder(async (base) => {
    startGridTrial("process", "none", "app-id");
    const session = (pid: number, status: number | null) =>
      ({ capturePane: async () => "pane", captureFullScrollback: async () => "scrollback", processPid: () => pid, recordedExitStatus: () => status }) as unknown as TmuxSession;
    // A pid that has gone since it was read: `ps` exits 1, and the file says how fx ended.
    await keepGridScreen(session(2 ** 22 + 12345, 137), "GONE");
    // No exit status was recorded.
    await keepGridScreen(session(2 ** 22 + 12345, null), "UNKNOWN");
    // A live process is listed by its state and age, never by its command line.
    await keepGridScreen(session(process.pid, null), "ALIVE");
    const kept = keptFolder(base);
    const text = (file: string) => readFileSync(join(kept, file), "utf8");
    expect(text("GONE-process.txt")).toContain("no process: ps exited 1 for process");
    expect(text("GONE-process.txt")).toContain("recorded exit status: 137");
    expect(text("UNKNOWN-process.txt")).toContain("recorded exit status: none");
    expect(text("ALIVE-process.txt")).toContain(String(process.pid));
    expect(text("ALIVE-process.txt")).not.toContain("no process");
    expect(text("ALIVE-process.txt").split("\n")[0]).not.toContain("COMMAND");
  });
});

test("a grid failure keeps the log and folder of a new session, the list of the store, and fx's last crash report when there is one", async () => {
  await withGridEvidenceFolder(async (base) => {
    const c = evidenceCase(base);
    const root = storeRoot(c.fixture.home);
    // A session the case created, beside the one it started from, and a folder that is no session.
    mkdirSync(join(root, "NEWSESSION12"));
    writeFileSync(join(root, "NEWSESSION12", "log.jsonl"), "the new log\n");
    mkdirSync(join(root, "not-a-session"));
    startGridTrial("new", "none", "app-id");
    keepGridEvidence(c, new Error("the row failed"));
    const first = keptFolder(base);
    expect(readFileSync(join(first, "new-NEWSESSION12-log.jsonl"), "utf8")).toBe("the new log\n");
    expect(readFileSync(join(first, "new-NEWSESSION12-folder.txt"), "utf8")).toContain("log.jsonl");
    expect(readFileSync(join(first, "sessions-folder.txt"), "utf8")).toContain("NEWSESSION12");
    expect(readFileSync(join(first, "log.jsonl"), "utf8")).toBe("the log\n");
    expect(readdirSync(first).filter((name) => name.startsWith("new-"))).toHaveLength(2);
    // No crash report, none kept.
    expect(existsSync(join(first, "last-crash.jsonl"))).toBe(false);

    mkdirSync(join(c.fixture.home, ".fx", "diagnostics"), { recursive: true });
    writeFileSync(join(c.fixture.home, ".fx", "diagnostics", "last-crash.jsonl"), "the crash\n");
    startGridTrial("new", "read-only", "app-id");
    keepGridEvidence(c, new Error("the row failed again"));
    const second = readdirSync(join(base, "artifacts")).map((name) => join(base, "artifacts", name)).find((dir) => dir !== first)!;
    expect(readFileSync(join(second, "last-crash.jsonl"), "utf8")).toBe("the crash\n");
  });
});

test("a grid failure with no FX_E2E_ARTIFACT_DIR keeps its files in a folder this run made, and says where", async () => {
  const savedTmp = process.env.TMPDIR;
  const savedErr = console.error;
  const base = mkdtempSync(join(tmpdir(), "fx-grid-fallback-test-"));
  const saidTo: string[] = [];
  try {
    await withGridEvidenceFolder(async (inner) => {
      delete process.env.FX_E2E_ARTIFACT_DIR;
      process.env.TMPDIR = base;
      gridFallbackBase = undefined;
      console.error = (line: string) => saidTo.push(line);
      const c = evidenceCase(inner);
      startGridTrial("fallback", "none", "app-id");
      keepGridEvidence(c, new Error("the first failure"));
      const runFolder = gridFallbackBase!;
      expect(runFolder.startsWith(join(base, "fx-grid-evidence-"))).toBe(true);
      expect(runFolder).not.toBe(join(base, "fx-grid-evidence"));
      // Another failure of the same run goes under the same folder, in a folder of its own.
      startGridTrial("fallback", "read-only", "app-id");
      keepGridEvidence(c, new Error("the second failure"));
      const kept = readdirSync(runFolder);
      expect(kept).toHaveLength(2);
      expect(readdirSync(base)).toEqual([basename(runFolder)]);
      // `readdirSync` has no fixed order, and macOS lists these two folders the other way round from Linux.
      expect([...saidTo].sort()).toEqual(kept.map((name) => `grid evidence kept in ${join(runFolder, name)}`).sort());
    });
  } finally {
    console.error = savedErr;
    if (savedTmp === undefined) delete process.env.TMPDIR;
    else process.env.TMPDIR = savedTmp;
    gridFallbackBase = undefined;
    rmSync(base, { recursive: true, force: true });
  }
});

test("a grid case with a long name keeps its evidence in a shortened folder, and the whole name is in the trail", async () => {
  await withGridEvidenceFolder(async (base) => {
    const c = evidenceCase(base);
    const row = "r".repeat(300);
    startGridTrial(row, "none", "app-id");
    keepGridEvidence(c, new Error("the row failed"));
    const kept = keptFolder(base);
    const folder = basename(kept);
    expect(Buffer.byteLength(folder)).toBeLessThanOrEqual(255);
    expect(folder.startsWith("r".repeat(100))).toBe(true);
    // Two names that start alike but end differently get different folders.
    expect(gridFolderName(`${row}-a`)).not.toBe(gridFolderName(`${row}-b`));
    expect(readFileSync(join(kept, "trail.txt"), "utf8").split("\n")[0]).toBe(`${row}-none-app-id`);
    expect(readFileSync(join(kept, "log.jsonl"), "utf8")).toBe("the log\n");
  });
});

/// Enters the case through `entry` and asks for `token`. Under `limit`, the
/// host runs with that file-size limit.
async function gridEnter(entry: GridEntry, c: GridCase, gateway: any, token: string, limit?: number, previousToken?: string): Promise<GridAttempt> {
  const began = Date.now();
  const what = `entry ${token} by ${entry}, previous ${previousToken ?? "none"}`;
  try {
    const attempt = await gridEnterOnce(entry, c, gateway, token, limit, previousToken);
    noteGridTrial(`${what}: ${attempt.entered ? "entered" : "refused"} in ${Date.now() - began}ms`);
    return attempt;
  } catch (error) {
    noteGridTrial(`${what}: threw after ${Date.now() - began}ms`);
    keepGridEvidence(c, error);
    throw error;
  }
}

async function gridEnterOnce(entry: GridEntry, c: GridCase, gateway: any, token: string, limit?: number, previousToken?: string): Promise<GridAttempt> {
  const prompt = `Grid token ${token}.`;
  const answer = `GRID_ANSWER_${token}`;
  const previousPrompt = previousToken !== undefined ? `Grid token ${previousToken}.` : undefined;
  const acceptRestoredPrior = previousPrompt !== undefined && hasPendingAcceptedPromptInLog(c.log, previousPrompt);
  switch (gridHost(entry)) {
    case "ask": {
      const args = entry === "ask-id" ? ["--resume", c.id, prompt] : entry === "ask-last" ? ["--resume", "last", prompt] : [prompt];
      const result = limit === undefined ? await ask(c.fixture, gateway, args) : await askWithSizeLimit(c.fixture, gateway, limit, args);
      let json: any;
      try {
        json = JSON.parse(result.stdout);
      } catch {}
      return { entered: result.code === 0 && json?.output === answer, said: `${json?.error ?? ""} ${result.stderr}` };
    }
    case "app": {
      const args = entry === "app-id" ? `--resume ${c.id}` : entry === "app-last" ? "-c" : "";
      const stderrPath = join(c.harness, `stderr-${token}.log`);
      writeFileSync(stderrPath, "");
      let cmd = `${shellQuote(FX_BIN)} ${args}`;
      if (limit !== undefined) {
        const script = join(c.harness, `limited-${token}.sh`);
        writeFileSync(script, `#!/bin/sh\ntrap '' XFSZ\nulimit -f ${limit}\nexec ${shellQuote(FX_BIN)} ${args}\n`, { mode: 0o700 });
        cmd = shellQuote(script);
      }
      const paneShowsRestoredPrior = (pane: string) =>
        acceptRestoredPrior &&
        pane.replace(/\s+/g, " ").includes(GRID_RESTORE_SINGULAR_NOTICE) &&
        gridComposerText(pane) === previousPrompt;
      const traceLog = join(c.harness, `trace-${token}.log`);
      const session = await TmuxSession.create({ cmd, cwd: c.fixture.workspace, env: { ...env(c.fixture, gateway), NO_COLOR: "1", FX_TRACE_LOG: traceLog, FX_TRACE_SCOPES: "session" }, stderrPath, remainOnExit: true });
      // The pane stays after fx exits, so its end is the exit status the
      // pane's wrapper records; tmux can mark the pane dead many seconds later.
      const exited = () => session.recordedExitStatus() !== null;
      const exit = async (what: string) => {
        const deadline = Date.now() + TIMEOUT;
        while (!exited()) {
          if (Date.now() > deadline) throw new Error(`${entry}: the app did not exit ${what}`);
          await Bun.sleep(50);
        }
      };
      try {
        // Either the composer shows, the app refuses and exits, or, for a
        // session another fx holds, the picker shows its busy row.
        let settled = false;
        const died = (async () => {
          while (!settled && !exited()) await Bun.sleep(50);
          return "exited" as const;
        })();
        const composerOrBusy = (pane: string) =>
          pane.includes(GRID_BUSY_ROW) || (hasEmptyComposer(pane) && !/^Sessions \d+ /m.test(pane));
        let started: "composer" | "restored" | "busy" | "neither" | "exited" = await Promise.race([
          acceptRestoredPrior
            ? session.waitForPane((pane) => paneShowsRestoredPrior(pane) || pane.includes(GRID_BUSY_ROW), TIMEOUT).then(
                (pane) => (pane.includes(GRID_BUSY_ROW) ? "busy" as const : "restored" as const),
                () => "neither" as const,
              )
            : session.waitForPane(composerOrBusy, TIMEOUT).then(
                (pane) => (pane.includes(GRID_BUSY_ROW) ? "busy" as const : "composer" as const),
                () => "neither" as const,
              ),
          died,
        ]);
        settled = true;
        if (started === "neither" && exited()) started = "exited";
        if (started === "exited") return { entered: false, said: readFileSync(stderrPath, "utf8") };
        if (started === "busy") return { entered: false, said: GRID_BUSY_ROW };
        if (started === "neither") throw new Error(`${entry}: the app neither showed its composer nor exited`);
        if (started === "restored") {
          await session.sendKeys("C-u");
          await session.waitForComposer(TIMEOUT);
        }
        await session.waitForStableComposer(TIMEOUT, 300);
        await session.sendText(prompt);
        let screen = "";
        const deadline = Date.now() + TIMEOUT;
        while (Date.now() < deadline) {
          screen = await session.captureFullScrollback();
          if (screen.includes(answer) || /✗ .*|[Cc]ouldn't save/.test(screen.slice(screen.lastIndexOf(prompt)))) break;
          await Bun.sleep(100);
        }
        // The reply shows even when saving it fails, so read the turn's end.
        await session.waitForComposer(TIMEOUT);
        screen = await session.captureFullScrollback();
        const turn = screen.slice(screen.lastIndexOf(prompt));
        await session.sendText("/quit");
        await exit("after /quit");
        return { entered: turn.includes(answer) && !/✗ |[Cc]ouldn't save/.test(turn), said: `${turn}\n${readFileSync(stderrPath, "utf8")}` };
      } catch (error) {
        await keepGridScreen(session, token);
        throw error;
      } finally {
        await session.kill();
      }
    }
    case "acp": {
      const client = await AcpRpc.start(c.fixture, gateway, {}, limit);
      try {
        let sessionId = c.id;
        if (entry === "acp-new") {
          const created = await client.request("session/new", { cwd: c.fixture.workspace, mcpServers: [] });
          if (created.error) return { entered: false, said: created.error.message };
          sessionId = created.result.sessionId;
        } else {
          const method = entry === "acp-load" ? "session/load" : "session/resume";
          const opened = await client.request(method, { sessionId, cwd: c.fixture.workspace, mcpServers: [] });
          if (opened.error) return { entered: false, said: opened.error.message };
        }
        const prompted = await client.request("session/prompt", { sessionId, ...acpPrompt(prompt) });
        if (prompted.error) return { entered: false, said: prompted.error.message };
        return { entered: client.texts("agent_message_chunk").join("").includes(answer), said: "" };
      } finally {
        await client.close();
      }
    }
  }
}

/// The history an entered session must show the model, by how the run left it.
function expectGridHistory(exit: GridExit, body: string, label: string) {
  // The blob comes back whole.
  expect(body, label).toContain("GRID_BIG_END");
  if (exit === "committed") expect(body, label).toContain("GRID_SECOND_ANSWER");
  else expect(body, label).toContain("Grid second.");
  if (exit === "crashed-mid-tool") {
    // Every call keeps a result: the finished one its own, the running
    // one an answer that it may have partly run.
    expectPairedToolCalls(body);
    expect(body, label).toContain("GRID_FAST_TOOL_OUTPUT");
    expect(body, label).toContain("may have partly run");
  }
}

/// A refused entry leaves the log as it was, except a lost blob: like a bad
/// line that open does not read, it is found by the history read after a
/// writable open, so that open has already ended a crashed turn, and its
/// close is written (D39).
function expectLogKept(faulted: Buffer, after: Buffer, exit: GridExit, fault: GridFault, label: string) {
  if (fault !== "lost-blob") return expect(after.equals(faulted), `${label} log unchanged`).toBe(true);
  expect(after.subarray(0, faulted.length).equals(faulted), `${label} log kept`).toBe(true);
  // The open that refused ended on its own, so the log it left is complete.
  const added = parseEndedJsonlLines<any>(after.subarray(faulted.length).toString("utf8")).map((line) => line.kind);
  expect(added, label).toEqual(exit.startsWith("crashed") ? ["turn_interrupted", "closed"] : ["closed"]);
}

/// The case's log after its entries. On a real full disk, a resume's
/// continued turn can open its log turn and then fail to save; the prompt's
/// turn never continues another turn's log turn, so it closes that one as
/// superseded and writes the continuation again (F5 in
/// `tests/tla/turn_cancel/design/DESIGN.md`). Such a log turn holds only its
/// continuation marker, and the next one starts with it, so no content goes.
/// Every other case supersedes nothing.
function gridLogLines(c: GridCase, fault: GridFault, label: string): LogLine[] {
  if (fault !== "full-disk" || !REAL_FULL_DISK) return logLines(c.fixture.home, c.id);
  const lines = logLinesWithCopies(c.fixture.home, c.id) as (LogLine & { turn?: number })[];
  const itemsOf = (turn: number | undefined) => lines.filter((line) => line.turn === turn && line.kind === "item").map((line) => line.type);
  for (const superseded of lines.filter((line) => line.type === "superseded")) {
    expect(itemsOf(superseded.turn), `${label}: superseded turn ${superseded.turn}`).toEqual(["turn_continued", "superseded"]);
    expect(itemsOf(superseded.turn! + 1)[0], `${label}: the turn after superseded turn ${superseded.turn}`).toBe("turn_continued");
  }
  return lines;
}

let gridTokens = 0;

/// One exit through one entry under every fault.
async function gridRow(exit: GridExit, entry: GridEntry) {
  const host = gridHost(entry);
  const base = await gridBase(exit, entry === "app-last" ? "app" : "ask");
  const under = mkdtempSync(join(tmpdir(), `fx-v2-grid-${exit}-${entry}-`));
  const { gateway, hold, asked } = gridGateway();
  const volume = join(under, "volume");
  const detach = REAL_FULL_DISK ? attachDiskImage(join(under, "disk.dmg"), volume) : () => {};
  try {
    for (const fault of GRID_FAULTS) {
      const label = `${exit} / ${fault} / ${entry}`;
      startGridTrial(exit, fault, entry);
      const c = gridCopy(base, fault === "full-disk" && REAL_FULL_DISK ? volume : under, under, fault);
      const token = `T${++gridTokens}`;
      const retry = `T${++gridTokens}`;
      let limit: number | undefined;
      let clear: () => Promise<void> = async () => {};
      let holder: ReturnType<typeof spawnAsk> | undefined;
      switch (fault) {
        case "torn-tail":
          tearTail(c.fixture, c.id);
          break;
        case "flipped-byte":
          flipMiddleByte(c.log);
          break;
        case "lost-blob": {
          const referenced = (logLines(c.fixture.home, c.id) as any[]).find((line) => Array.isArray(line.blobs) && line.blobs.length > 0);
          rmSync(join(storeRoot(c.fixture.home), c.id, "blobs", referenced.blobs[0]));
          break;
        }
        case "read-only": {
          const folder = join(storeRoot(c.fixture.home), c.id);
          chmodSync(c.log, 0o400);
          chmodSync(folder, 0o500);
          clear = async () => {
            chmodSync(folder, 0o700);
            chmodSync(c.log, 0o600);
          };
          break;
        }
        case "full-disk":
          if (REAL_FULL_DISK) {
            fillDisk(volume);
            clear = async () => rmSync(join(volume, ".filler"));
          } else {
            limit = blocksJustPast(c.log);
            clear = async () => {
              limit = undefined;
            };
          }
          break;
        case "busy": {
          const held = hold(`H${token}`);
          holder = spawnAsk(c.fixture, gateway, ["--resume", c.id, `Grid token H${token}.`]);
          await held.reached;
          clear = async () => {
            held.release();
            await holder!.exited;
          };
          break;
        }
      }
      const faulted = readFileSync(c.log);
      try {
        const first = await gridEnter(entry, c, gateway, token, limit);
        if (fault === "none" || fault === "torn-tail") {
          expect(first.entered, `${label}: ${first.said}`).toBe(true);
          expectGridHistory(exit, asked(token)!, label);
        } else if (fault === "full-disk" && first.entered) {
          // The turn fit in space its files already held, so nothing is
          // lost. The session's close may not have fit; the next open cuts
          // the line it tore (log.zig `Log.append`), so the session opens
          // and goes on once the disk has room.
          expectGridHistory(exit, asked(token)!, label);
          await clear();
          clear = async () => {};
          const second = await gridEnter(entry, c, gateway, retry, limit);
          expect(second.entered, `${label} after the fault cleared: ${second.said}`).toBe(true);
          expectGridHistory(exit, asked(retry)!, `${label} after the fault cleared`);
        } else {
          expect(first.entered, `${label} entered`).toBe(false);
          const cause = fault === "flipped-byte" || fault === "lost-blob" ? "damaged" : fault === "read-only" ? "denied" : fault === "full-disk" ? "full" : "busy";
          expect(first.said.trim(), label).toMatch(GRID_SAYS[cause][host]);
          if (cause === "damaged" || cause === "denied" || cause === "busy") {
            // Refused before the model: nothing asked, nothing written.
            expect(asked(token), label).toBeUndefined();
            if (cause !== "busy") expectLogKept(faulted, readFileSync(c.log), exit, fault, label);
          }
          if (cause !== "damaged") {
            await clear();
            clear = async () => {};
            const second = await gridEnter(entry, c, gateway, retry, limit, token);
            expect(second.entered, `${label} after the fault cleared: ${second.said}`).toBe(true);
            expectGridHistory(exit, asked(retry)!, `${label} after the fault cleared`);
          }
        }
        if (fault !== "flipped-byte" && fault !== "lost-blob") {
          const tail = readFileSync(c.log).subarray(-160);
          expect(tail.at(-1), `${label}: the log ends in ${JSON.stringify(tail.toString("utf8"))}`).toBe(0x0a);
          expectWholeLog(c.fixture, c.id);
          const lines = gridLogLines(c, fault, label);
          const reasons = lines.filter((line) => line.kind === "turn_interrupted").map((line) => line.reason);
          if (exit === "cancelled") expect(reasons, label).toContain("cancel");
          if (exit === "crashed" || exit === "crashed-mid-tool") expect(reasons, label).toContain("crash");
          expect(lines.map((line) => line.kind).at(-1), label).toBe("closed");
        }
      } catch (error) {
        keepGridEvidence(c, error);
        throw error;
      } finally {
        await clear();
        if (holder) await holder.exited;
        rmSync(c.fixture.root, { recursive: true, force: true });
        rmSync(c.harness, { recursive: true, force: true });
      }
    }
  } finally {
    gateway.stop();
    detach();
    rmSync(under, { recursive: true, force: true });
  }
}

/// A new session beside a saved one, with nothing wrong, with the sessions
/// folder read-only, and on a full disk. A refused turn creates nothing.
async function gridNewRow(entry: GridEntry) {
  const host = gridHost(entry);
  const base = await gridBase("committed", "ask");
  const under = mkdtempSync(join(tmpdir(), `fx-v2-grid-${entry}-`));
  const { gateway, asked } = gridGateway();
  const volume = join(under, "volume");
  const detach = REAL_FULL_DISK ? attachDiskImage(join(under, "disk.dmg"), volume) : () => {};
  try {
    for (const fault of ["none", "read-only", "full-disk"] as const) {
      const label = `new / ${fault} / ${entry}`;
      startGridTrial("new", fault, entry);
      const c = gridCopy(base, fault === "full-disk" && REAL_FULL_DISK ? volume : under, under, fault);
      const root = storeRoot(c.fixture.home);
      const token = `T${++gridTokens}`;
      const retry = `T${++gridTokens}`;
      let limit: number | undefined;
      let clear: () => void = () => {};
      if (fault === "read-only") {
        chmodSync(root, 0o500);
        clear = () => chmodSync(root, 0o700);
      } else if (fault === "full-disk" && REAL_FULL_DISK) {
        fillDisk(volume);
        clear = () => rmSync(join(volume, ".filler"));
      } else if (fault === "full-disk") {
        // Room for the new log's first lines, not for the turn.
        limit = 1;
        clear = () => {
          limit = undefined;
        };
      }
      const sessions = () => readdirSync(root).filter((name) => /^[A-Za-z0-9_-]{12}$/.test(name) && name !== c.id);
      try {
        const first = await gridEnter(entry, c, gateway, token, limit);
        if (fault === "none" || (fault === "full-disk" && first.entered)) {
          expect(first.entered, `${label}: ${first.said}`).toBe(true);
        } else {
          expect(first.entered, `${label} entered`).toBe(false);
          expect(first.said.trim(), label).toMatch(GRID_SAYS[fault === "read-only" ? "denied" : "full"][host]);
          if (fault === "read-only") expect(sessions(), `${label} created nothing`).toEqual([]);
          clear();
          clear = () => {};
          const second = await gridEnter(entry, c, gateway, retry, limit);
          expect(second.entered, `${label} after the fault cleared: ${second.said}`).toBe(true);
        }
        // A new session: none of the saved one's history.
        expect(asked(first.entered ? token : retry), label).not.toContain("GRID_BIG_END");
        const created = sessions();
        expect(created.length, label).toBeGreaterThan(0);
        for (const id of created) expectWholeLog(c.fixture, id);
        expect(readFileSync(c.log, "utf8"), label).not.toContain("Grid token");
      } catch (error) {
        keepGridEvidence(c, error);
        throw error;
      } finally {
        clear();
        rmSync(c.fixture.root, { recursive: true, force: true });
        rmSync(c.harness, { recursive: true, force: true });
      }
    }
  } finally {
    gateway.stop();
    detach();
    rmSync(under, { recursive: true, force: true });
  }
}

for (const entry of ["ask-new", "app-new", "acp-new"] as const) {
  const define = gridHost(entry) === "app" ? test.skipIf(!tmuxAvailable() || fileModesIgnored) : test.skipIf(fileModesIgnored);
  define(`fault grid: a new session by ${entry.slice(0, -4)}, with nothing wrong, a read-only folder and a full disk`, () => gridNewRow(entry), TIMEOUT * 6);
}

for (const exit of GRID_EXITS) {
  for (const entry of GRID_ENTRIES) {
    const define = gridHost(entry) === "app" ? test.skipIf(!tmuxAvailable() || fileModesIgnored) : test.skipIf(fileModesIgnored);
    define(`fault grid: a session ${exit}, entered by ${entry}, under every fault`, () => gridRow(exit, entry), TIMEOUT * 10);
  }
}
