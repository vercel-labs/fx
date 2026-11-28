import { expect, test } from "bun:test";
import { chmodSync, mkdirSync, readFileSync, utimesSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { FX_BIN, cleanupIsolatedTestHome, createIsolatedTestHome, runFx } from "../evals/eval-helpers";
import { replayGrids } from "./info-panel";
import { stdoutFrames } from "./render-lab/tape";
import { TmuxSession, tmuxAvailable } from "./tmux-helpers";

// A session of about 6 MB: long enough that writing it in one frame keeps
// keys from showing for a while, small enough for CI.
const TURNS = 300;
const ANSWER_BYTES = 20_000;
const TITLE = "PACED_HISTORY_SESSION";
// `resume_publication_bytes_per_frame` in src/ui/transcript/runtime.zig, plus
// room for the screen's repaint and escape sequences.
const PUBLICATION_BYTES_PER_FRAME = 128 * 1024;
const FRAME_LIMIT_BYTES = PUBLICATION_BYTES_PER_FRAME + 32 * 1024;
// A frame that writes history is large; a frame that only echoes a key is not.
const HISTORY_FRAME_MIN_BYTES = 16 * 1024;
const TYPED = "zqz";
const TIMEOUT_MS = 60_000;

function writeFile(path: string, data: string) {
  writeFileSync(path, data);
  chmodSync(path, 0o600);
}

/// Writes a session as an older fx saved it, for `fx sessions convert`.
function writeOldSession(home: string, workspace: string, id: string): void {
  const folder = join(home, ".fx", "sessions", id);
  mkdirSync(folder, { recursive: true, mode: 0o700 });
  const last = Date.now() - 60_000;
  const start = last - TURNS * 2_000;
  const filler = "lorem ipsum dolor sit amet ".repeat(Math.ceil(ANSWER_BYTES / 27)).slice(0, ANSWER_BYTES);
  const lines: string[] = [];
  let seq = 1;
  const event = (ts: number, body: unknown) => JSON.stringify({ schema_version: 3, seq: seq++, timestamp_ms: ts, event: body });
  for (let turn = 0; turn < TURNS; turn += 1) {
    const ts = start + (turn + 1) * 2_000;
    lines.push(event(ts - 1_500, { user: { text: turn === 0 ? TITLE : `${TITLE} follow-up ${turn}`, images: [], work_id: null } }));
    lines.push(event(ts, { assistant: { text: `ANSWER_${turn}_HEAD ${filler} ANSWER_${turn}_TAIL`, provider_replay: null, standalone_response: false } }));
    lines.push(event(ts, {
      turn_completed: {
        files: [],
        turn_summary: {
          started_at_ms: ts - 1_500,
          completed_at_ms: ts,
          thinking_duration_ms: 1,
          turn_duration_ms: 1_500,
          token_progress: { input_tokens: 4, output_tokens: 5, input_exact: false, output_exact: true },
        },
      },
    }));
  }
  writeFile(join(folder, "events.jsonl"), `${lines.join("\n")}\n`);
  utimesSync(join(folder, "events.jsonl"), last / 1_000, last / 1_000);
  writeFile(join(folder, "session.json"), `${JSON.stringify({
    schema_version: 4,
    id,
    origin_workspace_root: workspace,
    workspace_root: workspace,
    created_at_ms: start,
    updated_at_ms: last,
    conversation_language: "und-Latn",
    provider: "gateway",
    model: "test-model",
    effort: "auto",
    fast_mode: false,
    title: TITLE,
    subagent_child: false,
  })}\n`);
  writeFile(join(folder, "permissions.json"), JSON.stringify({ schema_version: 2, next_generation: 1, rules: [] }));
  writeFile(join(folder, "session.lock"), "");
}

/// The answer numbers in `text`, in the order they appear.
function answerOrder(text: string, edge: "HEAD" | "TAIL"): number[] {
  return [...text.matchAll(new RegExp(`ANSWER_(\\d+)_${edge}`, "g"))].map((match) => Number(match[1]));
}

test.skipIf(!tmuxAvailable())(
  "a large session opened from the picker writes its history a byte budget a frame, oldest first, while typed keys show",
  async () => {
    const home = createIsolatedTestHome();
    const workspace = join(home, "workspace");
    mkdirSync(workspace, { recursive: true });
    const tapePath = join(home, "resume.fxtape");
    const stderrPath = join(home, "stderr.log");
    const env = {
      HOME: home,
      FX_AUTO_UPGRADE: "0",
      AI_GATEWAY_API_KEY: "fx-test-no-model-calls",
      // Nothing listens here; the test sends no prompt.
      FX_GATEWAY_BASE_URL: "http://127.0.0.1:9",
    };
    let tui: TmuxSession | null = null;
    try {
      writeOldSession(home, workspace, "pacedhistory01");
      const converted = await runFx(["sessions", "convert", "--json"], { cwd: workspace, env, timeoutMs: TIMEOUT_MS });
      expect(converted.code).toBe(0);

      tui = await TmuxSession.create({
        cmd: `${FX_BIN} -r`,
        cwd: workspace,
        env: { ...env, FX_RECORD: tapePath },
        width: 100,
        height: 30,
        stderrPath,
        minimumHistoryLines: 200_000,
      });
      await tui.waitForPane((pane) => pane.includes(TITLE) && pane.includes("enter resume"), TIMEOUT_MS);
      await tui.sendKeys("Enter");
      await tui.waitForComposer(TIMEOUT_MS);
      await tui.sendLiteral(TYPED);
      await tui.waitForPane((pane) => pane.split("\n").some((line) => line.startsWith("┃") && line.includes(TYPED)), TIMEOUT_MS);
      // The newest answer is at the bottom once the history is written.
      await tui.waitForPane((pane) => pane.includes(`ANSWER_${TURNS - 1}_TAIL`), TIMEOUT_MS);
      const scrollback = await tui.captureFullScrollback();
      await tui.kill();
      tui = null;

      // Every answer reached the scrollback once, in order: no row dropped,
      // none repeated.
      const all = Array.from({ length: TURNS }, (_, turn) => turn);
      expect(answerOrder(scrollback, "HEAD")).toEqual(all);
      expect(answerOrder(scrollback, "TAIL")).toEqual(all);

      // No frame wrote more than one budget of history, so the loop read input
      // between frames.
      const frames = stdoutFrames(tapePath);
      const largest = Math.max(...frames.map((frame) => frame.payload.length));
      expect(largest).toBeLessThanOrEqual(FRAME_LIMIT_BYTES);

      // The typed keys showed before the last frame that wrote history.
      const grids = replayGrids(FX_BIN, tapePath, join(home, "replay"));
      const echoed = frames.find((frame) => grids.get(frame.index)?.some((row) => row.startsWith("┃") && row.includes(TYPED)));
      const historyFrames = frames.filter((frame) => frame.payload.length >= HISTORY_FRAME_MIN_BYTES);
      expect(echoed).toBeDefined();
      expect(historyFrames.length).toBeGreaterThan(2);
      expect(echoed!.index).toBeLessThan(historyFrames.at(-1)!.index);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      if (tui) await tui.kill();
      cleanupIsolatedTestHome(home);
    }
  },
  TIMEOUT_MS * 3,
);
