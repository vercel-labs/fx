// Checks driver.ts against a spec-compliant fx acp. sh-fx.md says that after
// session/new fx sends idle after its response, so --model rules must accept
// a server that does. Also checks that --only with no matching plan fails.
//
//   bun test ./tests/tla/drivers/acp/session_state/driver.test.ts

import { expect, test } from "bun:test";
import { chmodSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const driver = join(import.meta.dir, "driver.ts");

/// A fake fx acp that answers each request and, after session/new, sends the
/// idle state 50 ms after the response, as sh-fx.md says it does.
const MOCK_FX = [
  "#!/bin/sh",
  "# A spec-compliant fx acp for driver.test.ts: idle comes after the session/new response.",
  "while IFS= read -r line; do",
  "  id=$(printf '%s\\n' \"$line\" | sed -n 's/.*\"id\":\\([0-9]*\\).*/\\1/p')",
  "  case \"$line\" in",
  "    *'\"method\":\"initialize\"'*)",
  "      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":{\"protocolVersion\":1,\"agentCapabilities\":{\"_meta\":{\"sh.fx/sessionState\":{},\"sh.fx/listChanges\":{}}}}}\\n' \"$id\" ;;",
  "    *'\"method\":\"session/new\"'*)",
  "      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":{\"sessionId\":\"sess_1\"}}\\n' \"$id\"",
  "      sleep 0.05",
  "      printf '{\"jsonrpc\":\"2.0\",\"method\":\"_sh.fx/session/state_update\",\"params\":{\"sessionId\":\"sess_1\",\"update\":{\"state\":\"idle\"}}}\\n'",
  "      ;;",
  "    *'\"method\":\"session/prompt\"'*)",
  "      printf '{\"jsonrpc\":\"2.0\",\"method\":\"_sh.fx/session/state_update\",\"params\":{\"sessionId\":\"sess_1\",\"update\":{\"state\":\"running\"}}}\\n'",
  "      printf '{\"jsonrpc\":\"2.0\",\"method\":\"_sh.fx/session/list_changed\",\"params\":{\"cwd\":\"/tmp\"}}\\n'",
  "      curl -fsS -X POST \"$FX_GATEWAY_CHAT_URL\" -d '{}' > /dev/null",
  "      printf '{\"jsonrpc\":\"2.0\",\"method\":\"_sh.fx/session/state_update\",\"params\":{\"sessionId\":\"sess_1\",\"update\":{\"state\":\"idle\",\"stopReason\":\"end_turn\"}}}\\n'",
  "      printf '{\"jsonrpc\":\"2.0\",\"method\":\"_sh.fx/session/list_changed\",\"params\":{\"cwd\":\"/tmp\"}}\\n'",
  "      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":{\"stopReason\":\"end_turn\"}}\\n' \"$id\" ;;",
  "    *'\"method\":\"session/close\"'*)",
  "      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":{}}\\n' \"$id\" ;;",
  "    *'\"method\":\"session/status\"'*)",
  "      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":{\"status\":\"saved\"}}\\n' \"$id\" ;;",
  "    *'\"method\":\"session/list\"'*)",
  "      printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":{\"sessions\":[{\"sessionId\":\"sess_1\"}]}}\\n' \"$id\" ;;",
  "  esac",
  "done",
  "",
].join("\n");

function mockFx(): { dir: string; bin: string } {
  const dir = mkdtempSync(join(tmpdir(), "fx-session-state-driver-"));
  const bin = join(dir, "spec-fx.sh");
  writeFileSync(bin, MOCK_FX);
  chmodSync(bin, 0o755);
  return { dir, bin };
}

async function runDriver(args: string[], fxBin: string): Promise<{ exit: number; output: string }> {
  const proc = Bun.spawn(["bun", driver, ...args], {
    env: { ...process.env, FX_BIN: fxBin, FX_SOUND: "0" },
    stdout: "pipe",
    stderr: "pipe",
  });
  const [stdout, stderr] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text()]);
  return { exit: await proc.exited, output: stdout + stderr };
}

test("driver.ts --model rules does not reject a server that sends idle after its session/new response", async () => {
  const mock = mockFx();
  try {
    const run = await runDriver(["--model", "rules", "--only", "d3-close-then-status"], mock.bin);
    expect(run.output).not.toContain("first divergence at step 2");
  } finally {
    rmSync(mock.dir, { recursive: true, force: true });
  }
}, 180_000);

test("driver.ts --only with no plan that matches fails", async () => {
  const mock = mockFx();
  try {
    const run = await runDriver(["--only", "no-such-plan"], mock.bin);
    expect(run.exit).not.toBe(0);
    expect(run.output).toContain("matches no plan");
  } finally {
    rmSync(mock.dir, { recursive: true, force: true });
  }
}, 180_000);
