// StoreLockBudget: real fx processes take the MCP credential store's lock on
// the macOS Keychain backend while the harness slows their Keychain calls,
// lets one hang past its budget or stop reading its stdin, freezes or kills
// a holder, holds the lock itself with no stamp as an older fx does, or
// writes garbage into the lock file. Most processes are `fx mcp list --json`,
// which reads the store once under the lock and contacts no server; the
// others are `fx mcp logout web`, which also writes it. Their "MCP store
// lock" trace lines, a stamp when taken and before each Keychain call, and
// the harness's steps are checked by TLC against StoreLockBudgetTrace.tla,
// the rules of StoreLockBudget.tla on the real clock, and each run asserts
// what it must show.
//
// The Keychain is the user's, through a temp HOME that links
// ~/Library/Keychains and a throwaway USER, so no real account is read or
// written; the logouts write only that account's item.
//
// FX_TLA_REPEAT repeats the turns schedule with fresh seeds.
import { afterEach, expect, test } from "bun:test";
import { dlopen, FFIType, ptr } from "bun:ffi";
import { randomUUID } from "node:crypto";
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, symlinkSync, unlinkSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { artifacts, binary, repetitions } from "../lib/context";
import { psStateRuns } from "../../../e2e/tmux-helpers";
import { fixture, save, writeProfile, type Fixture } from "./driver";
import { pastRecords, traceOrder } from "./lock-trace";
import { checkTrace, type TraceRecord, type Verdict } from "./trace";

const SERVICE = "FX_MCP_OAUTH_CREDENTIALS_V3";
const ACCOUNT_PREFIX = "fx-tla-mcp-lock-";
/** credentials.zig hold_budget_ms and hold_slack_ms. */
const BUDGET = 10_000;
const SLACK = 2_000;
/** Scheduling noise allowed around every deadline. */
const TOLERANCE = 600;
const darwin = process.platform === "darwin";

// fx's stamps are on Zig's awake clock, CLOCK_UPTIME_RAW on macOS, which
// stops while the machine sleeps; Bun's hrtime doesn't. libproc finds each
// fx's Keychain calls among its children within a millisecond, before a
// ~100 ms call ends.
const libSystem = darwin
  ? dlopen("/usr/lib/libSystem.B.dylib", {
    clock_gettime_nsec_np: { args: [FFIType.i32], returns: FFIType.u64 },
    proc_listchildpids: { args: [FFIType.i32, FFIType.ptr, FFIType.i32], returns: FFIType.i32 },
    proc_pidpath: { args: [FFIType.i32, FFIType.ptr, FFIType.u32], returns: FFIType.i32 },
  }).symbols
  : null;
const CLOCK_UPTIME_RAW = 8;
const awakeMs = () => Number(BigInt(libSystem!.clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000n);

const childPids = new Int32Array(256);
const pathBytes = new Uint8Array(4096);
function children(pid: number): number[] {
  const n = libSystem!.proc_listchildpids(pid, ptr(childPids), childPids.byteLength);
  return n > 0 ? Array.from(childPids.subarray(0, Math.min(n, childPids.length))) : [];
}
function executable(pid: number): string | null {
  const n = libSystem!.proc_pidpath(pid, ptr(pathBytes), pathBytes.byteLength);
  return n > 0 ? new TextDecoder().decode(pathBytes.subarray(0, n)) : null;
}

/**
 * `paused` holds each Keychain call the harness stopped and has not let go:
 * a stopped process cannot exit, so each pid there is still that call.
 * `halts` stops the scene's slowReads loops.
 */
interface Scene { f: Fixture; account: string; lock: string; t0: number; records: TraceRecord[]; procs: Proc[]; paused: Set<number>; timers: ReturnType<typeof setTimeout>[]; halts: Array<() => void>; seeded?: boolean; cleaned?: boolean }
interface Proc { label: string; child: ReturnType<typeof Bun.spawn>; started: number; trace: string; done: Promise<{ code: number; out: string; err: string; ended: number }> }

function scene(name: string): Scene {
  const f = fixture(artifacts, name);
  writeProfile(f, { web: { type: "http", url: "http://127.0.0.1:9/mcp" } });
  mkdirSync(join(f.home, "Library"), { recursive: true });
  symlinkSync(join(homedir(), "Library", "Keychains"), join(f.home, "Library", "Keychains"), "dir");
  const account = `${ACCOUNT_PREFIX}${process.pid}-${randomUUID()}`;
  const s: Scene = { f, account, lock: join(f.home, ".fx", "mcp-credentials", "credentials-v3.lock"), t0: awakeMs(), records: [], procs: [], paused: new Set(), timers: [], halts: [] };
  openScenes.add(s);
  return s;
}

/**
 * The scenes that cleanup has not cleaned yet. A test that times out never
 * reaches its `finally`, so afterEach cleans its scene: no Keychain call is
 * left stopped, and no slowReads loop runs on (RULES.md R3.9).
 */
const openScenes = new Set<Scene>();
function cleanupOpenScenes() {
  for (const s of openScenes) cleanup(s);
}
afterEach(cleanupOpenScenes);

function note(s: Scene, event: string, data: Record<string, string | number>) {
  s.records.push({ event, data: { ...data, at: (data.at as number | undefined) ?? awakeMs() - s.t0 }, at: (data.at as number | undefined) ?? awakeMs() - s.t0 });
}

/** One `fx mcp list --json` (or `args`) against the scene's store, traced to its own file. */
function start(s: Scene, label: string, args = ["mcp", "list", "--json"]): Proc {
  const trace = join(s.f.base, `${label}.trace`);
  const env = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: s.f.home, USER: s.account, TMPDIR: process.env.TMPDIR ?? "/tmp",
    FX_NO_OPEN_BROWSER: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_TEST_SKIP_ONBOARDING: "1", FX_E2E_DISABLE_DOTENV: "1",
    FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "mcp,keychain", AI_GATEWAY_API_KEY: "fake-store-lock-key",
  };
  const started = awakeMs();
  const child = Bun.spawn([binary, ...args], { cwd: s.f.workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
  const done = Promise.all([child.exited, new Response(child.stdout).text(), new Response(child.stderr).text()])
    .then(([code, out, err]) => ({ code, out, err, ended: awakeMs() }));
  const proc = { label, child, started, trace, done };
  s.procs.push(proc);
  return proc;
}

/**
 * Slows each Keychain call the scene's fx processes make, each an
 * `osascript` child, by `pauseFor(n)` ms, n counting calls from 0, until
 * `stop`; with `only`, just the calls of that kind ("load" or "store"), the
 * others let go at once. `fx mcp list` makes one read per hold of the store
 * lock; other children, such as `security`'s Keychain check, go untouched.
 * Resolves `first` with the first slowed call's pid and its fx parent.
 */
/**
 * How slowReads and stopInKeychainCall find and tell apart the Keychain
 * calls, and read a call's state once its stop lands or misses; a test can
 * give its own.
 */
interface CallProbes { children(pid: number): number[]; executable(pid: number): string | null; argv(pid: number): string; stateAfterStop?(pid: number): string }
const osProbes: CallProbes = {
  children,
  executable,
  argv: (pid) => answered(spawnSync("ps", ["-ww", "-o", "args=", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 }), `ps -ww -o args= -p ${pid}`).stdout,
  stateAfterStop: (pid) => waitForStop(pid),
};

/// Stops `pid` with SIGSTOP and holds it in s.paused. A call that already
/// ended is not held: its pid is not ours to SIGKILL in cleanup, since it
/// can be reused. That is a call whose SIGSTOP fails, and also a zombie,
/// which takes a SIGSTOP but stays a zombie. A call that runs on and is not
/// stopped yet is still ours, so it is held. The pid joins s.paused as soon
/// as the SIGSTOP goes through, so cleanup ends it also when
/// `stateAfterStop`, which reads its `ps` state once the stop lands or
/// misses, throws. Returns whether it is held.
function stopHeld(s: Scene, pid: number, stateAfterStop: (pid: number) => string = waitForStop): boolean {
  try {
    process.kill(pid, "SIGSTOP");
  } catch {
    return false;
  }
  s.paused.add(pid);
  if (stopLanded(stateAfterStop(pid)) === "missed") {
    s.paused.delete(pid);
    return false;
  }
  return true;
}

/// stopHeld, and lets the call go after `ms`. Returns whether it is held.
function holdStopped(s: Scene, pid: number, ms: number, stateAfterStop: (pid: number) => string = waitForStop): boolean {
  if (!stopHeld(s, pid, stateAfterStop)) return false;
  // The SIGCONT's empty catch: the call can be gone by then, as when the
  // cleanup killed it first, and there is nothing left to continue.
  s.timers.push(setTimeout(() => { try { process.kill(pid, "SIGCONT"); } catch {} s.paused.delete(pid); }, ms));
  return true;
}

function slowReads(s: Scene, pauseFor: (n: number) => number, only?: "load" | "store", probes: CallProbes = osProbes) {
  const seen = new Set<number>();
  let calls = 0;
  let stopped = false;
  let failure: unknown;
  let resolveFirst: (v: { pid: number; parent: number }) => void = () => {};
  let rejectFirst: (error: unknown) => void = () => {};
  const first = new Promise<{ pid: number; parent: number }>((resolve, reject) => { resolveFirst = resolve; rejectFirst = reject; });
  // A test that only calls stop() still sees a loop failure there; this
  // keeps that failure from also being an unhandled rejection of `first`.
  first.catch(() => {});
  const halt = () => { stopped = true; };
  s.halts.push(halt);
  // Each call this loop stops is held by stopHeld's rule: it joins s.paused
  // at once, so cleanup ends it on every path, also when a later step here
  // throws, such as a ps that did not answer; and a call that ended, a
  // zombie or one that is gone, is not held.
  const stop = (pid: number) => stopHeld(s, pid, probes.stateAfterStop ?? waitForStop);
  const letGo = (pid: number) => {
    // The empty catch: the call can be gone by then, as when the cleanup
    // killed it first, and there is nothing left to continue.
    try { process.kill(pid, "SIGCONT"); } catch {}
    s.paused.delete(pid);
  };
  const ended = (async () => {
    try {
      while (!stopped) {
        for (const p of s.procs) {
          for (const pid of probes.children(p.child.pid)) {
            if (seen.has(pid)) continue;
            const exe = probes.executable(pid);
            // Forked but not yet exec'd: still fx; look again next time.
            if (exe === null || exe === binary || exe.endsWith("/fx")) continue;
            seen.add(pid);
            if (exe !== "/usr/bin/osascript") continue;
            if (only) {
              // Stopped before it reads its stdin, then told apart by its argv.
              if (!stop(pid)) continue;
              if (!probes.argv(pid).includes(` ${only} `)) {
                letGo(pid);
                continue;
              }
            }
            // A call is counted only once it is held, or let go on the
            // `only` path: a stop that missed leaves its number to the next
            // call, so the first call counted is the first one held.
            const ms = pauseFor(calls);
            if (ms > 0) {
              if (!only && !stop(pid)) continue;
              s.timers.push(setTimeout(() => letGo(pid), ms));
            } else if (only) letGo(pid);
            const n = calls++;
            if (n === 0) resolveFirst({ pid, parent: p.child.pid });
          }
        }
        await Bun.sleep(1);
      }
    } catch (error) {
      // The loop ends; the test sees the error through `first` or `stop`.
      failure = error;
      stopped = true;
      rejectFirst(error);
    }
  })();
  // A failure after `first` resolved is thrown by `stop`; `ended` settles
  // when the loop has stopped.
  return { first, ended, stop: () => { halt(); if (failure !== undefined) throw failure; } };
}

/** How long a stop the harness sends may take to land. */
const STOP_LANDS_MS = 2_000;

/**
 * `run` when ps answered with 0 or 1 (1 is a process that is gone). A ps
 * that timed out, that a signal ended, or that failed any other way throws,
 * so "" never stands for a ps that did not answer.
 */
function answered<T extends { status: number | null; signal: string | null; error?: Error }>(run: T, label: string): T {
  if (run.error || run.signal || (run.status !== 0 && run.status !== 1)) {
    const code = (run.error as NodeJS.ErrnoException | undefined)?.code;
    throw new Error(`${label} ${code === "ETIMEDOUT" || run.signal ? "did not answer" : "failed"}: ${code ?? (run.signal ? `ended by ${run.signal}` : `exit status ${run.status}`)}`, { cause: run.error });
  }
  return run;
}

/** The process's state letters from `ps`, "" once it is gone. */
function processState(pid: number): string {
  return answered(spawnSync("ps", ["-o", "stat=", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 }), `ps -o stat= -p ${pid}`).stdout.trim();
}

/**
 * Pure: whether a stop sent to a process has landed, from its `ps` state. A
 * stopped process shows `T`. A stop never lands on a process that is exiting
 * (`E`), one that ended (`psStateRuns`: a zombie, or one its parent is
 * reaping), or one that is gone, and until it lands the process still runs.
 */
function stopLanded(state: string): "stopped" | "missed" | "pending" {
  if (!psStateRuns(state) || state.includes("E")) return "missed";
  return state.startsWith("T") ? "stopped" : "pending";
}

/**
 * Pure: why a process is not stopped inside its Keychain call, or null when
 * it is. `state` is the `ps` state of the process the harness stopped, fx
 * itself or only the call's child; `listed` is whether fx still lists that
 * child. fx reaps the child before the call returns, and lets the store lock
 * go only after that.
 */
function notInKeychainCall(state: string, listed: boolean): string | null {
  const landed = stopLanded(state);
  if (landed === "pending") return `the stop never landed (ps state "${state}")`;
  if (landed === "missed") return `the stop missed (ps state "${state}")`;
  return listed ? null : "the call ended before the stop";
}

/** Polls `pid`'s state until a stop lands or misses, or STOP_LANDS_MS pass, without letting a timer run. */
function waitForStop(pid: number): string {
  const until = Date.now() + STOP_LANDS_MS;
  let state = processState(pid);
  while (stopLanded(state) === "pending" && Date.now() < until) {
    Bun.sleepSync(1);
    state = processState(pid);
  }
  return state;
}

/**
 * Stops `p` inside its first Keychain call, an `osascript` child: pauses the
 * child for `pauseMs` and, with `freeze`, stops `p` itself. On a busy machine
 * the harness can find the child only after its call is done, and then the
 * stop holds nothing. So in the same step, before a timer can resume the
 * child, it checks that the stop landed while fx still lists the child, and
 * otherwise throws the reason; such a run never reaches TLC. Returns the
 * child's pid.
 */
async function stopInKeychainCall(s: Scene, p: Proc, opts: { pauseMs: number; freeze?: boolean }, probes: CallProbes = osProbes): Promise<number> {
  const passed = new Set<number>();
  const deadline = Date.now() + 10_000;
  const stateAfterStop = probes.stateAfterStop ?? waitForStop;
  while (Date.now() < deadline) {
    for (const pid of probes.children(p.child.pid)) {
      if (passed.has(pid)) continue;
      const exe = probes.executable(pid);
      // Forked but not yet exec'd: still fx; look again next time.
      if (exe === null || exe === binary || exe.endsWith("/fx")) continue;
      passed.add(pid);
      if (exe !== "/usr/bin/osascript") continue;
      // A call that ended before its stop holds nothing, so fx is not frozen
      // after it: fx could be letting the lock go.
      // The call's state as the hold read it, so it is not read twice.
      let held = "";
      if (!holdStopped(s, pid, opts.pauseMs, (call) => (held = stateAfterStop(call)))) throw new Error(`${p.label} was not stopped inside its Keychain call: the call ended before its stop`);
      // The empty catch: fx can be gone by then, and the state read next
      // says so ("" is a stop that missed).
      if (opts.freeze) try { process.kill(p.child.pid, "SIGSTOP"); } catch {}
      const state = opts.freeze ? stateAfterStop(p.child.pid) : held;
      const reason = notInKeychainCall(state, probes.children(p.child.pid).includes(pid));
      if (reason) throw new Error(`${p.label} was not stopped inside its Keychain call: ${reason}`);
      return pid;
    }
    await Bun.sleep(1);
  }
  throw new Error(`${p.label} made no Keychain call to stop`);
}

test("a stop counts only when it landed while the Keychain call still ran", () => {
  // Stopped with the call's child still listed: fx is inside its hold.
  expect(notInKeychainCall("T", true)).toBeNull();
  expect(notInKeychainCall("T+", true)).toBeNull();
  // fx stopped after it reaped the child, so it may be letting the lock go:
  // the order behind "VIOLATES broken=NoGiveUpOnLiveHolder" in a frozen run.
  expect(notInKeychainCall("T", false)).toBe("the call ended before the stop");
  // A stop sent to a child that had already ended its call.
  expect(notInKeychainCall("Z", true)).toBe('the stop missed (ps state "Z")');
  // Or one that its parent was reaping, which Linux shows for a moment.
  expect(notInKeychainCall("X", true)).toBe('the stop missed (ps state "X")');
  expect(notInKeychainCall("RE", true)).toBe('the stop missed (ps state "RE")');
  expect(notInKeychainCall("", false)).toBe('the stop missed (ps state "")');
  // Still running when the wait for the stop ran out.
  expect(notInKeychainCall("S", true)).toBe('the stop never landed (ps state "S")');
});

// The same Security calls fx's osascript helper makes, for the throwaway account.
const KEYCHAIN_SCRIPT = `
ObjC.import("Security");
ObjC.import("Foundation");
const object = (value) => ObjC.castRefToObject(value);
function run(argv) {
  const query = $.NSMutableDictionary.alloc.init;
  query.setObjectForKey(object($.kSecClassGenericPassword), object($.kSecClass));
  query.setObjectForKey($(argv[1]), object($.kSecAttrAccount));
  query.setObjectForKey($(argv[2]), object($.kSecAttrService));
  if (argv[0] === "delete") {
    const status = $.SecItemDelete(query);
    if (status !== 0 && status !== -25300) throw new Error("keychain status=" + status);
    return "";
  }
  if (argv[0] === "load") {
    query.setObjectForKey($.NSNumber.numberWithBool(true), object($.kSecReturnData));
    query.setObjectForKey(object($.kSecMatchLimitOne), object($.kSecMatchLimit));
    const found = Ref();
    const status = $.SecItemCopyMatching(query, found);
    if (status === -25300) return "";
    if (status !== 0) throw new Error("keychain status=" + status);
    return $.NSString.alloc.initWithDataEncoding(ObjC.castRefToObject(found[0]), $.NSUTF8StringEncoding).js;
  }
  const secret = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
  const update = $.NSMutableDictionary.alloc.init;
  update.setObjectForKey(secret, object($.kSecValueData));
  if ($.SecItemUpdate(query, update) === 0) return "";
  query.setObjectForKey(secret, object($.kSecValueData));
  const status = $.SecItemAdd(query, null);
  if (status !== 0) throw new Error("keychain status=" + status);
  return "";
}`;

/** Stores, deletes, or loads (returning its text, "" when there is none) the scene's Keychain item. */
function keychainItem(s: Scene, op: "store" | "delete" | "load", text = ""): string {
  if (!s.account.startsWith(ACCOUNT_PREFIX)) throw new Error("refusing to touch a non-test MCP Keychain account");
  const r = spawnSync("/usr/bin/osascript", ["-l", "JavaScript", "-e", KEYCHAIN_SCRIPT, op, s.account, SERVICE], {
    input: text, encoding: "utf8", env: { ...process.env, HOME: s.f.home, USER: s.account },
  });
  if (r.status !== 0) {
    const cause = r.stderr?.trim() || r.error?.message || (r.signal ? `killed by ${r.signal}` : `exit status ${r.status}`);
    throw new Error(`keychain ${op} failed: ${cause}`);
  }
  return r.stdout.trim();
}

/** Saves web's login, and with `big` another server's of about 400 KB, larger than a pipe's buffer. */
function seedLogin(s: Scene, big = false) {
  const credential = (url: string, access = "a") => JSON.stringify({ access, refresh: "r", expires_at_ms: null, token_endpoint: `${url}/token`, revocation_endpoint: null, resource: `${url}/mcp`, client_id: "c", client_secret: null, method: "none" });
  const servers = [{ name: "web", url: "http://127.0.0.1:9/mcp", credential: credential("http://127.0.0.1:9") }];
  if (big) servers.push({ name: "big", url: "http://127.0.0.1:8/mcp", credential: credential("http://127.0.0.1:8", "x".repeat(400_000)) });
  keychainItem(s, "store", JSON.stringify({ version: 1, servers }));
  s.seeded = true;
}
const webSaved = (s: Scene) => keychainItem(s, "load").includes('"name":"web"');

/** Holds the lock from another process with no stamp, as an older fx does, for `seconds`. */
async function holdWithoutStamp(s: Scene, seconds: number) {
  mkdirSync(join(s.f.home, ".fx", "mcp-credentials"), { recursive: true, mode: 0o700 });
  const holder = Bun.spawn(["perl", "-e", 'use Fcntl qw(:flock); open(my $f, ">>", $ARGV[0]) or die; flock($f, LOCK_EX) or die; $| = 1; print "held\\n"; sleep $ARGV[1];', s.lock, String(seconds)], { stdout: "pipe" });
  const { value } = await holder.stdout.getReader().read();
  expect(new TextDecoder().decode(value)).toBe("held\n");
  return holder;
}

interface Seen { label: string; takes: { at: number; started: number }[]; stamps: number[]; releases: number[]; giveups: { at: number; started: number }[]; readFailed: boolean; events: { event: string; at: number; started?: number }[] }

/** The process's lock trace lines, on the scene's clock, also in the order it wrote them. */
function seen(s: Scene, p: Proc): Seen {
  const text = existsSync(p.trace) ? readFileSync(p.trace, "utf8") : "";
  const out: Seen = { label: p.label, takes: [], stamps: [], releases: [], giveups: [], readFailed: /\[keychain\] load failed/.test(text), events: [] };
  for (const line of text.split("\n")) {
    let m = /MCP store lock taken stamp=(\d+) started=(\d+)/.exec(line);
    if (m) out.events.push({ event: "take", at: Number(m[1]) - s.t0, started: Number(m[2]) - s.t0 });
    m = /MCP store lock stamped stamp=(\d+)/.exec(line);
    if (m) out.events.push({ event: "stamp", at: Number(m[1]) - s.t0 });
    m = /MCP store lock released stamp=\d+ at=(\d+)/.exec(line);
    if (m) out.events.push({ event: "release", at: Number(m[1]) - s.t0 });
    m = /MCP store lock given up stamp=\S+ started=(\d+) at=(\d+)/.exec(line);
    if (m) out.events.push({ event: "giveup", at: Number(m[2]) - s.t0, started: Number(m[1]) - s.t0 });
  }
  for (const e of out.events) {
    if (e.event === "take") out.takes.push({ at: e.at, started: e.started! });
    else if (e.event === "giveup") out.giveups.push({ at: e.at, started: e.started! });
    else ({ stamp: out.stamps, release: out.releases } as Record<string, number[]>)[e.event]!.push(e.at);
  }
  return out;
}

/** Waits until the scene's clock is past every record that `procs`, which have ended, wrote (`pastRecords`). */
async function afterRecordsOf(s: Scene, procs: Proc[]) {
  await pastRecords(procs.flatMap((p) => seen(s, p).events.map((e) => e.at)), () => awakeMs() - s.t0);
}

/** Waits for every process, folds their lines into the trace, and has TLC check it. */
async function finish(s: Scene): Promise<{ verdict: Verdict; seen: Seen[]; results: Awaited<Proc["done"]>[] }> {
  const results = await Promise.all(s.procs.map((p) => p.done));
  const all = s.procs.map((p) => seen(s, p));
  for (const [k, p] of s.procs.entries()) {
    const v = all[k]!;
    // The stamps are on the clock this harness reads: each lies inside its process's life.
    for (const t of v.takes) {
      expect(t.at + s.t0).toBeGreaterThanOrEqual(p.started - 5);
      expect(t.at + s.t0).toBeLessThanOrEqual(results[k]!.ended + 5);
    }
    for (const e of v.events) {
      s.records.push({ event: e.event, data: { p: p.label, at: e.at, ...(e.started === undefined ? {} : { started: e.started }) }, at: e.at });
    }
  }
  const verdict = await checkTrace({
    module: "StoreLockBudget", records: traceOrder(s.records), dir: join(s.f.base, "trace"),
    constants: { ObsBudget: BUDGET, ObsSlack: SLACK, ObsTolerance: TOLERANCE },
  });
  save(join(s.f.base, "seen.json"), { seen: all, results: results.map((r) => ({ code: r.code, err: r.err })) });
  console.log(`${s.f.base}: ${verdict.verdict}${verdict.broken ? ` broken=${verdict.broken.join(",")}` : ""} records=${verdict.records}`);
  return { verdict, seen: all, results };
}

function cleanup(s: Scene) {
  if (s.cleaned) return;
  s.cleaned = true;
  openScenes.delete(s);
  for (const halt of s.halts) halt();
  if (s.seeded) try { keychainItem(s, "delete"); } catch (err) { console.log(String(err)); }
  for (const t of s.timers) clearTimeout(t);
  // Each call still in `paused` is still stopped, so its pid is still that
  // call: SIGKILL ends it at once, also while it is stopped. The empty
  // catch: a call that SIGKILL cannot reach (ESRCH) has ended already.
  for (const pid of s.paused) try { process.kill(pid, "SIGKILL"); } catch {}
  s.paused.clear();
  // The empty catch: an fx that has exited already gives ESRCH, and there is
  // nothing left to continue or end.
  for (const p of s.procs) try { process.kill(p.child.pid, "SIGCONT"); p.child.kill("SIGKILL"); } catch {}
  // The empty catch: a scene whose Keychains link was not made, or is gone
  // already, gives ENOENT, and there is nothing to remove.
  try { unlinkSync(join(s.f.home, "Library", "Keychains")); } catch {}
}

const totals = (all: Seen[]) => ({
  takes: all.reduce((n, v) => n + v.takes.length, 0),
  releases: all.reduce((n, v) => n + v.releases.length, 0),
  giveups: all.reduce((n, v) => n + v.giveups.length, 0),
});

/** Waits until `p` took the store lock `n` times. */
async function waitForTake(p: Proc, s: Scene, timeoutMs: number, n = 1) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (seen(s, p).takes.length >= n) return;
    await Bun.sleep(10);
  }
  throw new Error(`${p.label} never took the store lock`);
}

test.skipIf(!darwin)("a slow Keychain read: the waiters take the lock in turn and none gives up", async () => {
  const s = scene("slb-slow");
  try {
    const slow = slowReads(s, (n) => (n === 0 ? 5_000 : 0));
    const holder = start(s, "holder");
    await slow.first;
    await waitForTake(holder, s, 10_000);
    for (const k of [1, 2, 3]) start(s, `waiter${k}`);
    const { verdict, seen: all, results } = await finish(s);
    slow.stop();
    expect(results.map((r) => r.code)).toEqual([0, 0, 0, 0]);
    expect(totals(all)).toEqual({ takes: 4, releases: 4, giveups: 0 });
    expect(verdict.verdict).toBe("ACCEPTED");
  } finally { cleanup(s); }
}, 90_000);

test.skipIf(!darwin)("a Keychain read that hangs past the budget is cut at it, and the waiters go on", async () => {
  const s = scene("slb-hang");
  try {
    const holder = start(s, "holder");
    await stopInKeychainCall(s, holder, { pauseMs: 16_000 });
    await waitForTake(holder, s, 10_000);
    for (const k of [1, 2]) start(s, `waiter${k}`);
    const { verdict, seen: all } = await finish(s);
    const h = all[0]!;
    expect(h.readFailed).toBe(true);
    // Cut by its hold's deadline, not its read's own 10 s from a later start.
    expect(h.releases[0]! - h.takes[0]!.at).toBeLessThanOrEqual(BUDGET + TOLERANCE);
    expect(totals(all)).toEqual({ takes: 3, releases: 3, giveups: 0 });
    expect(verdict.verdict).toBe("ACCEPTED");
  } finally { cleanup(s); }
}, 90_000);

for (let rep = 0; rep < Math.max(1, repetitions); rep++) {
  test.skipIf(!darwin)(`holders taking turns outlast a waiter's own 12 s and it still waits (seed ${rep})`, async () => {
    const s = scene(`slb-turns-${rep}`);
    try {
      // The first read slowed is held 8 s, so the processes after it are all
      // waiting before it ends. On a busy machine the first reads can finish
      // before they're seen and slowed, and with five processes and no long
      // first hold the last waiter then waited only about 9 s. Seeded: each
      // read after it is slowed 3 to 6 s; six processes queue, about 30 s.
      let seed = 0x5eed + rep;
      const next = () => ((seed = (seed * 1103515245 + 12345) % 2 ** 31) / 2 ** 31);
      const pauses = [8_000, ...Array.from({ length: 5 }, () => 3_000 + Math.floor(next() * 3_000))];
      save(join(s.f.base, "pauses.json"), pauses);
      const slow = slowReads(s, (n) => pauses[n] ?? 0);
      for (const k of [0, 1, 2, 3, 4, 5]) start(s, `p${k}`);
      const { verdict, seen: all } = await finish(s);
      slow.stop();
      const t = totals(all);
      expect(t).toEqual({ takes: 6, releases: 6, giveups: 0 });
      // The last process waited longer than 12 s from its own start.
      const longest = Math.max(...all.map((v) => (v.takes[0]?.at ?? 0) - (v.takes[0]?.started ?? 0)));
      save(join(s.f.base, "longest-wait.json"), { longest });
      expect(longest).toBeGreaterThan(BUDGET + SLACK);
      expect(verdict.verdict).toBe("ACCEPTED");
    } finally { cleanup(s); }
  }, 120_000);
}

test.skipIf(!darwin)("eight waiters behind slowed reads all get the lock", async () => {
  const s = scene("slb-stress");
  try {
    const slow = slowReads(s, () => 1_800);
    for (const k of [0, 1, 2, 3, 4, 5, 6, 7]) start(s, `p${k}`);
    const { verdict, seen: all, results } = await finish(s);
    slow.stop();
    expect(results.every((r) => r.code === 0)).toBe(true);
    expect(totals(all)).toEqual({ takes: 8, releases: 8, giveups: 0 });
    const waits = all.map((v) => (v.takes[0]?.at ?? 0) - (v.takes[0]?.started ?? 0)).sort((a, b) => a - b);
    save(join(s.f.base, "waits.json"), waits);
    console.log(`waits ms: ${waits.join(" ")}`);
    expect(verdict.verdict).toBe("ACCEPTED");
  } finally { cleanup(s); }
}, 120_000);

test.skipIf(!darwin)("a hundred fx reading the store at once all get the lock", async () => {
  const s = scene("slb-hundred");
  try {
    // As many windows refreshing their logins together; none is slowed.
    for (let k = 0; k < 100; k++) start(s, `p${k}`);
    const { verdict, seen: all, results } = await finish(s);
    expect(results.every((r) => r.code === 0)).toBe(true);
    expect(totals(all)).toEqual({ takes: 100, releases: 100, giveups: 0 });
    const waits = all.map((v) => (v.takes[0]?.at ?? 0) - (v.takes[0]?.started ?? 0)).sort((a, b) => a - b);
    console.log(`longest wait ms: ${waits.at(-1)}`);
    expect(verdict.verdict).toBe("ACCEPTED");
  } finally { cleanup(s); }
}, 240_000);

test.skipIf(!darwin)("a frozen holder: waiters give up 12 s after they start waiting, not before", async () => {
  const s = scene("slb-frozen");
  try {
    const holder = start(s, "holder");
    // ctrl+z: the holder itself stops, with the lock, inside its read.
    await stopInKeychainCall(s, holder, { pauseMs: 3_000, freeze: true });
    note(s, "freeze", { p: "holder" });
    await waitForTake(holder, s, 10_000);
    for (const k of [1, 2]) start(s, `waiter${k}`);
    const waiters = s.procs.slice(1);
    await Promise.all(waiters.map((w) => w.done));
    // Noted before the holder runs again, so its release never comes first.
    await afterRecordsOf(s, waiters);
    note(s, "thaw", { p: "holder" });
    process.kill(holder.child.pid, "SIGCONT");
    const { verdict, seen: all } = await finish(s);
    expect(totals(all).giveups).toBe(2);
    expect(verdict.verdict).toBe("ACCEPTED");
  } finally { cleanup(s); }
}, 90_000);

test.skipIf(!darwin)("a holder killed mid-hold: the next waiter takes the lock at once", async () => {
  const s = scene("slb-kill");
  let read = 0;
  try {
    const holder = start(s, "holder");
    read = await stopInKeychainCall(s, holder, { pauseMs: 30_000 });
    await waitForTake(holder, s, 10_000);
    for (const k of [1, 2]) start(s, `waiter${k}`);
    await Bun.sleep(2_000);
    // Its Keychain child stays behind, still paused, as after a crash: the
    // lock must go with fx itself, not wait for the child.
    // Noted before it is sent: the kill frees the lock at once, and a waiter's take must not come first.
    note(s, "kill", { p: "holder" });
    holder.child.kill("SIGKILL");
    const killedAt = awakeMs() - s.t0;
    await Promise.all(s.procs.slice(1).map((p) => p.done));
    // The store is left readable: one more list reads it.
    start(s, "after");
    const { verdict, seen: all, results } = await finish(s);
    const firstTake = Math.min(...all.slice(1, 3).map((v) => v.takes[0]?.at ?? Infinity));
    expect(firstTake - killedAt).toBeLessThan(TOLERANCE);
    expect(totals(all).giveups).toBe(0);
    expect(results.at(-1)!.code).toBe(0);
    expect(verdict.verdict).toBe("ACCEPTED");
  } finally {
    cleanup(s);
    // The empty catch: the read call has ended already, by the cleanup's own
    // SIGKILL or by itself (ESRCH), and there is nothing left to end.
    if (read > 1) try { process.kill(read, "SIGKILL"); } catch {}
  }
}, 90_000);

test.skipIf(!darwin)("an older fx holds the lock with no stamp: waiters give up 12 s after their own start", async () => {
  const s = scene("slb-older");
  try {
    // A stamp from earlier, before the waiters start.
    start(s, "earlier");
    await s.procs[0]!.done;
    const holder = await holdWithoutStamp(s, 16);
    note(s, "foreign", { p: "older" });
    for (const k of [1, 2]) start(s, `waiter${k}`);
    await Promise.all(s.procs.slice(1).map((p) => p.done));
    await afterRecordsOf(s, s.procs.slice(1));
    note(s, "foreign_release", { p: "older" });
    holder.kill();
    const { verdict, seen: all } = await finish(s);
    expect(totals(all).giveups).toBe(2);
    expect(verdict.verdict).toBe("ACCEPTED");
  } finally { cleanup(s); }
}, 90_000);

test.skipIf(!darwin)("garbage in the lock file counts as no stamp", async () => {
  const s = scene("slb-garbage");
  try {
    mkdirSync(join(s.f.home, ".fx", "mcp-credentials"), { recursive: true, mode: 0o700 });
    // Read as a stamp, these bytes lie far in the future.
    writeFileSync(s.lock, "garbage!", { mode: 0o600 });
    note(s, "scribble", { p: "harness" });
    const holder = await holdWithoutStamp(s, 16);
    note(s, "foreign", { p: "older" });
    start(s, "waiter");
    await s.procs[0]!.done;
    await afterRecordsOf(s, [s.procs[0]!]);
    note(s, "foreign_release", { p: "older" });
    holder.kill();
    const { verdict, seen: all } = await finish(s);
    const g = all[0]!.giveups[0]!;
    expect(g.at - g.started).toBeGreaterThanOrEqual(BUDGET + SLACK - TOLERANCE);
    expect(g.at - g.started).toBeLessThanOrEqual(BUDGET + SLACK + TOLERANCE);
    expect(verdict.verdict).toBe("ACCEPTED");
  } finally { cleanup(s); }
}, 90_000);

test.skipIf(!darwin)("a lone fx whose Keychain read and write take 6 s each signs out", async () => {
  const s = scene("slb-lone");
  try {
    // web's login is saved, so signing out reads the store and writes it back.
    seedLogin(s);
    // Each call takes 6 s, inside the 10 s a call has; the hold takes 12.
    const slow = slowReads(s, () => 6_000);
    start(s, "logout", ["mcp", "logout", "web"]);
    const { verdict, seen: all, results } = await finish(s);
    slow.stop();
    expect(results[0]!.code).toBe(0);
    expect(webSaved(s)).toBe(false);
    expect(readFileSync(s.procs[0]!.trace, "utf8")).not.toMatch(/\[keychain\] store failed|MCP credential not removed/);
    const t = totals(all);
    expect(t.giveups).toBe(0);
    expect(t.releases).toBe(t.takes);
    expect(verdict.verdict).toBe("ACCEPTED");
  } finally { cleanup(s); }
}, 90_000);

test.skipIf(!darwin)("a hold with two slow Keychain calls saves, and a waiter behind it waits", async () => {
  const s = scene("slb-two-calls");
  try {
    seedLogin(s);
    const slow = slowReads(s, () => 6_000);
    const logout = start(s, "logout", ["mcp", "logout", "web"]);
    // Signing out reads the store under the lock three times, then removes
    // the login: a read and a write in one hold, 12 s together.
    await waitForTake(logout, s, 40_000, 4);
    start(s, "waiter");
    const { verdict, seen: all, results } = await finish(s);
    slow.stop();
    expect(results.map((r) => r.code)).toEqual([0, 0]);
    expect(webSaved(s)).toBe(false);
    expect(totals(all).giveups).toBe(0);
    // The last hold stamped before each of its two calls and lasted longer
    // than one call's 10 s, and the waiter waited it out.
    const l = all[0]!;
    const taken = l.takes.at(-1)!.at;
    expect(l.stamps.filter((t) => t >= taken).length).toBe(2);
    expect(l.releases.at(-1)! - taken).toBeGreaterThan(BUDGET);
    const w = all[1]!.takes[0]!;
    expect(w.at).toBeGreaterThanOrEqual(l.releases.at(-1)!);
    expect(w.at - w.started).toBeGreaterThan(BUDGET);
    expect(verdict.verdict).toBe("ACCEPTED");
  } finally { cleanup(s); }
}, 120_000);

test.skipIf(!darwin)("a store write to an osascript that doesn't read its stdin ends 10 s after its stamp", async () => {
  const s = scene("slb-stuck-write");
  const stopped: number[] = [];
  try {
    // A document larger than the pipe's buffer: the write blocks on a reader that's stopped.
    seedLogin(s, true);
    const slow = slowReads(s, () => 25_000, "store");
    const logout = start(s, "logout", ["mcp", "logout", "web"]);
    const write = await slow.first;
    stopped.push(write.pid);
    start(s, "waiter");
    const { verdict, seen: all, results } = await finish(s);
    slow.stop();
    expect(results[1]!.code).toBe(0);
    expect(totals(all).giveups).toBe(0);
    const held = all[0]!;
    const lastStamp = Math.max(...held.takes.map((t) => t.at), ...held.stamps);
    expect(held.releases[0]! - lastStamp).toBeLessThanOrEqual(BUDGET + TOLERANCE);
    expect(readFileSync(logout.trace, "utf8")).toMatch(/\[keychain\] store failed/);
    // The stopped osascript went with the write.
    expect(stopped.filter((pid) => { try { process.kill(pid, 0); return true; } catch { return false; } })).toEqual([]);
    expect(verdict.verdict).toBe("ACCEPTED");
  } finally { cleanup(s); }
}, 120_000);

// The deep review of #5042, FOLLOW-UP 5: a ps that failed right after the
// SIGSTOP left the Keychain call stopped, out of `paused`, and the loop's
// error was an unhandled rejection. Real processes stand in for fx and its
// osascript child, and the ps probe throws.
test("a Keychain call stopped before its ps fails is reported, and the cleanup ends it", async () => {
  const fxStandIn = Bun.spawn(["sleep", "30"]);
  const call = Bun.spawn(["sleep", "30"]);
  const s = { procs: [{ child: fxStandIn }], paused: new Set<number>(), timers: [], halts: [] } as unknown as Scene;
  openScenes.add(s);
  const failed = new Error(`ps -ww -o args= -p ${call.pid} did not answer: ETIMEDOUT`);
  try {
    const slow = slowReads(s, () => 1_000, "load", {
      children: (pid) => (pid === fxStandIn.pid ? [call.pid] : []),
      executable: () => "/usr/bin/osascript",
      argv: () => { throw failed; },
    });
    expect(await slow.first.then(() => null, (error) => error)).toBe(failed);
    expect(() => slow.stop()).toThrow(failed);
    expect(s.paused.has(call.pid)).toBe(true);
    // The SIGSTOP lands a moment after the kill, and under load ps can still
    // read "R" first (the #5181 gate), so wait for it as holdStopped does.
    waitForStop(call.pid);
    expect(processState(call.pid)).toStartWith("T");
  } finally {
    cleanupOpenScenes();
  }
  expect(openScenes.has(s)).toBe(false);
  await Promise.all([call.exited, fxStandIn.exited]);
  expect(call.signalCode).toBe("SIGKILL");
  expect(fxStandIn.signalCode).toBe("SIGKILL");
  // A second cleanup, as from afterEach after the test's own, does nothing.
  cleanup(s);
});

test("a Keychain call that the loop lets go at once leaves paused, and the loop stops with the scene", async () => {
  const fxStandIn = Bun.spawn(["sleep", "30"]);
  const call = Bun.spawn(["sleep", "30"]);
  const s = { procs: [{ child: fxStandIn }], paused: new Set<number>(), timers: [], halts: [] } as unknown as Scene;
  openScenes.add(s);
  let looks = 0;
  const looked = Promise.withResolvers<void>();
  let ended: Promise<void> | undefined;
  try {
    const slow = slowReads(s, () => 0, "store", {
      children: (pid) => {
        looks += 1;
        if (looks === 5) looked.resolve();
        return pid === fxStandIn.pid ? [call.pid] : [];
      },
      executable: () => "/usr/bin/osascript",
      argv: () => "osascript -l JavaScript - load ",
    });
    ended = slow.ended;
    await looked.promise;
    expect(s.paused.size).toBe(0);
    expect(processState(call.pid)).not.toStartWith("T");
  } finally {
    // The cleanup alone stops the loop, as when a test fails before its own stop().
    cleanup(s);
  }
  await ended;
  call.kill("SIGKILL");
  await call.exited;
});

test("a Keychain call that ended before its SIGSTOP is not held for the cleanup", async () => {
  // The deep review of #5132: stopInKeychainCall held a call in s.paused also
  // when its SIGSTOP failed, so cleanup would SIGKILL a pid that was gone.
  const s = { procs: [], paused: new Set<number>(), timers: [], halts: [] } as unknown as Scene;
  openScenes.add(s);
  const gone = Bun.spawn(["true"]);
  await gone.exited;
  const call = Bun.spawn(["sleep", "30"]);
  try {
    expect(holdStopped(s, gone.pid, 1_000)).toBe(false);
    expect(s.paused.has(gone.pid)).toBe(false);
    expect(holdStopped(s, call.pid, 60_000)).toBe(true);
    expect([...s.paused]).toEqual([call.pid]);
    expect(processState(call.pid)).toStartWith("T");
  } finally {
    cleanupOpenScenes();
  }
  await call.exited;
  expect(call.signalCode).toBe("SIGKILL");
});

test("a Keychain call that has ended but is not reaped yet is not held for the cleanup", async () => {
  // The #5181 gate: a zombie takes a SIGSTOP, so it was held, and cleanup
  // would SIGKILL its pid after its parent reaped it. The parent forks a
  // child that ends at once, prints its pid, and never reaps it. (An sh that
  // does `true &` and then `exec sleep` can reap the child before the exec,
  // and a macOS runner's python3 can be a stub that prints nothing; perl is
  // on every runner.)
  const s = { procs: [], paused: new Set<number>(), timers: [], halts: [] } as unknown as Scene;
  openScenes.add(s);
  const parent = Bun.spawn(["perl", "-MPOSIX", "-e", "$| = 1; my $pid = fork() // die; POSIX::_exit(0) if $pid == 0; print \"$pid\\n\"; POSIX::pause();"], { stdout: "pipe" });
  const call = Bun.spawn(["sleep", "30"]);
  try {
    const reader = parent.stdout.getReader();
    let printed = "";
    while (!printed.includes("\n")) {
      const { value, done } = await reader.read();
      if (done) break;
      printed += new TextDecoder().decode(value);
    }
    reader.releaseLock();
    const zombie = Number(printed.trim());
    expect(Number.isInteger(zombie) && zombie > 0, `the zombie's parent printed ${JSON.stringify(printed)}`).toBe(true);
    // waitForStop polls until the state is a stop or a miss. Here it is a
    // miss: Z on Linux and on most Macs, and no process at all on CI's macOS
    // runner, where the ended child does not stay a zombie that ps shows.
    expect(stopLanded(waitForStop(zombie))).toBe("missed");
    expect(holdStopped(s, zombie, 60_000)).toBe(false);
    expect(s.paused.has(zombie)).toBe(false);
    // The zombie case on every system: a call whose state after the stop is Z
    // is not held, though its SIGSTOP went through.
    expect(holdStopped(s, call.pid, 60_000, () => "Z")).toBe(false);
    expect(s.paused.has(call.pid)).toBe(false);
    process.kill(call.pid, "SIGCONT");
    // A live call is still held and stopped, so the cleanup ends it.
    expect(holdStopped(s, call.pid, 60_000)).toBe(true);
    expect([...s.paused]).toEqual([call.pid]);
  } finally {
    cleanupOpenScenes();
    parent.kill("SIGKILL");
    // Our own sleep, also when it was not held because the test failed.
    call.kill("SIGKILL");
  }
  await Promise.all([parent.exited, call.exited]);
  expect(call.signalCode).toBe("SIGKILL");
});

test("a Keychain call that runs on and is not stopped yet is still held", async () => {
  // The #5181 gate: only a call that ended is let go. A live call whose stop
  // has not landed, as a traced one shows "t", is still ours, so it is held
  // and the cleanup ends it.
  const s = { procs: [], paused: new Set<number>(), timers: [], halts: [] } as unknown as Scene;
  openScenes.add(s);
  const call = Bun.spawn(["sleep", "30"]);
  try {
    for (const state of ["S", "R", "t"]) {
      s.paused.clear();
      expect(holdStopped(s, call.pid, 60_000, () => state)).toBe(true);
      expect([...s.paused]).toEqual([call.pid]);
    }
  } finally {
    cleanupOpenScenes();
    // Our own sleep, also when it was not held because the test failed.
    call.kill("SIGKILL");
  }
  await call.exited;
  expect(call.signalCode).toBe("SIGKILL");
});

test("a Keychain call whose state cannot be read after its stop stays held, and the cleanup ends it", async () => {
  // The deep review of #5181, BLOCKING 1: holdStopped added the pid to
  // s.paused only after it read the state, so a ps that did not answer left
  // the call stopped and out of reach of the cleanup.
  const s = { procs: [], paused: new Set<number>(), timers: [], halts: [] } as unknown as Scene;
  openScenes.add(s);
  const call = Bun.spawn(["sleep", "30"]);
  const failed = new Error(`ps -o stat= -p ${call.pid} did not answer: ETIMEDOUT`);
  let held = false;
  try {
    expect(() => holdStopped(s, call.pid, 60_000, () => { throw failed; })).toThrow(failed);
    held = s.paused.has(call.pid);
    expect(held).toBe(true);
    // The call is stopped, so only the cleanup can end it.
    expect(waitForStop(call.pid)).toStartWith("T");
  } finally {
    cleanupOpenScenes();
    // Our own sleep, when the test failed before the cleanup could hold it.
    if (!held) call.kill("SIGKILL");
  }
  await call.exited;
  expect(call.signalCode).toBe("SIGKILL");
});

test("a Keychain call that slowReads stops after it ended is not held for the cleanup", async () => {
  // The deep review of #5181, FOLLOW-UP 2: slowReads' own stop held every
  // call whose SIGSTOP went through, also a zombie, whose pid its parent can
  // reap and the system reuse before the cleanup's SIGKILL. It now holds by
  // holdStopped's rule. The probe reads `call` as a zombie.
  // The deep review of #5319, BLOCKING 1: with no `only`, a call was counted
  // before its stop, so a stop that missed took number 0, the live call
  // after it got pauseFor(1) and was not slowed as the first, and `first`
  // never resolved. A live call is listed after the zombie here, from the
  // sixth look on: it is the first one counted, gets pauseFor(0), is held,
  // and is let go after its pause.
  for (const only of [undefined, "load"] as const) {
    const fxStandIn = Bun.spawn(["sleep", "30"]);
    const call = Bun.spawn(["sleep", "30"]);
    const live = Bun.spawn(["sleep", "30"]);
    const s = { procs: [{ child: fxStandIn }], paused: new Set<number>(), timers: [], halts: [] } as unknown as Scene;
    openScenes.add(s);
    let looks = 0;
    let wasHeld = false;
    const looked = Promise.withResolvers<void>();
    // `shown` is the look that first listed the live call; by the look after
    // it, the loop has dealt with it.
    let shown = 0;
    let liveHeld = false;
    const lookedAfterLive = Promise.withResolvers<void>();
    const liveLetGo = Promise.withResolvers<void>();
    const asked: number[] = [];
    let ended: Promise<void> | undefined;
    try {
      const slow = slowReads(s, (n) => { asked.push(n); return n === 0 ? 50 : 60_000; }, only, {
        children: (pid) => {
          wasHeld ||= s.paused.has(call.pid);
          if (s.paused.has(live.pid)) liveHeld = true;
          else if (liveHeld) liveLetGo.resolve();
          looks += 1;
          if (looks === 5) looked.resolve();
          if (shown > 0 && looks === shown + 1) lookedAfterLive.resolve();
          if (pid !== fxStandIn.pid) return [];
          if (looks < 6) return [call.pid];
          shown ||= looks;
          return [call.pid, live.pid];
        },
        executable: () => "/usr/bin/osascript",
        argv: () => "osascript -l JavaScript - load ",
        stateAfterStop: (pid) => (pid === call.pid ? "Z" : waitForStop(pid)),
      });
      ended = slow.ended;
      // A call that is not held is not counted either, so `first` never
      // resolves for it; with `only`, a missed stop would still count it.
      let counted = false;
      slow.first.then(() => { counted = true; }, () => {});
      await looked.promise;
      expect(wasHeld || s.paused.has(call.pid), `only=${only}`).toBe(false);
      expect(counted, `only=${only}`).toBe(false);
      await lookedAfterLive.promise;
      // The live call is the first counted, and pauseFor got 0 for it.
      expect(await Promise.race([slow.first, Promise.resolve(null)]), `only=${only}`).toEqual({ pid: live.pid, parent: fxStandIn.pid });
      expect(asked, `only=${only}`).toEqual(only === undefined ? [0, 0] : [0]);
      // It is held for its pause, then let go.
      await liveLetGo.promise;
      expect(liveHeld, `only=${only}`).toBe(true);
      expect(processState(live.pid), `only=${only}`).not.toStartWith("T");
      slow.stop();
    } finally {
      cleanup(s);
      // Our own sleeps: the probe's zombie is a stopped sleep in truth.
      call.kill("SIGKILL");
      live.kill("SIGKILL");
      fxStandIn.kill("SIGKILL");
    }
    await ended;
    await Promise.all([call.exited, live.exited, fxStandIn.exited]);
  }
});

test("stopInKeychainCall reads the call's state once, and fx's only when it freezes fx", async () => {
  // The deep review of #5319, FOLLOW-UP 3: without `freeze`, the call's
  // state was read once in holdStopped and once more after it, a second ps
  // poll for an answer it already had.
  for (const freeze of [false, true]) {
    const fxStandIn = Bun.spawn(["sleep", "30"]);
    const call = Bun.spawn(["sleep", "30"]);
    const s = { procs: [], paused: new Set<number>(), timers: [], halts: [] } as unknown as Scene;
    openScenes.add(s);
    const holder = { label: "holder", child: fxStandIn } as unknown as Proc;
    const reads: number[] = [];
    try {
      const stopped = await stopInKeychainCall(s, holder, { pauseMs: 60_000, freeze }, {
        children: (pid) => (pid === fxStandIn.pid ? [call.pid] : []),
        executable: () => "/usr/bin/osascript",
        argv: () => "osascript -l JavaScript - load ",
        stateAfterStop: (pid) => { reads.push(pid); return waitForStop(pid); },
      });
      expect(stopped).toBe(call.pid);
      expect(reads, `freeze=${freeze}`).toEqual(freeze ? [call.pid, fxStandIn.pid] : [call.pid]);
    } finally {
      cleanupOpenScenes();
      call.kill("SIGKILL");
      fxStandIn.kill("SIGKILL");
    }
    await Promise.all([call.exited, fxStandIn.exited]);
  }
});

test("stopInKeychainCall fails, and does not freeze fx, when the call ended before its stop", async () => {
  // The deep review of #5181, FOLLOW-UP 1: stopInKeychainCall did not look
  // at what holdStopped returned, so with `freeze` it stopped fx after a
  // call that had already ended, and fx's listing of the zombie made the run
  // look stopped inside its call. The probes read the call as a zombie.
  const fxStandIn = Bun.spawn(["sleep", "30"]);
  const call = Bun.spawn(["sleep", "30"]);
  const s = { procs: [], paused: new Set<number>(), timers: [], halts: [] } as unknown as Scene;
  openScenes.add(s);
  const holder = { label: "holder", child: fxStandIn } as unknown as Proc;
  try {
    const stopped = stopInKeychainCall(s, holder, { pauseMs: 60_000, freeze: true }, {
      children: (pid) => (pid === fxStandIn.pid ? [call.pid] : []),
      executable: () => "/usr/bin/osascript",
      argv: () => "osascript -l JavaScript - load ",
      stateAfterStop: (pid) => (pid === call.pid ? "Z" : waitForStop(pid)),
    });
    expect(await stopped.then(() => null, (error: Error) => error.message)).toBe("holder was not stopped inside its Keychain call: the call ended before its stop");
    expect(s.paused.size).toBe(0);
    expect(processState(fxStandIn.pid)).not.toStartWith("T");
  } finally {
    cleanupOpenScenes();
    call.kill("SIGKILL");
    fxStandIn.kill("SIGKILL");
  }
  await Promise.all([call.exited, fxStandIn.exited]);
});

test("a loop failure seen only through stop() is not also an unhandled rejection", async () => {
  // The deep review of #5132: a test that only calls stop() left `first`
  // rejected with no handler, so the same failure was also an unhandled
  // rejection.
  const fxStandIn = Bun.spawn(["sleep", "30"]);
  const call = Bun.spawn(["sleep", "30"]);
  const s = { procs: [{ child: fxStandIn }], paused: new Set<number>(), timers: [], halts: [] } as unknown as Scene;
  openScenes.add(s);
  const failed = new Error(`ps -ww -o args= -p ${call.pid} did not answer: ETIMEDOUT`);
  const unhandled: unknown[] = [];
  const onUnhandled = (reason: unknown) => { unhandled.push(reason); };
  process.on("unhandledRejection", onUnhandled);
  try {
    const slow = slowReads(s, () => 1_000, "load", {
      children: (pid) => (pid === fxStandIn.pid ? [call.pid] : []),
      executable: () => "/usr/bin/osascript",
      argv: () => { throw failed; },
    });
    await slow.ended;
    expect(() => slow.stop()).toThrow(failed);
    // An unhandled rejection is reported after the current turn ends.
    await new Promise((resolve) => setImmediate(resolve));
    expect(unhandled).toEqual([]);
  } finally {
    process.off("unhandledRejection", onUnhandled);
    cleanupOpenScenes();
  }
  await Promise.all([call.exited, fxStandIn.exited]);
});
