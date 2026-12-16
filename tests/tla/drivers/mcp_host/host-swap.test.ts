// HostSwap: the real fx shell in tmux with fixture stdio servers, along HostSwap.tla.
// A call the harness holds (the fixture's `hold` tool, which answers only once the harness
// writes a file) keeps the host it leased while `/mcp remove` and `/mcp add` swap hosts. The
// trace is the fixtures' own log (start, call_start, call_end, eof: one process each, by pid)
// merged in time order with what the harness did (the `/mcp` verbs). Checked against
// HostSwap.tla through HostSwapTrace.tla.
import { afterAll, expect, test } from "bun:test";
import { rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { targetHelpers } from "../lib/context";
import { outDir } from "../lib/tlc";
import { BUN, FIXTURE, fixture, merge, save, serverEvents, stdioServer, waitFor, writeProfile, type Fixture, type ServerEvent } from "./driver";
import { Shell } from "./shell";
import { checkTrace, type TraceRecord } from "./trace";

const TOOL = "mcp_s_hold";

// This file's own output folder, so that removing it cannot take the folder the other files of a run share
// (`artifacts`, made once when `lib/context` loads: a file that runs after this one still writes into it). It stays when
// FX_TLA_OUT names where output goes, and goes without it.
const swapOut = outDir("host-swap");
afterAll(() => {
  if (process.env.FX_TLA_OUT) return;
  rmSync(swapOut, { recursive: true, force: true });
});
const log = (f: Fixture, ev: string, name?: string) => serverEvents(f).filter((e) => e.ev === ev && (name === undefined || e.name === name));

/** The fixtures' log as records of HostSwapTrace.tla: the one call is operation 1. */
function swapRecords(events: ServerEvent[]): TraceRecord[] {
  const out: TraceRecord[] = [];
  for (const e of events) {
    const note = `${e.name} pid ${e.pid}`;
    if (e.ev === "start") out.push({ event: "start", at: e.t, note });
    else if (e.ev === "eof") out.push({ event: "exit", at: e.t, note });
    else if (e.ev === "call_start") out.push({ event: "acquire", data: { op: 1 }, at: e.t, note });
    else if (e.ev === "call_end") out.push({ event: "release", data: { op: 1 }, at: e.t, note });
  }
  return out;
}

async function finish(shell: Shell) {
  const records = merge(shell.records, swapRecords(serverEvents(shell.f)));
  const verdict = await checkTrace({ module: "HostSwap", records, constants: { ObsOps: [1], ObsMaxSwaps: 4 }, dir: join(shell.f.base, "trace") });
  save(join(shell.f.base, "verdict.json"), verdict);
  return verdict;
}

async function holdShell(name: string) {
  const f = fixture(swapOut, name);
  writeProfile(f, { s: stdioServer(f, "s", { FIXTURE_HOLD_TOOL: "1" }) });
  const { fakeGatewayToolCall, fakeGatewayFinalText } = await targetHelpers();
  const shell = new Shell(f, [
    fakeGatewayToolCall("open", "toolbox", { open: TOOL }),
    fakeGatewayToolCall("call", "toolbox", { run: TOOL, arguments: {} }),
    fakeGatewayFinalText("HOLD_TURN_DONE"),
  ]);
  // The shell loads its first host at the start.
  shell.records.push({ event: "swap", data: { to: "host" }, at: Date.now() });
  await shell.start({ FX_PERMISSION_MODE: "full-access" });
  return shell;
}

test("a call holds the old host through a swap: its server stays until the call ends, the server added meanwhile starts only after the old one exited (trace ACCEPTED)", async () => {
  const shell = await holdShell("hs-hold");
  const f = shell.f;
  try {
    // A launch starts no server: the prompt does.
    await shell.tui.sendText("Run the hold tool.");
    await waitFor("s started", () => log(f, "start", "s")[0], 20_000);
    const called = await waitFor("the call started", () => log(f, "call_start", "s")[0], 30_000);
    // The last server goes while the call holds the host it leased: the shell swaps to no host.
    await shell.type("/mcp remove s", { event: "swap", data: { to: "none" } });
    await shell.tui.waitForText("Removed s", 15_000);
    // A server added now needs a new host, which waits for the retired host's server to be gone.
    const env = Object.entries({ FIXTURE_NAME: "t", FIXTURE_LOG: f.serverLog, FIXTURE_CONTROL: f.control }).map(([k, v]) => `--env ${k}=${v}`).join(" ");
    await shell.type(`/mcp add ${env} t -- ${BUN} ${FIXTURE}`, { event: "swap", data: { to: "host" } });
    await shell.tui.waitForText("Added t", 15_000);
    // Held: nothing stops the old server, and the new one does not start beside it.
    await Bun.sleep(2_000);
    expect(log(f, "eof")).toEqual([]);
    expect(log(f, "start", "t")).toEqual([]);
    expect(log(f, "call_end")).toEqual([]);
    writeFileSync(join(f.control, "release"), "go\n");
    const [answered] = await waitFor("the call ended", () => (log(f, "call_end", "s").length ? log(f, "call_end", "s") : null), 10_000);
    const [exited] = await waitFor("the old server exited", () => (log(f, "eof", "s").length ? log(f, "eof", "s") : null), 15_000);
    const [replacement] = await waitFor("the new server started", () => (log(f, "start", "t").length ? log(f, "start", "t") : null), 20_000);
    await shell.tui.waitForText("HOLD_TURN_DONE", 20_000);
    save(join(f.base, "swap-hold.json"), { called: called.t, ended: answered!.t, exited: exited!.t, replacement: replacement!.t });
    // The model got the held call's own result, and the old server went only after the lease ended.
    const asked = JSON.stringify((shell.gateway as unknown as { requests: unknown[] }).requests);
    expect(asked).toContain("HOLD_DONE s");
    expect(exited!.t).toBeGreaterThanOrEqual(answered!.t);
    expect(replacement!.t).toBeGreaterThanOrEqual(exited!.t);
    expect(log(f, "start", "s").length).toBe(1);
    const verdict = await finish(shell);
    expect(verdict.verdict).toBe("ACCEPTED");
  } finally { await shell.stop(); }
}, 180_000);

test("a swap with no lease held stops the old host's server at once (trace ACCEPTED)", async () => {
  const f = fixture(swapOut, "hs-idle");
  writeProfile(f, { s: stdioServer(f, "s") });
  const shell = new Shell(f);
  shell.records.push({ event: "swap", data: { to: "host" }, at: Date.now() });
  try {
    await shell.start();
    // A launch starts no server: the first prompt does. HostSwap.tla has no step for it.
    await shell.tui.sendText("Say hello.");
    await waitFor("s started", () => log(f, "start", "s")[0], 20_000);
    await waitFor("s listed", () => log(f, "listed", "s")[0], 20_000);
    await shell.type("/mcp remove s", { event: "swap", data: { to: "none" } });
    await shell.tui.waitForText("Removed s", 15_000);
    const [exited] = await waitFor("s exited", () => (log(f, "eof", "s").length ? log(f, "eof", "s") : null), 10_000);
    expect(log(f, "sigterm")).toEqual([]);
    expect(exited).toBeDefined();
    const verdict = await finish(shell);
    expect(verdict.verdict).toBe("ACCEPTED");
  } finally { await shell.stop(); }
}, 150_000);
