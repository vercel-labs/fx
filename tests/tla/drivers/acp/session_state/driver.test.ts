// Checks driver.ts against a spec-compliant fx acp. sh-fx.md says that after
// session/new fx sends idle after its response, so --model rules must accept
// a server that does. Also checks that --only refuses a bare, empty, or flag
// value and an invalid pattern, that --only with no matching plan writes no
// report, and that the wait after session/new ends on this session's idle, not
// on another session's.
//
//   bun test ./tests/tla/drivers/acp/session_state/driver.test.ts

import { expect, test } from "bun:test";
import { chmodSync, existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { loggingStub } from "../../lib/refusal";
import { ONLY_REFUSALS, acpReports, runRefusal } from "../refusal";

const driver = join(import.meta.dir, "driver.ts");

type MockOptions = { foreignIdle?: boolean };

/// A fake fx acp. After session/new it answers, then 50 ms later sends the idle
/// state for its session, as sh-fx.md says it does. With foreignIdle it first
/// sends an idle for another session, and its own idle 100 ms after that. It
/// sends no list change: d3's client lists nothing until its last step, and
/// sh-fx.md sends a list change only to a client that listed the folder.
function mockScript({ foreignIdle = false }: MockOptions = {}): string {
  const foreign = foreignIdle
    ? String.raw`      printf '{"jsonrpc":"2.0","method":"_sh.fx/session/state_update","params":{"sessionId":"sess_other","update":{"state":"idle"}}}\n'
      sleep 0.1`
    : "";
  return String.raw`#!/bin/sh
# A spec-compliant fx acp for driver.test.ts: idle comes after the session/new response.
while IFS= read -r line; do
  id=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1,"agentCapabilities":{"_meta":{"sh.fx/sessionState":{},"sh.fx/listChanges":{}}}}}\n' "$id" ;;
    *'"method":"session/new"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"sess_1"}}\n' "$id"
      sleep 0.05
${foreign}
      printf '{"jsonrpc":"2.0","method":"_sh.fx/session/state_update","params":{"sessionId":"sess_1","update":{"state":"idle"}}}\n'
      ;;
    *'"method":"session/prompt"'*)
      printf '{"jsonrpc":"2.0","method":"_sh.fx/session/state_update","params":{"sessionId":"sess_1","update":{"state":"running"}}}\n'
      curl -fsS -X POST "$FX_GATEWAY_CHAT_URL" -d '{}' > /dev/null
      printf '{"jsonrpc":"2.0","method":"_sh.fx/session/state_update","params":{"sessionId":"sess_1","update":{"state":"idle","stopReason":"end_turn"}}}\n'
      printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\n' "$id" ;;
    *'"method":"session/close"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{}}\n' "$id" ;;
    *'"method":"session/status"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"status":"saved"}}\n' "$id" ;;
    *'"method":"session/list"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"sessions":[{"sessionId":"sess_1"}]}}\n' "$id" ;;
  esac
done
`;
}

/// A scratch folder with the fake fx acp and an output folder for the driver.
function scratch(options: MockOptions = {}): { root: string; bin: string; out: string; log: string } {
  const root = mkdtempSync(join(tmpdir(), "fx-session-state-driver-"));
  const bin = join(root, "spec-fx.sh");
  writeFileSync(bin, mockScript(options));
  chmodSync(bin, 0o755);
  return { root, bin, out: join(root, "out"), log: join(root, "driver.log") };
}

async function runDriver(args: string[], fxBin: string, out: string): Promise<{ exit: number; output: string }> {
  const proc = Bun.spawn(["bun", driver, ...args], {
    env: { ...process.env, FX_BIN: fxBin, FX_SOUND: "0", FX_TLA_CASE: "driver", FX_TLA_OUT: out },
    stdout: "pipe",
    stderr: "pipe",
  });
  const [stdout, stderr] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text()]);
  return { exit: await proc.exited, output: stdout + stderr };
}

/// The `states` count the driver recorded at its first sync, after session/new.
/// sync counts every state_update that has arrived, so 2 means the wait ended
/// on this session's idle, and 1 means it ended on the other session's idle.
function statesAtFirstSync(out: string): number {
  const report = readdirSync(out).find((name) => name.startsWith("fx-tla-acp-session-state-rules-"));
  if (!report) throw new Error(`no rules report under ${out}`);
  const observed = JSON.parse(readFileSync(join(out, report, "traces", "d3-close-then-status", "observations.json"), "utf8"));
  return observed.find((observation: { act: string }) => observation.act === "sync").states;
}

test("driver.ts --model rules accepts a server that sends idle after its session/new response", async () => {
  const s = scratch();
  try {
    const run = await runDriver(["--model", "rules", "--only", "d3-close-then-status"], s.bin, s.out);
    expect(run.output).toContain("d3-close-then-status: ACCEPTED");
    expect(run.exit).toBe(0);
  } finally {
    rmSync(s.root, { recursive: true, force: true });
  }
}, 180_000);

test("driver.ts --only with no plan that matches fails and writes no report", async () => {
  const s = scratch();
  try {
    const { bin, started } = loggingStub(s.root);
    const run = await runDriver(["--only", "no-such-plan"], bin, s.out);
    expect(run.exit).not.toBe(0);
    expect(run.output).toContain("matches no plan");
    expect(acpReports(s.out)).toEqual([]);
    expect(existsSync(started)).toBe(false);
  } finally {
    rmSync(s.root, { recursive: true, force: true });
  }
}, 180_000);

for (const [name, args, message] of ONLY_REFUSALS) {
  test(`driver.ts refuses ${name} before it writes a report`, async () => {
    const s = scratch();
    try {
      const { bin, started } = loggingStub(s.root);
      const run = await runRefusal(driver, args, { FX_BIN: bin, FX_TLA_OUT: s.out }, s.log);
      expect(run.exit).not.toBeNull();
      expect(run.exit).not.toBe(0);
      expect(run.output).toContain(message);
      expect(acpReports(s.out)).toEqual([]);
      expect(existsSync(started)).toBe(false);
    } finally {
      rmSync(s.root, { recursive: true, force: true });
    }
  }, 120_000);
}

test("driver.ts --model rules waits for this session's idle, not another session's", async () => {
  const s = scratch({ foreignIdle: true });
  try {
    await runDriver(["--model", "rules", "--only", "d3-close-then-status"], s.bin, s.out);
    expect(statesAtFirstSync(s.out)).toBe(2);
  } finally {
    rmSync(s.root, { recursive: true, force: true });
  }
}, 180_000);
