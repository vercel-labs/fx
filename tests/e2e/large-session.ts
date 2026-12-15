/**
 * Saves a long session for tests and benchmarks of opening one: fx saves two
 * real turns against a fake gateway, each a `read_file` call and an answer,
 * and the log is then written again with the second turn copied until the
 * session reaches a size. The copies get new turn numbers, `seq`s, and
 * CRC32Cs, and the user text `Question <turn>.`, so a check can tell the
 * turns apart. No compaction line is written, so the whole log is one
 * compaction cycle. As fx does, a snapshot line of the folded state follows
 * each 64 KiB of log, so an open folds only the lines after the newest one.
 */
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { runFx } from "../evals/eval-helpers";
import { FAKE_GATEWAY_MODEL, fakeGatewayFinalText, fakeGatewayToolCall, startFakeGateway } from "./tmux-helpers";

const crcTable = (() => {
  const table = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0x82f63b78 ^ (c >>> 1) : c >>> 1;
    table[n] = c >>> 0;
  }
  return table;
})();

function crc32c(bytes: Uint8Array): number {
  let crc = 0xffffffff;
  for (const byte of bytes) crc = crcTable[(crc ^ byte) & 0xff]! ^ (crc >>> 8);
  return (crc ^ 0xffffffff) >>> 0;
}

/// fx writes a snapshot line once this much log follows the last one.
const SNAPSHOT_DISTANCE_BYTES = 64 * 1024;

function seal(line: object): string {
  const head = JSON.stringify(line).slice(0, -1);
  return `${head},"crc":"${crc32c(Buffer.from(head)).toString(16).padStart(8, "0")}"}\n`;
}

/// The text of turn `turn`'s prompt.
export function largeSessionQuestion(turn: number): string {
  return `Question ${turn}.`;
}

export type LargeSessionOptions = {
  home: string;
  workspace: string;
  /// Stop copying turns once the log holds this many bytes, or ...
  logBytes?: number;
  /// ... once it holds this many turns.
  turns?: number;
  /// The answer of each turn; a short one keeps the screen's rows few.
  answer: string;
  /// Lines in the file each turn reads; the result is saved in the log.
  fileLines: number;
};

/// Saves the session and returns its id and how many turns it holds.
export async function saveLargeSession(options: LargeSessionOptions): Promise<{ id: string; turns: number; logBytes: number }> {
  const { home, workspace } = options;
  writeFileSync(join(workspace, "notes.txt"), "line of notes\n".repeat(options.fileLines));
  let calls = 0;
  const gateway = startFakeGateway(
    Array.from({ length: 20 }, () => async (body: string) => {
      if (body.includes(`call_${calls}`)) return fakeGatewayFinalText(`Answer ${calls++}. ${options.answer}`);
      return fakeGatewayToolCall(`call_${calls}`, "read_file", { path: "notes.txt" });
    }),
  );
  const env = {
    HOME: home,
    AI_GATEWAY_API_KEY: "large-session-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
  };
  let id = "";
  try {
    for (let turn = 1; turn <= 2; turn++) {
      const args = ["ask", "--json", "--auto", ...(id ? ["--resume", id] : []), largeSessionQuestion(turn)];
      const run = await runFx(args, { cwd: workspace, env, timeoutMs: 60_000 });
      if (run.code !== 0) throw new Error(`fx ask failed: ${run.stderr}`);
      id ||= JSON.parse(run.stdout.trim().split("\n").pop()!).session_id;
    }
  } finally {
    gateway.stop();
  }

  const logPath = join(home, ".fx", "sessions", "v2", id, "log.jsonl");
  const lines = readFileSync(logPath, "utf8").split("\n").filter(Boolean).map((text) => {
    const { crc: _crc, ...line } = JSON.parse(text);
    return line;
  }).filter((line) => line.kind !== "snapshot" && line.kind !== "closed");
  const firstTurn = lines.findIndex((line) => line.kind === "turn_started");
  const secondTurn = lines.findIndex((line, index) => index > firstTurn && line.kind === "turn_started");
  const header = lines.slice(0, firstTurn);
  const template = lines.slice(secondTurn);
  // The newest value of each setting, which a snapshot folds.
  const settings: Record<string, unknown> = {};
  for (const line of [...header, ...template]) if (line.kind === "set") settings[line.key] = line.value;
  const out: string[] = [];
  let seq = 0;
  let bytes = 0;
  const push = (line: object) => {
    const text = seal(line);
    out.push(text);
    bytes += Buffer.byteLength(text);
  };
  for (const line of header) push({ ...line, seq: ++seq });
  let turn = 0;
  let snapshotAt = bytes;
  while ((options.turns === undefined || turn < options.turns) && (options.logBytes === undefined || bytes < options.logBytes)) {
    turn++;
    for (const line of template) {
      const copy = { ...line, seq: ++seq };
      if ("turn" in copy) copy.turn = turn;
      if (copy.type === "user") copy.data = { ...copy.data, text: largeSessionQuestion(turn) };
      push(copy);
    }
    if (bytes - snapshotAt >= SNAPSHOT_DISTANCE_BYTES) {
      push({
        v: 1,
        seq: ++seq,
        ts: Date.now(),
        kind: "snapshot",
        covers_seq: seq - 1,
        state: {
          open_turn: null,
          last_turn: turn,
          committed: turn,
          interrupted: 0,
          continued: 0,
          last_interrupted: null,
          // fx leaves out a setting no line set.
          ...settings,
          children: [],
          last_compaction_seq: null,
          compaction_offset: null,
          open_inputs: { last_id: 0, open: [] },
        },
      });
      snapshotAt = bytes;
    }
  }
  push({ v: 1, seq: ++seq, ts: Date.now(), kind: "closed" });
  writeFileSync(logPath, out.join(""));
  return { id, turns: turn, logBytes: bytes };
}
