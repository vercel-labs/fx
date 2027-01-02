// Resuming the oldest session from another folder loads the full catalog into
// the session picker; navigating it should keep every frame fast and preserve
// the rendered row layout and ordering.
import type { Story } from "../run";

// A Mac runs fx at full speed; Linux QEMU uses a smaller count so quadratic
// scaling still trips well above the composition budget.
const SESSION_COUNT = process.platform === "darwin" ? 1_000 : 500;
// Linux QEMU runs -icount shift=2 (4 ns virtual time per instruction; measured ~55 ms with fix vs ~1,894 ms on baseline at N=500).
const MAX_COMPOSITION_US = process.platform === "darwin" ? 15_000 : 250_000;

const SEED_SCRIPT = `
import { mkdirSync, realpathSync, statSync, utimesSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const count = ${SESSION_COUNT};
const store = join("/data/fx", "sessions", "v2");
const wsA = realpathSync("/data/ws");
const wsB = realpathSync("/data/ws-other");
mkdirSync(join(store, ".tmp"), { recursive: true, mode: 0o700 });

const crcTable = new Uint32Array(256);
for (let n = 0; n < 256; n += 1) {
  let c = n;
  for (let k = 0; k < 8; k += 1) c = c & 1 ? 0x82f63b78 ^ (c >>> 1) : c >>> 1;
  crcTable[n] = c >>> 0;
}
function seal(head) {
  let crc = 0xffffffff;
  for (const byte of Buffer.from(head)) crc = crcTable[(crc ^ byte) & 0xff] ^ (crc >>> 8);
  return head + ',"crc":"' + ((crc ^ 0xffffffff) >>> 0).toString(16).padStart(8, "0") + '"}\\n';
}

const ts = 1_790_000_000_000;
const middle = [
  '{"v":1,"seq":2,"ts":' + ts + ',"kind":"set","key":"prefs","value":{"provider":"gateway","model":"openai/gpt-5","effort":"auto","fast_mode":false}',
  '{"v":1,"seq":3,"ts":' + ts + ',"kind":"set","key":"permissions","value":{"schema_version":2,"next_generation":1,"rules":[]}',
  '{"v":1,"seq":4,"ts":' + ts + ',"kind":"set","key":"language","value":"und-Latn"',
  '{"v":1,"seq":5,"ts":' + ts + ',"kind":"turn_started","turn":1',
  '{"v":1,"seq":6,"ts":' + ts + ',"kind":"item","turn":1,"type":"user","data":{"text":"listed","images":[],"work_id":null}',
  '{"v":1,"seq":7,"ts":' + ts + ',"kind":"item","turn":1,"type":"assistant","data":{"text":"done","provider_replay":null,"standalone_response":false}',
  '{"v":1,"seq":8,"ts":' + ts + ',"kind":"item","turn":1,"type":"turn_end","data":{"files":[],"turn_summary":{"started_at_ms":' + ts + ',"completed_at_ms":' + ts + ',"thinking_duration_ms":0,"turn_duration_ms":0,"token_progress":{"input_tokens":1,"output_tokens":1,"input_exact":false,"output_exact":true}}}',
  '{"v":1,"seq":9,"ts":' + ts + ',"kind":"turn_committed","turn":1',
].map(seal).join("");
const closed = seal('{"v":1,"seq":11,"ts":' + ts + ',"kind":"closed"');
const index = [];

for (let i = 0; i < count; i += 1) {
  const id = "l" + String(i).padStart(11, "0");
  const ws = JSON.stringify(i === 0 ? wsB : wsA);
  const updatedMs = ts + i * 1000;
  const folder = join(store, id);
  mkdirSync(join(folder, "blobs"), { recursive: true, mode: 0o700 });
  const log = join(folder, "log.jsonl");
  const first = seal('{"v":1,"seq":1,"ts":' + ts + ',"kind":"session_created","id":"' + id + '","workspace":' + ws + ',"role":"root","host":"app"');
  const title = seal('{"v":1,"seq":10,"ts":' + ts + ',"kind":"set","key":"title","value":"session ' + i + '"');
  writeFileSync(log, first + middle + title + closed, { mode: 0o600 });
  writeFileSync(join(folder, "lock"), "", { mode: 0o600 });
  const mtimeS = Math.floor(updatedMs / 1000);
  utimesSync(log, mtimeS, mtimeS);
  index.push(seal(
    '{"op":"put","id":"' + id + '","role":"root","host":"app","workspace":' + ws + ',"origin":' + ws +
      ',"title":"session ' + i + '","language":"und-Latn","created":' + (updatedMs - 1) + ',"updated":' + updatedMs +
      ',"turns":1,"opened":[' + updatedMs + ',0,0,0,0],"log":' + statSync(log).size + ',"log_mtime":' + (mtimeS * 1000) +
      ',"updated_key":"message","turns_key":"ended"',
  ));
}
writeFileSync(join(store, "index.jsonl"), index.join(""), { mode: 0o600 });
`;

function parseSlowComposition(traceSlice: string): { count: number; maxCompUs: number; first: string } {
  let count = 0;
  let maxCompUs = 0;
  let first = "";
  for (const line of traceSlice.split("\n")) {
    if (!line.includes("[loop] slow_pass")) continue;
    const field = (name: string): number => Number(line.match(new RegExp(`\\b${name}=(\\d+)`))?.[1] ?? 0);
    if (field("frames") === 0) continue;
    const compUs = field("commit_us") - field("prepare_us") - field("validate_us") - field("write_us");
    if (compUs >= MAX_COMPOSITION_US) {
      count += 1;
      if (compUs > maxCompUs) maxCompUs = compUs;
      if (!first) first = line;
    }
  }
  return { count, maxCompUs, first };
}

const story: Story = {
  name: "RESUME-1: navigating a full resume picker stays fast",
  setup: {
    env: {
      FX_TRACE_SCOPES: "loop,session,frame_commit",
    },
  },
  async run(fx, check) {
    await fx.box.run("mkdir -p /box/run /data/ws-other");
    await fx.box.write("/box/run/seed-sessions.ts", SEED_SCRIPT);
    const seeded = await fx.box.run("bun /box/run/seed-sessions.ts");
    if (seeded.code !== 0) throw new Error(`failed to seed sessions: ${seeded.out}`);

    await fx.open("--resume l00000000000");
    const headerShown = await fx.shows(`Sessions ${SESSION_COUNT}`, 60);
    const questionShown = await fx.shows("Restart fx there\\?", 60);
    const picked = await fx.until("trace.launch_pick", 1, 60);
    check.result(`picker shows all ${SESSION_COUNT} sessions`, headerShown);
    check.result("folder question appears for the foreign session", questionShown);
    check.way("launch pick reached the target session", picked);

    const initialScreen = await fx.screen();
    check.result("bottom window shows session 19 down to session 0", initialScreen.includes("session 19") && initialScreen.includes("session 0"));

    const countWireFrames = async (): Promise<number> => {
      const { out } = await fx.box.run("grep -cF -- '[frame_commit] wire_frame' /box/run/trace 2>/dev/null || true");
      return Number(out.trim()) || 0;
    };
    const navStartBytes = Number((await fx.box.run("wc -c < /box/run/trace")).out.trim()) || 0;
    let frames = await countWireFrames();
    const pressAndWait = async (key: string): Promise<boolean> => {
      await fx.press(key);
      const advanced = await fx.box.waitFor(
        `n=$(grep -cF -- '[frame_commit] wire_frame' /box/run/trace 2>/dev/null || true); [ "\${n:-0}" -gt ${frames} ]`,
        60,
      );
      frames = await countWireFrames();
      return advanced;
    };

    const keys = ["Up", "Up", "Down", "Down", "Up"];
    let movedCount = 0;
    for (const key of keys) {
      if (await pressAndWait(key)) movedCount += 1;
    }
    const questionDropped = await fx.until("trace.picker_folder_question_dropped", 1, 30);
    let questionCleared = false;
    const clearDeadline = Date.now() + 5_000;
    while (questionDropped) {
      if (!(await fx.screen()).includes("Restart fx there?")) {
        questionCleared = true;
        break;
      }
      if (Date.now() >= clearDeadline) break;
      await Bun.sleep(50);
    }
    check.result("moving off the foreign session clears the folder question", questionCleared);
    check.way(`each of ${keys.length} navigation keys committed a frame`, movedCount === keys.length);

    const afterScreen = await fx.screen();
    const visibleIndices: number[] = [];
    for (const line of afterScreen.split("\n")) {
      const match = line.match(/^\s+session\s+(\d+)\s+/);
      if (match) visibleIndices.push(Number(match[1]));
    }
    const ordered = visibleIndices.length === 20 && visibleIndices.every((v, i) => i === 0 || v < visibleIndices[i - 1]!);
    check.result(`20 visible rows stay strictly ordered newest-first (saw ${visibleIndices.length})`, ordered);

    await fx.look();
    check.way("trace recorded launch_folder_question", fx.count("trace.launch_folder_question") >= 1);
    check.way("trace recorded launch_pick", fx.count("trace.launch_pick") >= 1);

    const navTrace = (await fx.box.run(`tail -c +${navStartBytes + 1} /box/run/trace | grep -F '[loop] slow_pass' || true`)).out;
    const slow = parseSlowComposition(navTrace);
    // Allow at most 1 isolated synchronous trace-file VFS stall under parallel
    // simulator disk activity; the quadratic regression triggers all 5/5 keys.
    check.way(
      `at most 1 slow_pass frame composition >= ${MAX_COMPOSITION_US} us (saw ${slow.count}/${keys.length}, max ${slow.maxCompUs} us)`,
      slow.count <= 1,
    );

    check.screens(await fx.screens(), [`Sessions ${SESSION_COUNT}`, "Restart fx there?", "session 0", "enter resume"]);
  },
};

export default [story];
