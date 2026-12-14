import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, readlinkSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { join } from "node:path";
import { runFx } from "../evals/eval-helpers";
import { contentText } from "./conditional-guidance-oracle";
import { fakeGatewayFinalText, fakeGatewayToolCall, processRuns, psStateRuns, startFakeGateway, TmuxSession, tmuxAvailable, answeredToolRun } from "./tmux-helpers";

// Sessions share a stdio MCP server through one owner process: one copy per
// launch config, one owner per profile, and a project server per repo.

const MODEL = "openai/gpt-5";
const TOOL_NAME = "mcp_fixture_echo";
const FIXTURE = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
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
let gateways: Gateway[] = [];
let cleanupPids = new Set<number>();
let tuis: TmuxSession[] = [];

afterEach(async () => {
  for (const tui of tuis) await tui.kill();
  tuis = [];
  for (const pid of cleanupPids) if (processRuns(pid)) process.kill(pid, "SIGKILL");
  cleanupPids = new Set();
  for (const gateway of gateways) gateway.stop();
  gateways = [];
  if (cleanupRoot) rmSync(cleanupRoot, { recursive: true, force: true });
  cleanupRoot = null;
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
    // own copy sends: fx, with the version this binary prints. The 2026 first
    // request carries it in its metadata; `initialize` is the legacy fallback.
    const version = (await runFx(["--version"])).stdout.trim();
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
    // The change came from outside the sessions between turns, so a session asks about it at its next turn start
    // (`src/core/control_files/guard.zig`); the person keeps it. A window that learns of the keep from the other asks
    // nothing.
    const keepIfAsked = async (tui: TmuxSession, reply: RegExp) => {
      const pane = await tui.waitForPane((p) => p.includes("Keep the change to the file ~/.fx/mcp.json?") || reply.test(p), 20_000);
      if (!reply.test(pane)) await tui.sendLiteralText("1");
      await tui.waitForText(reply, 20_000);
    };
    // A prompt reloads the config: A's owner starts the server, and B joins it once it is ready.
    await a.sendText("reload");
    await keepIfAsked(a, /A_RELOADED/);
    await waitFor("the shared server's first start", () => serverStarts(flakyWire).length === 1);
    await a.sendText("/mcp");
    await a.waitForText(/flaky +ready · 1 tool/, 20_000);
    for (const pid of [...ownerPids(root.fxHome), ...serverPids(root.wire), ...serverPids(flakyWire)]) cleanupPids.add(pid);
    await b.sendText("reload");
    await keepIfAsked(b, /B_RELOADED/);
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
