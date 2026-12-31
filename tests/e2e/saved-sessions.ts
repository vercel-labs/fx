// What fx saved in a test's home: the public view a later fx gives, and the
// store's own files for tests about the disk itself.
import { expect } from "bun:test";
import { chmodSync, cpSync, existsSync, mkdirSync, readdirSync, readFileSync, statSync, utimesSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { runFx } from "../evals/eval-helpers";

/// A saved session as `fx session --id <id> --json` shows it, whatever the
/// store keeps on disk.
export type SavedSession = {
  kind: "session_detail";
  id: string;
  created_at_ms: number;
  updated_at_ms: number;
  history_len: number;
  conversation_language: string;
  history: any[];
};

/// Reads session `id` through the built fx, as a resume would find it.
export async function savedSession(home: string, id: string): Promise<SavedSession> {
  const result = await runFx(["session", "--id", id, "--json"], {
    cwd: home,
    env: { HOME: home, FX_SOUND: "0", FX_AUTO_UPGRADE: "0" },
  });
  if (result.code !== 0) throw new Error(`fx session --id ${id} exited ${result.code}: ${result.stderr}`);
  return JSON.parse(result.stdout);
}

/// The folder holding every saved session.
export function storeRoot(home: string): string {
  return join(home, ".fx", "sessions", "v2");
}

/// One session's folder.
export function sessionDir(home: string, id: string): string {
  return join(storeRoot(home), id);
}

/// Everything a session saved, its log and every blob, as one text: for
/// checking what it kept or never kept, wherever the store put it.
export function savedText(home: string, id: string): string {
  const dir = sessionDir(home, id);
  const blobs = join(dir, "blobs");
  // fx writes a blob before the log line that names it, so the log is read
  // first: every blob it names is then on disk when the blobs are listed.
  const log = readFileSync(join(dir, "log.jsonl"), "utf8");
  const blobTexts = readdirSync(blobs).flatMap((name) => unlessGone(() => [readFileSync(join(blobs, name), "utf8")], []));
  return [log, ...blobTexts].join("\n");
}

/// Runs `read`, or returns `gone` when the file or folder it reads is not
/// there. fx writes a blob under a temporary name and then renames it, and it
/// renames a session's folder as it publishes or deletes it, so a path listed
/// a moment ago can be gone: the next listing has its new name. Any other
/// error still throws.
export function unlessGone<T>(read: () => T, gone: T): T {
  try {
    return read();
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code === "ENOENT") return gone;
    throw err;
  }
}

export type LogLine = { seq: number; kind: string; role?: string; type?: string; reason?: string; key?: string };

/// Parse every complete newline-terminated JSONL line so live pollers ignore
/// a trailing partial write while fx is still appending.
export function parseCompleteJsonlLines<T = LogLine>(text: string): T[] {
  return text.slice(0, text.lastIndexOf("\n") + 1).split("\n").filter((line) => line.trim().length > 0).map((line) => JSON.parse(line));
}

/// The lines of a log fx has stopped writing on its own, as text, each without its newline. Unlike a live read or a read after a kill, a torn last line or a blank line here is a bug in fx, so it throws.
export function endedJsonlLineTexts(text: string): string[] {
  if (text.length > 0 && !text.endsWith("\n")) {
    const tail = text.slice(text.lastIndexOf("\n") + 1);
    throw new Error(`torn last line in a log fx ended: ${JSON.stringify(tail.slice(0, 80))}`);
  }
  const lines = text.split("\n").slice(0, -1);
  lines.forEach((line, index) => {
    if (line.trim().length === 0) throw new Error(`blank line in a log fx ended: line ${index + 1}`);
  });
  return lines;
}

/// The records of a log fx has stopped writing on its own. A torn last line or a blank line throws, as in endedJsonlLineTexts.
export function parseEndedJsonlLines<T = LogLine>(text: string): T[] {
  return endedJsonlLineTexts(text).map((line) => JSON.parse(line));
}

/// The first complete line of a JSONL text, parsed, or null while line 1 is still being written.
export function firstCompleteJsonlLine<T = LogLine>(text: string): T | null {
  return parseCompleteJsonlLines<T>(text.slice(0, text.indexOf("\n") + 1))[0] ?? null;
}

/// Every complete line of a session's log. A line fx is still appending is
/// left out, so a test may read the log while fx runs.
function readLog(home: string, id: string): LogLine[] {
  return parseCompleteJsonlLines<LogLine>(readFileSync(join(sessionDir(home, id), "log.jsonl"), "utf8"));
}

/// Every line of a session's log. A streamed turn always matches its
/// commit, so no turn is ever superseded.
export function logLines(home: string, id: string): LogLine[] {
  const lines = readLog(home, id);
  expect(lines.filter((line) => line.type === "superseded")).toEqual([]);
  return lines;
}

/// Every line of a session's log that fx has stopped writing on its own. A torn last line or a blank line throws, and no turn is superseded, as in logLines.
export function endedLogLines(home: string, id: string): LogLine[] {
  const lines = parseEndedJsonlLines<LogLine>(readFileSync(join(sessionDir(home, id), "log.jsonl"), "utf8"));
  expect(lines.filter((line) => line.type === "superseded")).toEqual([]);
  return lines;
}

const crcTable = (() => {
  const table = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0x82f63b78 ^ (c >>> 1) : c >>> 1;
    table[n] = c >>> 0;
  }
  return table;
})();

/// CRC32C, the checksum every log line ends with.
export function crc32c(bytes: Uint8Array): number {
  let crc = 0xffffffff;
  for (const byte of bytes) crc = crcTable[(crc ^ byte) & 0xff]! ^ (crc >>> 8);
  return (crc ^ 0xffffffff) >>> 0;
}

/// Ends `head`, a log line's text before its checksum, with its CRC32C.
function sealLogHead(head: string): string {
  return `${head},"crc":"${crc32c(Buffer.from(head)).toString(16).padStart(8, "0")}"}\n`;
}

/// `line` as one log line of fx's: its JSON, sealed with its CRC32C.
export function sealLogLine(line: object): string {
  return sealLogHead(JSON.stringify(line).slice(0, -1));
}

/// Writes `count` saved sessions straight into `home`'s store, each with one
/// turn, titled `${titlePrefix}${i}`, in `workspaceOf(i)`, and newer as `i`
/// grows, with the index line fx would write for each, as fx saves them.
export function writeListedSessions(home: string, count: number, workspaceOf: (i: number) => string, titlePrefix: string): void {
  const store = storeRoot(home);
  mkdirSync(join(store, ".tmp"), { recursive: true, mode: 0o700 });
  const firstUpdatedMs = 1_790_000_000_000;
  const ts = firstUpdatedMs;
  const middle = [
    `{"v":1,"seq":2,"ts":${ts},"kind":"set","key":"prefs","value":{"provider":"gateway","model":"openai/gpt-5","effort":"auto","fast_mode":false}`,
    `{"v":1,"seq":3,"ts":${ts},"kind":"set","key":"permissions","value":{"schema_version":2,"next_generation":1,"rules":[]}`,
    `{"v":1,"seq":4,"ts":${ts},"kind":"set","key":"language","value":"und-Latn"`,
    `{"v":1,"seq":5,"ts":${ts},"kind":"turn_started","turn":1`,
    `{"v":1,"seq":6,"ts":${ts},"kind":"item","turn":1,"type":"user","data":{"text":"listed","images":[],"work_id":null}`,
    `{"v":1,"seq":7,"ts":${ts},"kind":"item","turn":1,"type":"assistant","data":{"text":"done","provider_replay":null,"standalone_response":false}`,
    `{"v":1,"seq":8,"ts":${ts},"kind":"item","turn":1,"type":"turn_end","data":{"files":[],"turn_summary":{"started_at_ms":${ts},"completed_at_ms":${ts},"thinking_duration_ms":0,"turn_duration_ms":0,"token_progress":{"input_tokens":1,"output_tokens":1,"input_exact":false,"output_exact":true}}}`,
    `{"v":1,"seq":9,"ts":${ts},"kind":"turn_committed","turn":1`,
  ].map(sealLogHead).join("");
  const closed = sealLogHead(`{"v":1,"seq":11,"ts":${ts},"kind":"closed"`);
  const index: string[] = [];
  for (let i = 0; i < count; i++) {
    const id = `l${String(i).padStart(11, "0")}`;
    const workspace = JSON.stringify(workspaceOf(i));
    const updatedMs = firstUpdatedMs + i * 1000;
    const folder = join(store, id);
    mkdirSync(join(folder, "blobs"), { recursive: true, mode: 0o700 });
    const log = join(folder, "log.jsonl");
    const first = sealLogHead(`{"v":1,"seq":1,"ts":${ts},"kind":"session_created","id":"${id}","workspace":${workspace},"role":"root","host":"app"`);
    const title = sealLogHead(`{"v":1,"seq":10,"ts":${ts},"kind":"set","key":"title","value":"${titlePrefix}${i}"`);
    writeFileSync(log, first + middle + title + closed, { mode: 0o600 });
    writeFileSync(join(folder, "lock"), "", { mode: 0o600 });
    // Whole seconds, so the stamp the index keeps reads back the same.
    const mtimeS = Math.floor(updatedMs / 1000);
    utimesSync(log, mtimeS, mtimeS);
    index.push(sealLogHead(
      `{"op":"put","id":"${id}","role":"root","host":"app","workspace":${workspace},"origin":${workspace},` +
        `"title":"${titlePrefix}${i}","language":"und-Latn","created":${updatedMs - 1},"updated":${updatedMs},"turns":1,` +
        `"opened":[${updatedMs},0,0,0,0],"log":${statSync(log).size},"log_mtime":${mtimeS * 1000},"updated_key":"message","turns_key":"ended"`,
    ));
  }
  writeFileSync(join(store, "index.jsonl"), index.join(""), { mode: 0o600 });
}

/// Writes session `id`'s log again with `edit` applied to each line's text
/// before its checksum, each line sealed with its CRC32C again. `edit` must
/// keep each line's length: snapshots record byte offsets into the log.
/// Call it only after fx has stopped writing the log on its own.
export function rewriteLogLines(home: string, id: string, edit: (head: string) => string) {
  const path = join(sessionDir(home, id), "log.jsonl");
  const marker = ',"crc":"';
  const lines = endedJsonlLineTexts(readFileSync(path, "utf8"));
  const sealed = lines.map((text) => {
    const before = text.slice(0, text.lastIndexOf(marker));
    const head = edit(before);
    expect(Buffer.byteLength(head)).toBe(Buffer.byteLength(before));
    return sealLogHead(head);
  });
  writeFileSync(path, sealed.join(""));
}

/// Makes session `id`'s log look as an fx from before the compaction count
/// saved it: its request estimates have no count. Each count is blanked in
/// place, since the log's lines keep their length.
export function saveAsOlderFx(home: string, id: string) {
  const counted = /("request_estimate":\{[^}]*?),"compaction_count":(\d+)/g;
  expect(readFileSync(join(sessionDir(home, id), "log.jsonl"), "utf8")).toMatch(counted);
  rewriteLogLines(home, id, (head) => head.replace(counted, (_match, estimate: string, count: string) => estimate + " ".repeat(`,"compaction_count":${count}`.length)));
  expect(readFileSync(join(sessionDir(home, id), "log.jsonl"), "utf8")).not.toMatch(counted);
}

/// Every line of a session's log, superseded turns included: for a test that
/// writes the fresh copies an older fx wrote.
export function logLinesWithCopies(home: string, id: string): LogLine[] {
  return readLog(home, id);
}

/// Writes session `id`'s log again from `edit`'s lines: each line, parsed and
/// without its checksum, becomes what `edit` returns, the lines of an array
/// in order, or goes when it returns null. Snapshots go first, since they
/// record byte offsets into the log, and fx folds the state from the lines
/// again. The lines are numbered again in order and each is sealed with its
/// CRC32C.
export function rebuildLog(home: string, id: string, edit: (line: any) => any | any[] | null) {
  const path = join(sessionDir(home, id), "log.jsonl");
  // A test rebuilds a log only after fx has stopped writing it.
  const kept = parseEndedJsonlLines<any>(readFileSync(path, "utf8")).flatMap((record) => {
    const { crc: _crc, ...line } = record;
    if (line.kind === "snapshot") return [];
    const edited = edit(line);
    return edited === null ? [] : Array.isArray(edited) ? edited : [edited];
  });
  const sealed = kept.map((line, index) => sealLogLine({ ...line, seq: index + 1 }));
  writeFileSync(path, sealed.join(""));
}

/// Every saved session's id, children included.
export function savedSessionIds(home: string): string[] {
  return readdirSync(storeRoot(home)).filter((name) => !name.startsWith(".") && !name.startsWith("index"));
}

/// The id of the one saved session.
export function onlySessionId(home: string): string {
  const ids = savedSessionIds(home);
  expect(ids.length).toBe(1);
  return ids[0]!;
}

/// Saved root sessions: a child's folder sits beside its parent's, and its
/// log's first line names its role. A log with no complete line yet is not
/// known to be a root, so it is left out.
export function rootSessionIds(home: string): string[] {
  return savedSessionIds(home).filter((id) => {
    const first = readLog(home, id)[0];
    return first !== undefined && first.role !== "child";
  });
}

/// Whether `error` says fx has not created a file yet.
function notCreatedYet(error: unknown): boolean {
  return (error as NodeJS.ErrnoException | undefined)?.code === "ENOENT";
}

/// How many turns the saved root sessions have committed. A store, folder,
/// or log fx has not created yet, and a first line it is still writing,
/// count as none yet. Any other error, such as a broken complete line or a
/// superseded turn, is thrown.
export function committedRootTurns(home: string): number {
  let ids: string[];
  try {
    ids = savedSessionIds(home);
  } catch (error) {
    if (notCreatedYet(error)) return 0;
    throw error;
  }
  let sum = 0;
  for (const id of ids) {
    let first: LogLine | undefined;
    try {
      first = readLog(home, id)[0];
    } catch (error) {
      if (notCreatedYet(error)) continue;
      throw error;
    }
    if (!first || first.role === "child") continue;
    sum += logLines(home, id).filter((line) => line.kind === "turn_committed").length;
  }
  return sum;
}

/// Waits until the saved root sessions hold more than `after` committed
/// turns. A fake model holds a child's answer on it: a report that arrives
/// while the parent's turn still runs joins that turn (`postMail` in
/// `src/core/agent/worker_runtime.zig`), so the receipt never gets its own
/// step.
export async function waitForRootTurnCommitted(home: string, after = 0, timeoutMs = 10_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (committedRootTurns(home) > after) return;
    await Bun.sleep(20);
  }
  throw new Error(`no root session committed more than ${after} turns`);
}

/// Holds a fake child's answer until the parent has saved the turn that sent
/// its message. A report that arrives while that turn still runs joins it
/// (`postMail` in `src/core/agent/worker_runtime.zig`), and the receipt would
/// get no request of its own, so a test's request counts and its reading of
/// the report would depend on which side is faster. A wait gives up after
/// `waitMs` (`waitForRootTurnCommitted`'s bound when unset): keep it below the
/// `runFx` bound of the run it holds, or `runFx` ends fx first and the kept
/// error never gets thrown.
export function holdChildAnswer(home: string, waitMs?: number) {
  let committedBefore = 0;
  // A wait that fails is kept and answered with an error response, so fx sees
  // a failed request and the run ends; the test throws the kept error after
  // it. Thrown out of the gateway's handler, it would fail the test at once
  // and leave fx running. The status is 400, which fx does not send again: it
  // sends a 500 again until `runFx`'s bound ends the run.
  let failed: unknown;
  return {
    /// Before the message that starts a child: it waits for a turn past the
    /// ones saved now.
    mark() {
      committedBefore = committedRootTurns(home);
    },
    /// Undefined once the parent has saved its turn; an error response when it never does.
    async wait(): Promise<Response | undefined> {
      if (failed === undefined) {
        try {
          await waitForRootTurnCommitted(home, committedBefore, waitMs);
          return undefined;
        } catch (error) {
          failed = error;
        }
      }
      return new Response("the parent's turn was not saved", { status: 400 });
    },
    /// After the run: throws a wait that failed.
    check() {
      if (failed !== undefined) throw failed;
    },
  };
}

/// `holdChildAnswer` for a test whose child's report must start main's next
/// turn, with the checks that show the hold held. Main's turn
/// that sent a message ends only once the child has asked to answer it, so
/// an answer that does not wait for that turn's save always comes too early,
/// not only when main happens to be slow; and `check` fails unless each
/// answer went out after main had saved the turn that sent its message.
export function holdChildAnswerInOrder(home: string, waitMs?: number) {
  const hold = holdChildAnswer(home, waitMs);
  // Main's saved turns when it sent each message, and when each answer went out.
  const committedAtMessage: number[] = [];
  const committedAtAnswer: number[] = [];
  // One for each answer, in the order the child asks to give them.
  const asked: { promise: Promise<void>; resolve: () => void }[] = [];
  const askedFor = (index: number) => (asked[index] ??= Promise.withResolvers<void>());
  let answers = 0;
  return {
    /// In main's request that sends a child a message.
    message() {
      committedAtMessage.push(committedRootTurns(home));
      hold.mark();
    },
    /// In the child's request that gives its answer: undefined once main has
    /// saved the turn that sent the message, an error response when it never does.
    async answer(): Promise<Response | undefined> {
      askedFor(answers++).resolve();
      const refused = await hold.wait();
      if (refused) return refused;
      committedAtAnswer.push(committedRootTurns(home));
      return undefined;
    },
    /// In the last request of main's turn that sent messages: waits until the
    /// child has asked to answer each message sent so far.
    async childAsked(): Promise<void> {
      if (committedAtMessage.length > 0) await askedFor(committedAtMessage.length - 1).promise;
    },
    /// Throws a wait that failed, for a `finally` that must name a failed
    /// hold rather than the pane timeout it leads to.
    checkWait() {
      hold.check();
    },
    /// After a run: throws a wait that failed, and fails unless `messages`
    /// messages went out so far, each answered after main had saved the turn
    /// that sent it.
    check(messages: number) {
      hold.check();
      if (committedAtMessage.length !== messages || committedAtAnswer.length !== messages) {
        throw new Error(`${committedAtMessage.length} messages and ${committedAtAnswer.length} answers went out, not ${messages} of each`);
      }
      committedAtAnswer.forEach((answered, index) => {
        const sent = committedAtMessage[index]!;
        if (answered <= sent) throw new Error(`answer ${index + 1} went out with ${answered} saved turns, before main saved the turn that sent its message (${sent} then)`);
      });
    },
  };
}

/// The parent's lines about its children, with fx's data parsed.
export function childLines(home: string, id: string): any[] {
  return (readLog(home, id) as any[])
    .filter((line) => line.kind === "child_spawned" || line.kind === "child_finished")
    .map((line) => ({ ...line, data: typeof line.data === "string" ? JSON.parse(line.data) : line.data }));
}

/// The newest work a parent's log records for its only child: the spawn,
/// and its finish once there is one.
export function childWork(home: string, parent: string) {
  const lines = childLines(home, parent);
  const spawned = lines.filter((line) => line.kind === "child_spawned");
  const current = spawned.at(-1);
  const finished = current ? lines.find((line) => line.kind === "child_finished" && line.work_id === current.work_id) : undefined;
  return { spawns: spawned.length, child: current?.child, work: current?.work_id, outcome: finished?.outcome ?? null };
}

/// The blob of the compactor record `name` (D50): the newest
/// `compaction_records` line names the blob mapping record names to blobs.
export function compactionRecordPath(home: string, id: string, name: string): string | undefined {
  const line = (readLog(home, id) as any[]).filter((l) => l.kind === "set" && l.key === "compaction_records").at(-1);
  if (!line) return undefined;
  expect(line.blobs).toContain(line.value.map);
  const blobs = join(sessionDir(home, id), "blobs");
  const hash = JSON.parse(readFileSync(join(blobs, line.value.map), "utf8"))[name];
  return hash ? join(blobs, hash) : undefined;
}

/// The command replays session `id` kept: each is one of its blobs, named in
/// the session by its handle, `fx-command-replay-<run>-<hash>.bin` (D44, D91).
/// A handle from before D91 has no run id.
export function commandReplays(home: string, id: string): { name: string; path: string }[] {
  const names = [...new Set(savedText(home, id).match(commandReplayHandles) ?? [])];
  return names.map((name) => ({ name, path: join(sessionDir(home, id), "blobs", commandReplayHash(name)) }));
}

const commandReplayHandles = /fx-command-replay-(?:[0-9a-f]{12}-)?[0-9a-f]{64}\.bin/g;

/// The blob of session `id` that a command replay handle names as the model reads it: the whole handle, or for
/// large output the short one with 16 digits of the hash.
export function commandReplayBlob(home: string, id: string, modelHandle: string): string {
  const digits = /^fx-command-replay-[0-9a-f]{12}-([0-9a-f]{16})(?:[0-9a-f]{48}\.bin)?$/.exec(modelHandle)![1]!;
  const blobs = join(sessionDir(home, id), "blobs");
  const named = readdirSync(blobs).filter((name) => name.startsWith(digits));
  expect(named, `blobs named by ${modelHandle}`).toHaveLength(1);
  return join(blobs, named[0]!);
}

/// The hash of the blob a command replay handle names, which comes last.
export function commandReplayHash(handle: string): string {
  return /([0-9a-f]{64})\.bin$/.exec(handle)![1]!;
}

/// Every tool call a saved history holds, finished or left open by an
/// interrupted turn, by id.
export function savedToolCallIds(history: any[]): string[] {
  return history.flatMap((turn) => [
    ...(turn.execution?.tool_steps ?? []).flatMap((step: any) => (step.tool_calls ?? []).map((call: any) => call.id)),
    ...(turn.tool_call ? [turn.tool_call.id] : []),
  ]);
}

/// Every tool result a saved history holds, in order.
export function savedToolResults(history: any[]): any[] {
  return history.flatMap((turn) => (turn.execution?.tool_steps ?? []).flatMap((step: any) => step.tool_results ?? []));
}

const V1_FIXTURES = join(import.meta.dirname, "..", "fixtures", "v1-sessions");

/// Copies the first `count` sessions an older fx (v0.0.14) saved for fixture
/// `kind` (`tests/fixtures/v1-sessions/generate.ts`) into `home`'s `~/.fx`,
/// private as that release left them, and returns their ids. With
/// `workspace`, each copy is saved there instead, so the latest session of
/// that workspace can be resumed.
export function copyV1Fixture(home: string, kind: string, count = 1, workspace?: string): string[] {
  const manifest = JSON.parse(readFileSync(join(V1_FIXTURES, "manifest.json"), "utf8"));
  const ids: string[] = manifest.kinds[kind].slice(0, count);
  expect(ids).toHaveLength(count);
  const sessions = join(home, ".fx", "sessions");
  mkdirSync(sessions, { recursive: true, mode: 0o700 });
  for (const id of ids) {
    const to = join(sessions, id);
    cpSync(join(V1_FIXTURES, kind, "sessions", id), to, { recursive: true });
    const privatize = (path: string) => {
      if (statSync(path).isDirectory()) {
        chmodSync(path, 0o700);
        for (const name of readdirSync(path)) privatize(join(path, name));
      } else chmodSync(path, 0o600);
    };
    if (workspace) {
      const metadata = join(to, "session.json");
      writeFileSync(metadata, JSON.stringify({ ...JSON.parse(readFileSync(metadata, "utf8")), workspace_root: workspace }));
    }
    privatize(to);
    // The log gets the time v1 left on it, its session.json's: v1 lists a
    // session by the later of the two, and a copy's own time would order
    // the copies by when they were made.
    const log = join(to, "events.jsonl");
    const saved = JSON.parse(readFileSync(join(to, "session.json"), "utf8")).updated_at_ms;
    if (typeof saved === "number" && existsSync(log)) utimesSync(log, saved / 1000, saved / 1000);
  }
  return ids;
}

/// What `fx ask` writes first when converting a session an older fx saved
/// takes over 150 ms (`slow_conversion_text` in
/// `src/core/session/session_adapter.zig`). A busy runner can make any
/// conversion that slow.
const SLOW_CONVERSION_NOTICE = "fx ask: Converting this session from the previous session format…\n";

/// `stderr` from an `fx ask` that opened a copied v1 session, without the one
/// slow-conversion notice it may start with.
export function withoutConversionNotice(stderr: string): string {
  return stderr.startsWith(SLOW_CONVERSION_NOTICE) ? stderr.slice(SLOW_CONVERSION_NOTICE.length) : stderr;
}

/// The session log's open accepted inputs: each `input_accepted` text with neither an `input_delivered` nor an
/// `input_withdrawn` line for its id, in log order.
export function openAcceptedTexts(home: string, id: string): string[] {
  const lines = parseCompleteJsonlLines<{ kind: string; id?: number; text?: string }>(
    readFileSync(join(sessionDir(home, id), "log.jsonl"), "utf8"),
  );
  const settled = new Set(lines.filter((line) => line.kind === "input_delivered" || line.kind === "input_withdrawn").map((line) => line.id));
  return lines.filter((line) => line.kind === "input_accepted" && !settled.has(line.id)).map((line) => line.text ?? "");
}

/// How many `input_accepted`, `input_delivered`, and `input_withdrawn` lines the session log holds for each accepted text.
export function acceptedLineCounts(home: string, id: string): Record<string, { accepted: number; delivered: number; withdrawn: number }> {
  const lines = parseCompleteJsonlLines<{ kind: string; id?: number; text?: string }>(
    readFileSync(join(sessionDir(home, id), "log.jsonl"), "utf8"),
  );
  const textOf = new Map<number | undefined, string>();
  const counts: Record<string, { accepted: number; delivered: number; withdrawn: number }> = {};
  for (const line of lines) {
    if (line.kind === "input_accepted") {
      const text = line.text ?? "";
      textOf.set(line.id, text);
      counts[text] ??= { accepted: 0, delivered: 0, withdrawn: 0 };
      counts[text].accepted += 1;
    } else if (line.kind === "input_delivered" || line.kind === "input_withdrawn") {
      const text = textOf.get(line.id);
      if (text === undefined) continue;
      counts[text]![line.kind === "input_delivered" ? "delivered" : "withdrawn"] += 1;
    }
  }
  return counts;
}
