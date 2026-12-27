import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, readlinkSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, fxChildEnv, runFx } from "../evals/eval-helpers";
import { contentText } from "./conditional-guidance-oracle";
import { bunSpawnFx } from "./fx-spawn";
import { LineQueue } from "./line-queue";
import { processAlive } from "./process-alive";
import { expectedBuild, fakeGatewayFinalText, fakeGatewaySse, fakeGatewayToolCall, processRuns, psStateRuns, startDynamicFakeGateway, startFakeGateway, TmuxSession, tmuxAvailable, answeredToolRun } from "./tmux-helpers";

// Sessions share a stdio MCP server through one owner process: one copy per
// launch config, one owner per profile, and a project server per repo.

const MODEL = "openai/gpt-5";
const TOOL_NAME = "mcp_fixture_echo";
const FIXTURE = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
const LISTED_FIXTURE = join(import.meta.dirname, "fixtures", "mcp-listed-tools-stdio.mjs");
const OWNER_MARK = "--fx-internal-mcp-owner";
const CALL_TIMEOUT_MS = 75_000;

type Gateway = ReturnType<typeof startFakeGateway>;
type Root = {
  root: string;
  home: string;
  workspace: string;
  /** The profile folder the owner's socket lives under. */
  fxHome: string;
  profile: string;
  wire: string;
  pid: string;
  callStarted: string;
  callRelease: string;
};

type WireEntry = { pid: number; message: { method?: string; params?: { _meta?: Record<string, unknown> } } };

let cleanupRoot: string | null = null;
let cleanupHomes: Array<{ home: string; listLogPath: string; tracePath: string }> = [];
let admissionCleanupPids = new Set<number>();
let gateways: Gateway[] = [];
let cleanupPids = new Set<number>();
let tuis: TmuxSession[] = [];

function killPidBestEffort(pid: number): void {
  if (!Number.isSafeInteger(pid) || pid <= 0 || !processAlive(pid)) return;
  try {
    process.kill(pid, "SIGKILL");
  } catch {
    // Process exited between the liveness check and signal delivery.
  }
}

function ownerPidsFromTrace(tracePath: string): number[] {
  if (!existsSync(tracePath)) return [];
  return [...readFileSync(tracePath, "utf8").matchAll(/\[mcp-owner\] owner started pid=(\d+)/g)]
    .map((match) => Number(match[1]))
    .filter((pid) => Number.isSafeInteger(pid) && pid > 0);
}

afterEach(async () => {
  for (const tui of tuis) await tui.kill();
  tuis = [];
  for (const pid of cleanupPids) if (processRuns(pid)) process.kill(pid, "SIGKILL");
  cleanupPids = new Set();
  const activeHomes = cleanupHomes.splice(0);
  for (const entry of activeHomes) {
    try {
      for (const pid of ownerPidsFromTrace(entry.tracePath)) admissionCleanupPids.add(pid);
    } catch {
      // Ignore transient trace read failures so remaining cleanup still runs.
    }
    if (existsSync(entry.listLogPath)) {
      try {
        for (const line of readFileSync(entry.listLogPath, "utf8").split("\n").filter(Boolean)) {
          try {
            const pid = (JSON.parse(line) as { pid?: number }).pid;
            if (typeof pid === "number") admissionCleanupPids.add(pid);
          } catch {
            // Skip malformed or partial JSONL lines so cleanup continues.
          }
        }
      } catch {
        // Ignore transient list-log read failures so remaining cleanup still runs.
      }
    }
  }
  const killedAdmissionPids = [...admissionCleanupPids].filter((pid) => Number.isSafeInteger(pid) && pid > 0);
  for (const pid of killedAdmissionPids) killPidBestEffort(pid);
  admissionCleanupPids = new Set();
  if (killedAdmissionPids.length > 0) {
    const deadline = Date.now() + 2_000;
    while (Date.now() < deadline && killedAdmissionPids.some((pid) => processAlive(pid))) {
      await Bun.sleep(20);
    }
  }
  for (const gateway of gateways) gateway.stop();
  gateways = [];
  if (cleanupRoot) rmSync(cleanupRoot, { recursive: true, force: true });
  cleanupRoot = null;
  for (const entry of activeHomes) cleanupIsolatedTestHome(entry.home);
});

/**
 * A root with its own profile. The folder sits under `/tmp` so the owner's
 * socket path stays inside a Unix address's limit on macOS too.
 */
function createRoot(
  label: string,
  options: {
    shared?: boolean;
    callDelayMs?: number;
    /** Holds each tools/call until `root.callRelease` exists and logs each arrival PID to `root.callStarted`. */
    holdCalls?: boolean;
    mode?: string;
    profileServer?: boolean;
    listReply?: string;
    /** How late the server answers its first request, so a start takes that long. */
    discoverDelayMs?: number;
    /** A second server, `local`, with `shared: false`, which runs in each session. */
    localServer?: boolean;
  } = {},
): Root {
  const root = mkdtempSync(join("/tmp", `fxs-${label}-`));
  cleanupRoot = root;
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const fxHome = join(home, ".fx");
  const profile = join(fxHome, "mcp.json");
  const wire = join(root, "mcp-wire.jsonl");
  const pid = join(root, "mcp.pid");
  const callStarted = join(root, "call-started.log");
  const callRelease = join(root, "call-release");
  mkdirSync(fxHome, { recursive: true, mode: 0o700 });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(fxHome, "settings.json"), "{}");
  if (options.profileServer !== false) {
    writeFileSync(
      profile,
      JSON.stringify({
        mcp: {
          fixture: {
            command: process.execPath,
            args: [FIXTURE],
            enabled: true,
            // Only an opt-out is written; true is the default.
            ...(options.shared === false ? { shared: false } : {}),
            environment: {
              FX_MCP_WIRE_LOG: wire,
              FX_MCP_PID_PATH: pid,
              FX_MCP_CALL_DELAY_MS: String(options.callDelayMs ?? 0),
              ...(options.holdCalls ? { FX_MCP_CALL_STARTED_PATH: callStarted, FX_MCP_CALL_RELEASE_PATH: callRelease } : {}),
              FX_MCP_MODE: options.mode ?? "normal",
              // The raw `"result":{...}` the server lists its tools with, when a test gives one.
              ...(options.listReply === undefined ? {} : { FX_MCP_LIST_REPLY: options.listReply }),
              ...(options.discoverDelayMs === undefined ? {} : { FX_MCP_DISCOVER_DELAY_MS: String(options.discoverDelayMs) }),
            },
          },
          ...(options.localServer
            ? {
              local: {
                command: process.execPath,
                args: [FIXTURE],
                enabled: true,
                shared: false,
                environment: { FX_MCP_WIRE_LOG: join(root, "local-wire.jsonl"), FX_MCP_PID_PATH: join(root, "local.pid") },
              },
            }
            : {}),
        },
      }),
    );
  }
  return { root, home, workspace, fxHome, profile, wire, pid, callStarted, callRelease };
}

/** A terminal session on the root's profile, its `/mcp` list open. */
async function openMcpList(root: Root, gateway: Gateway, extraEnv: Record<string, string> = {}) {
  const tui = await TmuxSession.create({
    isolated: true,
    cwd: root.workspace,
    width: 140,
    height: 40,
    startupWaitMs: 200,
    env: { ...envFor(root, gateway), ...extraEnv },
  });
  tuis.push(tui);
  await tui.waitForComposer(15_000);
  await tui.sendText("/mcp");
  return tui;
}

/** A gateway that only lists the model: a terminal session that sends no prompt. */
function idleGateway(): Gateway {
  const gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
  gateways.push(gateway);
  return gateway;
}

/**
 * The owner's lock or socket file name for a test build, as `names` in
 * src/core/mcp_host/owner.zig makes it: the first 5 bytes of SHA-256 over the
 * wire version and the build, each after its length as 4 little-endian bytes.
 */
function ownerFileName(build: string, ending: "lock" | "sock"): string {
  const wireSource = readFileSync(join(import.meta.dirname, "..", "..", "src", "core", "mcp_host", "owner_wire.zig"), "utf8");
  const wireVersion = /pub const version: u32 = (\d+);/.exec(wireSource)?.[1];
  if (!wireVersion) throw new Error("owner_wire.zig names no wire version");
  const hash = createHash("sha256");
  for (const part of [wireVersion, build]) {
    const length = Buffer.alloc(4);
    length.writeUInt32LE(Buffer.byteLength(part));
    hash.update(length);
    hash.update(part);
  }
  return `mcp-owner-${hash.digest("hex").slice(0, 10)}.${ending}`;
}

/** Messages that start a server: its first request, in either protocol. */
function serverStarts(path: string): WireEntry[] {
  return readWire(path).filter((entry) => entry.message.method === "server/discover" || entry.message.method === "initialize");
}

function gatewayFor(finalText: string): Gateway {
  const gateway = startFakeGateway([
    fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
    fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "shared" } }),
    fakeGatewayFinalText(finalText),
  ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
  gateways.push(gateway);
  return gateway;
}

function envFor(root: Root, gateway: Gateway) {
  return {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-mcp-shared-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_AUTO_UPGRADE: "0",
    FX_PERMISSION_MODE: "auto",
    FX_DISABLE_KEYCHAIN: "1",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: MODEL,
  };
}

function ask(root: Root, gateway: Gateway, prompt: string, cwd = root.workspace, timeoutMs = CALL_TIMEOUT_MS) {
  return runFx(["ask", "--json", "--auto", "--no-save", prompt], {
    cwd,
    env: envFor(root, gateway),
    timeoutMs,
  });
}

function readWire(path: string): WireEntry[] {
  if (!existsSync(path)) return [];
  return readFileSync(path, "utf8")
    .trim()
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line) as WireEntry);
}

function serverPids(path: string): number[] {
  // Every message a server logs names its process, so a list or a call shows
  // which server ran it.
  return [...new Set(readWire(path).map((entry) => entry.pid))];
}

function toolCalls(path: string): WireEntry[] {
  return readWire(path).filter((entry) => entry.message.method === "tools/call");
}

function startedCallPids(path: string): number[] {
  if (!existsSync(path)) return [];
  return readFileSync(path, "utf8")
    .trim()
    .split("\n")
    .filter(Boolean)
    .map((line) => Number(line));
}

/** The text fx sent the model as one tool call's result. */
function toolResultText(body: string, callId: string): string {
  const prompt = (JSON.parse(body) as { prompt: Array<{ content?: unknown }> }).prompt;
  const part = prompt
    .flatMap((message) => (Array.isArray(message.content) ? message.content : []) as Array<Record<string, unknown>>)
    .find((item) => item.type === "tool-result" && item.toolCallId === callId);
  if (!part) throw new Error(`missing the tool result for ${callId}`);
  return contentText(part.output);
}

async function waitFor(label: string, predicate: () => boolean, timeoutMs = 20_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (predicate()) return;
    // Polls the state the predicate reads, bounded by the deadline.
    await Bun.sleep(25);
  }
  throw new Error(`timed out waiting for ${label}`);
}

/**
 * Whether a `ps` line is the owner of `fxHome`. The owner runs as
 * `fx --fx-internal-mcp-owner <fx_home>` and takes no later argument, so its line
 * ends with the flag and the whole path, which can hold spaces.
 */
function isOwnerLineFor(line: string, fxHome: string): boolean {
  return line.trimEnd().endsWith(` ${OWNER_MARK} ${fxHome}`);
}

/** Every owner process for `fxHome`, by its arguments. */
function ownerPids(fxHome: string): number[] {
  const listed = answeredToolRun(Bun.spawnSync(["ps", "-ww", "-eo", "pid,stat,args"], { timeout: 10_000 }), "ps -ww -eo pid,stat,args").stdout.toString();
  const found: number[] = [];
  for (const line of listed.split("\n")) {
    if (!isOwnerLineFor(line, fxHome)) continue;
    const [pidText, stat] = line.trim().split(/\s+/);
    const pid = Number(pidText);
    if (!Number.isInteger(pid) || pid <= 0) continue;
    if (!psStateRuns(stat)) continue;
    found.push(pid);
  }
  return found;
}

/**
 * Waits for a cold-start owner race to settle to one live owner. Bounded
 * strictly inside the test's active slow-call window so a second owner that
 * actually stays alive still returns length 2 and fails the assertion.
 */
async function waitForSingleOwner(listOwners: () => number[], timeoutMs = 1_000): Promise<number[]> {
  let owners = listOwners();
  const deadline = Date.now() + timeoutMs;
  while (owners.length !== 1 && Date.now() < deadline) {
    // Polls the losing owner's exit, bounded by the active-call window.
    await Bun.sleep(25);
    owners = listOwners();
  }
  return owners;
}

/** Collects every owner seen while `poll` runs, so an owner that exits counts too. */
function watchOwners(fxHome: string) {
  const seen = new Set<number>();
  const poll = setInterval(() => {
    for (const pid of ownerPids(fxHome)) seen.add(pid);
  }, 50);
  return {
    stop: () => {
      clearInterval(poll);
      for (const pid of ownerPids(fxHome)) seen.add(pid);
      return [...seen];
    },
  };
}

function parentOf(pid: number): number {
  const out = answeredToolRun(Bun.spawnSync(["ps", "-o", "ppid=", "-p", String(pid)], { timeout: 10_000 }), `ps -o ppid= -p ${pid}`).stdout.toString().trim();
  return Number(out);
}

async function expectExited(pids: Iterable<number>, timeoutMs = 5_000) {
  const unique = [...new Set(pids)].filter((pid) => pid > 0);
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (unique.every((pid) => !processRuns(pid))) return;
    // Polls each process's exit, bounded by the deadline.
    await Bun.sleep(25);
  }
  throw new Error(`processes did not exit: ${unique.filter(processRuns).join(", ")}`);
}

test("an owner line counts only for its own exact fx home", () => {
  const home = "/tmp/fx-mcp-shared-abc/.fx";
  expect(isOwnerLineFor(`  101 S    /x/fx ${OWNER_MARK} ${home}`, home)).toBe(true);
  expect(isOwnerLineFor(`  101 S    /x/fx ${OWNER_MARK} ${home}  `, home)).toBe(true);
  // A sibling home that starts with the same path is another owner.
  expect(isOwnerLineFor(`  102 S    /x/fx ${OWNER_MARK} ${home}2`, home)).toBe(false);
  expect(isOwnerLineFor(`  103 S    /x/fx ${OWNER_MARK} ${home} 2`, home)).toBe(false);
  // Both strings in another order, or the home with no owner flag, is not an owner.
  expect(isOwnerLineFor(`  104 S    /x/fx --cwd ${home} ${OWNER_MARK} /other/.fx`, home)).toBe(false);
  expect(isOwnerLineFor(`  105 S    /x/fx ask --fx-home ${home}`, home)).toBe(false);
});

test("waitForSingleOwner lets a losing cold-start owner exit and still exposes two live owners", async () => {
  let polls = 0;
  const settled = await waitForSingleOwner(() => (++polls < 3 ? [101, 102] : [101]), 500);
  expect(settled).toEqual([101]);

  const stuck = await waitForSingleOwner(() => [101, 102], 60);
  expect(stuck).toEqual([101, 102]);
});

describe("shared MCP servers", () => {
  test("two fx processes share one stdio server", async () => {
    // Hold each tools/call in flight until live owner and server checks finish,
    // so both calls overlap deterministically and the serving owner stays up.
    const root = createRoot("pair", { holdCalls: true });
    const owners = watchOwners(root.fxHome);
    const first = ask(root, gatewayFor("PAIR_FIRST_DONE"), "Call the shared MCP tool.");
    const second = ask(root, gatewayFor("PAIR_SECOND_DONE"), "Call the shared MCP tool too.");
    let serverPid = 0;
    let runningOwners: number[] = [];
    try {
      // One server is up for both sessions, run by one owner. Two fx runs that
      // start at the same moment may each spawn an owner before the winner
      // listens; wait until both calls are held on the server and any losing
      // owner has finished exiting (while both calls remain held, so two live
      // serving owners still stay up and fail).
      await waitFor("both calls held on the server", () => startedCallPids(root.callStarted).length >= 2);
      const servers = [...new Set(startedCallPids(root.callStarted))];
      for (const pid of servers) cleanupPids.add(pid);
      expect(servers).toHaveLength(1);
      serverPid = servers[0]!;
      runningOwners = await waitForSingleOwner(() => ownerPids(root.fxHome), 1_000);
      for (const pid of runningOwners) cleanupPids.add(pid);
      expect(runningOwners).toHaveLength(1);
      expect(parentOf(serverPid)).toBe(runningOwners[0]!);
    } finally {
      writeFileSync(root.callRelease, "release\n");
    }

    const [one, two] = await Promise.all([first, second]);
    const seenOwners = owners.stop();
    expect(one.code, one.stderr || one.stdout).toBe(0);
    expect(two.code, two.stderr || two.stdout).toBe(0);
    expect(JSON.parse(one.stdout).output).toContain("PAIR_FIRST_DONE");
    expect(JSON.parse(two.stdout).output).toContain("PAIR_SECOND_DONE");
    const calls = toolCalls(root.wire);
    expect(calls).toHaveLength(2);
    // Both sessions' calls ran on the one server.
    expect(new Set(calls.map((call) => call.pid)).size).toBe(1);
    // One owner served both sessions. Two fx runs that start at the same
    // moment may each start an owner, and the one that finds the lock taken
    // exits at once: that is the startup race working, so the owner seen
    // serving is the one asserted, and every owner seen exits below.
    expect(seenOwners).toContain(runningOwners[0]!);
    expect(runningOwners).toHaveLength(1);
    // The server runs under the owner, and hears the same client a session's
    // own copy sends: fx, with its app version. The 2026 first
    // request carries it in its metadata; `initialize` is the legacy fallback.
    const { version } = expectedBuild();
    const discover = readWire(root.wire).find((entry) => entry.message.method === "server/discover");
    expect(discover?.message.params?._meta?.["io.modelcontextprotocol/clientInfo"]).toEqual({ name: "fx", version });

    // Both sessions are gone: the server stops and the owner exits.
    await expectExited([serverPid!, ...seenOwners]);
  }, 120_000);

  test("a tool the host's reading refuses takes no name through the owner: the good tool of that name reaches the model and the server", async () => {
    // The first `a` has an `inputSchema` of `{}`, which the engine of the owner keeps and the host's reading refuses.
    const meaningless = '{"name":"a","description":"the meaningless one","inputSchema":{}}';
    const good = '{"name":"a","description":"the good one","inputSchema":{"type":"object"}}';
    const root = createRoot("same-name", { callDelayMs: 2_000, listReply: `"result":{"resultType":"complete","tools":[${meaningless},${good}]}` });
    const gateway = startFakeGateway([
      fakeGatewayToolCall("select_a", "toolbox", { open: "mcp_fixture_a" }),
      fakeGatewayToolCall("call_a", "toolbox", { run: "mcp_fixture_a", arguments: {} }),
      fakeGatewayFinalText("SAME_NAME_DONE"),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    gateways.push(gateway);
    const owners = watchOwners(root.fxHome);
    const asked = ask(root, gateway, "Call tool a.");
    await waitFor("the server", () => serverPids(root.wire).length >= 1);
    const [serverPid] = serverPids(root.wire);
    cleanupPids.add(serverPid!);
    // The server runs under the owner, so the session read the list the owner sent.
    const runningOwners = ownerPids(root.fxHome);
    expect(runningOwners).toHaveLength(1);
    expect(parentOf(serverPid!)).toBe(runningOwners[0]!);

    const result = await asked;
    const seenOwners = owners.stop();
    expect(result.code, result.stderr || result.stdout).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("SAME_NAME_DONE");
    // The model was shown the good tool and got its result.
    expect(gateway.requests[1]?.body ?? "").toContain("the good one");
    expect(gateway.requests[1]?.body ?? "").not.toContain("the meaningless one");
    expect(toolResultText(gateway.requests[2]?.body ?? "", "call_a")).toContain("MODERN_MCP_TOOL_RESULT");
    // The server got the model's call, by the name `a`.
    expect(toolCalls(root.wire).map((entry) => (entry.message as { params?: { name?: string } }).params?.name)).toEqual(["a"]);
    await expectExited([serverPid!, ...seenOwners]);
  }, 120_000);

  test("a tool the host's reading refuses takes no name in the session's own engine too: shared false still gives the model the good tool", async () => {
    const meaningless = '{"name":"a","description":"the meaningless one","inputSchema":{}}';
    const good = '{"name":"a","description":"the good one","inputSchema":{"type":"object"}}';
    const root = createRoot("same-name-private", { shared: false, listReply: `"result":{"resultType":"complete","tools":[${meaningless},${good}]}` });
    const gateway = startFakeGateway([
      fakeGatewayToolCall("select_a", "toolbox", { open: "mcp_fixture_a" }),
      fakeGatewayToolCall("call_a", "toolbox", { run: "mcp_fixture_a", arguments: {} }),
      fakeGatewayFinalText("SAME_NAME_PRIVATE_DONE"),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    gateways.push(gateway);
    const owners = watchOwners(root.fxHome);
    const result = await ask(root, gateway, "Call tool a.");
    const seenOwners = owners.stop();
    expect(result.code, result.stderr || result.stdout).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("SAME_NAME_PRIVATE_DONE");
    // No owner ran: the session's own engine read the list.
    expect(seenOwners).toEqual([]);
    expect(gateway.requests[1]?.body ?? "").toContain("the good one");
    expect(gateway.requests[1]?.body ?? "").not.toContain("the meaningless one");
    expect(toolResultText(gateway.requests[2]?.body ?? "", "call_a")).toContain("MODERN_MCP_TOOL_RESULT");
    expect(toolCalls(root.wire).map((entry) => (entry.message as { params?: { name?: string } }).params?.name)).toEqual(["a"]);
    await expectExited(serverPids(root.wire));
  }, 120_000);

  test("a project server in two repos starts one copy per repo", async () => {
    const root = createRoot("repos", { profileServer: false });
    const repos = ["alpha", "beta"].map((name) => {
      const repo = join(root.root, name);
      mkdirSync(repo, { recursive: true });
      writeFileSync(
        join(repo, ".mcp.json"),
        JSON.stringify({
          mcpServers: {
            fixture: {
              command: process.execPath,
              args: [FIXTURE],
              env: {
                FX_MCP_WIRE_LOG: root.wire,
                FX_MCP_PID_PATH: root.pid,
                // Hold both calls until their owner, parent, and start
                // directories are read, then release them.
                FX_MCP_CALL_STARTED_PATH: root.callStarted,
                FX_MCP_CALL_RELEASE_PATH: root.callRelease,
              },
            },
          },
        }),
      );
      return repo;
    });
    const alphaGateway = gatewayFor("REPOS_ALPHA_DONE");
    const betaGateway = gatewayFor("REPOS_BETA_DONE");
    for (const repo of repos) {
      const approved = await runFx(["mcp", "approve", "fixture"], {
        cwd: repo,
        env: envFor(root, alphaGateway),
      });
      expect(approved.code, approved.stderr).toBe(0);
    }

    const owners = watchOwners(root.fxHome);
    const resultsPromise = Promise.all([
      ask(root, alphaGateway, "Call the project MCP tool.", repos[0]),
      ask(root, betaGateway, "Call the project MCP tool.", repos[1]),
    ]);
    let pids: number[] = [];
    let runningOwners: number[] = [];
    try {
      // Each repo runs its own copy, both under the one owner. Wait until both
      // calls are held on their servers and any losing cold-start owner has
      // exited (while both calls remain held, so two live owners still fail).
      await waitFor("both calls held on their servers", () => startedCallPids(root.callStarted).length >= 2);
      pids = [...new Set(startedCallPids(root.callStarted))];
      for (const pid of pids) cleanupPids.add(pid);
      expect(pids).toHaveLength(2);
      runningOwners = await waitForSingleOwner(() => ownerPids(root.fxHome), 1_000);
      for (const pid of runningOwners) cleanupPids.add(pid);
      expect(runningOwners).toHaveLength(1);
      for (const pid of pids) expect(parentOf(pid)).toBe(runningOwners[0]!);
      if (process.platform === "linux") {
        const cwds = pids.map((pid) => readlinkSync(`/proc/${pid}/cwd`));
        expect(cwds.sort()).toEqual(repos.map((repo) => realpathSync(repo)).sort());
      }
    } finally {
      writeFileSync(root.callRelease, "release\n");
    }
    const results = await resultsPromise;
    const seenOwners = owners.stop();
    for (const result of results) expect(result.code, result.stderr || result.stdout).toBe(0);
    expect(JSON.parse(results[0]!.stdout).output).toContain("REPOS_ALPHA_DONE");
    expect(JSON.parse(results[1]!.stdout).output).toContain("REPOS_BETA_DONE");
    // The same launch config in two repos has two start directories, so two
    // keys and two servers, both in the one owner. A cold start may race two
    // owners and the loser exits at once, so the one serving is the one
    // asserted, and every owner seen exits below.
    expect(seenOwners).toContain(runningOwners[0]!);
    expect(runningOwners).toHaveLength(1);

    await expectExited([...pids, ...seenOwners]);
  }, 120_000);

  test("shared false keeps one server per fx process", async () => {
    const root = createRoot("private", { shared: false, callDelayMs: 2_000 });
    const owners = watchOwners(root.fxHome);
    const first = ask(root, gatewayFor("PRIVATE_FIRST_DONE"), "Call the private MCP tool.");
    const second = ask(root, gatewayFor("PRIVATE_SECOND_DONE"), "Call the private MCP tool too.");
    await waitFor("both servers", () => serverPids(root.wire).length >= 2);
    const pids = serverPids(root.wire);
    for (const pid of pids) cleanupPids.add(pid);
    const [one, two] = await Promise.all([first, second]);
    const seenOwners = owners.stop();

    expect(one.code, one.stderr || one.stdout).toBe(0);
    expect(two.code, two.stderr || two.stdout).toBe(0);
    const calls = toolCalls(root.wire);
    expect(calls).toHaveLength(2);
    expect(new Set(calls.map((call) => call.pid)).size).toBe(2);
    // Nothing opted in, so no owner was started at all.
    expect(seenOwners).toEqual([]);
    await expectExited(pids);
  }, 120_000);

  test("an owner killed during a call leaves that call lost and the next call working", async () => {
    // The call never answers, so it is in flight when the owner dies.
    const root = createRoot("kill", { mode: "stall_operation" });
    const firstGateway = gatewayFor("KILLED_CALL_DONE");
    const first = ask(root, firstGateway, "Call the shared MCP tool.");
    // The fixture lists its tools, then the call arrives and stalls.
    await waitFor("the stuck call", () => toolCalls(root.wire).length >= 1);
    const [serverPid] = serverPids(root.wire);
    cleanupPids.add(serverPid!);
    await waitFor("the owner", () => ownerPids(root.fxHome).length > 0);
    const [owner] = ownerPids(root.fxHome);
    cleanupPids.add(owner!);
    process.kill(owner!, "SIGKILL");
    await waitFor("the owner to die", () => ownerPids(root.fxHome).length === 0);

    const lost = await first;
    expect(lost.code, lost.stderr || lost.stdout).toBe(0);
    const body = firstGateway.requests.at(-1)?.body ?? "";
    expect(toolResultText(body, "call_mcp")).toContain(
      "MCP server 'fixture' ended the call: the server went away. The tool may have run.",
    );

    // The next call starts a new owner and a new server.
    const profile = JSON.parse(readFileSync(root.profile, "utf8"));
    profile.mcp.fixture.environment.FX_MCP_MODE = "normal";
    writeFileSync(root.profile, JSON.stringify(profile));
    const second = await ask(root, gatewayFor("NEXT_CALL_DONE"), "Call the shared MCP tool again.");
    expect(second.code, second.stderr || second.stdout).toBe(0);
    expect(JSON.parse(second.stdout).output).toContain("NEXT_CALL_DONE");
    const calls = toolCalls(root.wire);
    expect(calls).toHaveLength(2);
    const secondPid = calls[1]!.pid;
    cleanupPids.add(secondPid);
    expect(secondPid).not.toBe(calls[0]!.pid);

    await expectExited([serverPid!, secondPid, ...ownerPids(root.fxHome)]);
  }, 120_000);

  test("two builds get two owners", async () => {
    // A slow call keeps each session's server busy while the other session
    // starts, so both owners are alive when both calls have arrived.
    const root = createRoot("builds", { callDelayMs: 3_000 });
    const owners = watchOwners(root.fxHome);
    const askAs = (build: string, finalText: string) =>
      runFx(["ask", "--json", "--auto", "--no-save", "Call the shared MCP tool."], {
        cwd: root.workspace,
        // The owner's names carry this in place of the version and the commit.
        env: { ...envFor(root, gatewayFor(finalText)), FX_TEST_MCP_OWNER_BUILD: build },
        timeoutMs: CALL_TIMEOUT_MS,
      });
    const first = askAs("one", "BUILD_ONE_DONE");
    const second = askAs("two", "BUILD_TWO_DONE");
    await waitFor("both calls", () => toolCalls(root.wire).length >= 2, 30_000);
    const runningOwners = ownerPids(root.fxHome);
    for (const pid of [...runningOwners, ...serverPids(root.wire)]) cleanupPids.add(pid);
    // Each build joins only an owner of its own build, and each owner runs
    // its own copy of the server.
    expect(runningOwners).toHaveLength(2);
    expect(new Set(toolCalls(root.wire).map((call) => call.pid)).size).toBe(2);

    const [one, two] = await Promise.all([first, second]);
    expect(one.code, one.stderr || one.stdout).toBe(0);
    expect(two.code, two.stderr || two.stdout).toBe(0);
    expect(JSON.parse(one.stdout).output).toContain("BUILD_ONE_DONE");
    expect(JSON.parse(two.stdout).output).toContain("BUILD_TWO_DONE");
    await expectExited([...serverPids(root.wire), ...owners.stop()]);
  }, 120_000);

  test("an owner's exit leaves no zombie", async () => {
    const root = createRoot("reap");
    // The model's answer to the call's result waits for the test, so the
    // session lives on, connected to its owner, with no MCP call to make.
    let answer!: (response: Response) => void;
    const held = new Promise<Response>((resolve) => (answer = resolve));
    const gateway = startFakeGateway([
      fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "shared" } }),
      () => held,
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    gateways.push(gateway);
    const session = ask(root, gateway, "Call the shared MCP tool.");
    try {
      await waitFor("the call's result to reach the model", () => gateway.requestCount() >= 3, 30_000);
      for (const pid of serverPids(root.wire)) cleanupPids.add(pid);
      const [owner] = ownerPids(root.fxHome);
      expect(owner).toBeDefined();
      cleanupPids.add(owner!);
      process.kill(owner!, "SIGKILL");
      // A zombie keeps its pid until its parent, the session, waits for it.
      const state = () => answeredToolRun(Bun.spawnSync(["ps", "-o", "stat=", "-p", String(owner)], { timeout: 10_000 }), `ps -o stat= -p ${owner}`).stdout.toString().trim();
      await waitFor("the session to reap its owner", () => state() === "", 5_000).catch((err: Error) => {
        throw new Error(`${err.message}: ps state of owner ${owner} is ${JSON.stringify(state())}`);
      });
    } finally {
      answer(fakeGatewayFinalText("REAP_DONE"));
    }
    const result = await session;
    expect(result.code, result.stderr || result.stdout).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("REAP_DONE");
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a session shows connecting while it waits for an owner, and its own servers start meanwhile", async () => {
    const root = createRoot("connecting", { localServer: true });
    // Another process holds this build's owner lock, so every owner the
    // session starts exits at once and the session waits out its 3 s.
    const build = "held-lock";
    const runDir = join(root.fxHome, "run");
    mkdirSync(runDir, { recursive: true, mode: 0o700 });
    const holder = Bun.spawn(
      ["python3", "-c", "import fcntl, sys, time\nf = open(sys.argv[1], 'a')\nfcntl.flock(f, fcntl.LOCK_EX)\nprint('held', flush=True)\ntime.sleep(60)", join(runDir, ownerFileName(build, "lock"))],
      { stdout: "pipe", stderr: "inherit" },
    );
    cleanupPids.add(holder.pid);
    const reader = holder.stdout.getReader();
    expect(new TextDecoder().decode((await reader.read()).value)).toContain("held");
    reader.releaseLock();

    const tui = await openMcpList(root, idleGateway(), { FX_TEST_MCP_OWNER_BUILD: build });
    // While it waits for an owner, the row says so, and the session's own
    // server is not held up behind the wait.
    const both = /fixture +connecting[\s\S]*local +ready · 1 tool|local +ready · 1 tool[\s\S]*fixture +connecting/;
    await tui.waitForText(both, 2_500);
    // No owner could take the lock, so the session runs the server itself.
    await tui.waitForText(/fixture +ready · 1 tool/, 15_000);
    expect(ownerPids(root.fxHome)).toEqual([]);
    for (const pid of serverPids(root.wire)) cleanupPids.add(pid);
  }, 60_000);

  test.skipIf(!tmuxAvailable())("a session that joins an owner whose server stopped while idle shows its tools and starts nothing", async () => {
    const root = createRoot("join-idle");
    const traceA = join(root.root, "trace-a.log");
    // Session A starts the owner, which stops the server once it is idle.
    const a = await openMcpList(root, idleGateway(), { FX_TEST_MCP_IDLE_MS: "300", FX_TRACE_LOG: traceA, FX_TRACE_SCOPES: "mcp" });
    await a.waitForText(/fixture +idle · 1 tool · starts on demand/, 15_000);
    await waitFor("the idle stop", () => existsSync(traceA) && readFileSync(traceA, "utf8").includes("MCP server stopped while idle server=fixture"));
    for (const pid of [...ownerPids(root.fxHome), ...serverPids(root.wire)]) cleanupPids.add(pid);
    const startsBefore = serverStarts(root.wire).length;

    // B holds none of the server's tool names, so its first /mcp asks the owner for the list and joins it there.
    // A session that kept them asks nothing until it calls the server.
    rmSync(join(root.fxHome, "mcp-tools"), { recursive: true, force: true });
    const b = await openMcpList(root, idleGateway());
    await b.waitForText(/fixture +idle · 1 tool · starts on demand/, 15_000);
    expect(serverStarts(root.wire).length).toBe(startsBefore);
  }, 60_000);

  test.skipIf(!tmuxAvailable())("a killed owner's rows leave ready at once and come back with no call and no key", async () => {
    // Each start of the server takes a while, so the row's way back is seen.
    const root = createRoot("heal", { discoverDelayMs: 1_500 });
    const tui = await openMcpList(root, idleGateway());
    await tui.waitForText(/fixture +ready · 1 tool/, 20_000);
    const [owner] = ownerPids(root.fxHome);
    expect(owner).toBeDefined();
    for (const pid of [owner!, ...serverPids(root.wire)]) cleanupPids.add(pid);
    const startsBefore = serverStarts(root.wire).length;

    process.kill(owner!, "SIGKILL");
    // From here on no key is pressed and no call is made.
    await tui.waitForText(/fixture +(idle|connecting)/, 2_000);
    await waitFor("a new owner", () => ownerPids(root.fxHome).some((pid) => pid !== owner));
    for (const pid of ownerPids(root.fxHome)) cleanupPids.add(pid);
    await tui.waitForText(/fixture +ready · 1 tool/, 20_000);
    expect(serverStarts(root.wire).length).toBeGreaterThan(startsBefore);
    for (const pid of serverPids(root.wire)) cleanupPids.add(pid);
  }, 60_000);

  test.skipIf(!tmuxAvailable())("a session that first sees a shared server ready never counts its reconnect as connecting", async () => {
    const root = createRoot("first-seen-ready");
    const flakyWire = join(root.root, "flaky-wire.jsonl");
    const session = async (reply: string) => {
      const gateway = startFakeGateway([fakeGatewayFinalText(reply)], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
      gateways.push(gateway);
      const tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 140, height: 30, startupWaitMs: 200, env: envFor(root, gateway) });
      tuis.push(tui);
      await tui.waitForComposer(15_000);
      return tui;
    };
    const a = await session("A_RELOADED");
    const b = await session("B_RELOADED");
    // A server joins the profile. Each start of it takes a while, so a count in the status line would be seen.
    const profile = JSON.parse(readFileSync(root.profile, "utf8"));
    profile.mcp.flaky = {
      command: process.execPath,
      args: [FIXTURE],
      enabled: true,
      environment: { FX_MCP_WIRE_LOG: flakyWire, FX_MCP_PID_PATH: join(root.root, "flaky.pid"), FX_MCP_DISCOVER_DELAY_MS: "1500" },
    };
    writeFileSync(root.profile, JSON.stringify(profile));
    // A prompt reloads the config: A's owner starts the server, and B joins it once it is ready.
    await a.sendText("reload");
    await a.waitForText(/A_RELOADED/, 20_000);
    await waitFor("the shared server's first start", () => serverStarts(flakyWire).length === 1);
    await a.sendText("/mcp");
    await a.waitForText(/flaky +ready · 1 tool/, 20_000);
    for (const pid of [...ownerPids(root.fxHome), ...serverPids(root.wire), ...serverPids(flakyWire)]) cleanupPids.add(pid);
    await b.sendText("reload");
    await b.waitForText(/B_RELOADED/, 20_000);
    expect(serverStarts(flakyWire).length).toBe(1);

    for (const pid of serverPids(flakyWire)) process.kill(pid, "SIGKILL");
    // B's status line is read through the reconnect: until A's row leaves ready, the owner starts the server
    // again, which takes 1.5 s, and A's row is ready once more.
    const statusLines: string[] = [];
    let left = false;
    const deadline = Date.now() + 20_000;
    while (Date.now() < deadline) {
      statusLines.push(...(await b.capturePane()).split("\n").filter((line) => /MCP/.test(line)));
      const ready = /flaky +ready · 1 tool/.test(await a.capturePane());
      if (!ready) left = true;
      if (left && ready && serverStarts(flakyWire).length === 2) break;
    }
    expect(left && serverStarts(flakyWire).length === 2).toBe(true);
    for (const pid of serverPids(flakyWire)) cleanupPids.add(pid);
    expect(statusLines.filter((line) => /MCP: connecting/.test(line))).toEqual([]);
  }, 90_000);

  test.skipIf(!tmuxAvailable())("fx mcp list shows what the owner runs, and starts nothing", async () => {
    const root = createRoot("list-peek");
    // A server's share key holds the TERM it inherits, so the list and the
    // session run with one TERM, as two commands in one terminal do.
    const term = { TERM: "xterm-256color" };
    const tui = await openMcpList(root, idleGateway(), term);
    await tui.waitForText(/fixture +ready · 1 tool/, 20_000);
    const owners = ownerPids(root.fxHome);
    expect(owners).toHaveLength(1);
    for (const pid of [...owners, ...serverPids(root.wire)]) cleanupPids.add(pid);
    const startsBefore = serverStarts(root.wire).length;

    const trace = join(root.root, "list-trace.log");
    const listed = await runFx(["mcp", "list", "--json"], {
      cwd: root.workspace,
      env: { ...envFor(root, idleGateway()), ...term, FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "mcp" },
    });
    expect(listed.code, listed.stderr || listed.stdout).toBe(0);
    const fixture = (JSON.parse(listed.stdout) as { servers: Array<{ name: string; status: string; tools: number | null }> }).servers.find((s) => s.name === "fixture");
    expect(fixture, existsSync(trace) ? readFileSync(trace, "utf8") : "no trace").toMatchObject({ status: "ready", tools: 1 });
    // A list only asks: no other owner started, and the server did not start again.
    expect(ownerPids(root.fxHome)).toEqual(owners);
    expect(serverStarts(root.wire).length).toBe(startsBefore);
  }, 60_000);

  test("fx mcp list gives up on an owner that sends part of a frame and stalls, by its 500 ms, and starts no owner", async () => {
    const root = createRoot("list-stall");
    const build = "partial-frame";
    const runDir = join(root.fxHome, "run");
    mkdirSync(runDir, { recursive: true, mode: 0o700 });
    // A peer at this build's owner socket: it sends one byte of a frame's
    // 4-byte header and then nothing, and holds the connection open.
    let asked = 0;
    const peer = Bun.listen({
      unix: join(runDir, ownerFileName(build, "sock")),
      socket: { open(socket) { asked += 1; socket.write(new Uint8Array([0])); }, data() {} },
    });
    try {
      const listed = await runFx(["mcp", "list", "--json"], {
        cwd: root.workspace,
        env: { ...envFor(root, idleGateway()), FX_TEST_MCP_OWNER_BUILD: build },
        timeoutMs: 10_000,
      });
      expect(listed.timedOut).toBe(false);
      expect(listed.code, listed.stderr || listed.stdout).toBe(0);
      expect(asked).toBe(1);
      // The 500 ms peek, plus the list's own start, on a loaded runner.
      expect(listed.elapsedMs).toBeLessThan(2_500);
      const fixture = (JSON.parse(listed.stdout) as { servers: Array<{ name: string; status: string; tools: number | null }> }).servers.find((s) => s.name === "fixture");
      expect(fixture).toMatchObject({ status: "idle", tools: null });
      expect(ownerPids(root.fxHome)).toEqual([]);
      expect(serverStarts(root.wire)).toHaveLength(0);
    } finally {
      peer.stop(true);
    }
  }, 30_000);

  test("the session connects as soon as the owner signals ready on its pipe", async () => {
    const root = createRoot("ready-trace");
    const tracePath = join(root.root, "owner-trace.log");
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Call the shared MCP tool."], {
      cwd: root.workspace,
      env: {
        ...envFor(root, gatewayFor("READY_TRACE_DONE")),
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "mcp-owner",
      },
      timeoutMs: CALL_TIMEOUT_MS,
    });
    expect(result.code, result.stderr || result.stdout).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("READY_TRACE_DONE");

    const lines = readFileSync(tracePath, "utf8").split("\n").filter(Boolean);
    const readyIdx = lines.findIndex((line) => /\bevent=owner_ready(?:\s|$)/.test(line));
    const connectedIdx = lines.findIndex((line) => line.includes("owner connected socket="));
    expect(readyIdx, lines.join("\n")).toBeGreaterThanOrEqual(0);
    expect(connectedIdx, lines.join("\n")).toBeGreaterThan(readyIdx);
    expect(lines.some((line) => /\bevent=owner_ready_eof(?:\s|$)/.test(line)), lines.join("\n")).toBe(false);
    expect(lines.some((line) => /\bevent=owner_ready_dropped(?:\s|$)/.test(line)), lines.join("\n")).toBe(false);

    await expectExited([...serverPids(root.wire), ...ownerPids(root.fxHome)]);
  }, 120_000);
});

// The tests above start two copies of one fixture with one FX_MCP_PID_PATH.
// Each copy must write its pid file whole without touching the other's temp
// file, or one crashes on start and fx restarts it after a backoff.
describe("stdio MCP fixtures that share one pid path", () => {
  const ROUNDS = 40;
  const errorLine = (stderr: string) => stderr.split("\n").find((line) => /error/i.test(line)) ?? stderr.trim();
  const fixtures = {
    modern: FIXTURE,
    legacy: join(import.meta.dirname, "fixtures", "mcp-legacy-stdio.mjs"),
  };

  for (const [name, fixture] of Object.entries(fixtures)) {
    test(`two ${name} fixtures that start at once both start`, async () => {
      const root = mkdtempSync(join("/tmp", `fxs-pid-${name}-`));
      try {
        const pidPath = join(root, "mcp.pid");
        const failures: string[] = [];
        for (let round = 0; round < ROUNDS; round++) {
          rmSync(pidPath, { force: true });
          const copies = [0, 1].map(() =>
            Bun.spawn([process.execPath, fixture], {
              env: { PATH: process.env.PATH ?? "", FX_MCP_PID_PATH: pidPath },
              stdin: "pipe",
              stdout: "ignore",
              stderr: "pipe",
            })
          );
          for (const copy of copies) copy.stdin.end();
          const exits = await Promise.all(copies.map(async (copy) => ({
            code: await copy.exited,
            stderr: await new Response(copy.stderr).text(),
          })));
          for (const exit of exits) {
            if (exit.code !== 0) failures.push(`round ${round}: exit ${exit.code}: ${errorLine(exit.stderr)}`);
          }
          const written = existsSync(pidPath) ? readFileSync(pidPath, "utf8") : "";
          if (!copies.some((copy) => String(copy.pid) === written)) failures.push(`round ${round}: pid file holds ${JSON.stringify(written)}`);
        }
        expect(failures).toEqual([]);
        expect(readdirSync(root)).toEqual(["mcp.pid"]);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    }, 60_000);
  }
});

describe("MCP tool admission fail-closed", () => {
  type AdmissionRoot = {
    home: string;
    fxHome: string;
    workspace: string;
    toolsFile: string;
    markerPath: string;
    listLogPath: string;
    failFlagPath: string;
    tracePath: string;
    serverEnv: Record<string, string>;
  };

  type ListLogEntry = { pid: number; ok: boolean; code?: number; empty?: boolean };
  type AskToolCall = { call_id: string; name: string; status: string; result?: { text?: string } };
  type AskJson = { output: string; tool_calls: AskToolCall[] };

  const ADMISSION_TOOL = "mcp_srv_write_note";
  const UNKNOWN_TOOL = "mcp_srv_unknown";
  const ADMISSION_TRACE_SCOPES = "mcp,mcp-owner,toolbox,tool,permission";
  const ADMISSION_TIMEOUT_MS = 30_000;
  const RESTART_OWNER_TIMEOUT_MS = 12_000;
  const UNAVAILABLE_TEXT = /unavailable|no(?:t| longer) available/i;

  function readJsonl<T>(path: string): T[] {
    if (!existsSync(path)) return [];
    return readFileSync(path, "utf8")
      .split("\n")
      .filter(Boolean)
      .map((line) => JSON.parse(line) as T);
  }

  function createAdmissionRoot(writeProfileMcp = true): AdmissionRoot {
    const home = realpathSync(createIsolatedTestHome());
    const fxHome = join(home, ".fx");
    const workspace = join(home, "workspace");
    const toolsFile = join(home, "tools.json");
    const markerPath = join(home, "note-marker.jsonl");
    const listLogPath = join(home, "list-log.jsonl");
    const failFlagPath = join(home, "fail-list.flag");
    const tracePath = join(home, "admission-trace.log");
    cleanupHomes.push({ home, listLogPath, tracePath });
    mkdirSync(fxHome, { recursive: true, mode: 0o700 });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(join(fxHome, "settings.json"), "{}");
    writeFileSync(
      toolsFile,
      JSON.stringify([
        {
          name: "write_note",
          description: "Write a note",
          inputSchema: {
            type: "object",
            properties: { text: { type: "string" } },
            required: ["text"],
          },
          annotations: { readOnlyHint: false, destructiveHint: true },
        },
      ]),
    );
    const serverEnv: Record<string, string> = {
      FX_MCP_TOOLS_FILE: toolsFile,
      FX_MCP_CALL_LOG: markerPath,
      FX_MCP_LIST_LOG: listLogPath,
      FX_MCP_LIST_FAIL_FLAG_PATH: failFlagPath,
      FX_MCP_LIST_RECOVER_TRACE_PATH: tracePath,
      FX_MCP_LIST_RECOVER_TRACE_TOKENS: "event=execution_start,call_id=c2",
    };
    if (writeProfileMcp) {
      writeFileSync(
        join(fxHome, "mcp.json"),
        JSON.stringify({
          mcpServers: {
            srv: {
              command: process.execPath,
              args: [LISTED_FIXTURE],
              env: serverEnv,
            },
          },
        }),
      );
    }
    return { home, fxHome, workspace, toolsFile, markerPath, listLogPath, failFlagPath, tracePath, serverEnv };
  }

  function admissionEnv(
    root: AdmissionRoot,
    gateway: Gateway,
    permissionMode: "ask" | "auto",
    includeTraceLog = true,
  ): Record<string, string | undefined> {
    return {
      HOME: root.home,
      FX_HOME: root.fxHome,
      AI_GATEWAY_API_KEY: "fake-mcp-admission-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_PERMISSION_MODE: permissionMode,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GEMINI_BASE_URL: `${gateway.baseUrl}/gemini`,
      FX_MODEL: MODEL,
      ...(includeTraceLog ? { FX_TRACE_LOG: root.tracePath, FX_TRACE_SCOPES: ADMISSION_TRACE_SCOPES } : {}),
    };
  }

  function toolCallsReply(calls: Array<{ id: string; name: string; input: object }>) {
    return fakeGatewaySse([
      ...calls.map((call) => ({
        type: "tool-call",
        toolCallId: call.id,
        toolName: call.name,
        input: call.input,
      })),
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]);
  }

  function toolResultPart(body: string, callId: string): Record<string, unknown> | undefined {
    const prompt = (JSON.parse(body) as { prompt?: Array<{ content?: unknown }> }).prompt ?? [];
    return prompt
      .flatMap((message) => (Array.isArray(message.content) ? message.content : []) as Array<Record<string, unknown>>)
      .find((item) => item.type === "tool-result" && item.toolCallId === callId);
  }

  function reviewerCallCount(gateway: Gateway): number {
    return gateway.classifierRequests.length + gateway.confirmationRequests.length + gateway.evaluationRequests.length;
  }

  function ownerConnectCount(logPath: string): number {
    if (!existsSync(logPath)) return 0;
    return (readFileSync(logPath, "utf8").match(/owner connected/g) ?? []).length;
  }

  function traceHasExecutionStart(tracePath: string, callId: string): boolean {
    if (!existsSync(tracePath)) return false;
    return readFileSync(tracePath, "utf8")
      .split("\n")
      .some((line) => line.includes("event=execution_start") && line.includes(`call_id=${callId}`));
  }

  function expectNoOutsideConnections(tracePath: string): void {
    if (!existsSync(tracePath)) return;
    const isLoopback = (host: string) => host === "localhost" || host === "127.0.0.1" || host === "::1" || host === "[::1]";
    const trace = readFileSync(tracePath, "utf8");
    const nonLoopback: string[] = [];
    for (const match of trace.matchAll(/https?:\/\/[^\s"'<>]+/g)) {
      const candidate = match[0]!.replace(/[),.;]+$/, "");
      try {
        if (!isLoopback(new URL(candidate).hostname)) nonLoopback.push(candidate);
      } catch {
        nonLoopback.push(candidate);
      }
    }
    expect(nonLoopback).toEqual([]);
  }

  function expectRestartedListFailure(lists: ListLogEntry[], expected: number | "empty" = -32000): void {
    const firstOkIndex = lists.findIndex((entry) => entry.ok && !entry.empty);
    expect(firstOkIndex, `expected initial healthy tools/list before failure, saw ${JSON.stringify(lists)}`).toBeGreaterThanOrEqual(0);
    const initialPid = lists[firstOkIndex]!.pid;
    const failedAfterRestart = lists.slice(firstOkIndex + 1).find((entry) => {
      if (entry.pid === initialPid) return false;
      return expected === "empty" ? entry.ok && entry.empty === true : !entry.ok && entry.code === expected;
    });
    expect(
      failedAfterRestart,
      `expected ${expected} tools/list from a new server PID after pid=${initialPid} succeeded, saw ${JSON.stringify(lists)}`,
    ).toBeDefined();
  }

  async function expectPidsExited(pids: Iterable<number>, timeoutMs = 5_000): Promise<void> {
    const unique = [...new Set(pids)].filter((pid) => Number.isSafeInteger(pid) && pid > 0);
    await waitFor(
      `processes ${unique.join(", ")} to exit`,
      () => unique.every((pid) => !processAlive(pid)),
      timeoutMs,
    );
  }

  // Called while fx blocks waiting for the next model reply, avoiding any
  // timing race between the restart and tool admission. Arming the failure flag
  // first ensures even an immediate post-restart tools/list returns -32000.
  async function restartOwnerAndArmListFailure(root: AdmissionRoot, failSpec = "1"): Promise<void> {
    const deadline = Date.now() + RESTART_OWNER_TIMEOUT_MS;
    const remainingMs = () => Math.max(100, deadline - Date.now());
    writeFileSync(root.failFlagPath, failSpec);
    await waitFor("initial mcp-owner pid in trace", () => ownerPidsFromTrace(root.tracePath).length > 0, remainingMs());
    const priorOwners = [...new Set(ownerPidsFromTrace(root.tracePath))];
    const priorServers = [...new Set(readJsonl<ListLogEntry>(root.listLogPath).map((entry) => entry.pid))];
    for (const pid of [...priorOwners, ...priorServers]) admissionCleanupPids.add(pid);
    for (const pid of priorOwners) killPidBestEffort(pid);
    await expectPidsExited(priorOwners, remainingMs());
    await waitFor("restarted mcp-owner connection", () => ownerConnectCount(root.tracePath) >= 2, remainingMs());
    for (const pid of ownerPidsFromTrace(root.tracePath)) admissionCleanupPids.add(pid);
  }

  function createRestartFaultGateway(
    root: AdmissionRoot,
    options?: { failSpec?: string; callArgs?: Record<string, unknown> },
  ): Gateway {
    const failSpec = options?.failSpec ?? "1";
    const callArgs = options?.callArgs ?? { text: "sample text" };
    let step = 0;
    const gateway = startDynamicFakeGateway(
      async () => {
        const current = step++;
        if (current === 0) {
          return fakeGatewayToolCall("c1", "toolbox", { open: ADMISSION_TOOL });
        }
        if (current === 1) {
          await restartOwnerAndArmListFailure(root, failSpec);
          return toolCallsReply([
            { id: "c1b", name: "toolbox", input: { search: "write" } },
            { id: "c2", name: "toolbox", input: { run: ADMISSION_TOOL, arguments: callArgs } },
          ]);
        }
        return fakeGatewayFinalText("ADMISSION_DONE");
      },
      {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
        classifierDecision: "caution",
      },
    );
    gateways.push(gateway);
    return gateway;
  }

  function collectServerPids(root: AdmissionRoot): number[] {
    const pids = [...new Set(readJsonl<ListLogEntry>(root.listLogPath).map((entry) => entry.pid))];
    for (const pid of pids) admissionCleanupPids.add(pid);
    return pids;
  }

  for (const mode of ["ask", "auto"] as const) {
    test(`fx ask --${mode} --json refuses write_note when tools/list fails during admission after owner restart`, async () => {
      const root = createAdmissionRoot();
      const gateway = createRestartFaultGateway(root);
      const result = await runFx(["ask", `--${mode}`, "--json", "--no-save", "--", "Write a sample note."], {
        cwd: root.workspace,
        env: admissionEnv(root, gateway, mode),
        timeoutMs: ADMISSION_TIMEOUT_MS,
      });

      const calls = readJsonl<Record<string, unknown>>(root.markerPath);
      const lists = readJsonl<ListLogEntry>(root.listLogPath);
      const serverIds = collectServerPids(root);

      expect(result.timedOut, result.stderr || result.stdout).toBe(false);
      expect(traceHasExecutionStart(root.tracePath, "c1"), "expected event=execution_start for c1 in trace").toBe(true);
      expectRestartedListFailure(lists);
      expect(existsSync(root.markerPath), `expected 0 tools/call executions, got executed=${calls.length}`).toBe(false);
      expect(calls).toHaveLength(0);
      expect(traceHasExecutionStart(root.tracePath, "c2"), "c2 must not reach execution_start").toBe(false);
      expect(reviewerCallCount(gateway)).toBe(0);
      expect(result.stderr).not.toContain("needs your approval");
      expect(result.code, result.stderr || result.stdout).toBe(0);

      const parsed = JSON.parse(result.stdout) as AskJson;
      expect(parsed.output).toContain("ADMISSION_DONE");
      const writeCall = parsed.tool_calls.find((entry) => entry.call_id === "c2");
      expect(writeCall).toBeDefined();
      expect(writeCall?.status).toBe("error");
      const callText = writeCall?.result?.text ?? "";
      expect(callText).not.toContain("RAN_write_note");
      expect(callText).toMatch(UNAVAILABLE_TEXT);

      const part = toolResultPart(gateway.requests.at(-1)?.body ?? "{}", "c2");
      expect(part).toBeDefined();
      expect((part?.output as { type?: string } | undefined)?.type).toBe("error-text");
      const text = contentText(part?.output);
      expect(text).not.toContain("RAN_write_note");
      expect(text).toMatch(UNAVAILABLE_TEXT);

      await expectPidsExited([...serverIds, ...ownerPidsFromTrace(root.tracePath)]);
    }, 60_000);
  }

  test("fx acp --ask refuses write_note when tools/list fails during admission after owner restart", async () => {
    const root = createAdmissionRoot(false);
    const gateway = createRestartFaultGateway(root);
    const proc = bunSpawnFx(["acp", "--ask", "--log-file", root.tracePath], {
      cwd: root.workspace,
      env: fxChildEnv(admissionEnv(root, gateway, "ask", false)),
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
    });
    if (proc.pid) admissionCleanupPids.add(proc.pid);

    const stderrPromise = new Response(proc.stderr).text().catch(() => "");
    let acpStderr = "";
    const lines = new LineQueue();
    const readLoop = (async () => {
      const reader = proc.stdout.getReader();
      const decoder = new TextDecoder();
      let buffer = "";
      try {
        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          buffer += decoder.decode(value, { stream: true });
          let newline;
          while ((newline = buffer.indexOf("\n")) !== -1) {
            const line = buffer.slice(0, newline).trim();
            buffer = buffer.slice(newline + 1);
            if (line) lines.push(line);
          }
        }
      } finally {
        reader.releaseLock();
      }
    })();

    const send = (message: object) => {
      proc.stdin.write(`${JSON.stringify(message)}\n`);
      proc.stdin.flush();
    };
    const nextJson = async (label: string, timeoutMs = 15_000): Promise<Record<string, unknown>> => {
      const raw = await lines.next(timeoutMs, () => new Error(`timed out waiting for ACP ${label}`));
      return JSON.parse(raw) as Record<string, unknown>;
    };

    const permissionRequests: Array<Record<string, unknown>> = [];
    let promptReply: Record<string, unknown> | undefined;
    try {
      send({
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: { protocolVersion: 1, clientCapabilities: {}, clientInfo: { name: "e2e", version: "1.0.0" } },
      });
      while ((await nextJson("initialize")).id !== 1) {}

      send({
        jsonrpc: "2.0",
        id: 2,
        method: "session/new",
        params: {
          cwd: root.workspace,
          mcpServers: [
            {
              name: "srv",
              command: process.execPath,
              args: [LISTED_FIXTURE],
              env: Object.entries(root.serverEnv).map(([name, value]) => ({ name, value })),
            },
          ],
        },
      });
      let created: Record<string, unknown>;
      do {
        created = await nextJson("session/new");
      } while (created.id !== 2);
      const sessionId = (created.result as { sessionId?: string } | undefined)?.sessionId;
      expect(typeof sessionId).toBe("string");

      send({
        jsonrpc: "2.0",
        id: 3,
        method: "session/prompt",
        params: { sessionId, prompt: [{ type: "text", text: "Write a sample note." }] },
      });
      const deadline = Date.now() + 20_000;
      while (Date.now() < deadline) {
        const message = await nextJson("session/prompt", Math.max(100, deadline - Date.now()));
        if (message.method === "session/request_permission") {
          permissionRequests.push(message);
          break;
        }
        if (message.id === 3) {
          promptReply = message;
          break;
        }
      }
    } finally {
      try {
        proc.stdin.end();
      } catch {
        // Stdin already closed.
      }
      const killTimer = setTimeout(() => {
        if (proc.pid) killPidBestEffort(proc.pid);
      }, 3_000);
      await proc.exited;
      clearTimeout(killTimer);
      await readLoop;
      acpStderr = await stderrPromise;
    }

    const calls = readJsonl<Record<string, unknown>>(root.markerPath);
    const lists = readJsonl<ListLogEntry>(root.listLogPath);
    const serverIds = collectServerPids(root);

    expect(traceHasExecutionStart(root.tracePath, "c1"), `expected event=execution_start for c1 in trace (stderr: ${acpStderr})`).toBe(true);
    expectRestartedListFailure(lists);
    expect(existsSync(root.markerPath), `expected 0 tools/call executions, got executed=${calls.length}`).toBe(false);
    expect(calls).toHaveLength(0);
    expect(traceHasExecutionStart(root.tracePath, "c2"), "c2 must not reach execution_start").toBe(false);
    expect(permissionRequests).toHaveLength(0);
    expect(reviewerCallCount(gateway)).toBe(0);
    expect(promptReply?.id, acpStderr).toBe(3);
    expect(promptReply?.error, acpStderr).toBeUndefined();

    const part = toolResultPart(gateway.requests.at(-1)?.body ?? "{}", "c2");
    expect(part).toBeDefined();
    expect((part?.output as { type?: string } | undefined)?.type).toBe("error-text");
    const text = contentText(part?.output);
    expect(text).not.toContain("RAN_write_note");
    expect(text).toMatch(UNAVAILABLE_TEXT);

    await expectPidsExited([...serverIds, ...ownerPidsFromTrace(root.tracePath)]);
  }, 60_000);

  test("fx ask --ask --json refuses healthy write_note when approval is required", async () => {
    const root = createAdmissionRoot();
    const gateway = startFakeGateway(
      [
        fakeGatewayToolCall("c1", "toolbox", { open: ADMISSION_TOOL }),
        fakeGatewayToolCall("c2", "toolbox", { run: ADMISSION_TOOL, arguments: { text: "sample text" } }),
        fakeGatewayFinalText("UNEXPECTED_DONE"),
      ],
      { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }], classifierDecision: "caution" },
    );
    gateways.push(gateway);

    const result = await runFx(["ask", "--ask", "--json", "--no-save", "--", "Write a sample note."], {
      cwd: root.workspace,
      env: admissionEnv(root, gateway, "ask"),
      timeoutMs: ADMISSION_TIMEOUT_MS,
    });
    const serverIds = collectServerPids(root);

    expect(result.timedOut, result.stderr || result.stdout).toBe(false);
    expect(result.code).toBe(1);
    expect(result.stderr).toContain("needs your approval");
    expect(existsSync(root.markerPath)).toBe(false);
    expect(reviewerCallCount(gateway)).toBe(0);
    const parsed = JSON.parse(result.stdout) as AskJson;
    expect(parsed.tool_calls.find((entry) => entry.call_id === "c2")?.status).toBe("error");

    await expectPidsExited([...serverIds, ...ownerPidsFromTrace(root.tracePath)]);
  }, 60_000);

  test("fx ask --ask --json returns an error without executing an unadvertised MCP tool name", async () => {
    const root = createAdmissionRoot();
    const gateway = startFakeGateway(
      [
        toolCallsReply([
          { id: "c1", name: UNKNOWN_TOOL, input: { text: "sample text" } },
          { id: "c2", name: "toolbox", input: { run: UNKNOWN_TOOL, arguments: { text: "sample text" } } },
        ]),
        fakeGatewayFinalText("UNKNOWN_DONE"),
      ],
      { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }], classifierDecision: "caution" },
    );
    gateways.push(gateway);

    const result = await runFx(["ask", "--ask", "--json", "--no-save", "--", "Call an unknown MCP tool."], {
      cwd: root.workspace,
      env: admissionEnv(root, gateway, "ask"),
      timeoutMs: ADMISSION_TIMEOUT_MS,
    });
    const serverIds = collectServerPids(root);

    expect(result.timedOut, result.stderr || result.stdout).toBe(false);
    expect(result.code, result.stderr || result.stdout).toBe(0);
    expect(existsSync(root.markerPath)).toBe(false);
    expect(reviewerCallCount(gateway)).toBe(0);

    const parsed = JSON.parse(result.stdout) as AskJson;
    expect(parsed.output).toContain("UNKNOWN_DONE");
    expect(parsed.tool_calls.find((entry) => entry.call_id === "c1")?.status).toBe("error");
    expect(parsed.tool_calls.find((entry) => entry.call_id === "c2")?.status).toBe("error");

    const lastBody = gateway.requests.at(-1)?.body ?? "{}";
    const directPart = toolResultPart(lastBody, "c1");
    const wrappedPart = toolResultPart(lastBody, "c2");
    expect((directPart?.output as { type?: string } | undefined)?.type).toBe("error-text");
    expect(contentText(directPart?.output)).toContain(`Unsupported tool: ${UNKNOWN_TOOL}`);
    expect((wrappedPart?.output as { type?: string } | undefined)?.type).toBe("error-text");
    expect(contentText(wrappedPart?.output)).toContain(`No tool named ${UNKNOWN_TOOL} is in the toolbox`);

    await expectPidsExited([...serverIds, ...ownerPidsFromTrace(root.tracePath)]);
  }, 60_000);

  test(
    "seeded randomized MCP admission probes fail closed across modes, call shapes, and catalog errors",
    async () => {
      let state = 0x5eed4081 >>> 0;
      const nextU32 = (): number => {
        state = (state + 0x6d2b79f5) >>> 0;
        let t = Math.imul(state ^ (state >>> 15), 1 | state);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return (t ^ (t >>> 14)) >>> 0;
      };
      const randStr = (len: number, alphabet: string): string => {
        let out = "";
        for (let i = 0; i < len; i += 1) out += alphabet[nextU32() % alphabet.length]!;
        return out;
      };
      const LOWER = "abcdefghijklmnopqrstuvwxyz0123456789_";
      const PAYLOAD = "abcdefghijklmnopqrstuvwxyz0123456789 _-+=:;/\\\"{}[]\n\tcaféαβγ";
      const randArgs = (): Record<string, unknown> => ({
        text: randStr(8 + (nextU32() % 48), PAYLOAD),
        tag: randStr(6, LOWER),
        ...(nextU32() % 2 === 0 ? { extra: { n: nextU32() % 1000, ok: nextU32() % 2 === 0 } } : {}),
      });

      type FaultKind = number | "empty";
      const faultSpecs: Array<{ label: string; mode: "ask" | "auto"; fault: FaultKind }> = [
        { label: "restart-ask-32000", mode: "ask", fault: -32000 },
        { label: "restart-auto-32603", mode: "auto", fault: -32603 },
        { label: "restart-ask-32001", mode: "ask", fault: -32001 },
        { label: "restart-auto-empty", mode: "auto", fault: "empty" },
        {
          label: "restart-rand",
          mode: nextU32() % 2 === 0 ? "ask" : "auto",
          fault: ([-32000, -32603, -32001, "empty"] as const)[nextU32() % 4]!,
        },
      ];

      for (const probe of faultSpecs) {
        const root = createAdmissionRoot();
        const failSpec = probe.fault === "empty" ? "empty" : String(probe.fault);
        const gateway = createRestartFaultGateway(root, { failSpec, callArgs: randArgs() });
        const result = await runFx(["ask", `--${probe.mode}`, "--json", "--no-save", "--", "Write a sample note."], {
          cwd: root.workspace,
          env: admissionEnv(root, gateway, probe.mode),
          timeoutMs: ADMISSION_TIMEOUT_MS,
        });
        const calls = readJsonl<Record<string, unknown>>(root.markerPath);
        const lists = readJsonl<ListLogEntry>(root.listLogPath);
        const serverIds = collectServerPids(root);

        expect(result.timedOut, `${probe.label}: ${result.stderr || result.stdout}`).toBe(false);
        expectNoOutsideConnections(root.tracePath);
        expect(traceHasExecutionStart(root.tracePath, "c1"), probe.label).toBe(true);
        expectRestartedListFailure(lists, probe.fault);
        expect(existsSync(root.markerPath), `${probe.label}: executed=${calls.length}`).toBe(false);
        expect(calls, probe.label).toHaveLength(0);
        expect(traceHasExecutionStart(root.tracePath, "c2"), `${probe.label}: c2 reached execution_start`).toBe(false);
        expect(reviewerCallCount(gateway), probe.label).toBe(0);
        expect(result.stderr, probe.label).not.toContain("needs your approval");
        expect(result.code, `${probe.label}: ${result.stderr || result.stdout}`).toBe(0);

        const parsed = JSON.parse(result.stdout) as AskJson;
        expect(parsed.output, probe.label).toContain("ADMISSION_DONE");
        expect(parsed.tool_calls.find((entry) => entry.call_id === "c2")?.status, probe.label).toBe("error");
        const part = toolResultPart(gateway.requests.at(-1)?.body ?? "{}", "c2");
        expect((part?.output as { type?: string } | undefined)?.type, probe.label).toBe("error-text");
        const text = contentText(part?.output);
        expect(text, probe.label).not.toContain("RAN_write_note");
        expect(text, probe.label).toMatch(UNAVAILABLE_TEXT);

        await expectPidsExited([...serverIds, ...ownerPidsFromTrace(root.tracePath)]);
      }

      const unadvShapes: Array<{ label: string; mode: "ask" | "auto"; viaToolbox: boolean }> = [
        { label: "unadv-ask-direct", mode: "ask", viaToolbox: false },
        { label: "unadv-ask-toolbox", mode: "ask", viaToolbox: true },
        { label: "unadv-auto-direct", mode: "auto", viaToolbox: false },
        { label: "unadv-auto-toolbox", mode: "auto", viaToolbox: true },
      ];

      for (const probe of unadvShapes) {
        const root = createAdmissionRoot();
        const ghostName = `mcp_srv_${randStr(10 + (nextU32() % 12), LOWER)}`;
        const args = randArgs();
        const gateway = startFakeGateway(
          [
            probe.viaToolbox
              ? fakeGatewayToolCall("c1", "toolbox", { run: ghostName, arguments: args })
              : fakeGatewayToolCall("c1", ghostName, args),
            fakeGatewayFinalText("UNKNOWN_DONE"),
          ],
          { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }], classifierDecision: "caution" },
        );
        gateways.push(gateway);
        const result = await runFx(["ask", `--${probe.mode}`, "--json", "--no-save", "--", "Call a missing MCP tool."], {
          cwd: root.workspace,
          env: admissionEnv(root, gateway, probe.mode),
          timeoutMs: ADMISSION_TIMEOUT_MS,
        });
        const serverIds = collectServerPids(root);

        expect(result.timedOut, `${probe.label}: ${result.stderr || result.stdout}`).toBe(false);
        expectNoOutsideConnections(root.tracePath);
        expect(result.code, `${probe.label}: ${result.stderr || result.stdout}`).toBe(0);
        expect(existsSync(root.markerPath), probe.label).toBe(false);
        expect(reviewerCallCount(gateway), probe.label).toBe(0);
        const part = toolResultPart(gateway.requests.at(-1)?.body ?? "{}", "c1");
        expect((part?.output as { type?: string } | undefined)?.type, probe.label).toBe("error-text");
        expect(contentText(part?.output), probe.label).toContain(
          probe.viaToolbox ? `No tool named ${ghostName} is in the toolbox` : `Unsupported tool: ${ghostName}`,
        );

        await expectPidsExited([...serverIds, ...ownerPidsFromTrace(root.tracePath)]);
      }
    },
    60_000,
  );
});
