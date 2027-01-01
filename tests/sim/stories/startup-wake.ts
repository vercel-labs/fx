import type { Story } from "../run";

const MAX_WAKE_LATENCY_MS = 100;
// Linux QEMU icount runs ~40x slower and a 256 MiB ext4 image caps at 16,384 inodes.
const IS_MAC = process.platform === "darwin";
const DIRS = IS_MAC ? 2_500 : 200;
const FILES_PER_DIR = IS_MAC ? 5 : 10;
const EXPECTED_FILES = DIRS * FILES_PER_DIR;

function traceTimestamp(trace: string, pattern: RegExp): number | null {
  for (const line of trace.split("\n")) {
    if (!pattern.test(line)) continue;
    const match = /^(\d+)\s/.exec(line);
    if (match) return Number(match[1]);
  }
  return null;
}

// Deferred startup credential wake is covered by the macOS E2E test; the
// simulator forces FX_DISABLE_KEYCHAIN=1 in tests/sim/fx.ts.
export default [
  {
    name: "WAKE-1: initial file index load wakes the idle loop without waiting for the poll timeout",
    setup: { diskMb: IS_MAC ? 512 : 256, env: { FX_TRACE_SCOPES: "auth,core,loop,workspace" } },
    times: 5,
    async run(fx, check) {
      const seedCmd = `bun -e 'const fs=require("node:fs");for(let d=0;d<${DIRS};d++){const p="/data/ws/d"+d;fs.mkdirSync(p,{recursive:true});for(let f=0;f<${FILES_PER_DIR};f++)fs.closeSync(fs.openSync(p+"/f"+f+".txt","w"));}'`;
      const seeded = await fx.box.run(seedCmd);
      if (seeded.code !== 0) {
        throw new Error(`failed to populate workspace (code ${seeded.code}): ${seeded.out}`);
      }
      await fx.open();
      const adopted = await fx.box.waitFor(
        "grep -q 'file index generation adopted generation=1' /box/run/trace",
        30,
      );
      const trace = await fx.box.read("/box/run/trace");
      const promptReady = await fx.shows("❯|>|┃", 10);
      const screen = await fx.screen();
      const drawn = await fx.screens();
      const readyAt = traceTimestamp(trace, /file index generation ready generation=1\b/);
      const joinedAt = traceTimestamp(trace, /file index generation joined generation=1\b/);
      const countMatch = /file index generation adopted generation=1\s+count=(\d+)\b/.exec(trace);
      const adoptedCount = countMatch ? Number(countMatch[1]) : null;
      const deltaMs = readyAt !== null && joinedAt !== null ? joinedAt - readyAt : null;

      check.result(
        `initial file index generation adopted ${adoptedCount ?? "missing"} entries (expected >= ${EXPECTED_FILES})`,
        adopted && adoptedCount !== null && adoptedCount >= EXPECTED_FILES && deltaMs !== null,
      );
      check.result(
        "the TUI prompt remains ready after index adoption",
        promptReady && !screen.includes("FX ENDED"),
      );
      check.way(
        `file index joined ${deltaMs ?? "missing"} ms after ready (limit < ${MAX_WAKE_LATENCY_MS} ms)`,
        deltaMs !== null && deltaMs < MAX_WAKE_LATENCY_MS,
      );
      check.screens(drawn, ["Run /help for commands", "full access"]);
    },
  },
] satisfies Story[];
