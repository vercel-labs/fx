// FX_SOUND=0 bun benchmarks/resume_key_latency.ts [--turns <n> | --log-mb <n>] [--keys <n>] [--fx <binary>]
//
// What opening a long saved session costs (Release QA S4.9 and S4.11): the
// time until its last question shows, fx's peak memory, and how long each
// key then takes to show in the composer (limit 3 ms). The cost of a key
// once grew with the transcript the screen holds, so this saves a session of
// `--turns` turns since its last compaction (default 1300, about 16 MB of
// log, like one compaction cycle of a long real session), or of `--log-mb`
// MB, opens it with `fx --resume`, and types `--keys` keys one at a time on
// a terminal it owns. Each key's time runs from its write to the first
// output that holds it. `--fx` opens the session with another fx build, such
// as one from main, to compare. Prints one JSON line.
//
// Measure a release build, from `zig build -Doptimize=ReleaseFast`: a Debug
// build prepares the scrollback of a `--log-mb` session so slowly that its
// output stops for seconds, the wait for the last question ends too early,
// and the first key times out.
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { FX_BIN } from "../tests/evals/eval-helpers";
import { largeSessionQuestion, saveLargeSession } from "../tests/e2e/large-session";

/// The fx that opens the session, and how many keys to type.
type Run = { fxBin: string; keyCount: number };

const cols = 120;
const rows = 40;
const quietMs = 1500;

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

/// fx's resident memory in MB: its peak on Linux, its current size on macOS,
/// where the caller samples it for the peak.
function residentMb(pid: number): number {
  if (process.platform === "linux") {
    const status = readFileSync(`/proc/${pid}/status`, "utf8");
    return Number(/VmHWM:\s+(\d+)/.exec(status)?.[1] ?? 0) / 1024;
  }
  return Number(execFileSync("ps", ["-o", "rss=", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 }).trim()) / 1024;
}

export async function measureOpen(home: string, workspace: string, id: string, lastTurn: number, run: Run) {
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
    const openedAt = performance.now();
    let peakMb = 0;
    const sampler = setInterval(() => {
      try {
        peakMb = Math.max(peakMb, residentMb(proc.pid));
      } catch {
        // fx has exited; the wait below reports it.
      }
    }, 20);
    try {
      const lastQuestion = largeSessionQuestion(lastTurn);
      let lastShownAt: number | null = null;
      while (!output.includes(lastQuestion) || performance.now() - lastOutputAt < quietMs) {
        if (performance.now() - openedAt > 120_000) throw new Error("fx never showed the last question");
        if (lastShownAt === null && output.includes(lastQuestion)) lastShownAt = performance.now();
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
      peakMb = Math.max(peakMb, residentMb(proc.pid));
      return { keys, peakMb, lastShownMs: (lastShownAt ?? performance.now()) - openedAt };
    } finally {
      clearInterval(sampler);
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
  const run: Run = { fxBin: fxIndex > 0 ? resolve(process.argv[fxIndex + 1]!) : FX_BIN, keyCount: flag("--keys", 20) };
  const logMb = flag("--log-mb", 0);
  const root = mkdtempSync(join(tmpdir(), "fx-resume-key-"));
  try {
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(home);
    mkdirSync(workspace);
    const saved = await saveLargeSession({
      home: realpathSync(home),
      workspace: realpathSync(workspace),
      turns: logMb > 0 ? undefined : flag("--turns", 1300),
      logBytes: logMb > 0 ? logMb * 1024 * 1024 : undefined,
      answer: "The quick brown fox jumps over the lazy dog. ".repeat(60),
      fileLines: 400,
    });
    const { keys, peakMb, lastShownMs } = await measureOpen(realpathSync(home), realpathSync(workspace), saved.id, saved.turns, run);
    const sorted = [...keys].sort((a, b) => a - b);
    console.log(JSON.stringify({
      turns: saved.turns,
      log_mb: Math.round(saved.logBytes / 1e5) / 10,
      last_messages_ms: Math.round(lastShownMs),
      peak_memory_mb: Math.round(peakMb * 10) / 10,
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
