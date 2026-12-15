// FX_SOUND=0 bun benchmarks/resume_key_latency.ts [--turns <n>] [--keys <n>] [--fx <binary>]
//
// How long a key takes to show in the composer right after fx opens a long
// saved session (Release QA S4.11 open-10gb-first-key; limit 3 ms). The cost
// of a key once grew with the transcript the screen holds, so this saves a
// session of `--turns` turns since its last compaction (default 1300, about
// 16 MB of log, like one compaction cycle of a long real session), opens it
// with `fx --resume`, and types `--keys` keys one at a time on a terminal it
// owns. Each key's time runs from its write to the first output that holds
// it. `--fx` opens the session with another fx build, such as one from
// main, to compare. Prints one JSON line.
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { FX_BIN, runFx } from "../tests/evals/eval-helpers";
import { sealLogLine } from "../tests/e2e/saved-sessions";
import { FAKE_GATEWAY_MODEL, fakeGatewayFinalText, fakeGatewayToolCall, startFakeGateway } from "../tests/e2e/tmux-helpers";

/// What one run measures: the fx that opens the session, the session's
/// turns, and how many keys to type.
type Run = { fxBin: string; turns: number; keyCount: number };

const cols = 120;
const rows = 40;
const quietMs = 1500;

/// Saves two real turns with fx and a fake gateway, each with a tool call and
/// a long answer, then writes the log again with the second turn copied
/// until the session has `turns` turns. Snapshot lines go, so fx folds the
/// state from the lines again on open.
export async function saveLongSession(home: string, workspace: string, turns: number): Promise<string> {
  writeFileSync(join(workspace, "notes.txt"), "line of notes\n".repeat(400));
  const answer = "The quick brown fox jumps over the lazy dog. ".repeat(60);
  let calls = 0;
  const gateway = startFakeGateway(
    Array.from({ length: 20 }, () => async (body: string) => {
      if (body.includes(`call_${calls}`)) return fakeGatewayFinalText(`Answer ${calls++}. ${answer}`);
      return fakeGatewayToolCall(`call_${calls}`, "read_file", { path: "notes.txt" });
    }),
  );
  const env = {
    HOME: home,
    AI_GATEWAY_API_KEY: "resume-key-latency",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
  };
  let id = "";
  try {
    for (let turn = 0; turn < 2; turn++) {
      const args = ["ask", "--json", "--auto", ...(id ? ["--resume", id] : []), `Question ${turn}: read notes.txt.`];
      const run = await runFx(args, { cwd: workspace, env, timeoutMs: 60_000 });
      if (run.code !== 0) throw new Error(`fx ask failed: ${run.stderr}`);
      id ||= JSON.parse(run.stdout.trim().split("\n").pop()!).session_id;
    }
  } finally {
    gateway.stop();
  }

  const store = join(home, ".fx", "sessions", "v2");
  const logPath = join(store, id, "log.jsonl");
  const lines = readFileSync(logPath, "utf8").split("\n").filter(Boolean).map((text) => {
    const { crc: _crc, ...line } = JSON.parse(text);
    return line;
  }).filter((line) => line.kind !== "snapshot" && line.kind !== "closed");
  const firstTurn = lines.findIndex((line) => line.kind === "turn_started");
  const secondTurn = lines.findIndex((line, index) => index > firstTurn && line.kind === "turn_started");
  const header = lines.slice(0, firstTurn);
  const template = lines.slice(secondTurn);
  const out: string[] = [];
  let seq = 0;
  for (const line of header) out.push(sealLogLine({ ...line, seq: ++seq }));
  for (let turn = 1; turn <= turns; turn++) {
    for (const line of template) {
      const copy = { ...line, seq: ++seq };
      if ("turn" in copy) copy.turn = turn;
      if (copy.type === "user") copy.data = { ...copy.data, text: `Question ${turn}: read notes.txt.` };
      out.push(sealLogLine(copy));
    }
  }
  out.push(sealLogLine({ v: 1, seq: ++seq, ts: Date.now(), kind: "closed" }));
  writeFileSync(logPath, out.join(""));
  return id;
}

/// The cursor of the terminal fx draws on, enough to answer its position
/// questions: absolute moves, relative moves, line feeds, and text.
class CursorTracker {
  row = 1;
  col = 1;
  private saved = { row: 1, col: 1 };
  private pending = "";

  feed(text: string, answer: (reply: string) => void) {
    const data = this.pending + text;
    this.pending = "";
    for (let i = 0; i < data.length; i++) {
      const ch = data[i]!;
      if (ch === "\x1b") {
        const rest = data.slice(i);
        const csi = /^\x1b\[([?>=]?)([0-9;]*)([ -\/]*)([@-~])/.exec(rest);
        if (csi) {
          this.csi(csi[1]!, csi[2]!, csi[4]!, answer);
          i += csi[0].length - 1;
          continue;
        }
        const osc = /^\x1b\][^\x07\x1b]*(\x07|\x1b\\)/.exec(rest);
        if (osc) {
          i += osc[0].length - 1;
          continue;
        }
        if (rest.length < 2 || (rest[1] === "[" && !csi) || (rest[1] === "]" && !osc)) {
          this.pending = rest;
          return;
        }
        if (rest[1] === "7") this.saved = { row: this.row, col: this.col };
        if (rest[1] === "8") ({ row: this.row, col: this.col } = this.saved);
        i += 1;
        continue;
      }
      if (ch === "\r") this.col = 1;
      else if (ch === "\n") this.row = Math.min(rows, this.row + 1);
      else if (ch === "\b") this.col = Math.max(1, this.col - 1);
      else if (ch >= " ") this.col = Math.min(cols, this.col + 1);
    }
  }

  private csi(prefix: string, params: string, final: string, answer: (reply: string) => void) {
    const values = params.split(";").map((value) => Number(value) || 0);
    const first = values[0] || 1;
    if (prefix !== "") return;
    switch (final) {
      case "H":
      case "f":
        this.row = Math.min(rows, values[0] || 1);
        this.col = Math.min(cols, values[1] || 1);
        break;
      case "A": this.row = Math.max(1, this.row - first); break;
      case "B": this.row = Math.min(rows, this.row + first); break;
      case "C": this.col = Math.min(cols, this.col + first); break;
      case "D": this.col = Math.max(1, this.col - first); break;
      case "G": this.col = Math.min(cols, first); break;
      case "d": this.row = Math.min(rows, first); break;
      case "n":
        if (values[0] === 6) answer(`\x1b[${this.row};${this.col}R`);
        break;
      case "c": answer("\x1b[?62;c"); break;
    }
  }
}

export async function measureKeys(home: string, workspace: string, id: string, run: Run) {
  let output = "";
  let lastOutputAt = performance.now();
  // The key being typed, and when the output that holds it arrived.
  let awaited: { key: string; from: number; shownAt: number | null } | null = null;
  const tracker = new CursorTracker();
  const decoder = new TextDecoder();
  let terminal: Bun.Terminal;
  terminal = new Bun.Terminal({
    cols,
    rows,
    data(_terminal, chunk) {
      const text = typeof chunk === "string" ? chunk : decoder.decode(chunk, { stream: true });
      output += text;
      lastOutputAt = performance.now();
      if (awaited && awaited.shownAt === null && output.slice(awaited.from).includes(awaited.key)) awaited.shownAt = lastOutputAt;
      tracker.feed(text, (reply) => terminal.write(reply));
    },
  });
  try {
    const env = { HOME: home, TERM: "xterm-256color", FX_AUTO_UPGRADE: "0", FX_SOUND: "0", AI_GATEWAY_API_KEY: "resume-key-latency", PATH: "/usr/bin:/bin" };
    const assignments = Object.entries(env).map(([key, value]) => `${key}=${value}`);
    const proc = Bun.spawn(["/usr/bin/env", "-i", ...assignments, run.fxBin, "--resume", id], { cwd: workspace, terminal });
    try {
      const openedAt = performance.now();
      const lastQuestion = `Question ${run.turns}:`;
      while (!output.includes(lastQuestion) || performance.now() - lastOutputAt < quietMs) {
        if (performance.now() - openedAt > 120_000) throw new Error("fx never showed the last question");
        await Bun.sleep(5);
      }
      const keys: number[] = [];
      const letters = "qzxwjk";
      for (let index = 0; index < run.keyCount; index++) {
        const key = letters[index % letters.length]!;
        awaited = { key, from: output.length, shownAt: null };
        const sentAt = performance.now();
        terminal.write(key);
        while (awaited.shownAt === null) {
          if (performance.now() - sentAt > 5_000) throw new Error(`key ${key} never showed`);
          await Bun.sleep(1);
        }
        keys.push(awaited.shownAt - sentAt);
        await Bun.sleep(150);
      }
      return keys;
    } finally {
      proc.kill();
      await proc.exited;
    }
  } finally {
    terminal.close();
  }
}

function flag(name: string, fallback: number): number {
  const index = process.argv.indexOf(name);
  return index > 0 ? Number(process.argv[index + 1]) : fallback;
}

async function main() {
  const fxIndex = process.argv.indexOf("--fx");
  const run: Run = {
    fxBin: fxIndex > 0 ? resolve(process.argv[fxIndex + 1]!) : FX_BIN,
    turns: flag("--turns", 1300),
    keyCount: flag("--keys", 20),
  };
  const root = mkdtempSync(join(tmpdir(), "fx-resume-key-"));
  try {
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(home);
    mkdirSync(workspace);
    const id = await saveLongSession(realpathSync(home), realpathSync(workspace), run.turns);
    const logBytes = readFileSync(join(home, ".fx", "sessions", "v2", id, "log.jsonl")).length;
    const keys = await measureKeys(realpathSync(home), realpathSync(workspace), id, run);
    const sorted = [...keys].sort((a, b) => a - b);
    console.log(JSON.stringify({
      turns: run.turns,
      log_mb: Math.round(logBytes / 1e5) / 10,
      first_key_ms: Math.round(keys[0]! * 100) / 100,
      median_key_ms: Math.round(sorted[Math.floor(sorted.length / 2)]! * 100) / 100,
      worst_key_ms: Math.round(sorted[sorted.length - 1]! * 100) / 100,
      keys_ms: keys.map((ms) => Math.round(ms * 100) / 100),
    }));
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

if (import.meta.main) await main();
