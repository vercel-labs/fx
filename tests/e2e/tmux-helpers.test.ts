import { expect, test } from "bun:test";
import { execFileSync, spawnSync, type ExecFileSyncOptions } from "node:child_process";
import {
  existsSync,
  mkdtempSync,
  mkdirSync,
  readdirSync,
  readlinkSync,
  realpathSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import {
  buildEvalProcessEnv,
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  DEFAULT_UNSET_ENV_KEYS,
  FX_BIN,
  fxChildEnv,
  plainEnv,
  isFxChildEnv,
  needsProcessSnapshot,
  REPO_ROOT,
  runFx,
  runTeardownSync,
} from "../evals/eval-helpers";
import { liveVercelChildEnv } from "../evals/live-vercel-runner";
import { completion, createConfiguredProviderFixture, neverAnswers } from "./fixtures/chat-completions";
import { bunSpawnFx, bunSpawnFxSync, execFxSync, fxProcessEnv, spawnFx, spawnFxSync } from "./fx-spawn";
import { endedJsonlLineTexts, firstCompleteJsonlLine, parseCompleteJsonlLines, parseEndedJsonlLines } from "./saved-sessions";
import { endedLogLines, logLines, rootSessionIds, savedSessionIds, sessionDir, storeRoot } from "./saved-sessions";
import { endPending, untilStopped } from "./fixtures/held-replies";
import { readTapeFrames } from "./render-lab/tape";
import { terminalModeWithoutPendin } from "./terminal-mode";
import {
  buildObservedCommand,
  buildTmuxLaunchCommand,
  droppedPath,
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  heldFakeGatewayFinalText,
  isVolatileTokenStatusRow,
  killLiveTmuxSessions,
  lastComposerLine,
  localCreditsEnv,
  MIRRORED_ENV_KEYS,
  paneExitMatches,
  paneStatusFromTmux,
  parseSingleChildPid,
  shellQuote,
  startDynamicFakeGateway,
  TMUX_NO_CONFIG,
  TEST_TMUX_SERVER,
  TmuxSession,
  tmux,
  tmuxArgv,
  tmuxAvailable,
  tmuxReportsServerGone,
  tmuxShellCommand,
  shellWord,
  tmuxStatus,
  turnSettled,
  unreapedDeadPaneServerPid,
  answeredToolRun,
  processRuns,
  processRunsBy,
  psStateRuns,
  ProcessToolDidNotAnswer,
  ProcessToolFailed,
  rethrowUnlessNothingFound,
} from "./tmux-helpers";
import { directTmuxCalls } from "./tmux-call-scan";
import { waitForCondition } from "./fixtures/shared-helpers";

const tmuxTest = test.skipIf(!tmuxAvailable());

/// Kills each of `sessions`, then the test's own tmux server `socketName`,
/// and then throws the first kill's error, if one threw: a failing kill skips
/// no later session's kill and leaves no server behind (RULES D7). A server that
/// is gone already fails kill-server, which leaves nothing to stop. A caller puts the rest of its cleanup in a finally around
/// this call, so it runs too.
async function stopSessionsAndServer(socketName: string, ...sessions: (TmuxSession | null | undefined)[]): Promise<void> {
  let failure: { error: unknown } | undefined;
  for (const session of sessions) {
    try {
      await session?.kill();
    } catch (error) {
      failure ??= { error };
    }
  }
  try {
    tmux(["kill-server"], { stdio: "pipe", server: socketName });
  } catch {}
  if (failure) throw failure.error;
}
const TMUX_DEFAULT_TEST_SWITCHES = new Set<string>([
  "FX_TEST_SKIP_ONBOARDING",
  "FX_TEST_INPUT_LOOP_NETWORK_GUARD",
]);
const UNIT_ONLY_TEST_ENV_KEYS = new Set<string>([
  "FX_TEST_AI_GATEWAY_API_KEY",
  "FX_TEST_DECISION_RUNS",
  "FX_TEST_DECISION_SEED",
  "FX_TEST_MCP_OAUTH_CREDENTIALS_V1",
  // The Keychain service prefix of the login store's items in unit tests
  // (`native_keychain.zig` `test_login_entry_service_prefix`), not a switch.
  "FX_TEST_OAUTH_LOGIN_V2",
  "FX_TEST_SETTINGS_TEAM",
  "FX_TEST_SHELL_PARITY_ALL_SHELLS",
  "FX_TEST_SNAPSHOT_MARKER",
  "FX_TEST_TERM",
  "FX_TEST_VAULT_TOKEN",
]);
const tmuxFxTest = test.skipIf(!tmuxAvailable() || !existsSync(FX_BIN));
const HELD_ENV_REPLY = "NO_HOLD_REACHED_FX";
const HELD_ENV_WAIT_MS = 15_000;
const HELD_ENV_TEST_TIMEOUT_MS = 60_000;

test("pane exit matching requires the expected observed status", () => {
  expect(paneExitMatches({ dead: false, status: null }, 0)).toBe(false);
  expect(paneExitMatches({ dead: true, status: null }, 0)).toBe(false);
  expect(paneExitMatches({ dead: true, status: 0 }, 0)).toBe(true);
  expect(paneExitMatches({ dead: true, status: 1 }, 0)).toBe(false);
  expect(paneExitMatches({ dead: true, status: 37 }, 37)).toBe(true);
});

test("only tmux's errors for a server that does not run count as a gone pane", () => {
  // The messages tmux prints when the server was killed and when its socket
  // was never made.
  expect(tmuxReportsServerGone("no server running on /tmp/tmux-1000/fx-e2e")).toBe(true);
  expect(tmuxReportsServerGone("error connecting to /tmp/tmux-1000/fx-e2e (No such file or directory)")).toBe(true);
  expect(tmuxReportsServerGone("error connecting to /tmp/tmux-1000/fx-e2e (Connection refused)")).toBe(true);
  expect(tmuxReportsServerGone("error connecting to /tmp/tmux-1000/fx-e2e (Permission denied)")).toBe(false);
  expect(tmuxReportsServerGone("directory /tmp/fx-e2e/tmux-1000 has unsafe permissions")).toBe(false);
  expect(tmuxReportsServerGone("protocol version mismatch (client 8, server 7)")).toBe(false);
  expect(tmuxReportsServerGone("")).toBe(false);
});

test("a pane's status reads tmux's answer, and a tmux error that is not a gone server throws", () => {
  const target = "fx-test-1:0.0";
  const recorded = () => 7;
  expect(paneStatusFromTmux(target, { output: "%3:0:\n" }, recorded)).toEqual({ dead: false, status: null });
  expect(paneStatusFromTmux(target, { output: "%3:1:0\n" }, recorded)).toEqual({ dead: true, status: 0 });
  // tmux marks the pane dead before it has the exit status.
  expect(paneStatusFromTmux(target, { output: "%3:1:\n" }, recorded)).toEqual({ dead: true, status: 7 });
  // The session is gone and the server still runs.
  expect(paneStatusFromTmux(target, { output: "::\n" }, recorded)).toEqual({ dead: true, status: 7 });
  expect(paneStatusFromTmux(target, { error: "no server running on /tmp/tmux-1000/fx" }, recorded))
    .toEqual({ dead: true, status: 7 });
  expect(() => paneStatusFromTmux(target, { error: "directory /tmp/fx/tmux-1000 has unsafe permissions" }, recorded))
    .toThrow(`tmux could not report pane ${target}: directory /tmp/fx/tmux-1000 has unsafe permissions`);
  expect(() => paneStatusFromTmux(target, { error: "spawnSync tmux ENOENT" }, recorded)).toThrow("spawnSync tmux ENOENT");
  // The extended 6-field format stays compatible with 3-field replies.
  expect(paneStatusFromTmux(target, { output: "%3:1:0:::4242\n" }, recorded)).toEqual({ dead: true, status: 0 });
  expect(paneStatusFromTmux(target, { output: "%3:1::2:1798596095:4242\n" }, () => null)).toEqual({ dead: true, status: null });
});

test("unreapedDeadPaneServerPid returns only the matching Linux isolated server PID for an unreaped dead pane", () => {
  const selfPid = 9001;
  const serverPid = 4242;
  // Legacy 3-field replies and non-6-field shapes never trigger a nudge.
  expect(unreapedDeadPaneServerPid({ output: "%3:1:\n" }, serverPid, selfPid, "linux")).toBeNull();
  expect(unreapedDeadPaneServerPid({ output: "%3:1:0\n" }, serverPid, selfPid, "linux")).toBeNull();
  expect(unreapedDeadPaneServerPid({ output: "%3:0:\n" }, serverPid, selfPid, "linux")).toBeNull();
  expect(unreapedDeadPaneServerPid({ output: "%3:1:::4242\n" }, serverPid, selfPid, "linux")).toBeNull();
  expect(unreapedDeadPaneServerPid({ output: "%3:1::::4242:extra\n" }, serverPid, selfPid, "linux")).toBeNull();

  // Exact match on Linux returns serverPid; other platforms return null.
  expect(unreapedDeadPaneServerPid({ output: "%3:1::::4242\n" }, serverPid, selfPid, "linux")).toBe(serverPid);
  expect(unreapedDeadPaneServerPid({ output: "%3:1::::4242\n" }, serverPid, selfPid, "darwin")).toBeNull();
  expect(unreapedDeadPaneServerPid({ output: "%3:1::::4242\n" }, serverPid, selfPid, "win32")).toBeNull();

  // Live panes, reaped panes, empty pane IDs, and errors return null.
  expect(unreapedDeadPaneServerPid({ output: "%3:0::::4242\n" }, serverPid, selfPid, "linux")).toBeNull();
  expect(unreapedDeadPaneServerPid({ output: "%3:1:0:::4242\n" }, serverPid, selfPid, "linux")).toBeNull();
  expect(unreapedDeadPaneServerPid({ output: "%3:1::2::4242\n" }, serverPid, selfPid, "linux")).toBeNull();
  expect(unreapedDeadPaneServerPid({ output: "%3:1::int::4242\n" }, serverPid, selfPid, "linux")).toBeNull();
  expect(unreapedDeadPaneServerPid({ output: "%3:1:::1798596095:4242\n" }, serverPid, selfPid, "linux")).toBeNull();
  for (const badPaneId of ["", "3", "%"]) {
    expect(unreapedDeadPaneServerPid({ output: `${badPaneId}:1::::4242\n` }, serverPid, selfPid, "linux")).toBeNull();
  }
  expect(unreapedDeadPaneServerPid({ error: "no server running on /tmp/tmux-1000/fx" }, serverPid, selfPid, "linux")).toBeNull();

  // Invalid or mismatched expected/reported PIDs never return a PID.
  for (const badExpected of [null, 0, -1, 1, selfPid, Number.NaN, 4242.5, Number.POSITIVE_INFINITY]) {
    const raw = badExpected === null ? "4242" : String(badExpected);
    expect(unreapedDeadPaneServerPid({ output: `%3:1::::${raw}\n` }, badExpected, selfPid, "linux")).toBeNull();
  }
  for (const badReported of ["0", "-1", "1", String(selfPid), "", "abc", "4242abc", "004242", "9999", "9007199254740993"]) {
    expect(unreapedDeadPaneServerPid({ output: `%3:1::::${badReported}\n` }, serverPid, selfPid, "linux")).toBeNull();
  }
});

test("unreapedDeadPaneServerPid fuzz matches all six invariants", () => {
  let state = 0x243f6a88 >>> 0;
  const next = (): number => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return (t ^ (t >>> 14)) >>> 0;
  };
  const pick = <T,>(items: readonly T[]): T => items[next() % items.length]!;
  const selfPid = 5555;
  const platforms = ["linux", "linux", "linux", "linux", "darwin", "win32"] as const;
  const paneIds = ["%0", "%3", "%42", "%9", ""] as const;
  const deads = ["1", "1", "1", "1", "0", ""] as const;
  const statuses = ["", "", "", "", "0", "1"] as const;
  const signals = ["", "", "", "", "2", "int"] as const;
  const deadTimes = ["", "", "", "", "1798596095"] as const;
  const expectedPids = [4242, 4242, 4242, 4242, 4242, null, 0, -1, 1, selfPid, Number.NaN] as const;

  let hits = 0;
  let misses = 0;
  for (let i = 0; i < 300; i += 1) {
    const platform = pick(platforms);
    const paneId = pick(paneIds);
    const dead = pick(deads);
    const status = pick(statuses);
    const signal = pick(signals);
    const deadTime = pick(deadTimes);
    const expectedServerPid = pick(expectedPids);
    const rawPid = pick([
      expectedServerPid === null ? "4242" : String(expectedServerPid),
      "4242",
      "4242",
      "0",
      "-1",
      "1",
      String(selfPid),
      "",
      "abc",
      "7777",
    ]);
    const reply = { output: `${paneId}:${dead}:${status}:${signal}:${deadTime}:${rawPid}\n` };
    const got = unreapedDeadPaneServerPid(reply, expectedServerPid, selfPid, platform);
    const want =
      platform === "linux" &&
      /^%\d+$/.test(paneId) &&
      dead === "1" &&
      status === "" &&
      signal === "" &&
      deadTime === "" &&
      expectedServerPid !== null &&
      Number.isSafeInteger(expectedServerPid) &&
      expectedServerPid > 1 &&
      expectedServerPid !== selfPid &&
      rawPid === String(expectedServerPid)
        ? expectedServerPid
        : null;
    expect(got).toBe(want);
    if (got !== null) hits += 1;
    else misses += 1;
  }
  expect(hits).toBeGreaterThan(0);
  expect(misses).toBeGreaterThan(0);
});

tmuxTest("waitForPane polling paneStatus still fails when the pane process ignores SIGINT", async () => {
  let session: TmuxSession | undefined;
  try {
    session = await TmuxSession.create({
      cmd: "/bin/sh -c \"trap '' INT; printf 'IGNORING_INT\\n'; exec sleep 30\"",
      isolated: true,
      remainOnExit: true,
      startupWaitMs: 0,
    });
    await session.waitForText("IGNORING_INT", 5_000);
    await session.sendKeys("C-c");
    const active = session;
    let error: unknown;
    try {
      await active.waitForPane((pane) => {
        active.paneStatus();
        return pane.includes("Pane is dead");
      }, 600);
    } catch (err) {
      error = err;
    }
    expect(error).toBeInstanceOf(Error);
    const message = (error as Error).message;
    expect(message).toContain("Timed out waiting for pane predicate");
    expect(message).toContain("IGNORING_INT");
    expect(active.paneStatus().dead).toBe(false);
  } finally {
    await session?.kill();
  }
});

tmuxTest("waitForPane preserves the last captured pane after kill", async () => {
  let session: TmuxSession | undefined;
  let killPromise: Promise<void> | undefined;
  try {
    session = await TmuxSession.create({
      cmd: "/bin/sh -c \"printf 'KEEP_LAST_PANE\\n'; exec sleep 30\"",
      isolated: true,
      startupWaitMs: 0,
    });
    await session.waitForText("KEEP_LAST_PANE", 5_000);
    const active = session;
    let triggered = false;
    let killed = false;
    let postKillEmptyPolls = 0;
    let error: unknown;
    try {
      await active.waitForPane((pane) => {
        if (!triggered && pane.includes("KEEP_LAST_PANE")) {
          triggered = true;
          killPromise = active.kill().finally(() => {
            killed = true;
          });
        } else if (killed && pane === "") {
          postKillEmptyPolls += 1;
        }
        return false;
      }, 1_000);
    } catch (err) {
      error = err;
    }
    await killPromise;
    expect(triggered).toBe(true);
    expect(postKillEmptyPolls).toBeGreaterThan(0);
    expect(error).toBeInstanceOf(Error);
    expect((error as Error).message).toContain("KEEP_LAST_PANE");
  } finally {
    await killPromise;
    await session?.kill();
  }
});

tmuxTest("a session that ended while its server still runs reads as dead with its exit status", async () => {
  const socketName = `fx-pane-gone-${process.pid}-${Date.now().toString(36)}`;
  // Both are made inside the try, so a failed second create still stops the server.
  let keeper: TmuxSession | undefined;
  let ended: TmuxSession | undefined;
  try {
    keeper = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
    ended = await TmuxSession.create({ cmd: "sh -c 'exit 3'", startupWaitMs: 0, socketName });
    expect(await ended.waitForSessionEnd()).toBe(true);
    expect(keeper.isAlive()).toBe(true);
    expect(ended.paneStatus()).toEqual({ dead: true, status: 3 });
  } finally {
    await stopSessionsAndServer(socketName, ended, keeper);
  }
});

// Killing or quitting the last session on a shared server must not tear down
// the server out from under the next TmuxSession.create (server exited
// unexpectedly).
tmuxTest("starting a session on a shared server does not race with the last session ending", async () => {
  const socketName = `fx-last-session-race-${process.pid}-${Date.now().toString(36)}`;
  let first: TmuxSession | undefined;
  let second: TmuxSession | undefined;
  try {
    // Path 1: kill-session on the last session concurrent with new-session.
    for (let i = 0; i < 40; i++) {
      first = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
      const killer = Bun.spawn(tmuxArgv(["kill-session", "-t", first.name], socketName), {
        stdio: ["ignore", "pipe", "pipe"],
      });
      second = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
      await killer.exited;
      expect(second.isAlive()).toBe(true);
      await first.kill();
      first = undefined;
      await second.kill();
      second = undefined;
    }

    // Path 2: last session exits on its own (as /quit does) as new-session runs.
    for (let i = 0; i < 20; i++) {
      const gate = `fx-race-go-${process.pid}-${i}`;
      first = await TmuxSession.create({
        cmd: `printf READY && exec ${tmuxShellCommand(["wait-for", gate], socketName)}`,
        startupWaitMs: 0,
        socketName,
      });
      await first.waitForText("READY", 5_000);
      const releaser = Bun.spawn(tmuxArgv(["wait-for", "-S", gate], socketName), {
        stdio: ["ignore", "pipe", "pipe"],
      });
      second = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
      await releaser.exited;
      expect(second.isAlive()).toBe(true);
      await first.kill();
      first = undefined;
      await second.kill();
      second = undefined;
    }

    // The server stayed alive across empty gaps; run-end cleanup stops it.
    await killLiveTmuxSessions();
    expect(() => tmux(["list-sessions"], { stdio: "pipe", server: socketName })).toThrow();
  } finally {
    await stopSessionsAndServer(socketName, second, first);
  }
}, 30_000);

// When every session on a kept-alive shared server has already ended on its
// own, killLiveTmuxSessions confirms the server is empty once instead of
// running kill-session per session, removes their files, and stops the server.
tmuxTest("killLiveTmuxSessions skips kill-session for ended sessions on an empty kept-alive server and stops it", async () => {
  const socketName = `fx-empty-keepalive-${process.pid}-${Date.now().toString(36)}`;
  let first: TmuxSession | undefined;
  let second: TmuxSession | undefined;
  let secondRun: TmuxSession["run"] | undefined;
  try {
    first = await TmuxSession.create({ cmd: "sh -c 'exit 0'", startupWaitMs: 0, socketName });
    second = await TmuxSession.create({ cmd: "sh -c 'exit 0'", startupWaitMs: 0, socketName });
    expect(await first.waitForSessionEnd()).toBe(true);
    expect(await second.waitForSessionEnd()).toBe(true);
    // Server stays alive with 0 sessions until run-end cleanup.
    expect(tmux(["list-sessions", "-F", "#{session_name}"], { encoding: "utf8", stdio: "pipe", server: socketName }).trim()).toBe("");
    const files = [
      first["launchScriptPath"],
      first["exitStatusPath"],
      second["launchScriptPath"],
      second["exitStatusPath"],
    ];
    expect(files.every((path) => existsSync(path))).toBe(true);

    const calls: string[] = [];
    const run = (secondRun = second["run"].bind(second));
    second["run"] = ((args: string[], options: object) => {
      calls.push(args[0]);
      return run(args, options);
    }) as typeof run;
    await killLiveTmuxSessions();
    expect(calls).toEqual([]);
    expect(files.filter((path) => existsSync(path))).toEqual([]);
    expect(() => tmux(["list-sessions"], { stdio: "pipe", server: socketName })).toThrow();
  } finally {
    if (second && secondRun) second["run"] = secondRun;
    await stopSessionsAndServer(socketName, second, first);
  }
});

// SIGTERM and SIGINT do not fire Node/Bun's "exit" event, so kept-alive shared
// servers must re-arm exit-empty on those signals and preserve the default
// signal termination when no other listener handles the signal (RULES D7).
tmuxTest("a process terminated by SIGTERM or SIGINT stops its idle kept-alive tmux server", async () => {
  const helperUrl = pathToFileURL(join(import.meta.dir, "tmux-helpers.ts")).href;
  const runChild = async (socketName: string, extraAfterCreate: string, signal: "SIGTERM" | "SIGINT") => {
    const script = [
      `import { TmuxSession } from ${JSON.stringify(helperUrl)};`,
      `const session = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName: ${JSON.stringify(socketName)} });`,
      "await session.kill();",
      extraAfterCreate,
      'process.stdout.write("READY\\n");',
      "process.stdin.resume();",
    ].join("\n");
    const child = Bun.spawn([process.execPath, "-e", script], {
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
    });
    try {
      const reader = child.stdout.getReader();
      const decoder = new TextDecoder();
      let stdout = "";
      while (!stdout.includes("READY\n")) {
        const { value, done } = await reader.read();
        if (done) break;
        stdout += decoder.decode(value, { stream: true });
      }
      expect(stdout).toContain("READY\n");
      expect(tmuxStatus(["list-sessions"], { stdio: "pipe", server: socketName })).toBe(0);
      child.kill(signal);
      const exitCode = await child.exited;
      while (true) {
        const { value, done } = await reader.read();
        if (done) break;
        stdout += decoder.decode(value, { stream: true });
      }
      const stderr = await new Response(child.stderr).text();
      return { exitCode, signalCode: child.signalCode, stdout, stderr };
    } finally {
      try { child.kill("SIGKILL"); } catch {}
    }
  };

  for (const signal of ["SIGTERM", "SIGINT"] as const) {
    const socketName = `fx-sig-${signal.toLowerCase()}-${process.pid}-${Date.now().toString(36)}`;
    try {
      const result = await runChild(socketName, "", signal);
      expect(result.signalCode, result.stderr).toBe(signal);
      expect(await waitForCondition(() => tmuxStatus(["list-sessions"], { stdio: "pipe", server: socketName }) !== 0, 5_000)).toBe(true);
    } finally {
      try {
        tmux(["kill-server"], { stdio: "pipe", server: socketName });
      } catch {}
    }
  }

  // When another listener handles SIGTERM, cleanup still re-arms exit-empty
  // without overriding the caller's signal handler.
  const handledSocket = `fx-sig-handled-${process.pid}-${Date.now().toString(36)}`;
  try {
    const result = await runChild(
      handledSocket,
      'process.on("SIGTERM", () => { process.stdout.write("CALLER_HANDLED\\n"); process.exit(42); });',
      "SIGTERM",
    );
    expect(result.exitCode, result.stderr).toBe(42);
    expect(result.signalCode).toBeNull();
    expect(result.stdout).toContain("CALLER_HANDLED\n");
    expect(await waitForCondition(() => tmuxStatus(["list-sessions"], { stdio: "pipe", server: handledSocket }) !== 0, 5_000)).toBe(true);
  } finally {
    try {
      tmux(["kill-server"], { stdio: "pipe", server: handledSocket });
    } catch {}
  }
}, 30_000);

// On tmux >= 3.7 (tmux/tmux#5473), once a kept-alive server's own cwd is
// unlinked, every later pane ignores `-c` and starts in the dead directory,
// printing the 115-char `/bin/sh` `shell-init: ... getcwd` error into the pane.
// Running the tmux CLI from `REPO_ROOT` and passing `-c <cwd>` to `new-session`
// keeps the server's cwd on a directory that outlives every test.
tmuxTest("shared tmux server keeps REPO_ROOT as its cwd after a session's temp workspace is deleted", async () => {
  const readProcessCwd = (pid: string): string => {
    if (process.platform === "linux") return readlinkSync(`/proc/${pid}/cwd`);
    const out = execFileSync("lsof", ["-a", "-p", pid, "-d", "cwd", "-Fn"], { encoding: "utf8", timeout: 10_000 });
    const line = out.split("\n").find((entry) => entry.startsWith("n"));
    if (!line) throw new Error(`could not read cwd for pid ${pid}: ${out}`);
    return line.slice(1);
  };

  const repoReal = realpathSync(REPO_ROOT);
  for (const minimumHistoryLines of [undefined, 5000]) {
    const socketName = `fx-cwd-${minimumHistoryLines ?? "std"}-${process.pid}-${Date.now().toString(36)}`;
    const firstDir = realpathSync(mkdtempSync(join(tmpdir(), "fx-tmux-cwd-first-")));
    const secondDir = realpathSync(mkdtempSync(join(tmpdir(), "fx-tmux-cwd-second-")));
    let first: TmuxSession | undefined;
    let second: TmuxSession | undefined;
    try {
      first = await TmuxSession.create({
        cmd: "sleep 30",
        cwd: firstDir,
        startupWaitMs: 0,
        socketName,
        minimumHistoryLines,
      });
      const serverPid = tmux(["display-message", "-p", "#{pid}"], {
        encoding: "utf8",
        stdio: "pipe",
        server: socketName,
      }).trim();
      await first.kill();
      rmSync(firstDir, { recursive: true, force: true });

      const serverCwd = readProcessCwd(serverPid);
      expect(serverCwd).toBe(repoReal);
      expect(serverCwd).not.toContain("deleted");

      second = await TmuxSession.create({
        cmd: `/bin/sh -c 'printf "PANE_CWD=%s SECOND_CWD_OK\\n" "$(pwd)"; exec sleep 30'`,
        cwd: secondDir,
        startupWaitMs: 0,
        socketName,
      });
      const pane = await second.waitForText("SECOND_CWD_OK", 5_000);
      expect(pane).toContain(`PANE_CWD=${secondDir} SECOND_CWD_OK`);
      expect(pane).not.toContain("shell-init");
      expect(pane).not.toContain("getcwd");
    } finally {
      await stopSessionsAndServer(socketName, second, first);
      rmSync(firstDir, { recursive: true, force: true });
      rmSync(secondDir, { recursive: true, force: true });
    }
  }
}, 20_000);

// A process.once SIGTERM handler registered before the first shared
// TmuxSession.create must keep the process alive when it handles the signal
// without exiting, run once, and still stop the idle kept-alive server (RULES D7).
tmuxTest("a process.once SIGTERM handler registered before TmuxSession.create stays alive and stops the idle server", async () => {
  const helperUrl = pathToFileURL(join(import.meta.dir, "tmux-helpers.ts")).href;
  const socketName = `fx-sig-once-before-${process.pid}-${Date.now().toString(36)}`;
  const script = [
    `import { TmuxSession } from ${JSON.stringify(helperUrl)};`,
    "let handled = 0;",
    'process.once("SIGTERM", () => {',
    "  handled += 1;",
    '  process.stdout.write(`HANDLED:${handled}\\n`);',
    "});",
    `const session = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName: ${JSON.stringify(socketName)} });`,
    "await session.kill();",
    'process.stdin.setEncoding("utf8");',
    'let input = "";',
    'process.stdin.on("data", (chunk) => {',
    "  input += chunk;",
    '  if (input.includes("PING\\n")) {',
    '    process.stdout.write(`ALIVE:${handled}\\n`);',
    "    process.exit(0);",
    "  }",
    "});",
    'process.stdout.write("READY\\n");',
    "process.stdin.resume();",
  ].join("\n");
  const child = Bun.spawn([process.execPath, "-e", script], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "pipe",
  });
  try {
    const reader = child.stdout.getReader();
    const decoder = new TextDecoder();
    let stdout = "";
    const readUntil = async (marker: string) => {
      while (!stdout.includes(marker)) {
        const { value, done } = await reader.read();
        if (done) break;
        stdout += decoder.decode(value, { stream: true });
      }
    };
    await readUntil("READY\n");
    expect(stdout).toContain("READY\n");
    expect(tmuxStatus(["list-sessions"], { stdio: "pipe", server: socketName })).toBe(0);

    child.kill("SIGTERM");
    await readUntil("HANDLED:1\n");
    expect(stdout).toContain("HANDLED:1\n");
    expect(
      await waitForCondition(
        () => tmuxStatus(["list-sessions"], { stdio: "pipe", server: socketName }) !== 0,
        5_000,
      ),
    ).toBe(true);

    try {
      child.stdin.write("PING\n");
      await child.stdin.end();
    } catch {
      // Child may already have exited if SIGTERM terminated it.
    }
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      stdout += decoder.decode(value, { stream: true });
    }
    const exitCode = await child.exited;
    const stderr = await new Response(child.stderr).text();
    expect(child.signalCode, stderr).toBeNull();
    expect(exitCode, stderr).toBe(0);
    expect(stdout).toContain("ALIVE:1\n");
    expect(stdout).not.toContain("HANDLED:2");
  } finally {
    try {
      child.kill("SIGKILL");
    } catch {
      // Child already exited.
    }
    try {
      tmux(["kill-server"], { stdio: "pipe", server: socketName });
    } catch {
      // Idle server already stopped.
    }
  }
}, 30_000);

// A kill that throws skips no later kill, the server still goes,
// and the caller gets the first kill's own error.
tmuxTest("stopSessionsAndServer tries every kill, stops the server, and throws the first kill's error", async () => {
  const serverGone = (socketName: string) => {
    try {
      tmux(["list-sessions"], { stdio: "pipe", server: socketName });
      return false;
    } catch {
      return true;
    }
  };
  const failingKill = (session: TmuxSession, error: Error) => {
    session.kill = async () => {
      throw error;
    };
  };
  // The real kill again, for a session whose kill the test made fail, so the
  // cleanup's stopSessionsAndServer tries each kill and stops the server
  // even when one throws.
  const restoreKill = (session: TmuxSession | undefined) => {
    if (session) Reflect.deleteProperty(session, "kill");
  };

  const lone = `fx-stop-lone-${process.pid}-${Date.now().toString(36)}`;
  let only: TmuxSession | undefined;
  const onlyError = new Error("ONLY_KILL_ERROR");
  try {
    only = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName: lone });
    failingKill(only, onlyError);
    expect(await stopSessionsAndServer(lone, only).then(() => null, (error: unknown) => error)).toBe(onlyError);
    expect(serverGone(lone)).toBe(true);
  } finally {
    restoreKill(only);
    await stopSessionsAndServer(lone, only);
  }

  const pair = `fx-stop-pair-${process.pid}-${Date.now().toString(36)}`;
  let first: TmuxSession | undefined;
  let second: TmuxSession | undefined;
  let third: TmuxSession | undefined;
  try {
    first = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName: pair });
    second = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName: pair });
    third = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName: pair });
    const firstError = new Error("FIRST_KILL_ERROR");
    failingKill(first, firstError);
    failingKill(third, new Error("THIRD_KILL_ERROR"));
    const secondScript = second["launchScriptPath"];
    expect(existsSync(secondScript)).toBe(true);
    expect(await stopSessionsAndServer(pair, first, second, third).then(() => null, (error: unknown) => error)).toBe(firstError);
    expect(existsSync(secondScript)).toBe(false);
    expect(serverGone(pair)).toBe(true);

    // Nothing to stop: no session, and a server that is already gone.
    await stopSessionsAndServer(pair, null, undefined);
    expect(serverGone(pair)).toBe(true);
  } finally {
    for (const session of [first, second, third]) restoreKill(session);
    await stopSessionsAndServer(pair, first, second, third);
  }
});

// The preload's end-of-run hook kills a session that still runs, and only
// forgets one that ended by itself, as a session a test quits does.
tmuxTest("killLiveTmuxSessions kills a session that still runs and removes the launch scripts of both", async () => {
  const socketName = `fx-run-end-${process.pid}-${Date.now().toString(36)}`;
  let running: TmuxSession | undefined;
  let ended: TmuxSession | undefined;
  let endedRun: TmuxSession["run"] | undefined;
  try {
    running = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
    ended = await TmuxSession.create({ cmd: "sh -c 'exit 3'", startupWaitMs: 0, socketName });
    const launchScripts = [running["launchScriptPath"], ended["launchScriptPath"]];
    expect(await ended.waitForSessionEnd()).toBe(true);
    expect(running.isAlive()).toBe(true);
    expect(launchScripts.every((path) => existsSync(path))).toBe(true);

    // The ended session runs no tmux command of its own: `running`, created
    // first, lists the server once for both.
    const calls: string[] = [];
    const run = (endedRun = ended["run"].bind(ended));
    ended["run"] = ((args: string[], options: object) => {
      calls.push(args[0]);
      return run(args, options);
    }) as typeof run;
    await killLiveTmuxSessions();
    expect(calls).toEqual([]);
    expect(running.isAlive()).toBe(false);
    expect(launchScripts.filter((path) => existsSync(path))).toEqual([]);
  } finally {
    if (ended && endedRun) ended["run"] = endedRun;
    await stopSessionsAndServer(socketName, running, ended);
  }
});

// A kill() that throws must not stop the end-of-run hook: it still ends that
// session by name, and every later one, and the server exits with its last
// session.
tmuxTest("killLiveTmuxSessions ends every session and its server when one kill throws", async () => {
  const socketName = `fx-run-end-throw-${process.pid}-${Date.now().toString(36)}`;
  let failing: TmuxSession | undefined;
  let later: TmuxSession | undefined;
  try {
    failing = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
    later = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
    failing.kill = async () => {
      throw new Error("planted kill failure");
    };
    const failingScript = failing["launchScriptPath"];
    expect(existsSync(failingScript)).toBe(true);
    const stopped = await killLiveTmuxSessions().then(() => null, (error: unknown) => error);
    expect(failing.isAlive()).toBe(false);
    // Its launch script goes too, as kill() removes it.
    expect(existsSync(failingScript)).toBe(false);
    expect(later.isAlive()).toBe(false);
    expect(() => tmux(["list-sessions"], { stdio: "pipe", server: socketName })).toThrow();
    expect(String((stopped as AggregateError).errors)).toContain("planted kill failure");
  } finally {
    if (failing) Reflect.deleteProperty(failing, "kill");
    await stopSessionsAndServer(socketName, failing, later);
  }
});

// A kill that never returns must not stop the end-of-run hook either: past its
// time limit the hook ends that session by name and goes on.
tmuxTest("killLiveTmuxSessions goes on past a kill that never returns", async () => {
  const socketName = `fx-run-end-hang-${process.pid}-${Date.now().toString(36)}`;
  let hanging: TmuxSession | undefined;
  let later: TmuxSession | undefined;
  try {
    hanging = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
    later = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
    hanging.kill = () => new Promise<void>(() => {});
    const stopped = await Promise.race([
      killLiveTmuxSessions().then(() => "resolved" as const, (error: unknown) => error),
      Bun.sleep(10_000).then(() => "still waiting" as const),
    ]);
    expect(stopped).toBeInstanceOf(AggregateError);
    expect(String((stopped as AggregateError).errors)).toContain("did not end within");
    expect(hanging.isAlive()).toBe(false);
    expect(later.isAlive()).toBe(false);
    expect(() => tmux(["list-sessions"], { stdio: "pipe", server: socketName })).toThrow();
  } finally {
    if (hanging) Reflect.deleteProperty(hanging, "kill");
    await stopSessionsAndServer(socketName, hanging, later);
  }
}, 20_000);

// A real kill is a run of synchronous tmux calls, which block the test process
// and every timer in it, so the limit above cannot stop one that hangs. Each
// call has a time limit of its own: a kill-session that blocks throws past it,
// and the hook ends the session by name and goes on. The blocking
// process gets the call's own options, as tmux would.
tmuxTest("killLiveTmuxSessions goes on past a tmux kill-session that blocks", async () => {
  const socketName = `fx-run-end-block-${process.pid}-${Date.now().toString(36)}`;
  let blocking: TmuxSession | undefined;
  let later: TmuxSession | undefined;
  let realRun: TmuxSession["run"] | undefined;
  try {
    blocking = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
    later = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
    const run = blocking["run"].bind(blocking);
    realRun = run;
    let blocked = false;
    blocking["run"] = ((args: string[], options: ExecFileSyncOptions) => {
      if (args[0] === "kill-session" && !blocked) {
        blocked = true;
        return execFileSync("sleep", ["8"], { ...options, stdio: "pipe" });
      }
      return run(args, options);
    }) as typeof run;
    const started = Date.now();
    const stopped = await killLiveTmuxSessions().then(() => "resolved" as const, (error: unknown) => error);
    const elapsed = Date.now() - started;
    expect(blocked).toBe(true);
    expect(stopped).toBeInstanceOf(AggregateError);
    expect(String((stopped as AggregateError).errors)).toContain("did not end within");
    expect(elapsed).toBeLessThan(6_000);
    expect(blocking.isAlive()).toBe(false);
    expect(later.isAlive()).toBe(false);
  } finally {
    if (blocking && realRun) blocking["run"] = realRun;
    await stopSessionsAndServer(socketName, blocking, later);
  }
}, 30_000);

// A test's own kill() whose kill-session blocks throws past its limit without
// ending the session, so the session stays live: the same kill() again ends
// it, and so does the end-of-run hook, each with its launch script.
tmuxTest("a direct kill whose tmux kill-session blocks leaves the session to a later kill and the end-of-run hook", async () => {
  const socketName = `fx-direct-block-${process.pid}-${Date.now().toString(36)}`;
  let retried: TmuxSession | undefined;
  let hooked: TmuxSession | undefined;
  const realRuns = new Map<TmuxSession, TmuxSession["run"]>();
  const blockFirstKillSession = (session: TmuxSession) => {
    const run = session["run"].bind(session);
    realRuns.set(session, run);
    let blocked = false;
    session["run"] = ((args: string[], options: ExecFileSyncOptions) => {
      if (args[0] === "kill-session" && !blocked) {
        blocked = true;
        return execFileSync("sleep", ["8"], { ...options, stdio: "pipe" });
      }
      return run(args, options);
    }) as typeof run;
  };
  try {
    retried = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
    hooked = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
    for (const session of [retried, hooked]) {
      blockFirstKillSession(session);
      const failed = await session.kill().then(() => "resolved", (error: unknown) => String(error));
      expect(failed).toContain(`tmux kill-session for ${session.name} did not end within`);
      expect(session.isAlive()).toBe(true);
      expect(existsSync(session["launchScriptPath"])).toBe(true);
    }

    await retried.kill();
    expect(retried.isAlive()).toBe(false);
    expect(existsSync(retried["launchScriptPath"])).toBe(false);

    await killLiveTmuxSessions();
    expect(hooked.isAlive()).toBe(false);
    expect(existsSync(hooked["launchScriptPath"])).toBe(false);
  } finally {
    for (const [session, run] of realRuns) session["run"] = run;
    await stopSessionsAndServer(socketName, retried, hooked);
  }
}, 30_000);

// The end-of-run hook's fallback for a kill that failed removes every file the
// session made, its exit status too, as kill() does.
tmuxTest("killLiveTmuxSessions removes the exit status file of a session whose kill failed", async () => {
  const socketName = `fx-run-end-status-${process.pid}-${Date.now().toString(36)}`;
  let ended: TmuxSession | undefined;
  try {
    ended = await TmuxSession.create({ cmd: "sh -c 'exit 3'", startupWaitMs: 0, socketName });
    expect(await ended.waitForSessionEnd()).toBe(true);
    const files = [ended["launchScriptPath"], ended["exitStatusPath"]];
    expect(files.filter((path) => !existsSync(path))).toEqual([]);
    ended.killAtRunEnd = async () => {
      throw new Error("planted run-end kill failure");
    };
    const stopped = await killLiveTmuxSessions().then(() => null, (error: unknown) => error);
    expect(String((stopped as AggregateError).errors)).toContain("planted run-end kill failure");
    expect(files.filter((path) => existsSync(path))).toEqual([]);
  } finally {
    if (ended) Reflect.deleteProperty(ended, "killAtRunEnd");
    await stopSessionsAndServer(socketName, ended);
  }
});

// The end-of-run hook lists each server once, and a list-sessions that blocks
// is killed past its own limit and says nothing about the server's sessions,
// so the hook still kills each of them, in about one limit.
tmuxTest("killLiveTmuxSessions still kills every session of a server whose list-sessions blocks", async () => {
  const socketName = `fx-run-end-list-block-${process.pid}-${Date.now().toString(36)}`;
  let first: TmuxSession | undefined;
  let second: TmuxSession | undefined;
  let realRun: TmuxSession["run"] | undefined;
  try {
    first = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
    second = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
    const scripts = [first["launchScriptPath"], second["launchScriptPath"]];
    const run = (realRun = first["run"].bind(first));
    let lists = 0;
    first["run"] = ((args: string[], options: ExecFileSyncOptions) => {
      if (args[0] === "list-sessions") {
        lists += 1;
        return execFileSync("sleep", ["8"], { ...options, stdio: "pipe" });
      }
      return run(args, options);
    }) as typeof run;
    const started = Date.now();
    await killLiveTmuxSessions();
    const elapsed = Date.now() - started;
    expect(lists).toBe(1);
    expect(elapsed).toBeLessThan(6_000);
    expect(first.isAlive()).toBe(false);
    expect(second.isAlive()).toBe(false);
    expect(scripts.filter((path) => existsSync(path))).toEqual([]);
  } finally {
    if (first && realRun) first["run"] = realRun;
    await stopSessionsAndServer(socketName, first, second);
  }
}, 30_000);

// When TmuxSession.create fails to start the session, each tmux call of its
// cleanup, the set-option that restores the server's history limit and both
// kill-session calls, has the same time limit as a kill's, so a tmux that
// blocks cannot hang the test process. Bun's
// execFileSync keeps the PATH it started with, so a child Bun process starts
// with a fake tmux first on its PATH: it fails the session's start, blocks on
// every other set-option and kill-session, and runs the rest with the real
// tmux.
tmuxTest("TmuxSession.create's cleanup goes on past tmux cleanup calls that block", async () => {
  const realTmux = Bun.which("tmux");
  expect(realTmux).not.toBeNull();
  const dir = mkdtempSync(join(tmpdir(), "fx-create-block-"));
  const socketName = `fx-create-block-${process.pid}-${Date.now().toString(36)}`;
  try {
    const fakeTmux = join(dir, "tmux");
    writeFileSync(
      fakeTmux,
      [
        "#!/bin/sh",
        'case " $* " in',
        '  *" new-session "*" -x "*) exit 1 ;;',
        '  *" set-option "*|*" kill-session "*) exec sleep 30 ;;',
        "esac",
        `exec ${shellQuote(realTmux!)} "$@"`,
        "",
      ].join("\n"),
      { mode: 0o755 },
    );
    const script = join(dir, "create.ts");
    writeFileSync(
      script,
      [
        `import { TmuxSession } from ${JSON.stringify(pathToFileURL(join(import.meta.dir, "tmux-helpers.ts")).href)};`,
        "const started = Date.now();",
        `const failed = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, minimumHistoryLines: 100, socketName: ${JSON.stringify(socketName)} }).then(() => false, () => true);`,
        "console.log(JSON.stringify({ failed, elapsed: Date.now() - started }));",
        "",
      ].join("\n"),
    );
    const child = spawnSync(process.execPath, [script], {
      encoding: "utf8",
      env: { ...process.env, PATH: `${dir}:${process.env.PATH ?? "/usr/bin:/bin"}` },
      timeout: 20_000,
      killSignal: "SIGKILL",
    });
    expect(child.error, child.stderr).toBeUndefined();
    const result = JSON.parse(child.stdout.trim().split("\n").at(-1) ?? "null");
    expect(result.failed).toBe(true);
    expect(result.elapsed).toBeLessThan(10_000);
  } finally {
    try {
      tmux(["kill-server"], { stdio: "pipe", server: socketName });
    } catch {}
    rmSync(dir, { recursive: true, force: true });
  }
}, 30_000);

// A tmux error from list-sessions other than "no server" says nothing about the
// server's sessions, so the end-of-run hook closes each one as kill() does.
// Bun's execFileSync keeps the PATH it started with, so the fake tmux is the
// session's own call: it fails list-sessions as execFileSync does and runs
// every other command for real.
tmuxTest("killLiveTmuxSessions still kills a running session when only list-sessions fails", async () => {
  const socketName = `fx-run-end-list-${process.pid}-${Date.now().toString(36)}`;
  let running: TmuxSession | undefined;
  let realRun: TmuxSession["run"] | undefined;
  try {
    running = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
    const calls: string[] = [];
    const run = (realRun = running["run"].bind(running));
    running["run"] = ((args: string[], options: object) => {
      calls.push(args[0]);
      if (args[0] === "list-sessions") {
        throw Object.assign(new Error("Command failed: tmux list-sessions"), { status: 1, stderr: "protocol version mismatch\n" });
      }
      return run(args, options);
    }) as typeof run;
    expect(running.isAlive()).toBe(true);
    calls.length = 0;
    await killLiveTmuxSessions();
    expect(calls[0]).toBe("list-sessions");
    expect(calls).toContain("kill-session");
    expect(running.isAlive()).toBe(false);
  } finally {
    if (running && realRun) running["run"] = realRun;
    await stopSessionsAndServer(socketName, running);
  }
});

// A server that is gone runs none of its sessions, so the end-of-run hook makes
// no kill-session call for them and only removes their files.
tmuxTest("killLiveTmuxSessions only removes the files of sessions whose server is gone", async () => {
  const socketName = `fx-run-end-gone-${process.pid}-${Date.now().toString(36)}`;
  // Made inside the try, so a failure after the create still stops the server.
  let session: TmuxSession | undefined;
  let realRun: TmuxSession["run"] | undefined;
  try {
    session = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
    const files = [session["launchScriptPath"], session["exitStatusPath"]];
    const gone = `no server running on /tmp/tmux-1000/${socketName}\n`;
    expect(tmuxReportsServerGone(gone)).toBe(true);
    const calls: string[] = [];
    const run = (realRun = session["run"].bind(session));
    session["run"] = ((args: string[], options: object) => {
      calls.push(args[0]);
      if (args[0] === "list-sessions") {
        throw Object.assign(new Error("Command failed: tmux list-sessions"), { status: 1, stderr: gone });
      }
      return run(args, options);
    }) as typeof run;
    expect(existsSync(files[0])).toBe(true);
    await killLiveTmuxSessions();
    expect(calls).toEqual(["list-sessions"]);
    expect(files.filter((path) => existsSync(path))).toEqual([]);
  } finally {
    if (session && realRun) session["run"] = realRun;
    await stopSessionsAndServer(socketName, session);
  }
});

// A server that answers list-sessions with nothing, though it runs, says
// nothing about its sessions either, so each one is closed as kill() does.
tmuxTest("killLiveTmuxSessions still kills a running session when list-sessions lists nothing", async () => {
  for (const answer of ["", " \n\t\n"]) {
    const socketName = `fx-run-end-empty-${process.pid}-${Date.now().toString(36)}`;
    let running: TmuxSession | undefined;
    let realRun: TmuxSession["run"] | undefined;
    try {
      running = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
      const calls: string[] = [];
      const run = (realRun = running["run"].bind(running));
      running["run"] = ((args: string[], options: object) => {
        calls.push(args[0]);
        return args[0] === "list-sessions" ? answer : run(args, options);
      }) as typeof run;
      expect(running.isAlive()).toBe(true);
      calls.length = 0;
      await killLiveTmuxSessions();
      expect(calls[0]).toBe("list-sessions");
      expect(calls).toContain("kill-session");
      expect(running.isAlive()).toBe(false);
    } finally {
      if (running && realRun) running["run"] = realRun;
      await stopSessionsAndServer(socketName, running);
    }
  }
});

// A wait that times out on an ended session says why its screen is empty: the
// program's exit status and the last 2000 bytes of its stderr, cut by bytes.
tmuxTest("every wait on an ended session names its exit status and the last 2000 bytes of its stderr", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-ended-note-"));
  const stderrPath = join(dir, "stderr.log");
  const payload = join(dir, "payload");
  const expectedTail = "€".repeat(663) + "X_TAIL_END\n";
  const waits: Record<string, (session: TmuxSession) => Promise<unknown>> = {
    waitForPane: (session) => session.waitForPane(() => false, 200),
    waitForStableGrid: (session) => session.waitForStableGrid(["never"], (grid) => grid, 200),
    waitForStableComposer: (session) => session.waitForStableComposer(200, 50),
    waitForStableScrollback: (session) => session.waitForStableScrollback(() => false, 200),
    waitForCursor: (session) => session.waitForCursor(() => false, 200),
  };
  try {
    // 3000 bytes of three-byte characters and an 11-byte end, so the last 2000
    // bytes start on a character: 663 of them, then the end. A cut by
    // characters would keep all 1000 of them.
    writeFileSync(payload, "€".repeat(1000) + "X_TAIL_END\n");
    for (const [name, wait] of Object.entries(waits)) {
      writeFileSync(stderrPath, "");
      const session = await TmuxSession.create({
        cmd: `sh -c 'cat "$0" >&2; exit 134' ${shellQuote(payload)}`,
        stderrPath,
        startupWaitMs: 0,
      });
      try {
        expect(await session.waitForSessionEnd()).toBe(true);
        const message = await wait(session).then(() => "", (err: Error) => err.message);
        expect(message, name).toContain("The tmux session has ended; its program's exit status: 134.");
        expect(message.split("Its stderr (last 2000 bytes):\n")[1], name).toBe(expectedTail);
      } finally {
        await session.kill();
      }
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// A live session, and a session whose dead pane tmux keeps, show their pane,
// so their timeouts add no ended-session note.
tmuxTest("a wait on a live session or a kept dead pane adds no ended-session note", async () => {
  // Both are made inside the try, so a failed second create still kills the first.
  let live: TmuxSession | undefined;
  let kept: TmuxSession | undefined;
  try {
    live = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0 });
    kept = await TmuxSession.create({ cmd: "sh -c 'exit 5'", startupWaitMs: 0, remainOnExit: true });
    const deadline = Date.now() + 5_000;
    while (kept.isPaneAlive() && Date.now() < deadline) await Bun.sleep(25);
    expect(kept.isPaneAlive()).toBe(false);
    for (const session of [live, kept]) {
      const message = await session.waitForPane(() => false, 200).then(() => "", (err: Error) => err.message);
      expect(message).toContain("Timed out waiting for pane predicate");
      expect(message).not.toContain("has ended");
      const cursorMessage = await session.waitForCursor(() => false, 200).then(() => "", (err: Error) => err.message);
      expect(cursorMessage).toContain("Timed out waiting for cursor predicate");
      expect(cursorMessage).not.toContain("has ended");
    }
  } finally {
    try {
      await kept?.kill();
    } finally {
      await live?.kill();
    }
  }
});

// waitForCursor names an ended session in its timeout too, and a cursor read
// that fails on a live session reaches the caller unchanged.
tmuxTest("waitForCursor's timeout names an ended session, and a live session's read error passes through", async () => {
  let ended: TmuxSession | undefined;
  let live: TmuxSession | undefined;
  try {
    ended = await TmuxSession.create({ cmd: "sh -c 'exit 7'", startupWaitMs: 0 });
    live = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0 });
    expect(await ended.waitForSessionEnd()).toBe(true);
    // No time to read the cursor: the timeout itself must carry the note.
    const timeoutMessage = await ended.waitForCursor(() => false, 0).then(() => "", (err: Error) => err.message);
    expect(timeoutMessage).toContain("Timed out waiting for cursor predicate");
    expect(timeoutMessage).toContain("The tmux session has ended; its program's exit status: 7.");

    const readError = new Error("cursor read failed");
    live.cursorPosition = () => {
      throw readError;
    };
    expect(await live.waitForCursor(() => false, 200).then(() => null, (err: unknown) => err)).toBe(readError);
  } finally {
    try {
      await live?.kill();
    } finally {
      await ended?.kill();
    }
  }
});

// A process tool that its deadline's SIGTERM makes exit 1 never reads as
// "nothing found", and the errors keep their cause. Each fake tool is a real
// program; a deadline of 300 ms ends the ones that do not answer.
function withFakeProcessTools(check: (tool: (name: string) => string) => void): void {
  const dir = mkdtempSync(join(tmpdir(), "fx-process-tool-"));
  const bodies: Record<string, string> = {
    found: "echo 4242",
    nothing: "exit 1",
    "exit-2": "echo 'pgrep: bad option' >&2; exit 2",
    killed: "kill -9 $$",
    sleeps: "exec sleep 5",
    // Ends its own sleep and exits 1 when the deadline's SIGTERM comes.
    "exits-1-on-term": "sleep 5 & trap 'kill $!; exit 1' TERM; wait $!",
  };
  try {
    for (const [name, body] of Object.entries(bodies)) writeFileSync(join(dir, name), `#!/bin/sh\n${body}\n`, { mode: 0o755 });
    check((name) => join(dir, name));
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

type ToolOutcome = { returned: true } | { thrown: string; message: string; cause: unknown };

function outcome(run: () => void): ToolOutcome {
  try {
    run();
    return { returned: true };
  } catch (error) {
    const kind = error instanceof ProcessToolDidNotAnswer ? "did not answer" : error instanceof ProcessToolFailed ? "failed" : "other";
    return { thrown: kind, message: (error as Error).message, cause: (error as Error).cause };
  }
}

test("answeredToolRun keeps exit 0 and 1 and throws, with the cause, for each run that says nothing", () => {
  withFakeProcessTools((tool) => {
    for (const [name, wanted] of [
      ["found", "returned"],
      ["nothing", "returned"],
      ["exit-2", "failed: exit status 2"],
      ["killed", "did not answer: ended by SIGKILL"],
      ["sleeps", "did not answer: ETIMEDOUT"],
      ["exits-1-on-term", "did not answer: ETIMEDOUT"],
    ] as const) {
      const bunRun = Bun.spawnSync([tool(name)], { timeout: 300 });
      const nodeRun = spawnSync(tool(name), [], { timeout: 300 });
      for (const [kind, run] of [["Bun.spawnSync", bunRun], ["spawnSync", nodeRun]] as const) {
        const got = outcome(() => answeredToolRun(run, name));
        if (wanted === "returned") {
          expect({ kind, name, got }).toEqual({ kind, name, got: { returned: true } });
          continue;
        }
        expect({ kind, name, message: "message" in got ? got.message : "" }).toEqual({ kind, name, message: `${name} ${wanted}` });
        expect({ kind, name, thrown: "thrown" in got ? got.thrown : "" }).toEqual({ kind, name, thrown: wanted.startsWith("failed") ? "failed" : "did not answer" });
        // node's spawnSync puts an error on a run that timed out; that error is the cause.
        if (kind === "spawnSync" && wanted.endsWith("ETIMEDOUT")) expect("cause" in got && got.cause).toBe(nodeRun.error);
      }
    }
    const missing = spawnSync(tool("missing"), [], { timeout: 300 });
    const got = outcome(() => answeredToolRun(missing, "missing"));
    expect("message" in got && got.message).toBe("missing failed: ENOENT");
    expect("thrown" in got && got.thrown).toBe("failed");
    expect("cause" in got && got.cause).toBe(missing.error);
  });
});

test("rethrowUnlessNothingFound returns only for the tool's own exit 1 and keeps the error as the cause", () => {
  withFakeProcessTools((tool) => {
    expect(execFileSync(tool("found"), [], { encoding: "utf8", timeout: 300 }).trim()).toBe("4242");
    for (const [name, wanted] of [
      ["nothing", "returned"],
      ["exit-2", "failed: exit status 2"],
      ["killed", "did not answer: ended by SIGKILL"],
      ["sleeps", "did not answer: ETIMEDOUT"],
      ["exits-1-on-term", "did not answer: ETIMEDOUT"],
      ["missing", "failed: ENOENT"],
    ] as const) {
      let raised: unknown;
      try {
        execFileSync(tool(name), [], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], timeout: 300 });
      } catch (error) {
        raised = error;
      }
      expect({ name, raised: raised !== undefined }).toEqual({ name, raised: true });
      const got = outcome(() => rethrowUnlessNothingFound(raised, name));
      if (wanted === "returned") {
        expect({ name, got }).toEqual({ name, got: { returned: true } });
        continue;
      }
      expect({ name, message: "message" in got ? got.message : "" }).toEqual({ name, message: `${name} ${wanted}` });
      expect({ name, thrown: "thrown" in got ? got.thrown : "" }).toEqual({ name, thrown: wanted.startsWith("failed") ? "failed" : "did not answer" });
      expect({ name, cause: "cause" in got && got.cause === raised }).toEqual({ name, cause: true });
    }
  });
});

test("psStateRuns counts a zombie and a process its parent is reaping as ended", () => {
  // Linux shows X for a moment after Z while the parent reaps the zombie, so
  // X counts as ended as Z does.
  for (const state of ["", " ", "Z", "Z+", "Zs", "X", "x", " X\n"]) expect(psStateRuns(state)).toBe(false);
  // Stopped by a signal or a tracer, a process can go on, so it runs.
  for (const state of ["S", "Ss", "R+", "D", "I<", "T", "t", "S+\n"]) expect(psStateRuns(state)).toBe(true);
});

test("processRuns sees a process as ended from its zombie on, also when ps shows it reaped once", () => {
  // A planted ps answers as Linux can: the process runs,
  // then it is a zombie, then once X while its parent reaps it, then gone.
  const dir = mkdtempSync(join(tmpdir(), "fx-ps-plant-"));
  try {
    const states = join(dir, "states");
    writeFileSync(states, "S\nZ\nX\n");
    const ps = join(dir, "ps");
    writeFileSync(
      ps,
      [
        "#!/bin/sh",
        `state=$(head -n 1 '${states}')`,
        `tail -n +2 '${states}' > '${states}.next' && mv '${states}.next' '${states}'`,
        `[ -n "$state" ] || exit 1`,
        `printf '%s\\n' "$state"`,
      ].join("\n") + "\n",
      { mode: 0o755 },
    );
    const reads = [processRunsBy(ps, 4242), processRunsBy(ps, 4242), processRunsBy(ps, 4242), processRunsBy(ps, 4242)];
    expect(reads).toEqual([true, false, false, false]);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("launched process PID parsing requires one direct child", () => {
  expect(parseSingleChildPid("31415\n", 27182)).toBe(31415);
  expect(() => parseSingleChildPid("", 27182)).toThrow(
    "tmux pane process 27182 has 0 direct children",
  );
  expect(() => parseSingleChildPid("31415\n31416\n", 27182)).toThrow(
    "tmux pane process 27182 has 2 direct children",
  );
  expect(() => parseSingleChildPid("not-a-pid\n", 27182)).toThrow(
    "invalid child PID",
  );
});

tmuxTest("the launched process PID skips a shell that runs the pane command as a child", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-pane-shell-"));
  let session: TmuxSession | undefined;
  // The folder goes on every path after it is made, also when the write or
  // the create throws.
  try {
    // tmux starts the pane through its default shell. This one runs the
    // command as a child instead of replacing itself, as bash does on Linux.
    const shell = join(dir, "child-shell");
    writeFileSync(shell, '#!/bin/sh\n/bin/sh -c "$2"\nexit $?\n', { mode: 0o755 });
    const savedShell = process.env.SHELL;
    process.env.SHELL = shell;
    try {
      session = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 200, isolated: true });
    } finally {
      if (savedShell === undefined) delete process.env.SHELL;
      else process.env.SHELL = savedShell;
    }
    try {
      // The watcher starts the command just after the pane starts.
      let pid = 0;
      const deadline = Date.now() + 5_000;
      while (pid === 0) {
        try {
          pid = session.processPid();
        } catch (err) {
          if (Date.now() > deadline) throw err;
          await Bun.sleep(25);
        }
      }
      const name = execFileSync("ps", ["-o", "comm=", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 }).trim();
      expect(name.split("/").at(-1)).toBe("sleep");
      // The pane's direct child is the watcher shell, not the command.
      const panePid = session.panePid();
      const paneChild = parseSingleChildPid(execFileSync("pgrep", ["-P", String(panePid)], { encoding: "utf8", timeout: 10_000 }), panePid);
      expect(paneChild).not.toBe(pid);
    } finally {
      await session?.kill();
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

tmuxTest("the launched process PID skips the wrapper shell when the temp folder's name holds a single quote", async () => {
  // The wrapper shell names its exit status file as the shell quotes it,
  // `'…it'\''s…'`, which does not hold the path itself. With a stderr file,
  // the pane's shell runs that wrapper as its child.
  const dir = mkdtempSync(join(tmpdir(), "fx-pane-it's-"));
  const stderrPath = join(dir, "stderr.log");
  let session: TmuxSession | undefined;
  // The folder goes on every path after it is made, also when the write or
  // the create throws.
  try {
    writeFileSync(stderrPath, "");
    const savedTmpdir = process.env.TMPDIR;
    process.env.TMPDIR = dir;
    try {
      session = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 200, isolated: true, stderrPath });
    } finally {
      if (savedTmpdir === undefined) delete process.env.TMPDIR;
      else process.env.TMPDIR = savedTmpdir;
    }
    try {
      // The watcher starts the command just after the pane starts.
      let pid = 0;
      const deadline = Date.now() + 5_000;
      while (pid === 0) {
        try {
          pid = session.processPid();
        } catch (err) {
          if (Date.now() > deadline) throw err;
          await Bun.sleep(25);
        }
      }
      const name = execFileSync("ps", ["-o", "comm=", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 }).trim();
      expect(name.split("/").at(-1)).toBe("sleep");
    } finally {
      await session?.kill();
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

tmuxTest("the launched process PID skips a child pane shell when the temp folder's name holds a single quote", async () => {
  // The child pane shell's own child gets the wrapper as an argument, so it
  // names the exit status file quoted twice, `'\''` inside `'\''`: neither the
  // path nor its single quoting.
  const dir = mkdtempSync(join(tmpdir(), "fx-pane-it's-"));
  let session: TmuxSession | undefined;
  // The folder goes on every path after it is made, also when the write or
  // the create throws.
  try {
    const shell = join(dir, "child-shell");
    writeFileSync(shell, '#!/bin/sh\n/bin/sh -c "$2"\nexit $?\n', { mode: 0o755 });
    const savedShell = process.env.SHELL;
    const savedTmpdir = process.env.TMPDIR;
    process.env.SHELL = shell;
    process.env.TMPDIR = dir;
    try {
      session = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 200, isolated: true });
    } finally {
      if (savedShell === undefined) delete process.env.SHELL;
      else process.env.SHELL = savedShell;
      if (savedTmpdir === undefined) delete process.env.TMPDIR;
      else process.env.TMPDIR = savedTmpdir;
    }
    try {
      // The watcher starts the command just after the pane starts.
      const started = session;
      let pid = 0;
      let lastError: unknown;
      const found = await waitForCondition(() => {
        try {
          pid = started.processPid();
          return true;
        } catch (err) {
          lastError = err;
          return false;
        }
      }, 5_000);
      if (!found) throw lastError;
      const name = execFileSync("ps", ["-o", "comm=", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 }).trim();
      expect(name.split("/").at(-1)).toBe("sleep");
    } finally {
      await session?.kill();
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

tmuxTest("reading the remain-on-exit format throws when tmux has no such pane or no server", async () => {
  const socketName = `fx-roe-format-${process.pid}-${Date.now().toString(36)}`;
  let first: TmuxSession | undefined;
  let second: TmuxSession | undefined;
  try {
    first = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
    second = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
    const [one, two] = [first, second];
    expect(one.remainOnExitFormat().length).toBeGreaterThan(0);
    // The server still runs, and tmux exits 0 for a target it cannot find.
    await one.kill();
    expect(() => one.remainOnExitFormat()).toThrow(`tmux found no pane ${one.name}:0.0`);
    // A shared server stays alive after its last session ends until stopped.
    await two.kill();
    expect(() => two.remainOnExitFormat()).toThrow(`tmux found no pane ${two.name}:0.0`);
    tmux(["kill-server"], { stdio: "pipe", server: socketName });
    expect(() => two.remainOnExitFormat()).toThrow(/no server running|error connecting/);
  } finally {
    await stopSessionsAndServer(socketName, second, first);
  }
});

tmuxTest("a test that times out does not leave its tmux server or pane process after Bun exits", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-tmux-timeout-"));
  const socketName = `fx-timeout-${process.pid}-${Date.now().toString(36)}`;
  const report = join(dir, "report.json");
  const helperUrl = pathToFileURL(join(import.meta.dir, "tmux-helpers.ts")).href;
  try {
    writeFileSync(
      join(dir, "timed-out.test.ts"),
      [
        `import { writeFileSync } from "node:fs";`,
        `import { test } from "bun:test";`,
        `import { TmuxSession } from ${JSON.stringify(helperUrl)};`,
        `test("body keeps waiting after its timeout", async () => {`,
        `  const session = await TmuxSession.create({ cmd: "sleep 60", startupWaitMs: 300, socketName: ${JSON.stringify(socketName)} });`,
        `  writeFileSync(${JSON.stringify(report)}, JSON.stringify({ name: session.name, pane: session.processPid() }));`,
        `  await session.waitForPane(() => false, 30_000);`,
        `}, 3_000);`,
        `test("a later test ends the file", () => {});`,
      ].join("\n"),
    );
    // The child fails by design: its first test times out. Only its leftovers matter.
    spawnSync(process.execPath, ["test", join(dir, "timed-out.test.ts")], {
      cwd: import.meta.dir,
      encoding: "utf8",
      timeout: 60_000,
    });
    const { name, pane } = JSON.parse(readFileSync(report, "utf8")) as { name: string; pane: number };
    expect(tmuxStatus(["has-session", "-t", name], { stdio: "pipe", server: socketName })).not.toBe(0);
    // The pane process ends with its server, and its parent may still be
    // reaping it, so this waits for it, within a limit.
    expect(await waitForCondition(() => !processRuns(pane), 5_000)).toBe(true);
  } finally {
    try {
      tmux(["kill-server"], { stdio: "pipe", server: socketName });
    } catch {}
    rmSync(dir, { recursive: true, force: true });
  }
}, 60_000);

test("held gateway response disposes before it is requested", async () => {
  const held = heldFakeGatewayFinalText();

  held.dispose();
  held.dispose();

  expect(await held.response.text()).toBe("");
});

test("unrequested held gateway response does not keep Bun alive", () => {
  const helperUrl = pathToFileURL(join(import.meta.dir, "tmux-helpers.ts")).href;
  const result = spawnSync(
    process.execPath,
    [
      "-e",
      `import { heldFakeGatewayFinalText } from ${JSON.stringify(helperUrl)}; ` +
      "const held = heldFakeGatewayFinalText(); held.dispose();",
    ],
    { encoding: "utf8", timeout: 1_000 },
  );

  expect(result.error).toBeUndefined();
  expect(result.status).toBe(0);
  expect(result.stderr).toBe("");
});

test("held gateway response disposes after its stream starts", async () => {
  const held = heldFakeGatewayFinalText();
  const reader = held.response.body!.getReader();

  expect((await reader.read()).done).toBe(false);
  held.dispose();
  held.dispose();

  expect((await reader.read()).done).toBe(true);
});

test("volatile token status rows stay narrowly classified", () => {
  expect(isVolatileTokenStatusRow("  (↑10 ↓5)")).toBe(true);
  expect(isVolatileTokenStatusRow("  0s (↑10 ↓5)")).toBe(true);
  expect(isVolatileTokenStatusRow("  1m 2s (↑1.2k ↓3k)")).toBe(true);
  expect(isVolatileTokenStatusRow("• Streaming (↑10 ↓5)")).toBe(false);
  expect(isVolatileTokenStatusRow("ordinary output (↑10 ↓5)")).toBe(false);
});

test("observed command keeps wrapper signal diagnostics out of captured stderr", () => {
  const root = mkdtempSync(join(tmpdir(), "fx-observed-command-"));
  const stderrPath = join(root, "fx.stderr");
  const exitStatusPath = join(root, "exit-status");

  try {
    for (const shellPath of ["/bin/sh", "/bin/dash"].filter(existsSync)) {
      const observedCommand = buildObservedCommand(
        `/bin/sh -c 'printf "fx stderr\\n" >&2; kill -TERM $$'`,
        stderrPath,
        exitStatusPath,
        root,
      ).replaceAll("/bin/sh", shellPath);
      const result = spawnSync(shellPath, ["-c", observedCommand], {
        encoding: "utf8",
      });

      expect(result.status).toBe(143);
      expect(readFileSync(stderrPath, "utf8")).toBe("fx stderr\n");
      expect(readFileSync(exitStatusPath, "utf8")).toBe("143\n");
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("observed command restores its requested cwd after inheriting a deleted directory", () => {
  const root = mkdtempSync(join(tmpdir(), "fx-observed-cwd-"));
  const dead = join(root, "dead");
  const live = join(root, "live's cwd");
  const status = join(root, "exit-status");

  try {
    mkdirSync(dead);
    mkdirSync(live);
    const observed = buildObservedCommand(
      "/bin/pwd -P",
      undefined,
      status,
      live,
    );
    const result = spawnSync("/bin/sh", [
      "-c",
      'cd -- "$1" && rmdir -- "$1" && eval "$2"',
      "deleted-cwd",
      dead,
      observed,
    ], { encoding: "utf8" });

    expect(result.status).toBe(0);
    expect(result.stdout.trim()).toBe(realpathSync(live));
    expect(readFileSync(status, "utf8")).toBe("0\n");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("observed command records a failed cwd change without running the child", () => {
  const root = mkdtempSync(join(tmpdir(), "fx-observed-cwd-missing-"));
  const status = join(root, "exit-status");
  const missing = join(root, "missing");

  try {
    for (const stderrPath of [undefined, join(root, "stderr")]) {
      const observed = buildObservedCommand("printf ran", stderrPath, status, missing);
      const result = spawnSync("/bin/sh", ["-c", observed], { encoding: "utf8" });

      expect(result.status).toBe(125);
      expect(readFileSync(status, "utf8")).toBe("125\n");
      expect(result.stdout).toBe("");
      if (stderrPath) expect(readFileSync(stderrPath, "utf8")).toContain(missing);
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

tmuxTest("tmux launch scrubs stale overrides without storing explicit credentials", async () => {
  const socketName = `fx-env-isolation-${process.pid}-${Date.now()}`;
  const root = mkdtempSync(join(tmpdir(), "fx-tmux-env-isolation-"));
  const probePath = join(root, "probe.mjs");
  const resultPath = join(root, "result.json");
  const originalValues = new Map(
    DEFAULT_UNSET_ENV_KEYS.map((key) => [key, process.env[key]] as const),
  );
  const staleValues = Object.fromEntries(
    DEFAULT_UNSET_ENV_KEYS.map((key) => [key, `stale-${key.toLowerCase()}`]),
  );
  const seedEnv = {
    ...process.env,
    ...staleValues,
  };

  let session: TmuxSession | undefined;
  try {
    tmux(
      [...TMUX_NO_CONFIG, "new-session", "-d", "-s", "fx-stale-env-seed", "sleep 60"],
      { env: seedEnv, stdio: "pipe", server: socketName },
    );

    for (const key of DEFAULT_UNSET_ENV_KEYS) delete process.env[key];

    const explicitCredential = "explicit-auth-sentinel";
    const explicitRecordInput = "explicit-record-input-sentinel";
    writeFileSync(
      probePath,
      `await Bun.write(${JSON.stringify(resultPath)}, JSON.stringify({\n` +
        DEFAULT_UNSET_ENV_KEYS.map((key) =>
          `  ${JSON.stringify(key)}: process.env[${JSON.stringify(key)}] ?? null,\n`
        ).join("") +
        "}));\nawait Bun.sleep(5_000);\n",
    );
    session = await TmuxSession.create({
      cmd: `${process.execPath} ${probePath}`,
      startupWaitMs: 200,
      socketName,
      env: {
        AI_GATEWAY_API_KEY: explicitCredential,
        FX_RECORD_INPUT: explicitRecordInput,
      },
    });

    const resultDeadline = Date.now() + 5_000;
    while (!existsSync(resultPath) && Date.now() < resultDeadline) {
      await Bun.sleep(25);
    }
    expect(existsSync(resultPath)).toBe(true);
    const observed = JSON.parse(readFileSync(resultPath, "utf8"));
    expect(observed.AI_GATEWAY_API_KEY).toBe(explicitCredential);
    // A key the test sets itself is kept; every other stale one is gone. The
    // Token Pass check's credits URL is the harness's closed loopback port,
    // never a stale one.
    expect(observed.FX_RECORD_INPUT).toBe(explicitRecordInput);
    expect(observed.FX_TEST_GATEWAY_CREDITS_URL).toBe(localCreditsEnv({}).FX_TEST_GATEWAY_CREDITS_URL);
    for (const key of DEFAULT_UNSET_ENV_KEYS) {
      if (key === "AI_GATEWAY_API_KEY" || key === "FX_RECORD_INPUT" || key === "FX_TEST_GATEWAY_CREDITS_URL") continue;
      if (TMUX_DEFAULT_TEST_SWITCHES.has(key)) {
        expect(observed[key], `${key} should use tmux default`).toBe("1");
      } else if (key === "TMUX" || key === "TMUX_PANE") {
        // tmux sets these for the pane itself, naming the pane's own server.
        continue;
      } else {
        expect(observed[key], `${key} reached the pane`).toBeNull();
      }
    }
    expect(observed.TMUX).toContain(`/${socketName},`);
    expect(observed.TMUX_PANE).toMatch(/^%\d+$/);

    const startCommand = tmux(
      [
        "display-message",
        "-t",
        `${session.name}:0.0`,
        "-p",
        "#{pane_start_command}",
      ],
      { encoding: "utf8", server: socketName },
    );
    expect(startCommand).not.toContain(explicitCredential);
    for (const value of Object.values(staleValues)) {
      expect(startCommand).not.toContain(value);
    }
    const sessionEnvironment = tmux(
      ["show-environment", "-t", session.name],
      { encoding: "utf8", server: socketName },
    );
    expect(sessionEnvironment).not.toContain("AI_GATEWAY_API_KEY=");
    expect(sessionEnvironment).not.toContain(explicitCredential);
  } finally {
    try {
      await stopSessionsAndServer(socketName, session);
    } finally {
      for (const [key, value] of originalValues) {
        if (value === undefined) delete process.env[key];
        else process.env[key] = value;
      }
      rmSync(root, { recursive: true, force: true });
    }
  }
});

// A pane starts from its tmux server's environment, so a server that a
// TmuxSession starts must hold FX_SOUND=0 even when the tests run with sound.
// Every tmux call here names the test's own socket, and TMUX and TMUX_PANE
// are cleared while it runs, so it never reaches a developer's tmux server.
tmuxTest("a tmux server that TmuxSession starts holds FX_SOUND=0 when the tests run with FX_SOUND=max", async () => {
  const socketName = `fx-sound-server-${process.pid}-${Date.now()}`;
  const original = { FX_SOUND: process.env.FX_SOUND, TMUX: process.env.TMUX, TMUX_PANE: process.env.TMUX_PANE };
  process.env.FX_SOUND = "max";
  delete process.env.TMUX;
  delete process.env.TMUX_PANE;
  let session: TmuxSession | null = null;
  try {
    session = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 100, socketName });
    const global = execFileSync("tmux", ["-L", socketName, "show-environment", "-g", "FX_SOUND"], { encoding: "utf8" });
    expect(global.trim()).toBe("FX_SOUND=0");
  } finally {
    try {
      await stopSessionsAndServer(socketName, session);
    } finally {
      for (const [key, value] of Object.entries(original)) {
        if (value === undefined) delete process.env[key];
        else process.env[key] = value;
      }
    }
  }
});

test("every setting fx reads from the environment is in DEFAULT_UNSET_ENV_KEYS, except FX_SOUND", () => {
  const text = readFileSync(join(REPO_ROOT, "src", "core", "config", "env_settings.zig"), "utf8");
  const settings = new Set<string>();
  for (const match of text.matchAll(/"(FX_[A-Z0-9_]+)"/g)) {
    if (!match[1]!.startsWith("FX_TEST_")) settings.add(match[1]!);
  }
  expect(settings).toContain("FX_PROVIDER_ORDER");
  expect(settings).toContain("FX_SOUND");
  // `fxChildEnv` and `TmuxSession` set FX_SOUND=0 themselves, so a test
  // never plays sound unless it sets FX_SOUND.
  settings.delete("FX_SOUND");
  const unset = new Set<string>(DEFAULT_UNSET_ENV_KEYS);
  expect([...settings].filter((name) => !unset.has(name)).sort()).toEqual([]);
  // A pane would take an unset name back from this process.
  expect(MIRRORED_ENV_KEYS.filter((name) => unset.has(name))).toEqual([]);
});

/// The names fx reads that the harness passes from this process on purpose,
/// each with its reason. Every other FX_ name fx reads is on
/// `DEFAULT_UNSET_ENV_KEYS`, so a developer's shell cannot change a test.
const PASSED_FX_ENV_KEYS = new Map<string, string>([
  ["FX_SOUND", "fxChildEnv and TmuxSession set it to 0 themselves"],
  ["FX_DISABLE_KEYCHAIN", "TmuxSession sets it to 1 itself, and mcp-auth.test.ts sets it for every fx it starts"],
  ...MIRRORED_ENV_KEYS.map((key) => [key, "a pane takes it from this process (MIRRORED_ENV_KEYS)"] as const),
]);

/// FX_ names that only fx's unit tests read, from an environment each test
/// builds itself.
const UNIT_ONLY_FX_ENV_KEYS = new Set<string>([
  "FX_IO_LIVE_ENV_0",
  "FX_IO_LIVE_ENV_199",
  "FX_IO_LIVE_ENV_MISSING",
  "FX_IO_TEST",
  "FX_SECRET_SCAN_KEYCHAIN_BYTES",
  "FX_SECRET_SCAN_KEYCHAIN_FIRST",
  "FX_SECRET_SCAN_KEYCHAIN_SECOND",
]);

/// A constant that holds the name of an FX_ variable, and where a reader can
/// take it: by its own name in its file, or after a `.` anywhere when it is
/// pub.
type FxNameConstant = { file: string; name: string; isPub: boolean; fxName: string; bare: RegExp; qualified: RegExp };

function fxNameConstant(file: string, name: string, isPub: boolean, fxName: string): FxNameConstant {
  return { file, name, isPub, fxName, bare: new RegExp(`(?<![\\w.])${name}\\b`), qualified: new RegExp(`\\.${name}\\b`) };
}

/// Each line of `text` that holds `needle`, once.
function linesHolding(text: string, needle: string): string[] {
  const lines: string[] = [];
  for (let at = text.indexOf(needle); at >= 0; ) {
    const start = text.lastIndexOf("\n", at) + 1;
    const newline = text.indexOf("\n", at);
    const end = newline < 0 ? text.length : newline;
    lines.push(text.slice(start, end));
    at = text.indexOf(needle, end);
  }
  return lines;
}

/// Every FX_ name that the .zig files under `src` read from the environment.
///
/// A read names its variable in a call to a function such as `getenv`,
/// `getenvAbsolutePath`, `envOverrideText`, or `loadOptionalEnv`, or in a
/// constant such as `strict_env` that such a call takes. It can also take
/// its name from any other constant, such as child_env's `session_id_name`
/// in `getenv(child_env.session_id_name)`, or from a constant
/// that names such a constant, such as tool_bridge's
/// `pub const socket_env = child_env.bridge_socket_name;`.
function fxEnvReads(src: string): Set<string> {
  const call = /\b\w*env\w*\([^)\n]*?"(FX_[A-Z0-9_]+)"/gi;
  const constant = /\b(?:const|var)\s+\w*env\w*\s*(?::\s*\[\]const u8\s*)?=\s*"(FX_[A-Z0-9_]+)"/gi;
  const named = /\b(pub\s+)?const\s+(\w+)\s*(?::\s*\[\]const u8\s*)?=\s*"(FX_[A-Z0-9_]+)"\s*;/g;
  const callArguments = /\b\w*env\w*\(([^)\n]*)/gi;
  const reads = new Set<string>();
  const constants: FxNameConstant[] = [];
  // Each file is read and decoded once, in the order of the paths, so that a
  // test can give the same files in another order by their names alone. The
  // rounds below search every file for the pub names, so each is decoded.
  const texts = new Map<string, string>();
  for (const file of readdirSync(src, { recursive: true, encoding: "utf8" }).sort()) {
    if (file.endsWith(".zig")) texts.set(file, readFileSync(join(src, file), "utf8"));
  }
  // Each read and each name constant is on one line that names an FX_
  // variable, and most files name none.
  for (const [file, text] of texts) {
    if (!text.includes('"FX_')) continue;
    for (const line of linesHolding(text, '"FX_')) {
      for (const match of line.matchAll(call)) reads.add(match[1]!);
      for (const match of line.matchAll(constant)) reads.add(match[1]!);
      for (const match of line.matchAll(named)) constants.push(fxNameConstant(file, match[2]!, match[1] !== undefined, match[3]!));
    }
  }
  // Any file can take a pub constant after a `.`, or name it in a constant
  // of its own. Two modules can give one pub name different FX_ names, and
  // a constant made of that name takes each of them, so each round searches
  // every file for the pairs of a pub name and an FX_ name that it has not
  // searched yet, and a constant made of the name takes the pair's FX_ name.
  // A new pub pair goes to the next round, so the result is the same in any
  // order of the files and the rounds.
  const taken = new Map<string, Set<string>>();
  const searched = new Set<string>();
  const queue = (round: Map<string, Set<string>>, name: string, fxName: string) => {
    const pair = `${name} ${fxName}`;
    if (searched.has(pair)) return;
    searched.add(pair);
    if (!round.has(name)) round.set(name, new Set());
    round.get(name)!.add(fxName);
  };
  let round = new Map<string, Set<string>>();
  for (const c of constants) if (c.isPub) queue(round, c.name, c.fxName);
  while (round.size > 0) {
    const next = new Map<string, Set<string>>();
    const names = [...round.keys()];
    const qualified = new RegExp(`\\.(${names.join("|")})\\b`, "g");
    for (const [file, text] of texts) {
      const found = new Set([...text.matchAll(qualified)].map((match) => match[1]!));
      if (found.size === 0) continue;
      if (!taken.has(file)) taken.set(file, new Set());
      for (const name of found) {
        taken.get(file)!.add(name);
        takeAliases(constants, file, text, name, round.get(name)!, (alias, fxName) => queue(next, alias, fxName));
      }
    }
    round = next;
  }
  // A reader's name holds env in any case, such as `getenv` or
  // `loadOptionalEnv`, and callArguments ignores case, so no file is left
  // out for the case of its letters.
  for (const [file, text] of texts) {
    const here = constants.filter((c) => c.file === file || (c.isPub && taken.get(file)?.has(c.name)));
    if (here.length === 0) continue;
    for (const line of text.split("\n")) {
      if (!here.some((c) => line.includes(c.name))) continue;
      for (const match of line.matchAll(callArguments)) {
        for (const c of here) {
          if ((c.file === file && c.bare.test(match[1]!)) || (c.isPub && c.qualified.test(match[1]!))) reads.add(c.fxName);
        }
      }
    }
  }
  return reads;
}

/// Adds to `constants` each constant of `file` made of the pub name `name`,
/// such as `pub const socket_env = child_env.socket_name;`, with each
/// FX_ name in `fxNames`, and hands each new pub one to `queuePub` for the
/// next round. A constant it has already covers a new one, but a pub one is
/// new beside one that is not, since only a pub one reaches other files.
function takeAliases(
  constants: FxNameConstant[],
  file: string,
  text: string,
  name: string,
  fxNames: Set<string>,
  queuePub: (alias: string, fxName: string) => void,
) {
  const alias = /\b(pub\s+)?const\s+(\w+)\s*(?::\s*\[\]const u8\s*)?=\s*(?:\w+\.)+(\w+)\s*;/g;
  for (const line of linesHolding(text, `.${name}`)) {
    for (const match of line.matchAll(alias)) {
      if (match[3] !== name) continue;
      const isPub = match[1] !== undefined;
      for (const fxName of fxNames) {
        if (constants.some((c) => c.file === file && c.name === match[2] && c.fxName === fxName && (c.isPub || !isPub))) continue;
        constants.push(fxNameConstant(file, match[2]!, isPub, fxName));
        if (isPub) queuePub(match[2]!, fxName);
      }
    }
  }
}

// Every name fx reads is on the list, so a developer's FX_SYNC_UPDATES=0
// cannot fail a test that looks for a synchronized update, nor
// FX_TRACE_STDERR every test that expects an empty stderr.
test("every FX_ name fx reads from the environment is in DEFAULT_UNSET_ENV_KEYS, except the few the harness passes on purpose", () => {
  const reads = fxEnvReads(join(REPO_ROOT, "src"));
  // A read by `getenv`, by another reader with the name after its first
  // argument, through a constant whose name says env, and through child_env's
  // name constants.
  expect(reads).toContain("FX_SYNC_UPDATES");
  expect(reads).toContain("FX_HOME");
  expect(reads).toContain("FX_GATEWAY_BASE_URL");
  for (const name of ["FX_SESSION_ID", "FX_AGENT", "FX_SOCKET", "FX_TOKEN", "FX_MCP_CALL_SOCKET", "FX_MCP_CALL_TOKEN"]) expect(reads).toContain(name);
  const unset = new Set<string>(DEFAULT_UNSET_ENV_KEYS);
  const passed = (name: string) => PASSED_FX_ENV_KEYS.has(name) || UNIT_ONLY_FX_ENV_KEYS.has(name);
  // The FX_TEST_ switches have their own test below.
  expect([...reads].filter((name) => !name.startsWith("FX_TEST_") && !unset.has(name) && !passed(name)).sort()).toEqual([]);
  // A name passed on purpose is not also unset, and each is one fx reads.
  expect([...PASSED_FX_ENV_KEYS.keys(), ...UNIT_ONLY_FX_ENV_KEYS].filter((name) => unset.has(name) || !reads.has(name)).sort()).toEqual([]);
  // It reads every file under src/, which on a loaded runner can pass Bun's
  // 5 s default.
}, 30_000);

test("the FX_ read scan counts a camelCase reader and a constant that names a name constant", () => {
  const src = mkdtempSync(join(tmpdir(), "fx-env-read-scan-"));
  try {
    const files: Record<string, string[]> = {
      // The only reader is camelCase, and no line says "env".
      "camel.zig": ['const camel_key = "FX_PLANTED_CAMEL";', "fn read() void {", "    _ = loadOptionalEnv(camel_key);", "}"],
      "child.zig": [
        'pub const planted_name = "FX_PLANTED_ALIAS";',
        'pub const planted_chain = "FX_PLANTED_CHAIN";',
        'pub const planted_local = "FX_PLANTED_LOCAL";',
        'pub const planted_unread = "FX_PLANTED_UNREAD";',
        'pub const planted_scoped = "FX_PLANTED_SCOPED";',
      ],
      "wire.zig": [
        'const child = @import("child.zig");',
        "pub const socket_env = child.planted_name;",
        "pub const chain_one: []const u8 = child.planted_chain;",
        "pub const unread_env = child.planted_unread;",
      ],
      // A constant that names a constant that names one.
      "nested/chain.zig": ['const wire = @import("../wire.zig");', "pub const chain_two = wire.chain_one;"],
      "reader.zig": [
        'const wire = @import("wire.zig");',
        'const chain = @import("nested/chain.zig");',
        'const scoped = @import("scoped.zig");',
        "fn read() void {",
        "    _ = io_mod.getenv(wire.socket_env);",
        "    _ = io_mod.getenv(chain.chain_two);",
        "    _ = io_mod.getenv(scoped.Public.scoped_name);",
        "}",
      ],
      // A constant that is not pub, then a pub one of the same name in another
      // struct: the first does not cover the second, which another file reads.
      "scoped.zig": [
        'const child = @import("child.zig");',
        "const Private = struct {",
        "    const scoped_name = child.planted_scoped;",
        "};",
        "pub const Public = struct {",
        "    pub const scoped_name = child.planted_scoped;",
        "};",
      ],
      // A constant of the file's own that names one, read by its own name.
      "local.zig": ['const child = @import("child.zig");', "const local = child.planted_local;", "fn read() void {", "    _ = std.posix.getenv(local);", "}"],
    };
    mkdirSync(join(src, "nested"));
    for (const [name, lines] of Object.entries(files)) writeFileSync(join(src, name), lines.join("\n") + "\n");
    // FX_PLANTED_UNREAD has a constant that names it, but no reader takes it.
    expect([...fxEnvReads(src)].sort()).toEqual(["FX_PLANTED_ALIAS", "FX_PLANTED_CAMEL", "FX_PLANTED_CHAIN", "FX_PLANTED_LOCAL", "FX_PLANTED_SCOPED"]);
  } finally {
    rmSync(src, { recursive: true, force: true });
  }
});

// A name that two modules share, such as `override_env` in runner/vercel's
// transport.zig and vercel.zig, keeps the FX_ name that a later round, or a
// later file in the same round, gives it.
test("the FX_ read scan gives a constant every FX_ name of the shared name it is made of, whatever order the files come in", () => {
  // The case: d.zig's `shared_key` gets FX_TWO only in a later
  // round, after `shared_key` was searched for a.zig's FX_ONE.
  const laterRound: [string, string[]][] = [
    ["a.zig", ['pub const shared_key = "FX_ONE";']],
    ["b.zig", ['pub const raw_key = "FX_TWO";']],
    ["c.zig", ['const b = @import("b.zig");', "pub const z = b.raw_key;"]],
    ["d.zig", ['const c = @import("c.zig");', "pub const shared_key = c.z;"]],
    ["e.zig", ['const d = @import("d.zig");', "const local_alias = d.shared_key;", "fn read() void {", "    _ = io_mod.getenv(local_alias);", "}"]],
  ];
  // d.zig's `shared_key` gets FX_TWO in the round that searches a.zig's, so
  // e.zig took it only when it came after d.zig.
  const sameRound: [string, string[]][] = [
    ["a.zig", ['pub const shared_key = "FX_ONE";']],
    ["b.zig", ['pub const raw_key = "FX_TWO";']],
    ["d.zig", ['const b = @import("b.zig");', "pub const shared_key = b.raw_key;"]],
    ["e.zig", ['const d = @import("d.zig");', "const local_alias = d.shared_key;", "fn read() void {", "    _ = io_mod.getenv(local_alias);", "}"]],
  ];
  for (const [name, files] of [["later round", laterRound], ["same round", sameRound]] as const) {
    // The scan reads the files in the order of their names, so the same
    // contents under the names in reverse come in the other order.
    const names = files.map(([file]) => file);
    for (const order of ["forward", "reverse"] as const) {
      const src = mkdtempSync(join(tmpdir(), "fx-env-read-order-"));
      try {
        files.forEach(([, lines], index) => {
          const file = order === "forward" ? names[index]! : names[names.length - 1 - index]!;
          writeFileSync(join(src, file), lines.join("\n") + "\n");
        });
        expect({ name, order, reads: [...fxEnvReads(src)].sort() }).toEqual({ name, order, reads: ["FX_ONE", "FX_TWO"] });
      } finally {
        rmSync(src, { recursive: true, force: true });
      }
    }
  }
});

test("every runtime FX_TEST_* switch fx reads is in DEFAULT_UNSET_ENV_KEYS", () => {
  const src = join(REPO_ROOT, "src");
  const switches = new Set<string>();
  for (const file of readdirSync(src, { recursive: true, encoding: "utf8" })) {
    if (!file.endsWith(".zig")) continue;
    const bytes = readFileSync(join(src, file));
    // Most files name no switch: a search of the raw bytes skips them before
    // any decoding, which is most of the scan's time.
    if (bytes.indexOf("FX_TEST_") < 0) continue;
    for (const match of bytes.toString("utf8").matchAll(/\b(FX_TEST_[A-Z0-9_]+)\b/g)) {
      if (!UNIT_ONLY_TEST_ENV_KEYS.has(match[1]!)) switches.add(match[1]!);
    }
  }
  expect(switches).toContain("FX_TEST_REPORT_DELIVERY_HELD");
  expect(switches).toContain("FX_TEST_SHELL_QUIET_NOTICE_MS");
  expect(switches).toContain("FX_TEST_MCP_IDLE_MS");
  const unset = new Set<string>(DEFAULT_UNSET_ENV_KEYS);
  expect(DEFAULT_UNSET_ENV_KEYS.filter((name, idx) => DEFAULT_UNSET_ENV_KEYS.indexOf(name) !== idx)).toEqual([]);
  expect([...switches].filter((name) => !unset.has(name)).sort()).toEqual([]);
  // It reads every file under src/, which can pass Bun's 5 s default on a
  // loaded runner.
}, 30_000);

/// The phases of the `workspace_capture` items that the profile's sessions
/// saved, from whole log lines only, so it can read a log fx still writes.
function savedCapturePhases(home: string): string[] {
  if (!existsSync(storeRoot(home))) return [];
  return savedSessionIds(home).flatMap((id) => {
    const log = join(storeRoot(home), id, "log.jsonl");
    if (!existsSync(log)) return [];
    return parseCompleteJsonlLines<any>(readFileSync(log, "utf8"))
      .filter((line) => line.kind === "item" && line.type === "workspace_capture")
      .map((line) => (typeof line.data === "string" ? JSON.parse(line.data) : line.data).phase);
  });
}

// fx reads its holds in release builds. A start capture that sees its hold
// writes the marker, and a search that sees FX_TEST_GREP_RELEASE waits for a
// file that never comes, so the reply after it never shows.
tmuxFxTest("test holds in the tmux server's environment never reach fx", async () => {
  const socketName = `fx-held-env-${process.pid}-${Date.now().toString(36)}`;
  let gateway: ReturnType<typeof startDynamicFakeGateway> | undefined;
  let session: TmuxSession | undefined;
  // Every step after the folder is made sits inside the try, whose finally
  // removes it.
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tmux-held-env-")));
  try {
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const stderrPath = join(root, "fx.stderr");
    const captureHeld = join(root, "capture-held");
    // A start capture that saw its hold goes on at once after its marker.
    const captureRelease = join(root, "capture-release");
    const grepRelease = join(root, "grep-release");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace);
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ experimental: { workspace_capture: true } }));
    writeFileSync(join(workspace, "notes.txt"), "needle\n");
    writeFileSync(captureRelease, "");
    for (const args of [["init", "-q", "-b", "main"], ["add", "notes.txt"], ["commit", "-q", "-m", "first"]]) {
      execFileSync("git", ["-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", ...args], {
        cwd: workspace,
        env: { HOME: home, GIT_CONFIG_NOSYSTEM: "1", PATH: process.env.PATH ?? "/usr/bin:/bin" },
        stdio: "pipe",
      });
    }
    const activeGateway = startDynamicFakeGateway((body) =>
      body.includes("held-env-grep")
        ? fakeGatewayFinalText(HELD_ENV_REPLY)
        : fakeGatewayToolCall("held-env-grep", "grep_files", { pattern: "needle" })
    );
    gateway = activeGateway;

    tmux(
      [...TMUX_NO_CONFIG, "new-session", "-d", "-s", "fx-held-env-seed", "sleep 60"],
      {
        server: socketName,
        env: {
          ...process.env,
          FX_TEST_WORKSPACE_CAPTURE_START_HELD: captureHeld,
          FX_TEST_WORKSPACE_CAPTURE_START_RELEASE: captureRelease,
          FX_TEST_GREP_RELEASE: grepRelease,
        },
        stdio: "pipe",
      },
    );
    session = await TmuxSession.create({
      cwd: workspace,
      socketName,
      stderrPath,
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-held-env-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_GATEWAY_BASE_URL: activeGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: activeGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: activeGateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
      },
    });
    await session.waitForComposer();
    await session.sendText("Find the needle.");
    const replied = await session.waitForText(HELD_ENV_REPLY, HELD_ENV_WAIT_MS).then(() => true, () => false);
    // The saved start capture shows that the capture passed its hold point.
    await session.waitForPane(() => savedCapturePhases(home).includes("start"), HELD_ENV_WAIT_MS);
    expect(savedCapturePhases(home)).toContain("start");

    expect({ replied, captureHeld: existsSync(captureHeld) }).toEqual({ replied: true, captureHeld: false });
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  } finally {
    try {
      await stopSessionsAndServer(socketName, session);
    } finally {
      try {
        gateway?.stop();
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    }
  }
}, HELD_ENV_TEST_TIMEOUT_MS);

tmuxFxTest("a shell's FX_SYNC_UPDATES never turns off a test fx's synchronized updates", async () => {
  const socketName = `fx-sync-env-${process.pid}-${Date.now().toString(36)}`;
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tmux-sync-env-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const tape = join(root, "fx.fxtape");
  const original = process.env.FX_SYNC_UPDATES;
  let session: TmuxSession | undefined;
  try {
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace);
    process.env.FX_SYNC_UPDATES = "0";
    // TmuxSession starts a server through fxChildEnv, which drops the name,
    // so the test starts its server first, from this shell's environment, as
    // a developer's long-lived server holds it. Then only the pane's own
    // `-u FX_SYNC_UPDATES` keeps it from fx.
    tmux(
      [...TMUX_NO_CONFIG, "new-session", "-d", "-s", "fx-sync-env-seed", "sleep 60"],
      { server: socketName, env: { ...process.env }, stdio: "pipe" },
    );
    expect(tmux(["show-environment", "-g", "FX_SYNC_UPDATES"], { server: socketName, stdio: "pipe" }).toString().trim())
      .toBe("FX_SYNC_UPDATES=0");
    session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: workspace,
      socketName,
      env: { HOME: home, FX_RECORD: tape, FX_AUTO_UPGRADE: "0" },
    });
    await session.waitForComposer(15_000);
    await session.kill();
    const written = Buffer.concat(
      readTapeFrames(tape, { ignoreTruncatedTail: true })
        .filter((frame) => frame.kind === 1)
        .map((frame) => frame.payload),
    );
    expect(written.includes(Buffer.from("\x1b[?2026h")), "fx wrote no synchronized update").toBe(true);
    // A process the harness spawns itself drops it too.
    expect(fxChildEnv({}).FX_SYNC_UPDATES).toBeUndefined();
  } finally {
    try {
      await stopSessionsAndServer(socketName, session);
    } finally {
      if (original === undefined) delete process.env.FX_SYNC_UPDATES;
      else process.env.FX_SYNC_UPDATES = original;
      rmSync(root, { recursive: true, force: true });
    }
  }
});

tmuxTest("pane environment does not poison a shared tmux server", async () => {
  const socketName = `fx-pe-${process.pid}-${Date.now().toString(36)}`;
  const root = mkdtempSync(join(tmpdir(), "fx-tmux-pane-env-isolation-"));
  const seededHome = join(root, "seeded-home");
  const probePath = join(root, "probe.mjs");
  const firstResultPath = join(root, "first.json");
  const secondResultPath = join(root, "second.json");
  const originalRecord = process.env.FX_RECORD;
  let first: TmuxSession | undefined;
  let second: TmuxSession | undefined;

  try {
    delete process.env.FX_RECORD;
    writeFileSync(
      probePath,
      `await Bun.write(process.argv[2], JSON.stringify({\n` +
        `  HOME: process.env.HOME ?? null,\n` +
        `  FX_RECORD: process.env.FX_RECORD ?? null,\n` +
        `}));\nawait Bun.sleep(5_000);\n`,
    );

    first = await TmuxSession.create({
      cmd: `${process.execPath} ${probePath} ${firstResultPath}`,
      socketName,
      startupWaitMs: 100,
      env: {
        HOME: seededHome,
        FX_RECORD: "stale-record-path",
      },
    });
    second = await TmuxSession.create({
      cmd: `${process.execPath} ${probePath} ${secondResultPath}`,
      socketName,
      startupWaitMs: 100,
    });

    const resultDeadline = Date.now() + 5_000;
    while (
      (!existsSync(firstResultPath) || !existsSync(secondResultPath)) &&
      Date.now() < resultDeadline
    ) {
      await Bun.sleep(25);
    }
    expect(existsSync(firstResultPath)).toBe(true);
    expect(existsSync(secondResultPath)).toBe(true);
    expect(JSON.parse(readFileSync(firstResultPath, "utf8"))).toEqual({
      HOME: seededHome,
      FX_RECORD: "stale-record-path",
    });
    expect(JSON.parse(readFileSync(secondResultPath, "utf8"))).toEqual({
      HOME: process.env.HOME ?? null,
      FX_RECORD: null,
    });
  } finally {
    try {
      await stopSessionsAndServer(socketName, second, first);
    } finally {
      if (originalRecord === undefined) delete process.env.FX_RECORD;
      else process.env.FX_RECORD = originalRecord;
      rmSync(root, { recursive: true, force: true });
    }
  }
});

test("waitForReplyAndTurnEnd without a timeout waits as long as waitForText does", async () => {
  const timeouts: Array<number | undefined> = [];
  const stub = { waitForPane: async (_predicate: (pane: string) => boolean, timeoutMs?: number) => {
    timeouts.push(timeoutMs);
    return "";
  } };
  await TmuxSession.prototype.waitForReplyAndTurnEnd.call(stub as unknown as TmuxSession, "REPLY");
  await TmuxSession.prototype.waitForText.call(stub as unknown as TmuxSession, "REPLY");
  expect(timeouts[0]).toBeDefined();
  expect(timeouts[0]).toBe(timeouts[1]);
});

tmuxTest("waitForReplyAndTurnEnd waits for the turn's end, not only the reply's text", async () => {
  const root = mkdtempSync(join(tmpdir(), "fx-tmux-reply-turn-end-"));
  const releasePath = join(root, "release");
  const scriptPath = join(root, "pane.sh");
  let session: TmuxSession | undefined;
  try {
    writeFileSync(scriptPath, [
      "printf 'REPLY_TEXT_DONE\\nGenerating (1s)\\n'",
      `while [ ! -e '${releasePath}' ]; do sleep 0.05; done`,
      "clear",
      "printf 'REPLY_TEXT_DONE\\n'",
      "sleep 60",
      "",
    ].join("\n"));
    session = await TmuxSession.create({ cmd: `/bin/sh ${scriptPath}`, startupWaitMs: 0 });
    await session.waitForPane(
      (pane) => pane.includes("REPLY_TEXT_DONE") && pane.includes("Generating ("),
      10_000,
    );
    // The pane now shows the text and a live turn until the release file exists. A second
    // capture means the helper's first check of that pane did not return, while a helper that
    // checked only the text would return at the first one.
    const capture = session.capturePane.bind(session);
    let captures = 0;
    let secondCapture!: () => void;
    const sawSecondCapture = new Promise<void>((resolve) => { secondCapture = resolve; });
    session.capturePane = async (...args: Parameters<TmuxSession["capturePane"]>) => {
      const pane = await capture(...args);
      captures += 1;
      if (captures === 2) secondCapture();
      return pane;
    };
    let settledPane: string | undefined;
    const settled = session.waitForReplyAndTurnEnd("REPLY_TEXT_DONE", 10_000).then((pane) => {
      settledPane = pane;
    });
    await Promise.race([sawSecondCapture, settled]);
    expect(settledPane).toBeUndefined();

    writeFileSync(releasePath, "");
    await settled;
    expect(settledPane).toContain("REPLY_TEXT_DONE");
    expect(settledPane).not.toContain("Generating (");
  } finally {
    try {
      await session?.kill();
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }
});

tmuxTest("minimum history lines survive a fresh tmux server restart", async () => {
  const socketName = `fx-history-limit-${process.pid}-${Date.now()}`;
  let first: TmuxSession | undefined;
  let session: TmuxSession | undefined;
  try {
    first = await TmuxSession.create({
      cmd: "sleep 60",
      minimumHistoryLines: 100_000,
      socketName,
      startupWaitMs: 0,
    });
    expect(first.historyLimit()).toBe(100_000);
    await first.kill();
    first = undefined;

    session = await TmuxSession.create({
      cmd: "sleep 60",
      minimumHistoryLines: 100_000,
      socketName,
      startupWaitMs: 0,
    });
    expect(session.historyLimit()).toBe(100_000);
  } finally {
    await stopSessionsAndServer(socketName, session, first);
  }
});

tmuxTest("a tmux server the harness starts ignores the developer's tmux config", async () => {
  const socketName = `fx-no-config-${process.pid}-${Date.now().toString(36)}`;
  const referenceSocket = `${socketName}-ref`;
  const home = mkdtempSync(join(tmpdir(), "fx-tmux-hostile-home-"));
  const hostileConfig = "set -g base-index 1\nset -g pane-base-index 1\nset -g remain-on-exit-format 'HOSTILE'\n";
  const savedHome = process.env.HOME;
  const savedConfigHome = process.env.XDG_CONFIG_HOME;
  const serverState = (socket: string, sessionName: string) => {
    const onServer = (...args: string[]) => tmux(args, { encoding: "utf8", server: socket }).trim();
    return {
      indexes: onServer("display-message", "-p", "-t", sessionName, "#{window_index}.#{pane_index}"),
      deadPaneFormat: onServer("show-options", "-gv", "remain-on-exit-format"),
    };
  };
  let session: TmuxSession | undefined;
  try {
    writeFileSync(join(home, ".tmux.conf"), hostileConfig);
    mkdirSync(join(home, ".config", "tmux"), { recursive: true });
    writeFileSync(join(home, ".config", "tmux", "tmux.conf"), hostileConfig);
    process.env.HOME = home;
    process.env.XDG_CONFIG_HOME = join(home, ".config");
    try {
      session = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });
    } finally {
      if (savedHome === undefined) delete process.env.HOME;
      else process.env.HOME = savedHome;
      if (savedConfigHome === undefined) delete process.env.XDG_CONFIG_HOME;
      else process.env.XDG_CONFIG_HOME = savedConfigHome;
    }
    // tmux's defaults, from a server that loads no config at all.
    tmux(["-f", "/dev/null", "new-session", "-d", "-s", "reference", "sleep 30"], { server: referenceSocket });
    expect(serverState(socketName, session.name)).toEqual(serverState(referenceSocket, "reference"));
  } finally {
    try {
      await stopSessionsAndServer(socketName, session);
    } finally {
      try {
        tmux(["kill-server"], { stdio: "pipe", server: referenceSocket });
      } catch {}
      rmSync(home, { recursive: true, force: true });
    }
  }
});

tmuxTest("tmux launch drops an inherited FX_HOME unless the test passes one", async () => {
  const socketName = `fx-fx-home-${process.pid}-${Date.now()}`;
  const root = mkdtempSync(join(tmpdir(), "fx-tmux-fx-home-"));
  const previous = process.env.FX_HOME;
  const sessions: TmuxSession[] = [];
  const paneFxHome = async (name: string, env: Record<string, string>) => {
    const probePath = join(root, `${name}.mjs`);
    const resultPath = join(root, `${name}.json`);
    writeFileSync(
      probePath,
      `await Bun.write(${JSON.stringify(resultPath)}, JSON.stringify({ FX_HOME: process.env.FX_HOME ?? null }));\n` +
        "await Bun.sleep(5_000);\n",
    );
    sessions.push(await TmuxSession.create({
      cmd: `${process.execPath} ${probePath}`,
      startupWaitMs: 200,
      socketName,
      env,
    }));
    const deadline = Date.now() + 5_000;
    while (!existsSync(resultPath) && Date.now() < deadline) {
      await Bun.sleep(25);
    }
    expect(existsSync(resultPath)).toBe(true);
    return JSON.parse(readFileSync(resultPath, "utf8")).FX_HOME;
  };

  try {
    process.env.FX_HOME = join(root, "developer-profile");
    // TmuxSession starts a server through fxChildEnv, which drops FX_HOME,
    // so the test starts its server first, from this shell's environment, as
    // a developer's long-lived server holds it. Then only the pane's own
    // `-u FX_HOME` keeps it from the pane.
    tmux(
      [...TMUX_NO_CONFIG, "new-session", "-d", "-s", "fx-home-seed", "sleep 60"],
      { server: socketName, env: { ...process.env }, stdio: "pipe" },
    );
    expect(tmux(["show-environment", "-g", "FX_HOME"], { server: socketName, stdio: "pipe" }).toString().trim())
      .toBe(`FX_HOME=${process.env.FX_HOME}`);
    expect(await paneFxHome("inherited", {})).toBeNull();

    const explicit = join(root, "test-profile");
    expect(await paneFxHome("explicit", { FX_HOME: explicit })).toBe(explicit);
  } finally {
    try {
      await stopSessionsAndServer(socketName, ...sessions);
    } finally {
      if (previous === undefined) delete process.env.FX_HOME;
      else process.env.FX_HOME = previous;
      rmSync(root, { recursive: true, force: true });
    }
  }
});

test("fxChildEnv drops every name on the unset list and keeps the caller's own", () => {
  const inherited: Record<string, string> = { PATH: "/usr/bin" };
  for (const key of DEFAULT_UNSET_ENV_KEYS) inherited[key] = `stale-${key.toLowerCase()}`;
  // The names alone: toEqual also compares the symbol key that marks fxChildEnv's output.
  const names = (env: Record<string, string | undefined>) => Object.fromEntries(Object.entries(env));

  // Every child is muted, unless the test sets FX_SOUND itself.
  expect(names(fxChildEnv({}, { inherited }))).toEqual({ PATH: "/usr/bin", FX_SOUND: "0" });
  expect(names(fxChildEnv({ HOME: "/Users/example", FX_HOME: "/Users/example/profile", NO_COLOR: undefined }, { inherited }))).toEqual({
    PATH: "/usr/bin",
    FX_SOUND: "0",
    HOME: "/Users/example",
    FX_HOME: "/Users/example/profile",
    NO_COLOR: undefined,
  });
  expect(names(fxChildEnv({}, { inherited, keepCredentials: true }))).toEqual({
    PATH: "/usr/bin",
    FX_SOUND: "0",
    AI_GATEWAY_API_KEY: "stale-ai_gateway_api_key",
    VERCEL_OIDC_TOKEN: "stale-vercel_oidc_token",
    VERCEL_TOKEN: "stale-vercel_token",
  });
  expect(DEFAULT_UNSET_ENV_KEYS).toContain("FX_TEST_RECOVERY_RETRY_BUDGET_MS");
  expect(fxChildEnv({ FX_TEST_RECOVERY_RETRY_BUDGET_MS: "1500" }, { inherited }).FX_TEST_RECOVERY_RETRY_BUDGET_MS).toBe("1500");
  // A developer's routing and reviewer model stay out of a test's fx.
  expect(DEFAULT_UNSET_ENV_KEYS).toEqual(expect.arrayContaining(["FX_PROVIDER_ORDER", "FX_PROVIDER_STRICT", "FX_REVIEW_MODEL"]));
  // SSH session variables stay out unless a test sets them on purpose.
  expect(DEFAULT_UNSET_ENV_KEYS).toEqual(expect.arrayContaining(["SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY"]));
  expect(
    fxChildEnv({ SSH_CONNECTION: "203.0.113.7 52144 198.51.100.9 22" }, { inherited }).SSH_CONNECTION,
  ).toBe("203.0.113.7 52144 198.51.100.9 22");
  expect(inherited.FX_TEST_SHELL_YIELD_HELD).toBe("stale-fx_test_shell_yield_held");
});

test("buildEvalProcessEnv drops inherited test switches while keeping credentials and explicit overrides", () => {
  const prevFxHome = process.env.FX_HOME;
  const prevBudget = process.env.FX_TEST_RECOVERY_RETRY_BUDGET_MS;
  const prevQuiet = process.env.FX_TEST_SHELL_QUIET_NOTICE_MS;
  const prevKey = process.env.AI_GATEWAY_API_KEY;
  process.env.FX_HOME = "/Users/example/profile";
  process.env.FX_TEST_RECOVERY_RETRY_BUDGET_MS = "100";
  process.env.FX_TEST_SHELL_QUIET_NOTICE_MS = "250";
  process.env.AI_GATEWAY_API_KEY = "eval-credential-sentinel";

  try {
    const env = buildEvalProcessEnv("/tmp/fx-eval-home-test", "selected/model");

    expect(env).not.toHaveProperty("FX_HOME");
    expect(env).not.toHaveProperty("FX_TEST_RECOVERY_RETRY_BUDGET_MS");
    expect(env).not.toHaveProperty("FX_TEST_SHELL_QUIET_NOTICE_MS");
    expect(env.AI_GATEWAY_API_KEY).toBe("eval-credential-sentinel");
    expect(env.HOME).toBe("/tmp/fx-eval-home-test");
    expect(env.FX_MODEL).toBe("selected/model");

    const explicit = buildEvalProcessEnv("/tmp/fx-eval-home-test", "selected/model", {
      FX_TEST_RECOVERY_RETRY_BUDGET_MS: "1500",
    });
    expect(explicit.FX_TEST_RECOVERY_RETRY_BUDGET_MS).toBe("1500");
  } finally {
    if (prevFxHome === undefined) delete process.env.FX_HOME;
    else process.env.FX_HOME = prevFxHome;
    if (prevBudget === undefined) delete process.env.FX_TEST_RECOVERY_RETRY_BUDGET_MS;
    else process.env.FX_TEST_RECOVERY_RETRY_BUDGET_MS = prevBudget;
    if (prevQuiet === undefined) delete process.env.FX_TEST_SHELL_QUIET_NOTICE_MS;
    else process.env.FX_TEST_SHELL_QUIET_NOTICE_MS = prevQuiet;
    if (prevKey === undefined) delete process.env.AI_GATEWAY_API_KEY;
    else process.env.AI_GATEWAY_API_KEY = prevKey;
  }
});

test("liveVercelChildEnv strips ambient fx test switches while keeping VERCEL_TOKEN and FX_SOUND=0", () => {
  const previous = {
    FX_HOME: process.env.FX_HOME,
    FX_RECORD: process.env.FX_RECORD,
    FX_DEBUG_RECORD: process.env.FX_DEBUG_RECORD,
    FX_TEST_FAIL_ON_DURABLE_MUTATION: process.env.FX_TEST_FAIL_ON_DURABLE_MUTATION,
    FX_TEST_VERCEL_API_URL: process.env.FX_TEST_VERCEL_API_URL,
  };
  process.env.FX_HOME = "/Users/example/profile";
  process.env.FX_RECORD = "/tmp/ambient.fxtape";
  process.env.FX_DEBUG_RECORD = "1";
  process.env.FX_TEST_FAIL_ON_DURABLE_MUTATION = "1";
  process.env.FX_TEST_VERCEL_API_URL = "http://127.0.0.1:9999";

  try {
    const childEnv = liveVercelChildEnv("vca_test_token");
    expect(childEnv).not.toHaveProperty("FX_HOME");
    expect(childEnv).not.toHaveProperty("FX_RECORD");
    expect(childEnv).not.toHaveProperty("FX_DEBUG_RECORD");
    expect(childEnv).not.toHaveProperty("FX_TEST_FAIL_ON_DURABLE_MUTATION");
    expect(childEnv).not.toHaveProperty("FX_TEST_VERCEL_API_URL");
    expect(childEnv.VERCEL_TOKEN).toBe("vca_test_token");
    expect(childEnv.FX_SOUND).toBe("0");

    const probeEnv = { ...childEnv, VERCEL_TOKEN: "vca_probe" };
    expect(probeEnv.VERCEL_TOKEN).toBe("vca_probe");
    expect(probeEnv.FX_SOUND).toBe("0");
    expect(probeEnv).not.toHaveProperty("FX_HOME");
  } finally {
    for (const [key, value] of Object.entries(previous)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
});

test("runFx takes the process snapshot after a timeout or a signal", () => {
  expect(needsProcessSnapshot({ code: 0, signal: null, timedOut: false })).toBe(false);
  expect(needsProcessSnapshot({ code: 2, signal: null, timedOut: false })).toBe(false);
  expect(needsProcessSnapshot({ code: 0, signal: null, timedOut: true })).toBe(true);
  expect(needsProcessSnapshot({ code: null, signal: "SIGTERM", timedOut: false })).toBe(true);
});

test("runFx takes the process snapshot on a plain failure when asked", () => {
  expect(needsProcessSnapshot({ code: 2, signal: null, timedOut: false }, true)).toBe(true);
  expect(needsProcessSnapshot({ code: 0, signal: null, timedOut: false }, true)).toBe(false);
});

test.skipIf(!existsSync(FX_BIN))(
  "runFx passes FX_HOME to fx only when the test sets it",
  async () => {
    const previous = process.env.FX_HOME;
    let home: string | undefined;
    let fxHome: string | undefined;
    let bodyFailed = false;

    try {
      home = createIsolatedTestHome();
      fxHome = createIsolatedTestHome();
      writeFileSync(join(fxHome, "settings.json"), '{"update_channel":"dev"}\n');
      process.env.FX_HOME = fxHome;
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_SOUND: "0",
      };

      const inherited = await runFx(["status", "--json"], { env });
      expect(inherited.code).toBe(0);
      expect(JSON.parse(inherited.stdout).update_channel).toBe("stable");

      const passed = await runFx(["status", "--json"], { env: { ...env, FX_HOME: fxHome } });
      expect(passed.code).toBe(0);
      expect(JSON.parse(passed.stdout).update_channel).toBe("dev");
    } catch (err) {
      bodyFailed = true;
      throw err;
    } finally {
      runTeardownSync(
        [
          [
            "restore FX_HOME",
            () => {
              if (previous === undefined) delete process.env.FX_HOME;
              else process.env.FX_HOME = previous;
            },
          ],
          ["cleanup fxHome", () => { if (fxHome) cleanupIsolatedTestHome(fxHome); }],
          ["cleanup home", () => { if (home) cleanupIsolatedTestHome(home); }],
        ],
        bodyFailed,
      );
    }
  },
);

test("turnSettled is false for every live turn row and true once settled or on post-turn rows", () => {
  const unsettledPanes = [
    "• Running (0s) (↑6 ↓5)\n\n┃",
    "  Running (0s) (↑6 ↓5)\n\n┃",
    "• Generating (12s) (↑50k ↓1.2k)\n\n┃",
    "  Generating (0s)\n\n┃",
    "Generating (1s)\n\n┃",
    "• Working\n\n┃",
    "  Working\n\n┃",
    "• Working (3s)\n\n┃",
    "  Working (1m5s) (↑10 ↓20)\n\n┃",
    "• Thinking\n\n┃",
    "  Thinking\n\n┃",
    "• Thinking (3s)\n\n┃",
    "  Thinking (10m15s) (↑10 ↓20)\n\n┃",
    "• Compacting 66% (12s)\n\n┃",
    "  Compacting 0% (0s)\n\n┃",
    "• Stopping compaction (2s)\n\n┃",
    "  Stopping compaction (2s)\n\n┃",
    "• Gateway error · retrying (try 2) · 3s\n\n┃",
    "  Gateway error · retrying (try 2) · 3s\n\n┃",
    "• Gateway error · retrying (try 4) · 1m 20s\n\n┃",
    "⚠ Connection lost · in 4s (try 2) · 3s\n\n┃",
    "• Connecting (0s) · try 2\n\n┃",
    "• Sending (1s) · try 2\n\n┃",
    "• Waiting for reply (0s) · try 2\n\n┃",
    "  Waiting for reply (0s) · try 2\n\n┃",
    "• Working (0s)\n\n┃",
    "  Working (12s)\n\n┃",
    "• Working (1m5s)\n\n┃",
  ];
  for (const pane of unsettledPanes) {
    expect({ pane, settled: turnSettled(pane) }).toEqual({ pane, settled: false });
  }

  const settledPanes = [
    "● Ran ./command-output-controls.sh ✓\n\n  CONTROL_OUTPUT_DONE\n\n  Ran 1 command · 0s (↑6 ↓5)\n\n┃",
    "  Ran 1 command · 0s (↑6 ↓5)\n\n┃",
    "  ANSWER\n\n  (↑6 ↓5)\n\n┃",
    "• Waiting on 2 subagents (5s) · ctrl+x to view\n\n┃",
    "• Waiting on 3 subagents (12s) · ↓ to view\n\n┃",
    "  Waiting on 1 subagent (2s) · ↓ to view\n\n┃",
    "● Running sleep 5\n\n  STARTED\n\n┃",
    "⚠ Provider unavailable · stopped after 3 attempts\n\n┃",
    "  Thinking about Running a test.\n\n┃",
    "  Starting the server takes a moment.\n\n┃",
    "  Working on the parser takes a moment.\n\n┃",
  ];
  for (const pane of settledPanes) {
    expect(turnSettled(pane)).toBe(true);
  }
});

// JS copy of `fitStatusLabel` (`src/ui/footer/render_input.zig`) and of
// `wrappedStaticActivityLabel` and `StaticLabelRows` (`src/ui/transcript/shimmer_runtime.zig`)
// in a band of `max_static_status_activity_rows` rows, so narrow-pane wrap tests match real
// panes. It matches them only for plain labels: each UTF-16 unit takes one column, and the
// label holds no escape sequence, tab, line break, zero-width mark, or wide character.
function wrapCut(text: string, maxWidth: number): string {
  if (text.length <= maxWidth) return text;
  const prefix = text.slice(0, maxWidth);
  // A word that ends right at the width keeps its line, without the spaces after it.
  if (text[maxWidth] === " ") {
    const kept = prefix.replace(/[ \t]+$/, "");
    return kept.length > 0 ? kept : prefix;
  }
  const lastSpace = Math.max(prefix.lastIndexOf(" "), prefix.lastIndexOf("\t"));
  if (lastSpace > 0) {
    const cut = text.slice(0, lastSpace);
    const kept = cut.replace(/[ \t]+$/, "");
    return kept.length > 0 ? kept : cut;
  }
  return prefix;
}

function omissionMarker(cols: number): string {
  return cols >= 3 ? "..." : ".".repeat(cols);
}

function wrapPlainStaticLabel(label: string, cols: number, maxRows: number, keepsEnd: boolean): string {
  if (label.length <= cols) return label;
  if (cols === 0) return "";
  // The status mark and the indent under it hang only while they leave a column for the text.
  const prefix = label.length > 1 && label[1] === " " && cols >= 3 ? label.slice(0, 2) : "";
  const indentWidth = Math.max(prefix.length, 1);
  const indent = indentWidth < cols ? " ".repeat(indentWidth) : "";
  let remaining = label.slice(prefix.length);
  const lines: string[] = [];
  while (remaining.length > 0 && lines.length < maxRows) {
    const lead = lines.length === 0 ? prefix : indent;
    const available = cols - lead.length;
    const chunk = wrapCut(remaining, available);
    const after = remaining.slice(chunk.length).replace(/^[ \t]+/, "");
    // The last row cuts only when more text follows it, not only the spaces it breaks at.
    if (after.length > 0 && lines.length + 1 === maxRows) {
      const marker = omissionMarker(available);
      const contentWidth = available - marker.length;
      const kept = keepsEnd ? marker + remaining.slice(remaining.length - contentWidth) : wrapCut(remaining, contentWidth) + marker;
      lines.push(lead + kept);
      break;
    }
    lines.push(lead + chunk);
    remaining = after;
  }
  return lines.join("\n");
}

function wrapStaticActivityRow(
  label: string,
  cols: number,
  options: { shortLabel?: string; preserveTrailingContext?: boolean; blinkOff?: boolean } = {},
): string {
  const chosen = options.shortLabel && cols > 0 && label.length > cols ? options.shortLabel : label;
  const rendered = wrapPlainStaticLabel(chosen, cols, 3, options.preserveTrailingContext ?? false);
  if (options.blinkOff && rendered.startsWith("•")) {
    return ` ${rendered.slice(1)}`;
  }
  return rendered;
}

test("wrapStaticActivityRow wraps a plain label as wrappedStaticActivityLabel does", () => {
  for (const preserveTrailingContext of [false, true]) {
    // Wider than 3 rows only by its spaces, so its last row draws whole. The Zig test
    // "a static status label wider than its rows only by the spaces at its end draws whole"
    // checks the same label.
    expect(wrapStaticActivityRow("⚠ aaaa bbbbb ccccc  ", 7, { preserveTrailingContext })).toBe(
      "⚠ aaaa\n  bbbbb\n  ccccc",
    );
    // Narrow rows hang no status mark, and at 1 column no indent.
    expect(wrapStaticActivityRow("• abcd", 2, { preserveTrailingContext })).toBe("•\n a\n .");
    expect(wrapStaticActivityRow("• abcd", 1, { preserveTrailingContext })).toBe("•\na\n.");
    // The marker fits the columns after the indent, not the whole row.
    expect(wrapStaticActivityRow("⚠ Error ", 3, { preserveTrailingContext })).toBe("⚠ E\n  r\n  .");
  }
});

test("turnSettled is false for every recovery.zig live row across blink forms and narrow wraps", () => {
  const reasons = [
    "Offline",
    "Connection lost",
    "Unreadable reply",
    "Gateway error",
    "Gateway refused the login",
    "Rate limited",
    "Conversation too long",
    "Retrying",
  ];
  const clocks = ["1s", "1m 12s", "1h 02m"];

  const warningRows: Array<{ name: string; label: string; shortLabel?: string }> = [
    { name: "waiting Offline", label: "⚠ Offline · in 12s (try 2)" },
    ...reasons.flatMap((reason) =>
      clocks.map((clock) => ({
        name: `waiting ${reason} (${clock})`,
        label: `⚠ ${reason} · in ${clock} (try 3)`,
      }))
    ),
    {
      name: "signInStatus polling",
      label: "⚠ Sign-in expired · waiting 12s · trying again",
      shortLabel: "⚠ Sign-in expired · waiting 12s",
    },
    {
      name: "signInStatus waiting",
      label: "⚠ Sign-in expired · waiting 1m 12s · next try in 4s",
      shortLabel: "⚠ Sign-in expired · waiting 1m 12s",
    },
  ];

  const retryingRows: Array<{ name: string; label: string }> = [
    { name: "retrying compacting", label: "• Conversation too long · compacting, then retrying" },
    { name: "retrying resuming", label: "• Resuming the interrupted request (try 2)" },
    { name: "retrying after_sign_in", label: "• Signed in · retrying (try 2)" },
    { name: "retrying after_user", label: "• Retrying (try 2)" },
    { name: "retrying after_content_filter", label: "• Blocked by the content filter · retrying (1/3)" },
    { name: "retrying server no_fast", label: "• Gateway error · retrying without Fast (try 2)" },
    ...reasons.map((reason) => ({
      name: `retrying ${reason}`,
      label: `• ${reason} · retrying (try 2)`,
    })),
    ...["Connecting", "Sending", "Waiting for reply"].flatMap((stage) =>
      ["0s", ...clocks].map((clock) => ({
        name: `retrying stage ${stage} (${clock})`,
        label: `• ${stage} (${clock}) · try 2`,
      }))
    ),
  ];

  const failures: Array<{ name: string; cols: number; blinkOff: boolean; rendered: string }> = [];

  for (const row of warningRows) {
    for (const cols of [80, 40, 32]) {
      const rendered = wrapStaticActivityRow(row.label, cols, {
        shortLabel: row.shortLabel,
        preserveTrailingContext: true,
      });
      if (turnSettled(`${rendered}\n\n┃`)) {
        failures.push({ name: row.name, cols, blinkOff: false, rendered });
      }
    }
  }

  for (const row of retryingRows) {
    for (const cols of [80, 40, 32]) {
      for (const blinkOff of [false, true]) {
        const rendered = wrapStaticActivityRow(row.label, cols, {
          preserveTrailingContext: true,
          blinkOff,
        });
        if (turnSettled(`${rendered}\n\n┃`)) {
          failures.push({ name: row.name, cols, blinkOff, rendered });
        }
      }
    }
  }

  expect(failures).toEqual([]);
});

test("turnSettled is true for recovery.zig stopped need-user and daily-limit rows across narrow wraps", () => {
  const stoppedRows: Array<{ name: string; label: string; shortLabel?: string }> = [
    { name: "dailyLimitStatus <60s", label: "⚠ Usage limit reached · resets in under a minute" },
    { name: "dailyLimitStatus h+min", label: "⚠ Usage limit reached · resets in 2 h 15 min", shortLabel: "⚠ Usage limit reached" },
    { name: "dailyLimitStatus d+h", label: "⚠ Usage limit reached · resets in 26 d 3 h" },
    { name: "dailyLimitStatus h", label: "⚠ Usage limit reached · resets in 2 h" },
    { name: "dailyLimitStatus min", label: "⚠ Usage limit reached · resets in 15 min" },
    { name: "dailyLimitStatus bare", label: "⚠ Usage limit reached" },
    { name: "needStatus sign_in", label: "⚠ Sign-in expired" },
    { name: "needStatus quota", label: "⚠ Out of credits" },
    {
      name: "needStatus content_filter",
      label: "⚠ Blocked by the content filter · press Esc and rephrase",
      shortLabel: "⚠ Blocked by content filter · Esc, then rephrase",
    },
    { name: "needStatus rejected", label: "⚠ The provider rejected this request · press Esc" },
    {
      name: "needStatus too_long",
      label: "⚠ Still too long after compacting · press Esc and shorten your message",
      shortLabel: "⚠ Still too long · Esc, then shorten it",
    },
  ];

  const unexpectedUnsettled: Array<{ name: string; cols: number; rendered: string }> = [];
  for (const row of stoppedRows) {
    for (const cols of [80, 40, 32]) {
      const rendered = wrapStaticActivityRow(row.label, cols, {
        shortLabel: row.shortLabel,
        preserveTrailingContext: true,
      });
      if (!turnSettled(`${rendered}\n\n┃`)) {
        unexpectedUnsettled.push({ name: row.name, cols, rendered });
      }
    }
  }
  expect(unexpectedUnsettled).toEqual([]);
});

test("turnSettled still settles on non-live terminal failure and finished recovery notices", () => {
  const nonLiveTexts = [
    "⚠ Network interrupted · stopped after 1 attempt\n\n┃",
    "⚠ Network interrupted · OS error, see /trace · stopped after 3 attempts\n\n┃",
    "⚠ Connection lost · stopped after 3 attempts\n\n┃",
    "⚠ Connection lost · stream closed · stopped after 2 attempts\n\n┃",
    "⚠ Response ended early · stopped after 3 attempts\n\n┃",
    "⚠ Response ended early · stream interrupted · stopped after 1 attempt\n\n┃",
    "⚠ Gateway stream timed out · stopped after 2 attempts\n\n┃",
    "⚠ Provider unavailable · stopped after 3 attempts\n\n┃",
    "⚠ Provider unavailable · HTTP 503 · no_available_providers: No providers are currently available · stopped after 4 attempts\n\n┃",
    "⚠ Rate limited · stopped after 2 attempts\n\n┃",
    "⚠ Rate limited · HTTP 429 · stopped after 3 attempts\n\n┃",
    "⚠ Authentication expired · stopped after 1 attempt\n\n┃",
    "⚠ Provider request limit reached · stopped after 1 attempt\n\n┃",
    "⚠ Saved compaction · stopped after 1 attempt\n\n┃",
    "⚠ blocked · content filter\n\n┃",
    "⚠ blocked · content_filter: filtered · content filter\n\n┃",
    "⚠ Response interrupted · partial output preserved\n\n┃",
    "⚠ Tool state needs review · context preserved\n\n┃",
    "⚠ Model response failed\n\n┃",
    "⚠ Model response recovery ended\n\n┃",
    "⚠ API access denied · HTTP 403 · Provider: wafer\n\n┃",
    "⚠ Gateway error · HTTP 502\n\n┃",
    "⚠ Your team has restricted access to this provider. Contact the owner of the account.\n\n┃",
    "✓ Recovered · resumed after provider retry\n\n┃",
    "  Blocked by the content filter. Change your request and send it again.\n\n┃",
    "  Connection lost while inspecting the logs.\n\n┃",
  ];
  const unexpectedUnsettled = nonLiveTexts.filter((pane) => !turnSettled(pane));
  expect(unexpectedUnsettled).toEqual([]);
});

test("parseCompleteJsonlLines ignores a half-written trailing JSONL line", () => {
  expect(parseCompleteJsonlLines("")).toEqual([]);
  expect(parseCompleteJsonlLines('{"seq":1,"kind":"meta"}\n{"seq":2,"kind":"it')).toEqual([
    { seq: 1, kind: "meta" },
  ]);
  expect(parseCompleteJsonlLines('{"seq":1,"kind":"meta"}\r\n{"seq":2,"kind":"item"}\r\n')).toEqual([
    { seq: 1, kind: "meta" },
    { seq: 2, kind: "item" },
  ]);
  expect(parseCompleteJsonlLines('{"seq":1,"kind":"meta"}\r\n{"seq":2,"kind":"it')).toEqual([
    { seq: 1, kind: "meta" },
  ]);
  expect(parseCompleteJsonlLines("\n\n\r\n")).toEqual([]);
  expect(parseCompleteJsonlLines<{ seq: number }>('{"seq":1}\r\n\r\n{"seq":2}\r\n')).toEqual([{ seq: 1 }, { seq: 2 }]);
  expect(parseCompleteJsonlLines('{"seq":1')).toEqual([]);
  expect(parseCompleteJsonlLines('\n{"seq":1,"kind":"meta"}\n\n{"seq":2,"kind":"item"}\n')).toEqual([
    { seq: 1, kind: "meta" },
    { seq: 2, kind: "item" },
  ]);
});

test("firstCompleteJsonlLine reads line 1 only once it is complete", () => {
  expect(firstCompleteJsonlLine("")).toBeNull();
  expect(firstCompleteJsonlLine('{"seq":1')).toBeNull();
  // A blank CRLF line 1 yields null even when a record follows: the helper reads
  // only line 1, and parseCompleteJsonlLines skips blank lines (today's rule).
  expect(firstCompleteJsonlLine<{ seq: number }>("\r\n{\"seq\":2}\n")).toBeNull();
  expect(firstCompleteJsonlLine<{ seq: number }>('{"seq":1}\n{"seq":2}\n')).toEqual({ seq: 1 });
  expect(firstCompleteJsonlLine<{ seq: number }>('{"seq":1}\n{"seq')).toEqual({ seq: 1 });
  expect(() => firstCompleteJsonlLine('{"seq":\n')).toThrow();
});

test("parseEndedJsonlLines reads 3 complete lines as 3, and an empty text as none", () => {
  expect(parseEndedJsonlLines<{ seq: number }>('{"seq":1}\n{"seq":2}\n{"seq":3}\n').map((line) => line.seq)).toEqual([1, 2, 3]);
  expect(parseEndedJsonlLines("")).toEqual([]);
});

test("parseEndedJsonlLines throws on a torn last line and names its text", () => {
  expect(() => parseEndedJsonlLines('{"seq":1}\n{"seq":2}\n{"seq":3}\n{"seq":4,"ki')).toThrow(JSON.stringify('{"seq":4,"ki'));
});

test("parseEndedJsonlLines throws on a damaged complete line", () => {
  expect(() => parseEndedJsonlLines('{"seq":1}\n{"seq":\n')).toThrow();
});

test("parseEndedJsonlLines throws on a blank line inside the log", () => {
  expect(() => parseEndedJsonlLines('{"seq":1}\n\n{"seq":2}\n')).toThrow(/^blank line in a log fx ended: line 2$/);
  expect(() => parseEndedJsonlLines('{"seq":1}\n\r\n{"seq":2}\n')).toThrow(/^blank line in a log fx ended: line 2$/);
  expect(() => parseEndedJsonlLines('{"seq":1}\n   \n{"seq":2}\n')).toThrow(/^blank line in a log fx ended: line 2$/);
  // The first and the last line before the final newline are checked too.
  expect(() => parseEndedJsonlLines('\n{"seq":1}\n')).toThrow(/^blank line in a log fx ended: line 1$/);
  expect(() => parseEndedJsonlLines('{"seq":1}\n\n')).toThrow(/^blank line in a log fx ended: line 2$/);
  expect(() => parseEndedJsonlLines("\n")).toThrow(/^blank line in a log fx ended: line 1$/);
  expect(parseEndedJsonlLines<{ seq: number }>('{"seq":1}\r\n{"seq":2}\r\n')).toEqual([{ seq: 1 }, { seq: 2 }]);
});

test("endedJsonlLineTexts gives each line of an ended log as text without its newline, and throws as parseEndedJsonlLines does", () => {
  expect(endedJsonlLineTexts('{"seq":1}\n{"seq":2}\n')).toEqual(['{"seq":1}', '{"seq":2}']);
  expect(endedJsonlLineTexts("")).toEqual([]);
  expect(() => endedJsonlLineTexts('{"seq":1}\n{"se')).toThrow(/^torn last line in a log fx ended: /);
  expect(() => endedJsonlLineTexts('{"seq":1}\n\n{"seq":2}\n')).toThrow(/^blank line in a log fx ended: line 2$/);
});

test("endedLogLines reads a session's ended log strictly, and refuses a superseded turn as logLines does", () => {
  const home = mkdtempSync(join(tmpdir(), "fx-ended-log-lines-"));
  try {
    const logs: Record<string, string> = {
      "s-ended": '{"seq":1,"kind":"session_created"}\n{"seq":2,"kind":"set","key":"title"}\n',
      "s-torn": '{"seq":1,"kind":"session_created"}\n{"seq":2,"ki',
      "s-blank": '{"seq":1,"kind":"session_created"}\n\n{"seq":2,"kind":"set"}\n',
      "s-superseded": '{"seq":1,"kind":"session_created"}\n{"seq":2,"kind":"item","type":"superseded"}\n',
    };
    for (const [id, text] of Object.entries(logs)) {
      mkdirSync(sessionDir(home, id), { recursive: true });
      writeFileSync(join(sessionDir(home, id), "log.jsonl"), text);
    }
    expect(endedLogLines(home, "s-ended").map((line) => line.seq)).toEqual([1, 2]);
    expect(() => endedLogLines(home, "s-torn")).toThrow(/^torn last line in a log fx ended: /);
    expect(logLines(home, "s-torn").map((line) => line.seq)).toEqual([1]);
    expect(() => endedLogLines(home, "s-blank")).toThrow(/^blank line in a log fx ended: line 2$/);
    expect(() => endedLogLines(home, "s-superseded")).toThrow();
    expect(() => logLines(home, "s-superseded")).toThrow();
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("rootSessionIds lists only root sessions whose first complete line is in their log", () => {
  const home = mkdtempSync(join(tmpdir(), "fx-root-session-ids-"));
  try {
    const logs: Record<string, string> = {
      "s-root": '{"seq":1,"kind":"session_created","role":"root"}\n',
      "s-child": '{"seq":1,"kind":"session_created","role":"child"}\n',
      "s-empty": "",
      "s-half-written": '{"seq":1,"kind":"session_c',
      "s-leading-blank": '\n{"seq":1,"kind":"session_created","role":"root"}\n',
      "s-root-torn-tail": '{"seq":1,"kind":"session_created","role":"root"}\n{"seq":2,"kind":"it',
    };
    for (const [id, text] of Object.entries(logs)) {
      mkdirSync(join(storeRoot(home), id), { recursive: true });
      writeFileSync(join(storeRoot(home), id, "log.jsonl"), text);
    }
    expect(rootSessionIds(home).sort()).toEqual(["s-leading-blank", "s-root", "s-root-torn-tail"]);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("turnSettled keeps without_effort_updates and cause_text live rows unsettled across 200/80/60/40/32 cols and blink forms while settling terminal rows", () => {
  const widths = [200, 80, 60, 40, 32] as const;
  const clocks = ["1s", "1m 12s", "1h 02m"] as const;
  const causeText = "local did not send a first response within 500 ms; raise timeouts.first_response_ms";

  const liveFailures: Array<{ name: string; cols: number; blinkOff: boolean; rendered: string }> = [];
  for (const cols of widths) {
    for (const blinkOff of [false, true]) {
      const noEffort = wrapStaticActivityRow("• Retrying without the effort change", cols, {
        preserveTrailingContext: true,
        blinkOff,
      });
      if (turnSettled(`${noEffort}\n\n┃`)) {
        liveFailures.push({ name: "without_effort_updates", cols, blinkOff, rendered: noEffort });
      }

      const causeRetry = wrapStaticActivityRow(`• ${causeText} · retrying (try 1)`, cols, {
        preserveTrailingContext: true,
        blinkOff,
      });
      if (turnSettled(`${causeRetry}\n\n┃`)) {
        liveFailures.push({ name: "retrying cause_text", cols, blinkOff, rendered: causeRetry });
      }
    }

    for (const clock of clocks) {
      const causeWait = wrapStaticActivityRow(`⚠ ${causeText} · in ${clock} (try 2)`, cols, {
        preserveTrailingContext: true,
      });
      if (turnSettled(`${causeWait}\n\n┃`)) {
        liveFailures.push({ name: `waiting cause_text (${clock})`, cols, blinkOff: false, rendered: causeWait });
      }
    }
  }
  expect(liveFailures).toEqual([]);

  const terminalRows = [
    `⚠ ${causeText} for this connection in settings`,
    `⚠ Gateway stream timed out · ${causeText} for this connection in settings · stopped after 2 attempts`,
    `✗ Request failed: ${causeText} for this connection in settings`,
    "⚠ Provider unavailable · stopped after 3 attempts",
  ];
  const unexpectedUnsettled: Array<{ row: string; cols: number; rendered: string }> = [];
  for (const row of terminalRows) {
    for (const cols of widths) {
      const rendered = wrapStaticActivityRow(row, cols, { preserveTrailingContext: true });
      if (!turnSettled(`${rendered}\n\n┃`)) {
        unexpectedUnsettled.push({ row, cols, rendered });
      }
    }
  }
  expect(unexpectedUnsettled).toEqual([]);
});

test.skipIf(!tmuxAvailable())(
  "turnSettled stays false on a live first-response timeout row at 200 and 60 columns and settles once the turn ends",
  async () => {
    let calls = 0;
    const f = createConfiguredProviderFixture((body) => {
      calls += 1;
      return calls <= 3 ? neverAnswers() : completion(body.model, "FIRST_RESPONSE_RECOVERED");
    });
    let tui: TmuxSession | null = null;
    try {
      f.settings.providers.local.timeouts = { first_response_ms: 500 };
      f.save();
      tui = await TmuxSession.create({ cwd: f.workspace, env: f.env, width: 200, height: 30 });
      await tui.waitForComposer(15_000);
      await tui.sendText("hello");
      await tui.sendKeys("Enter");

      const widePane = await tui.waitForPane(
        (pane) => /⚠ local did not send a first response within 500 ms; raise timeouts\.first_response_ms · in \d+s \(try \d+\)/.test(pane),
        20_000,
      );
      expect(turnSettled(widePane)).toBe(false);

      await tui.resizeWindow(60, 30);
      const narrowPane = await tui.waitForPane(
        (pane) => /⚠ local did not send a first response within 500 ms; raise\s*\n\s*timeouts\.first_response_ms · in \d+s \(try \d+\)/.test(pane),
        20_000,
      );
      expect(turnSettled(narrowPane)).toBe(false);

      await tui.waitForReplyAndTurnEnd("FIRST_RESPONSE_RECOVERED", 30_000);
      const settledPane = await tui.capturePane();
      expect(turnSettled(settledPane)).toBe(true);
      expect(calls).toBe(4);
    } finally {
      try {
        await tui?.kill();
      } finally {
        f.close();
      }
    }
  },
  60_000,
);

test("turnSettled stays true when a finished reply quotes live waiting or retrying suffix text", () => {
  const c2Pane200 = [
    "𝒇x v0.0.18 · Run /help for commands",
    "",
    "┃ explain the status line",
    "",
    "  The status line said: local did not send a first response within 500 ms; raise timeouts.first_response_ms · retrying (try 2).",
    "",
    "  • local did not send a first response within 500 ms; raise timeouts.first_response_ms",
    "  • ollama did not send a first response within 120 s; raise timeouts.first_response_ms for this connection in settings",
    "",
    "  ────────────────────────────────────────────────────────────────────────────────────────────────────────────────",
    "  local did not send a first response within 500 ms; raise timeouts.first_response_ms · in 1s (try 2)",
    "",
    "  ────────────────────────────────────────────────────────────────────────────────────────────────────────────────",
    "",
    "  QUOTE_DONE",
    "",
    "  0s (↑6 ↓3)",
    "",
    "┃",
    "",
    "ask · local-model",
    "",
  ].join("\n");

  const c2Pane32 = [
    "  retrying (try 2).",
    "",
    "  • local did not send a first",
    "    response within 500 ms; raise",
    "    timeouts.first_response_ms",
    "  • ollama did not send a first",
    "    response within 120 s; raise",
    "    timeouts.first_response_ms",
    "    for this connection",
    "    in settings",
    "",
    "  ──────────────────────────────",
    "  local did not send a first res",
    "  ponse within 500 ms; raise tim",
    "  eouts.first_response_ms · in 1",
    "  s (try 2)",
    "",
    "  ──────────────────────────────",
    "",
    "  QUOTE_DONE",
    "",
    "  0s (↑6 ↓3)",
    "",
    "┃",
    "",
    "ask · local-model",
    "",
  ].join("\n");

  expect({
    wide: turnSettled(c2Pane200),
    narrow: turnSettled(c2Pane32),
  }).toEqual({
    wide: true,
    narrow: true,
  });
});

// Connection names are `[A-Za-z][A-Za-z0-9_-]*`, 1 to 64 bytes (src/core/config/configured_provider.zig).
const CAUSE_ROW_CONNECTION_NAMES = [1, 5, 9, 16, 17, 48, 57, 64].map((length) =>
  ("local-ollama_node" + "abcdefghij".repeat(5)).slice(0, length)
);
const CAUSE_ROW_BOUNDS = ["500 ms", "1234 ms", "120 s"] as const;
const CAUSE_ROW_WIDTHS = [200, 120, 80, 60, 40, 32] as const;
const STEERING_BANNERS = [
  "",
  "\n\n┋ follow-up steer",
  "\n\n┋ follow-up steer that wraps\n┋ onto a second line…",
  // No blank line before the banner, and a bare rail line.
  "\n┋ follow-up steer",
  "\n\n┋",
] as const;

function expiredWaitCause(name: string, bound: string): string {
  return `${name} did not send a first response within ${bound}; raise timeouts.first_response_ms`;
}

test("turnSettled stays false on live cause_text rows for every connection name length, bound, width, blink form, and steering banner", () => {
  const settled: Array<{ pane: string }> = [];
  let checked = 0;
  for (const name of CAUSE_ROW_CONNECTION_NAMES) {
    for (const bound of CAUSE_ROW_BOUNDS) {
      const cause = expiredWaitCause(name, bound);
      for (const cols of CAUSE_ROW_WIDTHS) {
        const rows = [
          ...["1s", "1m 12s", "1h 02m"].map((clock) =>
            wrapStaticActivityRow(`⚠ ${cause} · in ${clock} (try 2)`, cols, { preserveTrailingContext: true })
          ),
          ...[false, true].map((blinkOff) =>
            wrapStaticActivityRow(`• ${cause} · retrying (try 2)`, cols, { preserveTrailingContext: true, blinkOff })
          ),
        ];
        for (const row of rows) {
          for (const banner of STEERING_BANNERS) {
            const pane = `┃ hello\n\n${row}${banner}\n\n┃`;
            checked += 1;
            if (turnSettled(pane)) settled.push({ pane });
          }
        }
      }
    }
  }
  expect(checked).toBe(CAUSE_ROW_CONNECTION_NAMES.length * CAUSE_ROW_BOUNDS.length * CAUSE_ROW_WIDTHS.length * 5 * STEERING_BANNERS.length);
  expect(settled).toEqual([]);
});

test("turnSettled stays true on terminal cause_text rows and on a finished turn under a steering banner", () => {
  const unsettled: Array<{ pane: string }> = [];
  for (const name of CAUSE_ROW_CONNECTION_NAMES) {
    for (const bound of CAUSE_ROW_BOUNDS) {
      const cause = expiredWaitCause(name, bound);
      const terminalRows = [
        `⚠ ${cause} for this connection in settings`,
        `⚠ Gateway stream timed out · ${cause} for this connection in settings · stopped after 2 attempts`,
        `✗ Request failed: ${cause} for this connection in settings`,
      ];
      for (const cols of CAUSE_ROW_WIDTHS) {
        for (const terminalRow of terminalRows) {
          const row = wrapStaticActivityRow(terminalRow, cols, { preserveTrailingContext: true });
          for (const banner of STEERING_BANNERS) {
            const pane = `┃ hello\n\n${row}${banner}\n\n┃`;
            if (!turnSettled(pane)) unsettled.push({ pane });
          }
        }
      }
    }
  }
  for (const banner of STEERING_BANNERS) {
    const pane = `┃ hello\n\n  local did not send a first response within 500 ms; raise timeouts.first_response_ms · retrying (try 2)\n\n  QUOTE_DONE\n\n  0s (↑6 ↓3)${banner}\n\n┃`;
    if (!turnSettled(pane)) unsettled.push({ pane });
  }
  expect(unsettled).toEqual([]);
});

test.skipIf(!tmuxAvailable())(
  "turnSettled stays false on live wrapped cause_text rows from the built fx and settles once the turn ends",
  async () => {
    const cases = [
      // Each width breaks the cause row inside its words. A word that ends
      // right at the width stays on its row.
      { name: "local-test-proxy", firstResponseMs: 1234, width: 60, row: /⚠ local-test-proxy did not send a first response within[\s\S]*· in\s+\d+s\s+\(try \d+\)/ },
      { name: "localhost", firstResponseMs: 2000, width: 32, row: /^(?:• |  )localhost did not send a first\s*$/m },
      { name: "local-ollama-node", firstResponseMs: 2000, width: 40, row: /^(?:• |  )local-ollama-node did not send a first\s*$/m },
    ];
    const results: Array<{ name: string; liveSettled: boolean; doneSettled: boolean }> = [];
    for (const c of cases) {
      let released = false;
      const f = createConfiguredProviderFixture((body) => (released ? completion(body.model, "CAUSE_ROW_RECOVERED") : neverAnswers()));
      let tui: TmuxSession | null = null;
      try {
        const providers = f.settings.providers as Record<string, unknown>;
        providers[c.name] = { ...f.settings.providers.local, timeouts: { first_response_ms: c.firstResponseMs } };
        (f.settings.models as Record<string, string>)[c.name] = "local-model";
        f.settings.provider = c.name;
        f.save();
        tui = await TmuxSession.create({ cwd: f.workspace, env: f.env, width: c.width, height: 30 });
        await tui.waitForComposer(15_000);
        await tui.sendText("hello");
        await tui.sendKeys("Enter");
        const livePane = await tui.waitForPane((pane) => c.row.test(pane), 30_000);
        const liveSettled = turnSettled(livePane);
        released = true;
        await tui.waitForReplyAndTurnEnd("CAUSE_ROW_RECOVERED", 60_000);
        results.push({ name: c.name, liveSettled, doneSettled: turnSettled(await tui.capturePane()) });
      } finally {
        released = true;
        try {
          await tui?.kill();
        } finally {
          f.close();
        }
      }
    }
    expect(results).toEqual(cases.map((c) => ({ name: c.name, liveSettled: false, doneSettled: true })));
  },
  180_000,
);

test("lastComposerLine returns the final unindented composer line or undefined", () => {
  expect(lastComposerLine("")).toBeUndefined();
  expect(lastComposerLine("• Ready\n  status\n❯ prompt\n")).toBeUndefined();
  expect(lastComposerLine("┃ SWITCH_USER HIDDEN_FAIL_PROMPT\n\n  reply\n\n┃   ")).toBe("┃");
  expect(lastComposerLine("┃ first   \r\n  body\r\n┃ second   \r\n")).toBe("┃ second");
  expect(lastComposerLine("  ┃ item\n  ┃ second")).toBeUndefined();
  expect(lastComposerLine("┃ search\n  ┃ item")).toBe("┃ search");
});

test("shellQuote wraps a plain path in single quotes", () => {
  expect(shellQuote("/Users/example/fx")).toBe("'/Users/example/fx'");
});

test("shellQuote keeps a path with spaces as one shell word", () => {
  expect(shellQuote("/tmp/fx space/bin/fx")).toBe("'/tmp/fx space/bin/fx'");
});

test("shellQuote closes, escapes, and reopens the quotes around a single quote", () => {
  expect(shellQuote("/tmp/it's/fx")).toBe("'/tmp/it'\\''s/fx'");
});

test("shellQuote of an empty string is an empty quoted word", () => {
  expect(shellQuote("")).toBe("''");
});

test("shellQuote reaches /bin/sh unchanged for spaces, quotes, and expansions", () => {
  const hostile = "/tmp/fx space 'quote' (1) [a] $HOME `id` $(id) *";
  const printed = execFileSync("/bin/sh", ["-c", `printf %s ${shellQuote(hostile)}`], { encoding: "utf8" });
  expect(printed).toBe(hostile);
});

test("droppedPath puts a backslash before each space, quote, and backslash, and leaves the rest", () => {
  expect(droppedPath("/Users/example/shot.png")).toBe("/Users/example/shot.png");
  expect(droppedPath(`/tmp/a\\b c'd"e/shot (1).png`)).toBe(`/tmp/a\\\\b\\ c\\'d\\"e/shot\\ (1).png`);
});

tmuxTest("TmuxSession.create launches its default cmd exactly as shellQuote(FX_BIN)", async () => {
  const socketName = `fx-default-cmd-${process.pid}-${Date.now().toString(36)}`;
  const home = mkdtempSync(join(tmpdir(), "fx-default-cmd-home-"));
  const env = { FX_HOME: join(home, "profile") };
  const sessions: TmuxSession[] = [];
  // The start command names its own session in the exit-status path, so the
  // name is masked before the default launch and the explicit launch compare.
  const startCommand = (session: TmuxSession) =>
    tmux(
      [...TMUX_NO_CONFIG, "display-message", "-p", "-t", session.name, "#{pane_start_command}"],
      { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], server: socketName },
    ).trim().replaceAll(session.name, "SESSION");
  try {
    const defaulted = await TmuxSession.create({ startupWaitMs: 0, socketName, env });
    sessions.push(defaulted);
    const explicit = await TmuxSession.create({ cmd: shellQuote(FX_BIN), startupWaitMs: 0, socketName, env });
    sessions.push(explicit);
    expect(startCommand(defaulted)).toBe(startCommand(explicit));
    expect(readFileSync(join(tmpdir(), `${defaulted.name}.launch.sh`), "utf8")).toBe(
      readFileSync(join(tmpdir(), `${explicit.name}.launch.sh`), "utf8"),
    );
  } finally {
    try {
      await stopSessionsAndServer(socketName, ...sessions);
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  }
});

test("buildTmuxLaunchCommand keeps tmux new-session under 16 KiB for a large workflow_dispatch environment without writing credentials to disk", () => {
  const bigEnv: Record<string, string> = {};
  for (let i = 0; i < 120; i++) {
    bigEnv[`RUNNER_VAR_${String(i).padStart(3, "0")}`] =
      `/Users/example/hostedtoolcache/tool_${i}/21.0.13-100000002.0/arm64/Contents/Home`;
  }
  bigEnv.GITHUB_REF = "refs/heads/fazxes/keep-all-mcp-test-homes-under-tmp";
  bigEnv.GITHUB_REF_NAME = "fazxes/keep-all-mcp-test-homes-under-tmp";
  bigEnv.GITHUB_WORKFLOW_REF =
    "vercel-labs/fx/.github/workflows/macos.yml@refs/heads/fazxes/keep-all-mcp-test-homes-under-tmp";
  bigEnv.GITHUB_EVENT_NAME = "workflow_dispatch";

  const secret = "explicit-credential-sentinel";
  const built = buildTmuxLaunchCommand({
    cmd: shellQuote(FX_BIN),
    cwd: "/private/var/folders/9d/l02zfgrs7c16twd3wbpdmhkc0000gn/T/fx-ask-image-refused-taYC9i/workspace",
    env: {
      ...bigEnv,
      HOME: "/private/var/folders/9d/l02zfgrs7c16twd3wbpdmhkc0000gn/T/fx-ask-image-copy-5hx64o/home",
      AI_GATEWAY_API_KEY: secret,
      GEMINI_API_KEY: "AIza-fake-gemini-key",
      FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:51167",
    },
    stderrPath: "/private/var/folders/9d/l02zfgrs7c16twd3wbpdmhkc0000gn/T/fx-ask-image-copy-5hx64o/plain-stderr.log",
    exitStatusPath: "/var/folders/9d/l02zfgrs7c16twd3wbpdmhkc0000gn/T/fx-test-2324-335.exit-status",
    launchScriptPath: "/var/folders/9d/l02zfgrs7c16twd3wbpdmhkc0000gn/T/fx-test-2324-335.launch.sh",
  });

  // tmux's imsg command buffer is 16,384 bytes (MAX_IMSGSIZE); keeping the
  // non-credential env in launchScript keeps tmuxCommand well below 2 KiB.
  expect(Buffer.byteLength(built.tmuxCommand, "utf8")).toBeLessThan(2048);
  expect(built.tmuxCommand).not.toContain(secret);
  expect(built.launchScript).not.toContain(secret);
  expect(built.sessionEnvArgs).toEqual(["-e", `AI_GATEWAY_API_KEY=${secret}`]);
  expect(built.launchScript).toContain("RUNNER_VAR_119=");
  expect(built.launchScript).toContain("FX_TEST_GEMINI_BASE_URL=http://127.0.0.1:51167");
});

// A pane's launch with `env`, with `inherited` as this process's environment.
function launchWith(env: Record<string, string | undefined>, inherited: Record<string, string | undefined>) {
  return buildTmuxLaunchCommand({
    cmd: shellQuote(FX_BIN),
    cwd: "/tmp/fx-env-rule",
    env,
    exitStatusPath: "/tmp/fx-env-rule.exit-status",
    launchScriptPath: "/tmp/fx-env-rule.launch.sh",
    inheritedEnv: inherited,
  });
}

test("buildTmuxLaunchCommand refuses each form of a copy of the runner's environment", () => {
  const inherited = { PATH: "/usr/bin", FX_DEBUG_RECORD: "1", FX_TEST_RUNNER_CANARY: "1" };
  const copies: Record<string, Record<string, string | undefined>> = {
    spread: { ...inherited },
    assign: Object.assign({}, inherited),
    clone: structuredClone(inherited),
    spreadWithOwnValues: { ...inherited, HOME: "/Users/example", FX_AUTO_UPGRADE: "0" },
  };
  for (const [form, env] of Object.entries(copies)) {
    expect(() => launchWith(env, inherited), form).toThrow(
      "TmuxSession env is a copy of process.env: it carries FX_TEST_RUNNER_CANARY.",
    );
  }
});

test("TmuxSession's and runFx's refusals advise the test's own names first, and an fx-spawn door's advises fxChildEnv first", async () => {
  const inherited = { PATH: "/usr/bin", FX_TEST_RUNNER_CANARY: "1" };
  const message = (refuse: () => unknown) => {
    try {
      refuse();
    } catch (err) {
      return String(err);
    }
    throw new Error("expected a refusal");
  };
  const tmux = message(() => launchWith({ ...inherited }, inherited));
  expect(tmux).toContain("Set only the names the test needs: the pane's launch script in the temp directory");
  expect(tmux.indexOf("Set only the names")).toBeLessThan(tmux.indexOf("fxChildEnv(...)"));
  const door = message(() => fxProcessEnv("spawnFx", { env: { ...inherited } }, inherited));
  expect(door).toContain("Build it with fxChildEnv(...), or set only the names the test needs.");
  // runFx builds fx's environment itself, so fxChildEnv(...) there would
  // replace runFx's own names, such as NO_COLOR.
  const run = await runFx(["--version"], { env: { ...process.env } }).then(
    () => {
      throw new Error("expected a refusal");
    },
    (err: unknown) => String(err),
  );
  expect(run).toContain("runFx env is a copy of process.env: it carries FX_TEST_RUNNER_CANARY.");
  expect(run).toContain("Pass only the names the test sets; runFx builds the rest.");
  expect(run).not.toContain("fxChildEnv");
});

test("buildTmuxLaunchCommand takes a test's own values even when the runner's shell holds the same ones", () => {
  const own = { FX_DEBUG_RECORD: "1", FX_AUTO_UPGRADE: "0", FX_PERMISSION_MODE: "auto" };
  const inherited = { PATH: "/usr/bin", ...own, FX_TEST_RUNNER_CANARY: "1" };
  const built = launchWith({ HOME: "/Users/example", ...own }, inherited);
  for (const [key, value] of Object.entries(own)) {
    expect(built.launchScript).toContain(shellQuote(`${key}=${value}`));
  }
});

test("buildTmuxLaunchCommand refuses fxChildEnv's environment, and unsets the runner's names for a test's own", () => {
  const inherited = { PATH: "/usr/bin", FX_DEBUG_RECORD: "1", FX_TEST_RUNNER_CANARY: "1" };
  expect(() => launchWith(fxChildEnv({ FOO: "1" }, { inherited }), inherited)).toThrow(
    "TmuxSession env is fxChildEnv(...) output, a copy of the whole shell environment.",
  );
  const built = launchWith({ FOO: "1" }, inherited);
  expect(built.launchScript).toContain(`-u ${shellQuote("FX_DEBUG_RECORD")}`);
  expect(built.launchScript).toContain(`-u ${shellQuote("FX_TEST_RUNNER_CANARY")}`);
  expect(built.launchScript).toContain(shellQuote("FOO=1"));
});

test("buildTmuxLaunchCommand takes a test's own FX_MODEL over the runner's", () => {
  const inherited = { FX_MODEL: "runner/model", FX_TEST_RUNNER_CANARY: "1" };
  const built = launchWith({ FX_MODEL: "test/model" }, inherited);
  expect(built.launchScript).toContain(shellQuote("FX_MODEL=test/model"));
});

test("buildTmuxLaunchCommand passes a credential at the runner's value", () => {
  const inherited = { AI_GATEWAY_API_KEY: "runner-key", FX_TEST_RUNNER_CANARY: "1" };
  const built = launchWith({ AI_GATEWAY_API_KEY: "runner-key" }, inherited);
  expect(built.sessionEnvArgs).toEqual(["-e", "AI_GATEWAY_API_KEY=runner-key"]);
});

test("buildTmuxLaunchCommand takes an explicit unset of a runner's name", () => {
  const inherited = { FX_DEBUG_RECORD: "1", FX_TEST_RUNNER_CANARY: "1" };
  const built = launchWith({ FX_DEBUG_RECORD: undefined }, inherited);
  expect(built.launchScript).toContain(`-u ${shellQuote("FX_DEBUG_RECORD")}`);
});

test("TmuxSession.create refuses a copy of process.env before it starts tmux", async () => {
  const socketName = `fx-env-copy-${process.pid}-${Date.now()}`;
  try {
    await expect(
      TmuxSession.create({ cmd: "true", socketName, startupWaitMs: 0, env: { ...process.env } }),
    ).rejects.toThrow("FX_TEST_RUNNER_CANARY");
    expect(tmuxStatus(["list-sessions"], { server: socketName })).not.toBe(0);
  } finally {
    tmuxStatus(["kill-server"], { server: socketName });
  }
});

test("runFx and TmuxSession refuse fxChildEnv's output, also after a spread, and say what to pass", async () => {
  const inherited = { PATH: "/usr/bin", FX_TEST_RUNNER_CANARY: "1" };
  const built = () => fxChildEnv({ HOME: "/tmp/fx-home" }, { inherited });
  const forms: Record<string, Record<string, string | undefined>> = {
    output: built(),
    spread: { ...built(), FX_PERMISSION_MODE: "auto" },
    assign: Object.assign({}, built(), { NO_COLOR: "1" }),
  };
  const refusal = async (start: () => unknown) => {
    try {
      await start();
    } catch (err) {
      return String(err);
    }
    throw new Error("expected a refusal");
  };
  for (const [form, env] of Object.entries(forms)) {
    const tmux = await refusal(() => launchWith(env, inherited));
    expect(tmux, form).toContain("TmuxSession env is fxChildEnv(...) output, a copy of the whole shell environment.");
    expect(tmux, form).toContain("Set only the names the test needs");
    const run = await refusal(() => runFx(["--version"], { env }));
    expect(run, form).toContain("runFx env is fxChildEnv(...) output, a copy of the whole shell environment.");
    expect(run, form).toContain("Pass only the names the test sets; runFx builds the rest.");
  }
  // The same object with only the test's names passes both.
  expect(launchWith({ HOME: "/tmp/fx-home", FX_PERMISSION_MODE: "auto" }, inherited).launchScript).toContain(
    "FX_PERMISSION_MODE=auto",
  );
});

test("TmuxSession.create refuses fxChildEnv's output before it starts tmux", async () => {
  const socketName = `fx-env-built-${process.pid}-${Date.now()}`;
  try {
    await expect(
      TmuxSession.create({ cmd: "true", socketName, startupWaitMs: 0, env: { ...fxChildEnv(), FX_MODEL: "m" } }),
    ).rejects.toThrow("TmuxSession env is fxChildEnv(...) output");
    expect(tmuxStatus(["list-sessions"], { server: socketName })).not.toBe(0);
  } finally {
    tmuxStatus(["kill-server"], { server: socketName });
  }
});

test("each fx-spawn door gives its child every name of the env it builds, and no fxChildEnv mark", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-door-built-"));
  // A stand-in fx for each door and form: it writes the environment it got,
  // one name per line, next to itself.
  const recorder = (door: string, form: string) => {
    const bin = join(dir, `${door}-${form}`);
    writeFileSync(bin, `#!/bin/sh\nenv > ${shellQuote(`${bin}.env`)}\n`, { mode: 0o755 });
    return bin;
  };
  const forms: Record<string, () => Record<string, string | undefined> | undefined> = {
    none: () => undefined,
    output: () => fxChildEnv({ FX_DOOR_OWN: "own" }),
    spread: () => ({ ...fxChildEnv({ FX_DOOR_OWN: "own" }), FX_DOOR_EXTRA: "extra" }),
  };
  type Env = Record<string, string | undefined> | undefined;
  const doors: Record<string, (bin: string, env: Env) => Promise<unknown>> = {
    spawnFx: (bin, env) => new Promise((done) => spawnFx([], { bin, env, stdio: "ignore" }).on("close", done)),
    spawnFxSync: async (bin, env) => expect(spawnFxSync([], { bin, env }).status).toBe(0),
    execFxSync: async (bin, env) => execFxSync([], { bin, env }),
    bunSpawnFx: async (bin, env) => expect(await bunSpawnFx([], { bin, env }).exited).toBe(0),
    bunSpawnFxSync: async (bin, env) => expect(bunSpawnFxSync([], { bin, env }).exitCode).toBe(0),
  };
  try {
    for (const [door, start] of Object.entries(doors)) {
      for (const [form, env] of Object.entries(forms)) {
        const bin = recorder(door, form);
        await start(bin, env());
        const lines = readFileSync(`${bin}.env`, "utf8").split("\n").filter((line) => line !== "");
        const marks = lines.filter((line) => line.startsWith("fxChildEnv=") || line.startsWith("="));
        expect({ door, form, marks }).toEqual({ door, form, marks: [] });
        expect({ door, form, own: lines.includes("FX_DOOR_OWN=own") }).toEqual({ door, form, own: form !== "none" });
        expect({ door, form, path: lines.some((line) => line.startsWith("PATH=")) }).toEqual({ door, form, path: true });
        expect({ door, form, sound: lines.includes("FX_SOUND=0") }).toEqual({ door, form, sound: true });
        expect({ door, form, extra: lines.includes("FX_DOOR_EXTRA=extra") }).toEqual({ door, form, extra: form === "spread" });
      }
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

tmuxTest("a TmuxSession pane's environment has no fxChildEnv mark as a variable", async () => {
  const root = mkdtempSync(join(tmpdir(), "fx-pane-env-"));
  const out = join(root, "pane.env");
  let session: TmuxSession | undefined;
  try {
    // An isolated server starts from this create's tmux client, whose
    // environment is fxChildEnv's output.
    session = await TmuxSession.create({
      cmd: `/bin/sh -c ${shellQuote(`env > ${shellQuote(out)}`)}`,
      cwd: root,
      isolated: true,
      startupWaitMs: 0,
      env: { HOME: root, PATH: process.env.PATH ?? "/usr/bin:/bin" },
    });
    expect(await session.waitForSessionEnd(10_000)).toBe(true);
    const lines = readFileSync(out, "utf8").split("\n").filter((line) => line !== "");
    expect(lines.filter((line) => line.startsWith("fxChildEnv=") || line.startsWith("="))).toEqual([]);
    expect(lines).toContain(`HOME=${root}`);
    expect(lines).toContain("FX_SOUND=0");
  } finally {
    try {
      await session?.kill();
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }
}, 20_000);

test("a process that loads tmux-helpers holds FX_TEST_RUNNER_CANARY, and fxChildEnv drops it", () => {
  const helpers = join(import.meta.dirname, "tmux-helpers.ts");
  const child = spawnSync(
    process.execPath,
    ["--eval", `await import(${JSON.stringify(helpers)}); console.log(process.env.FX_TEST_RUNNER_CANARY ?? "unset");`],
    { env: plainEnv(fxChildEnv()), encoding: "utf8" },
  );
  expect(child.stdout.trim(), child.stderr).toBe("1");
  expect(process.env.FX_TEST_RUNNER_CANARY).toBe("1");
  expect(fxChildEnv()).not.toHaveProperty("FX_TEST_RUNNER_CANARY");
});

test("each fx-spawn door and runFx refuse a copy of process.env before they start fx", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-door-copy-"));
  const bin = join(dir, "fx");
  const ran = join(dir, "ran");
  const copy = { ...process.env };
  const refused = (door: string) => `${door} env is a copy of process.env: it carries FX_TEST_RUNNER_CANARY.`;
  try {
    writeFileSync(bin, `#!/bin/sh\ntouch ${shellQuote(ran)}\n`, { mode: 0o755 });
    expect(() => spawnFx(["--version"], { bin, env: copy })).toThrow(refused("spawnFx"));
    expect(() => spawnFxSync(["--version"], { bin, env: copy })).toThrow(refused("spawnFxSync"));
    expect(() => execFxSync(["--version"], { bin, env: copy })).toThrow(refused("execFxSync"));
    expect(() => bunSpawnFx(["--version"], { bin, env: copy })).toThrow(refused("bunSpawnFx"));
    expect(() => bunSpawnFxSync(["--version"], { bin, env: copy })).toThrow(refused("bunSpawnFxSync"));
    await expect(runFx(["--version"], { env: copy })).rejects.toThrow(refused("runFx"));
    expect(spawnSync(bin).status).toBe(0);
    expect(existsSync(ran)).toBe(true);
    rmSync(ran);
    expect(() => spawnFxSync(["--version"], { bin, env: copy })).toThrow(refused("spawnFxSync"));
    expect(existsSync(ran)).toBe(false);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("fxProcessEnv gives fx fxChildEnv() without an env, and a test's env as it built it", () => {
  const inherited = {
    PATH: "/usr/bin",
    AI_GATEWAY_API_KEY: "runner-key",
    FX_MODEL: "runner/model",
    FX_TEST_RUNNER_CANARY: "1",
  };
  const built = fxChildEnv({ HOME: "/tmp/fx-home" }, { inherited });
  const given = fxProcessEnv("spawnFx", { env: built }, inherited);
  expect(given).toEqual(Object.fromEntries(Object.entries(built)));
  expect(isFxChildEnv(given)).toBe(false);
  const own = { PATH: "/usr/bin", FX_MODEL: "runner/model" };
  expect(fxProcessEnv("spawnFx", { env: own }, inherited)).toEqual(own);
  expect(() => fxProcessEnv("spawnFx", { env: { ...inherited, HOME: "/tmp/fx-home" } }, inherited)).toThrow(
    "spawnFx env is a copy of process.env: it carries FX_TEST_RUNNER_CANARY.",
  );

  const plain = fxProcessEnv("spawnFx", {}, inherited);
  expect(plain).toEqual(Object.fromEntries(Object.entries(fxChildEnv({}, { inherited }))));
  expect(isFxChildEnv(plain)).toBe(false);
  expect(plain).not.toHaveProperty("FX_TEST_RUNNER_CANARY");
  expect(plain).not.toHaveProperty("AI_GATEWAY_API_KEY");
  expect(plain.FX_SOUND).toBe("0");
  const withKey = fxProcessEnv("spawnFx", { keepCredentials: true }, inherited);
  expect(withKey.AI_GATEWAY_API_KEY).toBe("runner-key");
  expect(withKey).not.toHaveProperty("FX_TEST_RUNNER_CANARY");
});

test.skipIf(!existsSync(FX_BIN))("each fx-spawn door starts FX_BIN with the env it builds", async () => {
  const version = (await runFx(["--version"])).stdout.trim();
  expect(version).not.toBe("");
  expect(execFxSync(["--version"], { encoding: "utf8" }).trim()).toBe(version);
  expect(spawnFxSync(["--version"], { env: fxChildEnv(), encoding: "utf8" }).stdout.trim()).toBe(version);
  expect(bunSpawnFxSync(["--version"]).stdout.toString().trim()).toBe(version);
  const bun = bunSpawnFx(["--version"], { stdout: "pipe" });
  expect(await new Response(bun.stdout).text()).toBe(`${version}\n`);
  expect(await bun.exited).toBe(0);
  const node = spawnFx(["--version"], { stdio: ["ignore", "pipe", "ignore"] });
  let out = "";
  node.stdout!.on("data", (chunk: Buffer) => (out += chunk.toString()));
  expect(await new Promise((resolve) => node.on("close", resolve))).toBe(0);
  expect(out.trim()).toBe(version);
});

tmuxTest("TmuxSession.create launches with a 124-variable workflow_dispatch environment and removes its launch script on kill", async () => {
  const root = mkdtempSync(join(tmpdir(), "fx-tmux-large-env-"));
  const probePath = join(root, "probe.mjs");
  const resultPath = join(root, "result.json");
  const stderrPath = join(root, "stderr.log");
  const bigEnv: Record<string, string> = {};
  for (let i = 0; i < 120; i++) {
    bigEnv[`RUNNER_VAR_${String(i).padStart(3, "0")}`] =
      `/Users/example/hostedtoolcache/tool_${i}/21.0.13-100000002.0/arm64/Contents/Home`;
  }
  bigEnv.GITHUB_REF = "refs/heads/fazxes/keep-all-mcp-test-homes-under-tmp";
  bigEnv.GITHUB_REF_NAME = "fazxes/keep-all-mcp-test-homes-under-tmp";
  bigEnv.GITHUB_WORKFLOW_REF =
    "vercel-labs/fx/.github/workflows/macos.yml@refs/heads/fazxes/keep-all-mcp-test-homes-under-tmp";
  bigEnv.GITHUB_EVENT_NAME = "workflow_dispatch";

  const secret = "large-env-credential-sentinel";
  const socketName = `fx-large-env-${process.pid}-${Date.now().toString(36)}`;
  let session: TmuxSession | undefined;
  let launchScriptPath = "";
  let exitStatusPath = "";
  try {
    writeFileSync(
      probePath,
      `await Bun.write(${JSON.stringify(resultPath)}, JSON.stringify({\n` +
        `  HOME: process.env.HOME ?? null,\n` +
        `  AI_GATEWAY_API_KEY: process.env.AI_GATEWAY_API_KEY ?? null,\n` +
        `  RUNNER_VAR_119: process.env.RUNNER_VAR_119 ?? null,\n` +
        `  GITHUB_EVENT_NAME: process.env.GITHUB_EVENT_NAME ?? null,\n` +
        `  FX_TEST_GREP_RELEASE: process.env.FX_TEST_GREP_RELEASE ?? null,\n` +
        `}));\nawait Bun.sleep(5_000);\n`,
    );
    // A stale hold value in the runner's environment, which the pane must
    // not get: the launch unsets every listed name that the test does not set.
    const previousGrepRelease = process.env.FX_TEST_GREP_RELEASE;
    process.env.FX_TEST_GREP_RELEASE = "stale-hold-value";
    try {
      // TmuxSession starts a server through fxChildEnv, which drops the name,
      // so the test starts its server first, from this shell's environment,
      // as a runner's long-lived server holds it. Then only the pane's own
      // `-u FX_TEST_GREP_RELEASE` keeps it from the pane.
      tmux(
        [...TMUX_NO_CONFIG, "new-session", "-d", "-s", "fx-large-env-seed", "sleep 60"],
        { server: socketName, env: { ...process.env }, stdio: "pipe" },
      );
      expect(tmux(["show-environment", "-g", "FX_TEST_GREP_RELEASE"], { server: socketName, stdio: "pipe" }).toString().trim())
        .toBe("FX_TEST_GREP_RELEASE=stale-hold-value");
      session = await TmuxSession.create({
        cmd: `${shellQuote(process.execPath)} ${shellQuote(probePath)}`,
        cwd: root,
        stderrPath,
        socketName,
        startupWaitMs: 100,
        // The test's own names: TmuxSession refuses fxChildEnv's output.
        env: {
          ...bigEnv,
          HOME: root,
          AI_GATEWAY_API_KEY: secret,
          PATH: process.env.PATH ?? "/usr/bin:/bin",
        },
      });
    } finally {
      if (previousGrepRelease === undefined) delete process.env.FX_TEST_GREP_RELEASE;
      else process.env.FX_TEST_GREP_RELEASE = previousGrepRelease;
    }
    launchScriptPath = join(tmpdir(), `${session.name}.launch.sh`);
    exitStatusPath = join(tmpdir(), `${session.name}.exit-status`);
    expect(existsSync(launchScriptPath)).toBe(true);
    expect(readFileSync(launchScriptPath, "utf8")).not.toContain(secret);

    const deadline = Date.now() + 5_000;
    while (!existsSync(resultPath) && Date.now() < deadline) {
      await Bun.sleep(25);
    }
    expect(existsSync(resultPath)).toBe(true);
    expect(JSON.parse(readFileSync(resultPath, "utf8"))).toEqual({
      HOME: root,
      AI_GATEWAY_API_KEY: secret,
      RUNNER_VAR_119: bigEnv.RUNNER_VAR_119,
      GITHUB_EVENT_NAME: "workflow_dispatch",
      FX_TEST_GREP_RELEASE: null,
    });
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  } finally {
    // The seed session keeps the server up for 60 s, so it goes also when
    // the kill fails, and the folder goes also then.
    // The file checks come after the stop, so a kill that throws shows its
    // own error, not a script file it had no chance to remove.
    try {
      await stopSessionsAndServer(socketName, session);
      if (launchScriptPath) expect(existsSync(launchScriptPath)).toBe(false);
      if (exitStatusPath) expect(existsSync(exitStatusPath)).toBe(false);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }
});

tmuxTest("TmuxSession.create without stderrPath runs trailing statements in compound semicolon commands", async () => {
  let session: TmuxSession | undefined;
  try {
    session = await TmuxSession.create({
      cmd: `printf 'FIRST_PART\\n'; echo "SECOND_PART $?"; sleep 5`,
      isolated: true,
      startupWaitMs: 100,
    });
    await session.waitForText("SECOND_PART 0", 5_000);
    const pane = await session.capturePane();
    expect(pane).toContain("FIRST_PART");
    expect(pane).toContain("SECOND_PART 0");
  } finally {
    await session?.kill();
  }
});

// A reply the test controls with its `resolve` and `reject`.
function controlledReply() {
  let resolve!: (response: Response) => void;
  let reject!: (error: Error) => void;
  const reply = new Promise<Response>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { reply, resolve, reject };
}

test("untilStopped gives the reply when it settles first, and the reply leaves the pending set", async () => {
  const pending = new Set<() => void>();
  const held = controlledReply();
  const raced = untilStopped(pending, held.reply, "stopped");
  expect(pending.size).toBe(1);
  held.resolve(new Response("the answer", { status: 200 }));
  const response = await raced;
  expect(response.status).toBe(200);
  expect(await response.text()).toBe("the answer");
  expect(pending.size).toBe(0);
});

test("untilStopped passes on a reply that rejects before a stop, and the reply leaves the pending set", async () => {
  const pending = new Set<() => void>();
  const held = controlledReply();
  const raced = untilStopped(pending, held.reply, "stopped");
  held.reject(new Error("handler failed"));
  await expect(raced).rejects.toThrow("handler failed");
  expect(pending.size).toBe(0);
});

test("endPending ends each held reply with its own 503 that carries the reason", async () => {
  const pending = new Set<() => void>();
  const raced = [1, 2, 3, 4].map(() => untilStopped(pending, new Promise<Response>(() => {}), "fake gateway stopped"));
  expect(pending.size).toBe(4);
  endPending(pending);
  expect(pending.size).toBe(0);
  const responses = await Promise.all(raced);
  expect(new Set(responses).size).toBe(4);
  for (const response of responses) {
    expect(response.status).toBe(503);
    expect(await response.text()).toBe("fake gateway stopped");
  }
});

test("endPending leaves a settled reply alone, is safe to call twice, and a late settle changes nothing", async () => {
  const pending = new Set<() => void>();
  const unhandled: unknown[] = [];
  const onUnhandled = (reason: unknown) => unhandled.push(reason);
  process.on("unhandledRejection", onUnhandled);
  try {
    const done = controlledReply();
    const answered = untilStopped(pending, done.reply, "stopped");
    done.resolve(new Response("early", { status: 200 }));
    expect((await answered).status).toBe(200);

    const late = controlledReply();
    const stopped = untilStopped(pending, late.reply, "stopped");
    const lateReject = controlledReply();
    const stoppedToo = untilStopped(pending, lateReject.reply, "stopped");
    expect(pending.size).toBe(2);
    endPending(pending);
    endPending(pending);
    expect(pending.size).toBe(0);
    expect((await stopped).status).toBe(503);
    expect((await stoppedToo).status).toBe(503);

    late.resolve(new Response("too late", { status: 200 }));
    lateReject.reject(new Error("too late"));
    await new Promise((resolve) => setImmediate(resolve));
    expect(pending.size).toBe(0);
    expect(unhandled).toEqual([]);
  } finally {
    process.off("unhandledRejection", onUnhandled);
  }
});

test("the fake gateway's stop ends a held reply, closes its connection with no 503, and is safe twice", async () => {
  const arrived = Promise.withResolvers<void>();
  const gateway = startDynamicFakeGateway(() => {
    arrived.resolve();
    return new Promise<Response>(() => {});
  });
  let stopped = false;
  try {
    const call = fetch(gateway.chatUrl, { method: "POST", body: "{}" }).then(
      (response) => ({ status: response.status }),
      (error: Error) => ({ error: error.name }),
    );
    await arrived.promise;
    expect(gateway.requestCount()).toBe(1);
    expect(gateway.heldReplyCount()).toBe(1);
    gateway.stop();
    gateway.stop();
    stopped = true;
    expect(gateway.heldReplyCount()).toBe(0);
    const outcome = await call;
    expect(outcome).not.toHaveProperty("status");
    expect(outcome).toHaveProperty("error");
    await expect(fetch(gateway.chatUrl, { method: "POST", body: "{}" })).rejects.toThrow();
  } finally {
    if (!stopped) gateway.stop();
  }
});

test("the custom provider fixture's close ends a held reply, closes its connection with no 503, and is safe twice", async () => {
  const arrived = Promise.withResolvers<void>();
  const f = createConfiguredProviderFixture(() => {
    arrived.resolve();
    return neverAnswers();
  });
  let closed = false;
  try {
    const url = `${f.settings.providers.local.base_url}/chat/completions`;
    const call = fetch(url, { method: "POST", body: JSON.stringify({ model: "local-model" }) }).then(
      (response) => ({ status: response.status }),
      (error: Error) => ({ error: error.name }),
    );
    await arrived.promise;
    expect(f.requests.length).toBe(1);
    expect(f.heldReplyCount()).toBe(1);
    f.close();
    f.close();
    closed = true;
    expect(f.heldReplyCount()).toBe(0);
    const outcome = await call;
    expect(outcome).not.toHaveProperty("status");
    expect(outcome).toHaveProperty("error");
    await expect(fetch(url, { method: "POST", body: "{}" })).rejects.toThrow();
  } finally {
    if (!closed) f.close();
  }
});

// The code on each line of a TypeScript source, with its comments taken out
// and the text inside its strings blanked: block comments, also across
// lines, and line comments go; the text of a string, a template literal, or a
// regex literal becomes spaces, so a word or a comment marker in one is never
// read as code. A template literal, and the code in its `${...}`, may span
// lines and nest, and that code stays code. A `/` starts a regex literal
// where a value can start: at the start of the code, after an operator or an
// opening bracket, or after a keyword such as `return` or `else`. After
// `x++`, `x--`, or a non-null `x!` a value ends, so a `/` there divides, and
// a keyword after a `.` is a property name. A regex right after a control
// statement's `)`, as in `if (x) /re/`, is read as a division: telling that
// `)` from a call's needs a parser, and no file this scan reads has one.
function codeLines(text: string): string[] {
  let inBlock = false;
  // The last code before here, across lines, to tell a regex from a division.
  let last = "";
  // Open template literals, and the brace depth of the code in each `${...}`.
  const frames: Array<{ kind: "template" } | { kind: "expr"; depth: number }> = [];
  const regexMayStart = () => {
    const before = last.trimEnd();
    if (before === "") return true;
    if (/(\+\+|--)$/.test(before) || /[\w$)\]]!$/.test(before)) return false;
    return /[(,=:[!&|?{};+\-*%<>~^]$/.test(before) || /(?<![.\w$])(return|typeof|case|in|of|delete|void|throw|new|yield|await|else|do)$/.test(before);
  };
  return text.split("\n").map((line) => {
    let code = "";
    let quote: "'" | "\"" | null = null;
    for (let i = 0; i < line.length; i += 1) {
      const c = line[i]!;
      const next = line[i + 1];
      const frame = frames.at(-1);
      if (inBlock) {
        if (c === "*" && next === "/") {
          inBlock = false;
          i += 1;
          // The comment parts the code around it, as a space would.
          code += " ";
        }
        continue;
      }
      if (quote !== null) {
        if (c === "\\" && next !== undefined) {
          code += "  ";
          i += 1;
        } else if (c === quote) {
          code += c;
          quote = null;
        } else {
          code += " ";
        }
        continue;
      }
      if (frame?.kind === "template") {
        if (c === "\\" && next !== undefined) {
          code += "  ";
          i += 1;
        } else if (c === "`") {
          code += c;
          frames.pop();
        } else if (c === "$" && next === "{") {
          code += "${";
          i += 1;
          frames.push({ kind: "expr", depth: 0 });
        } else {
          code += " ";
        }
        last = code;
        continue;
      }
      if (c === "/" && next === "*") {
        inBlock = true;
        i += 1;
        continue;
      }
      if (c === "/" && next === "/") break;
      if (c === "/" && regexMayStart()) {
        // A regex literal, to its closing slash outside a [...] class.
        let inClass = false;
        let end = i + 1;
        for (; end < line.length; end += 1) {
          const r = line[end]!;
          if (r === "\\") end += 1;
          else if (r === "[") inClass = true;
          else if (r === "]") inClass = false;
          else if (r === "/" && !inClass) break;
        }
        code += "/" + " ".repeat(Math.max(0, Math.min(end, line.length) - i - 1)) + (end < line.length ? "/" : "");
        i = end;
        last = code;
        continue;
      }
      code += c;
      if (c === "'" || c === "\"") quote = c;
      else if (c === "`") frames.push({ kind: "template" });
      else if (frame?.kind === "expr" && c === "{") frame.depth += 1;
      else if (frame?.kind === "expr" && c === "}") {
        if (frame.depth === 0) frames.pop();
        else frame.depth -= 1;
      }
      if (c.trim() !== "") last = code;
    }
    if (code.trim() !== "") last = code;
    return code;
  });
}

// What is wrong with how one source file's test servers end the replies they
// hold through `untilStopped`, and how many such servers it has. Each
// `endPending(set)` must come right after its own `.stop(true)`: on its line
// after any earlier `endPending`, or, when it is the line's first, on the
// nearest code line above. It belongs to the nearest server of that set above
// it, or to the first one when it comes before them all, as an `afterAll` can,
// and every server must own one. A call whose set this cannot read, and an
// import of `untilStopped` under another name, are problems too.
function heldReplyProblems(relative: string, text: string): { problems: string[]; servers: number } {
  const lines = codeLines(text);
  const problems: string[] = [];
  const sites: Array<{ name: string; line: number }> = [];
  const ends: Array<{ name: string; line: number }> = [];
  let calls = 0;
  lines.forEach((line, index) => {
    if (/\buntilStopped\s+as\b/.test(line)) problems.push(`${relative}:${index + 1}: imports untilStopped under another name`);
    calls += [...line.matchAll(/\buntilStopped\s*\(/g)].length;
    for (const match of line.matchAll(/\buntilStopped\s*\(\s*([\w.]+)\s*,/g)) sites.push({ name: match[1]!, line: index });
    let after = 0;
    for (const match of line.matchAll(/\bendPending\s*\(\s*([\w.]+)\s*\)/g)) {
      let stopped = line.slice(after, match.index).includes(".stop(true)");
      if (!stopped && after === 0) {
        let above = index - 1;
        while (above >= 0 && lines[above]!.trim() === "") above -= 1;
        // Only the code after the line's last endPending: a stop before it
        // is that endPending's own.
        const aboveLine = lines[above] ?? "";
        const aboveEnds = [...aboveLine.matchAll(/\bendPending\s*\(\s*[\w.]+\s*\)/g)];
        const lastEnd = aboveEnds.at(-1);
        const free = lastEnd === undefined ? aboveLine : aboveLine.slice(lastEnd.index! + lastEnd[0].length);
        stopped = free.includes(".stop(true)");
      }
      after = match.index! + match[0].length;
      if (stopped) ends.push({ name: match[1]!, line: index });
      else problems.push(`${relative}:${index + 1}: endPending(${match[1]}) does not follow its own .stop(true)`);
    }
  });
  if (calls > sites.length) {
    problems.push(`${relative}: ${calls - sites.length} untilStopped call(s) whose pending set this check cannot read`);
  }
  const owned = new Set<{ name: string; line: number }>();
  for (const end of ends) {
    const own = sites.filter((site) => site.name === end.name && site.line <= end.line).at(-1)
      ?? sites.find((site) => site.name === end.name);
    if (own) owned.add(own);
  }
  for (const site of sites) {
    if (!owned.has(site)) problems.push(`${relative}:${site.line + 1}: the server that holds replies in ${site.name} never ends them after a stop`);
  }
  return { problems, servers: sites.length };
}

// One fake source file for heldReplyProblems, from its lines.
const heldSource = (...lines: string[]) => lines.join("\n");
const serverWith = (set: string) => `const server = Bun.serve({ fetch: (req) => untilStopped(${set}, handle(req), "stopped") });`;

test("heldReplyProblems accepts a server whose stop ends its set, also with comments, a same-line stop, and an afterAll above it", () => {
  expect(heldReplyProblems("a.ts", heldSource(serverWith("pending"), "server.stop(true);", "endPending(pending);"))).toEqual({ problems: [], servers: 1 });
  expect(heldReplyProblems("a.ts", heldSource(serverWith("pending"), "server.stop(true);", "// the held replies go nowhere now", "", "endPending(pending);")).problems).toEqual([]);
  expect(heldReplyProblems("a.ts", heldSource(serverWith("pending"), "server.stop(true); endPending(pending);")).problems).toEqual([]);
  expect(heldReplyProblems("a.ts", heldSource(serverWith("state.pending"), "server.stop(true);", "endPending(state.pending);")).problems).toEqual([]);
  expect(heldReplyProblems("a.ts", heldSource("afterAll(() => {", "  for (const s of servers) s.stop(true);", "  endPending(pending);", "});", serverWith("pending"))).problems).toEqual([]);
  expect(heldReplyProblems("a.ts", heldSource("/* untilStopped(pending, a, b) was here", "   and is gone */", "// untilStopped(pending, a, b)")).servers).toBe(0);
});

test("heldReplyProblems pairs each server with its own end, so a missing end hides behind no extra one", () => {
  const twoServers = (firstEnds: number, secondEnds: number) => heldSource(
    serverWith("pending"),
    ...Array.from({ length: firstEnds }, () => "server.stop(true); endPending(pending);"),
    serverWith("pending"),
    ...Array.from({ length: secondEnds }, () => "server.stop(true); endPending(pending);"),
  );
  expect(heldReplyProblems("a.ts", twoServers(1, 1))).toEqual({ problems: [], servers: 2 });
  expect(heldReplyProblems("a.ts", twoServers(0, 2)).problems).toEqual(["a.ts:1: the server that holds replies in pending never ends them after a stop"]);
});

test("heldReplyProblems finds a server that never ends its set, and an end with no stop of its own", () => {
  expect(heldReplyProblems("a.ts", heldSource(serverWith("state.pending"), "server.stop(true);")).problems).toEqual(["a.ts:1: the server that holds replies in state.pending never ends them after a stop"]);
  expect(heldReplyProblems("a.ts", heldSource(serverWith("pending"), "endPending(pending);", "server.stop(true);")).problems).toEqual([
    "a.ts:2: endPending(pending) does not follow its own .stop(true)",
    "a.ts:1: the server that holds replies in pending never ends them after a stop",
  ]);
  // Two ends after one stop on one line: only the first has a stop of its own.
  expect(heldReplyProblems("a.ts", heldSource(serverWith("a"), serverWith("b"), "server.stop(true); endPending(a); endPending(b);")).problems).toEqual([
    "a.ts:3: endPending(b) does not follow its own .stop(true)",
    "a.ts:2: the server that holds replies in b never ends them after a stop",
  ]);
  // A stop that is only in a comment is no stop.
  expect(heldReplyProblems("a.ts", heldSource(serverWith("pending"), "server.stop(); // not .stop(true)", "endPending(pending);")).problems).toEqual([
    "a.ts:3: endPending(pending) does not follow its own .stop(true)",
    "a.ts:1: the server that holds replies in pending never ends them after a stop",
  ]);
  // A server after an inline comment is still a server.
  expect(heldReplyProblems("a.ts", heldSource(`/* held */ ${serverWith("pending")}`)).problems).toEqual(["a.ts:1: the server that holds replies in pending never ends them after a stop"]);
});

test("heldReplyProblems reads a comment marker inside a string or a template literal as code", () => {
  expect(heldReplyProblems("a.ts", heldSource('const marker = "/* open";', serverWith("pending"))).problems).toEqual([
    "a.ts:2: the server that holds replies in pending never ends them after a stop",
  ]);
  expect(heldReplyProblems("a.ts", heldSource("const text = `a /* b", "c`;", serverWith("pending"))).problems).toEqual([
    "a.ts:3: the server that holds replies in pending never ends them after a stop",
  ]);
  expect(heldReplyProblems("a.ts", heldSource('const url = "http://127.0.0.1"; ' + serverWith("pending"), "server.stop(true);", "endPending(pending);")).problems).toEqual([]);
  // The words in a string are not code: neither a stop nor an end.
  expect(heldReplyProblems("a.ts", heldSource(serverWith("pending"), 'log("server.stop(true); endPending(pending);");')).problems).toEqual([
    "a.ts:1: the server that holds replies in pending never ends them after a stop",
  ]);
});

test("heldReplyProblems reads a regex literal as one token, also with quotes, backticks, or comment markers in it", () => {
  for (const regex of ['/"/', "/'/", "/`/", "/[/*]/", "/^\\/dev\\//"]) {
    expect(heldReplyProblems("a.ts", heldSource(serverWith("pending"), `const r = ${regex}; // endPending(pending)`, "server.stop(true);")).problems).toEqual([
      "a.ts:1: the server that holds replies in pending never ends them after a stop",
    ]);
    expect(heldReplyProblems("a.ts", heldSource(`const r = ${regex};`, serverWith("pending"), "server.stop(true);", "endPending(pending);"))).toEqual({ problems: [], servers: 1 });
  }
  // A slash after a value is a division, not a regex.
  expect(heldReplyProblems("a.ts", heldSource("const half = total / 2; const third = total / 3;", serverWith("pending"), "server.stop(true);", "endPending(pending);")).problems).toEqual([]);
  // A regex after `else` or `do`.
  for (const regex of ["if (a) b(); else /[/*]/.test(s);", "do /[/*]/.test(s); while (false);"]) {
    expect(heldReplyProblems("a.ts", heldSource(regex, serverWith("pending"))).problems).toEqual([
      "a.ts:2: the server that holds replies in pending never ends them after a stop",
    ]);
  }
  // A division after a name, a non-null assertion, an increment or a
  // decrement, or a property named like a keyword, one form to a line: a slash read as a
  // regex would end at the comment and leave its endPending as code.
  for (const division of ["total / 2", "count! / 2", "fn()! / 2", "arr[0]! / 2", "i++ / 2", "i-- / 2", "a.of / 2"]) {
    expect(heldReplyProblems("a.ts", heldSource(`const x = ${division}; // endPending(pending)`, serverWith("pending"))).problems, division).toEqual([
      "a.ts:2: the server that holds replies in pending never ends them after a stop",
    ]);
  }
});

test("heldReplyProblems gives each stop to one endPending, also across lines", () => {
  expect(heldReplyProblems("a.ts", heldSource(serverWith("a"), serverWith("b"), "server.stop(true); endPending(a);", "endPending(b);")).problems).toEqual([
    "a.ts:4: endPending(b) does not follow its own .stop(true)",
    "a.ts:2: the server that holds replies in b never ends them after a stop",
  ]);
  expect(heldReplyProblems("a.ts", heldSource(serverWith("a"), serverWith("b"), "first.stop(true); endPending(a); second.stop(true);", "endPending(b);")).problems).toEqual([]);
});

test("heldReplyProblems keeps the code on both sides of a block comment apart", () => {
  expect(heldReplyProblems("a.ts", heldSource('const f = (r) => { return/* held */untilStopped(pending, handle(r), "stopped"); };'))).toEqual({
    problems: ["a.ts:1: the server that holds replies in pending never ends them after a stop"],
    servers: 1,
  });
  expect(heldReplyProblems("a.ts", heldSource('import { untilStopped/* alias */as hold } from "./fixtures/held-replies";')).problems).toEqual([
    "a.ts:1: imports untilStopped under another name",
  ]);
  expect(heldReplyProblems("a.ts", heldSource(serverWith("pending"), "server.stop(true);", "return/* done */endPending(pending);"))).toEqual({ problems: [], servers: 1 });
});

test("heldReplyProblems fails a call whose set it cannot read and an import under another name", () => {
  expect(heldReplyProblems("a.ts", heldSource("Bun.serve({ fetch: (req) => untilStopped(", "  pending, handle(req), \"stopped\") });", "server.stop(true);", "endPending(pending);")).problems).toEqual([
    "a.ts: 1 untilStopped call(s) whose pending set this check cannot read",
  ]);
  expect(heldReplyProblems("a.ts", heldSource("Bun.serve({ fetch: (req) => untilStopped (pending, handle(req), \"stopped\") });")).problems).toEqual([
    "a.ts:1: the server that holds replies in pending never ends them after a stop",
  ]);
  expect(heldReplyProblems("a.ts", heldSource('import { untilStopped as hold } from "./fixtures/held-replies";')).problems).toEqual([
    "a.ts:1: imports untilStopped under another name",
  ]);
});

// Every test server that holds its replies through `untilStopped` must end them
// with `endPending` once it stops, or a reply a failed test held stays parked
// (RULES.md D7). Most such servers live inside one test, where no runtime
// test reaches them, so this checks their wiring in the source with
// heldReplyProblems. A call through a name that does not say untilStopped,
// such as a local alias, is not checked.
test("every test server that holds replies through untilStopped ends them after its stop", () => {
  const testsRoot = join(REPO_ROOT, "tests");
  const skip = new Set([
    join(testsRoot, "e2e", "fixtures", "held-replies.ts"),
    // The helpers' own unit tests, which hold replies with no server.
    join(testsRoot, "e2e", "tmux-helpers.test.ts"),
  ]);
  const problems: string[] = [];
  let servers = 0;
  for (const relative of new Bun.Glob("**/*.ts").scanSync({ cwd: testsRoot })) {
    if (relative.split("/").includes("node_modules")) continue;
    const path = join(testsRoot, relative);
    if (skip.has(path)) continue;
    const bytes = readFileSync(path);
    // Most files hold no reply: a search of the raw bytes skips them before
    // any decoding.
    if (bytes.indexOf("untilStopped") < 0) continue;
    const text = bytes.toString("utf8");
    if (!/\buntilStopped\b/.test(text)) continue;
    const found = heldReplyProblems(relative, text);
    problems.push(...found.problems);
    servers += found.servers;
  }
  expect(problems).toEqual([]);
  expect(servers).toBeGreaterThanOrEqual(18);
  // It reads every .ts file under tests/, which on a loaded runner can pass
  // Bun's 5 s default.
}, 30_000);

// Every tmux command a test runs names a server of the test's own, never the
// default server or the one TMUX names, so a test never touches the
// developer's tmux.
test("a test's tmux commands name a server of its own and never tmux's default", () => {
  expect(TEST_TMUX_SERVER).toBe(`fx-e2e-${process.pid}`);
  expect(tmuxArgv(["list-sessions"])).toEqual(["tmux", "-L", TEST_TMUX_SERVER, "list-sessions"]);
  expect(tmuxArgv(["list-sessions"], "fx-own")).toEqual(["tmux", "-L", "fx-own", "list-sessions"]);
  expect(tmuxShellCommand(["list-sessions"], "fx own")).toBe("tmux -L 'fx own' 'list-sessions'");
  for (const server of ["default", ""]) {
    expect(() => tmuxArgv(["kill-server"], server)).toThrow("a test's tmux server needs a name of its own");
    expect(() => tmuxShellCommand(["kill-server"], server)).toThrow("a test's tmux server needs a name of its own");
    expect(() => tmux(["kill-server"], { server })).toThrow("a test's tmux server needs a name of its own");
  }
});

tmuxTest("a TmuxSession never reaches the tmux server that TMUX names", async () => {
  // A server of the test's own stands in for the developer's.
  const standIn = `fx-stand-in-${process.pid}-${Date.now()}`;
  const savedTmux = process.env.TMUX;
  const savedPane = process.env.TMUX_PANE;
  let session: TmuxSession | undefined;
  try {
    tmux([...TMUX_NO_CONFIG, "new-session", "-d", "-s", "developer", "sleep 60"], { server: standIn, stdio: "pipe" });
    const socketPath = tmux(["display-message", "-p", "#{socket_path}"], { server: standIn, encoding: "utf8" }).trim();
    const serverPid = tmux(["display-message", "-p", "#{pid}"], { server: standIn, encoding: "utf8" }).trim();
    process.env.TMUX = `${socketPath},${serverPid},0`;
    process.env.TMUX_PANE = "%0";

    session = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0 });

    expect(session.server).toBe(TEST_TMUX_SERVER);
    expect(tmuxStatus(["has-session", "-t", session.name], { stdio: "pipe" })).toBe(0);
    expect(tmux(["list-sessions", "-F", "#{session_name}"], { server: standIn, encoding: "utf8" }).trim()).toBe("developer");
  } finally {
    if (savedTmux === undefined) delete process.env.TMUX;
    else process.env.TMUX = savedTmux;
    if (savedPane === undefined) delete process.env.TMUX_PANE;
    else process.env.TMUX_PANE = savedPane;
    // The session is on the test's shared server; the stand-in goes after it.
    await stopSessionsAndServer(standIn, session);
  }
});

test("the tmux call scan finds each form of a tmux command a test runs itself", () => {
  const found = directTmuxCalls;
  for (const source of [
    'execFileSync("tmux", ["kill-server"]);',
    'spawnSync("tmux", ["has-session", "-t", name]);',
    'execSync(`tmux capture-pane -t ${name} -p`);',
    'Bun.spawn(["tmux", "attach-session", "-t", name]);',
    'const script = ["exec tmux send-keys -t x -H 1b"];',
    'run("a && tmux wait-for done");',
    'TMUX_TMPDIR="$dir" tmux kill-server',
    "tmux -L x list-sessions",
    // By path, with no command, after a pipe, command, or env, and by an
    // alias or a prefix tmux takes.
    'execFileSync("/usr/bin/tmux", ["list-sessions"]);',
    'Bun.spawn(["/opt/homebrew/bin/tmux", "ls"]);',
    'Bun.spawn(["tmux"]);',
    'run("printf x | tmux load-buffer -");',
    'run("command tmux ls");',
    'run("env TMUX_TMPDIR=/tmp/x tmux kill-ser");',
    "`tmux capturep -p -t ${name}`",
    // An option that is a digit, attached, or in a cluster, and tmux after a wrapper.
    'execSync("tmux -2 kill-server");',
    'execSync("tmux -Ldefault kill-server");',
    'execSync("tmux -uS /tmp/tmux-1000/default kill-server");',
    'execSync("env -u TMUX tmux kill-server");',
    "TMUX_TMPDIR=/tmp/x tmux kill-server",
    'Bun.spawn(["env", "-u", "TMUX", "tmux", "kill-server"]);',
    "timeout 10 tmux ls",
  ]) {
    expect(found(source), source).toEqual([1]);
  }
  expect(found('first();\nexecFileSync(\n  "tmux",\n  ["send-keys", "-t", name],\n);')).toEqual([2]);
  for (const source of [
    // A version query reaches no server, in each form.
    'execFileSync("tmux", ["-V"], { stdio: "ignore" });',
    'execSync("tmux -V");',
    'Bun.spawnSync(["tmux", "-V"]);',
    // The helpers name the test's own server.
    'tmux(["kill-server"], { server: socketName });',
    // A TERM value, a test's name, and prose.
    'expect(hasSemanticSymbol(text, "tmux", "linux")).toBe(true);',
    'test("tmux path-source Vision approval names the image", () => {});',
    "// `tmux capture-pane` reads the whole pane.",
    'throw new Error("tmux session did not exit");',
    'throw new Error("tmux has no clipboard here");',
    'const term = "tmux-256color";',
    '"2. resize the window to 70x24",',
  ]) {
    expect(found(source), source).toEqual([]);
  }
});

test("the tmux call scan catches the cases the tmux-door rule catches", () => {
  // scripts/tests/test_check_boundaries.py runs the same cases through the
  // tmux-door rule of scripts/check_boundaries.py.
  const cases = JSON.parse(readFileSync(join(REPO_ROOT, "scripts/tmux_scan_cases.json"), "utf8")) as {
    shell: { catch: string[]; pass: string[] };
    argv: { catch: string[][]; pass: string[][] };
  };
  const shell = (text: string) => `run(${JSON.stringify(text)});`;
  const argv = (words: string[]) => `Bun.spawn(${JSON.stringify(words)});`;
  for (const source of [...cases.shell.catch.map(shell), ...cases.argv.catch.map(argv)]) {
    expect(directTmuxCalls(source), source).toEqual([1]);
  }
  for (const source of [...cases.shell.pass.map(shell), ...cases.argv.pass.map(argv)]) {
    expect(directTmuxCalls(source), source).toEqual([]);
  }
});

// The files that run tmux themselves: the helpers and their own tests, which
// check the commands the helpers build, and the CI runner, which names only
// the sockets under each file's own TMUX_TMPDIR. The simulator's tmux runs in
// its virtual machine, or on a Mac with a TMUX_TMPDIR and a name of its own.
const TMUX_DOORS = new Set(["tests/e2e/tmux-helpers.ts", "tests/e2e/tmux-helpers.test.ts", "tests/e2e/ci-run-files.sh", "tests/sim/fx.ts", "tests/sim/mac/box.ts"]);

test("the helpers refuse a server that is not the caller's own, however a call names it", () => {
  for (const server of ["", "default", "../tmux-1000/default", "/tmp/tmux-1000/default"]) {
    expect(() => tmuxArgv(["list-sessions"], server), server).toThrow("needs a name of its own");
  }
  for (const args of [
    ["-L", "default", "list-sessions"],
    ["-S", "/tmp/tmux-1000/default", "list-sessions"],
    ["-f", "/dev/null", "-Ldefault", "list-sessions"],
    ["-uS", "/tmp/tmux-1000/default", "list-sessions"],
    // A value option at the end of a cluster takes the next word, so the
    // option after it is still read.
    ["-uf", "/dev/null", "-L", "default", "list-sessions"],
    ["-2", "-L", "default", "list-sessions"],
  ]) {
    expect(() => tmuxArgv(args), args.join(" ")).toThrow("server option");
    expect(() => tmux(args, { stdio: "pipe" }), args.join(" ")).toThrow("server option");
  }
  // A value attached to its option is the value, even one with an L or S in it.
  expect(tmuxArgv(["-fList.conf", "list-sessions"], "fx-own")).toEqual(["tmux", "-L", "fx-own", "-fList.conf", "list-sessions"]);
  expect(tmuxArgv(["-f", "-S", "new-session"], "fx-own")).toEqual(["tmux", "-L", "fx-own", "-f", "-S", "new-session"]);
  // An option after the command is the command's own, such as capture-pane's
  // start line.
  expect(tmuxArgv(["capture-pane", "-p", "-S", "-"], "fx-own")).toEqual(["tmux", "-L", "fx-own", "capture-pane", "-p", "-S", "-"]);
  expect(tmuxArgv(["-f", "/dev/null", "new-session", "-d"], "fx-own")).toEqual(["tmux", "-L", "fx-own", "-f", "/dev/null", "new-session", "-d"]);
});

test("a tmux shell command takes its whole command as words, and only its command's own words may be shell text", () => {
  // A helper that gave only the start of a command would let text after it
  // name another server.
  expect(tmuxShellCommand(["wait-for", "-S", "done"], "fx-own")).toBe("tmux -L 'fx-own' 'wait-for' '-S' 'done'");
  expect(tmuxShellCommand(["send-keys", "-t", shellWord('"$target"'), "-H", shellWord('"$@"')], "fx-own")).toBe(
    `tmux -L 'fx-own' 'send-keys' '-t' "$target" '-H' "$@"`,
  );
  expect(tmuxShellCommand(["-f", "/dev/null", "new-session", "-d"], "fx-own")).toBe("tmux -L 'fx-own' '-f' '/dev/null' 'new-session' '-d'");
  for (const args of [
    ["-L", "default", "list-sessions"],
    ["-uS", "/tmp/tmux-1000/default", "list-sessions"],
    [shellWord("-L default list-sessions")],
    [shellWord("list-sessions")],
    ["-f", "/dev/null", shellWord("-L default list-sessions")],
    ["-uf", "/dev/null", shellWord("-L default list-sessions")],
    ["-f", shellWord("$conf"), "list-sessions"],
    ["--", shellWord("-L default list-sessions")],
    [],
  ]) {
    expect(() => tmuxShellCommand(args), JSON.stringify(args)).toThrow();
  }
  // The shell runs the command on the helper's server: the words reach tmux
  // as written.
  const shown = execFileSync("/bin/sh", ["-c", `printf '%s\\n' ${tmuxShellCommand(["display-message", "-p", "#{pane_width}x#{pane_height}"], "fx own").slice("tmux ".length)}`], {
    encoding: "utf8",
  });
  expect(shown.split("\n")).toEqual(["-L", "fx own", "display-message", "-p", "#{pane_width}x#{pane_height}", ""]);
});

test("no file under tests/ or benchmarks/ runs tmux except through tmux-helpers.ts", () => {
  const found: string[] = [];
  const walk = (folder: string) => {
    for (const name of readdirSync(join(REPO_ROOT, folder))) {
      if (name === "node_modules") continue;
      const path = `${folder}/${name}`;
      if (statSync(join(REPO_ROOT, path)).isDirectory()) walk(path);
      else if (/\.(?:[cm]?[jt]s|tsx|sh)$/.test(name) && !TMUX_DOORS.has(path)) {
        const bytes = readFileSync(join(REPO_ROOT, path));
        // Each pattern names tmux: a search of the raw bytes skips a file
        // without it before any decoding.
        if (bytes.indexOf("tmux") < 0) continue;
        for (const line of directTmuxCalls(bytes.toString("utf8"))) found.push(`${path}:${line}`);
      }
    }
  };
  walk("tests");
  walk("benchmarks");
  expect(found).toEqual([]);
  // It reads every source file under tests/ and benchmarks/, which on a
  // loaded runner can pass Bun's 5 s default.
}, 30_000);

// The cleanup rule of this file (RULES D7): once a test makes a folder with
// mkdtempSync, it writes no file, starts no process, session, or gateway before the try whose finally removes
// the folder, outside a catch there; and it kills each session it makes in a
// finally after that line, outside a catch there, with kill() or
// stopSessionsAndServer, so the session's launch script goes with it, not only
// its server. The scan reads the source as text, each test from its first line
// to the line that closes it. It skips a line that starts a comment or a
// string, such as a line of a test file that a test writes, and checks the
// statements beside mkdtempSync and inside a try, if, or loop there, not the
// body of a function the test defines there. A test may be indented, as one
// in a loop is; it ends at the first closing line at its own indentation. A
// session made another way, such as one pushed straight onto a list, is left
// to review.
const TEST_START = /^\s*(?:tmuxTest|tmuxFxTest|test)[.(]/;
const TEST_END = /^\s*(?:\}(?:, \w+)?)?\);$/;
const SETUP_CALL =
  /\b(?:writeFileSync|appendFileSync|mkdirSync|symlinkSync|copyFileSync|cpSync|renameSync|chmodSync|spawnSync|execFileSync|execSync|TmuxSession\.create|start\w*Gateway|tmux|Bun\.write)\(/;
// A block whose lines run in line with the code around it, as the body of a
// function defined there does not.
const INLINE_BLOCK =
  /^\s*(?:\}\s*)?(?:try|finally|else|catch(?: \(\w+\))?|(?:(?:else )?if|for(?: await)?|while) \(.*\)) \{$/;
const CLAUSE = /^\s*\} (?:catch(?: \(\w+\))?|finally) \{$/;
const CATCH_CLAUSE = /^\s*\} catch(?: \(\w+\))? \{/;

function isCode(line: string): boolean {
  return !/^\s*(?:\/\/|["'`])/.test(line);
}

function indentOf(line: string): number {
  return /^\s*/.exec(line)![0].length;
}

// The line that closes the block the line at `open` starts: the next line
// that is no deeper than it.
function blockEnd(lines: string[], open: number, last: number): number {
  let index = open + 1;
  while (index <= last && !(lines[index].trim() && indentOf(lines[index]) <= indentOf(lines[open]))) index++;
  return index;
}

// The line after the catch clause at `index`: the line after its block, or
// the next line when the clause closes on its own line.
function afterCatch(lines: string[], index: number, last: number): number {
  const clause = lines[index].trim().slice(1);
  const opened = clause.split("{").length - clause.split("}").length;
  return opened > 0 ? blockEnd(lines, index, last) : index + 1;
}

// Every line inside a finally block from `first` to `last`, nested ones too,
// but not a catch or what is inside it, which runs only when its try throws.
function finallyLines(lines: string[], first: number, last: number): string[] {
  const found: string[] = [];
  for (let index = first; index <= last; ) {
    if (CATCH_CLAUSE.test(lines[index])) {
      index = afterCatch(lines, index, last);
      continue;
    }
    if (lines[index].trim() !== "} finally {") {
      index++;
      continue;
    }
    const end = blockEnd(lines, index, last);
    for (let at = index + 1; at < end; ) {
      if (CATCH_CLAUSE.test(lines[at])) {
        at = afterCatch(lines, at, last);
        continue;
      }
      if (isCode(lines[at])) found.push(lines[at]);
      at++;
    }
    index = end;
  }
  return found;
}

function removesFolder(lines: string[], tryLine: number, last: number, folder: string): boolean {
  const removal = new RegExp(`\\brmSync\\(${folder}\\b`);
  for (let clause = blockEnd(lines, tryLine, last); clause <= last && CLAUSE.test(lines[clause]); ) {
    const end = blockEnd(lines, clause, last);
    if (lines[clause].includes("finally") && finallyLines(lines, clause, end).some((line) => removal.test(line))) return true;
    clause = end;
  }
  return false;
}

// Whether the line at `index` runs as part of the block the folder's line is
// in: each block between them is a try, if, or loop, not a function body.
function runsInline(lines: string[], folder: number, index: number): boolean {
  const base = indentOf(lines[folder]);
  let depth = indentOf(lines[index]);
  for (let at = index - 1; depth > base && at > folder; at--) {
    if (!lines[at].trim() || indentOf(lines[at]) >= depth) continue;
    if (!INLINE_BLOCK.test(lines[at])) return false;
    depth = indentOf(lines[at]);
  }
  return depth === base;
}

// The setup lines after the folder's line, before the try at its depth whose
// finally removes the folder, or to the end of its block when none does.
function setupBeforeTry(lines: string[], folder: number, last: number): number[] {
  const indent = indentOf(lines[folder]);
  const name = /(\w+) = .*mkdtempSync\(/.exec(lines[folder])?.[1];
  const found: number[] = [];
  for (let index = folder + 1; index <= last; index++) {
    const line = lines[index];
    if (line.trim() && indentOf(line) < indent) break;
    const isTry = indentOf(line) === indent && line.trim() === "try {";
    if (isTry && name && removesFolder(lines, index, last, name)) break;
    if (isCode(line) && SETUP_CALL.test(line) && runsInline(lines, folder, index)) found.push(index);
  }
  return found;
}

// A kill counts only in a finally after the line that makes the session, which
// runs on every path from there.
function killsSession(lines: string[], made: number, last: number, session: string): boolean {
  const cleanup = finallyLines(lines, made, last).join("\n");
  if (new RegExp(`\\b${session}\\??\\.kill\\(|stopSessionsAndServer\\([^)]*\\b${session}\\b`).test(cleanup)) return true;
  // A session pushed onto a list that the test stops, as with
  // stopSessionsAndServer(socketName, ...sessions).
  const code = lines.slice(made, last + 1).filter(isCode).join("\n");
  for (const [, list] of code.matchAll(new RegExp(`\\b(\\w+)\\.push\\(${session}\\)`, "g"))) {
    if (new RegExp(`stopSessionsAndServer\\([^)]*\\.\\.\\.${list}\\b`).test(cleanup)) return true;
  }
  return false;
}

// Each gap as "<line>: <test name>: <what>".
function cleanupGaps(source: string): string[] {
  const lines = source.split("\n");
  const gaps: string[] = [];
  let first = -1;
  for (let last = 0; last < lines.length; last++) {
    // A test on one line makes no folder and no session.
    const oneLine = lines[last].endsWith(");");
    if (first < 0) {
      if (TEST_START.test(lines[last]) && !oneLine) first = last;
      continue;
    }
    // A test that closes in a form TEST_END does not know would hide the
    // next one inside it.
    if (TEST_START.test(lines[last])) {
      gaps.push(`${first + 1}: the scan finds no end of this test`);
      first = oneLine ? -1 : last;
      continue;
    }
    if (!TEST_END.test(lines[last]) || indentOf(lines[last]) !== indentOf(lines[first])) continue;
    const name = /(["'`])(.*?)\1/.exec(lines.slice(first, first + 2).join("\n"))?.[2] ?? "";
    const gap = (index: number, what: string) => gaps.push(`${index + 1}: ${name}: ${what}`);
    for (let index = first; index <= last; index++) {
      if (!isCode(lines[index])) continue;
      if (lines[index].includes("mkdtempSync(")) {
        for (const setup of setupBeforeTry(lines, index, last)) gap(setup, "setup before the try that removes the folder");
      }
      const made = /\b(\w+) = await TmuxSession\.create\(/.exec(lines[index]);
      if (made && !killsSession(lines, index, last, made[1])) gap(index, `${made[1]} is not killed in a finally`);
    }
    first = -1;
  }
  if (first >= 0) gaps.push(`${first + 1}: the scan finds no end of this test`);
  return gaps;
}

// Each planted line is a string on a line of its own, so the scan of this file
// skips it.
const plantedTest = (body: string[]) => ['tmuxTest("plant", async () => {', ...body.map((line) => `  ${line}`), "});"].join("\n");
const plantedFolder = [
  'const dir = mkdtempSync(join(tmpdir(), "fx-plant-"));',
];
const plantedRemoval = [
  "try {",
  "} finally {",
  "  rmSync(dir, { recursive: true, force: true });",
  "}",
];

test("the cleanup scan finds setup before a folder's try and a session its test never kills", () => {
  for (const setup of [
    'writeFileSync(join(dir, "a"), "");',
    'mkdirSync(join(dir, "a"));',
    'execFileSync("git", ["init", dir]);',
    'sessions.push(await TmuxSession.create({ cmd: "sleep 30", cwd: dir }));',
    'gateway = startDynamicFakeGateway(() => "");',
  ]) {
    expect(cleanupGaps(plantedTest([...plantedFolder, setup, ...plantedRemoval])), setup).toEqual([
      "3: plant: setup before the try that removes the folder",
    ]);
    expect(cleanupGaps(plantedTest([...plantedFolder, "try {", `  ${setup}`, ...plantedRemoval.slice(1)])), setup).toEqual([]);
  }
  // The body of a function defined beside the folder, and a line of a file
  // the test writes, run only when called inside the try.
  for (const beside of [
    [
      "const write = () => {",
      '  writeFileSync(join(dir, "a"), "");',
      "};",
    ],
    [
      "const source = [",
      '  `writeFileSync("a", "");`,',
      "];",
    ],
  ]) {
    expect(cleanupGaps(plantedTest([...plantedFolder, ...beside, ...plantedRemoval])), beside.join("\n")).toEqual([]);
  }

  const made = [
    "try {",
    '  session = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });',
    "} finally {",
  ];
  expect(cleanupGaps(plantedTest([...made, '  tmux(["kill-server"], { stdio: "pipe", server: socketName });', "}"]))).toEqual([
    "3: plant: session is not killed in a finally",
  ]);
  for (const stop of [
    "await stopSessionsAndServer(socketName, session);",
    "await session?.kill();",
  ]) {
    expect(cleanupGaps(plantedTest([...made, `  ${stop}`, "}"])), stop).toEqual([]);
  }
  const listed = [
    "try {",
    "  const defaulted = await TmuxSession.create({ startupWaitMs: 0, socketName });",
    "  sessions.push(defaulted);",
    "} finally {",
    "  await stopSessionsAndServer(socketName, ...sessions);",
    "}",
  ];
  expect(cleanupGaps(plantedTest(listed))).toEqual([]);

  const unclosed = [
    'test("open", () => {',
    "}",
    'test("next", () => {});',
  ];
  expect(cleanupGaps(unclosed.join("\n"))).toEqual(["1: the scan finds no end of this test"]);
  expect(cleanupGaps(unclosed.slice(0, 2).join("\n"))).toEqual(["1: the scan finds no end of this test"]);
  expect(cleanupGaps(unclosed.slice(2).join("\n"))).toEqual([]);
});

test("the cleanup scan counts only the try whose finally removes the folder", () => {
  // A try whose finally does not remove the folder, such as one that only
  // restores TMPDIR, does not protect the setup inside it or after it.
  const restoring = [
    "try {",
    '  writeFileSync(join(dir, "a"), "");',
    "} finally {",
    "  process.env.TMPDIR = savedTmpdir;",
    "}",
  ];
  expect(cleanupGaps(plantedTest([...plantedFolder, ...restoring, ...plantedRemoval]))).toEqual([
    "4: plant: setup before the try that removes the folder",
  ]);
  const restored = [
    "try {",
    "} finally {",
    "  process.env.TMPDIR = savedTmpdir;",
    "}",
    'writeFileSync(join(dir, "a"), "");',
  ];
  expect(cleanupGaps(plantedTest([...plantedFolder, ...restored, ...plantedRemoval]))).toEqual([
    "7: plant: setup before the try that removes the folder",
  ]);
  // A folder that no try removes leaves every setup line unprotected.
  expect(cleanupGaps(plantedTest([...plantedFolder, 'writeFileSync(join(dir, "a"), "");']))).toEqual([
    "3: plant: setup before the try that removes the folder",
  ]);
  // The removal may sit in a try nested in the finally, after a kill.
  const nested = [
    "try {",
    "} finally {",
    "  try {",
    "    await session?.kill();",
    "  } finally {",
    "    rmSync(dir, { recursive: true, force: true });",
    "  }",
    "}",
  ];
  expect(cleanupGaps(plantedTest([...plantedFolder, ...nested]))).toEqual([]);
});

for (const setup of [
  'tmux(["new-session", "-d", "-s", "plant"], { server: socketName });',
  'await Bun.write(join(dir, "a"), "");',
]) {
  test(`the cleanup scan finds ${setup.replace(/^await /, "").split("(")[0]}( before the folder's try`, () => {
    expect(cleanupGaps(plantedTest([...plantedFolder, setup, ...plantedRemoval]))).toEqual([
      "3: plant: setup before the try that removes the folder",
    ]);
    expect(cleanupGaps(plantedTest([...plantedFolder, "try {", `  ${setup}`, ...plantedRemoval.slice(1)]))).toEqual([]);
  });
}

test("the cleanup scan counts a kill only in a finally", () => {
  // A kill on the happy path only, inside the try, leaves the session alive
  // when the test fails before it.
  const happyPathKill = [
    "try {",
    '  session = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });',
    "  await session.kill();",
    "} finally {",
    '  tmux(["kill-server"], { stdio: "pipe", server: socketName });',
    "}",
  ];
  expect(cleanupGaps(plantedTest(happyPathKill))).toEqual(["3: plant: session is not killed in a finally"]);
  const happyPathStop = [
    "try {",
    "  const defaulted = await TmuxSession.create({ startupWaitMs: 0, socketName });",
    "  sessions.push(defaulted);",
    "  await stopSessionsAndServer(socketName, ...sessions);",
    "} finally {",
    "}",
  ];
  expect(cleanupGaps(plantedTest(happyPathStop))).toEqual(["3: plant: defaulted is not killed in a finally"]);
});

test("the cleanup scan finds setup inside else if and for await blocks before the folder's try", () => {
  const branches = [
    "if (first) {",
    "} else if (second) {",
    '  writeFileSync(join(dir, "a"), "");',
    "}",
  ];
  expect(cleanupGaps(plantedTest([...plantedFolder, ...branches, ...plantedRemoval]))).toEqual([
    "5: plant: setup before the try that removes the folder",
  ]);
  const looped = [
    "for await (const line of lines) {",
    '  writeFileSync(join(dir, "a"), line);',
    "}",
  ];
  expect(cleanupGaps(plantedTest([...plantedFolder, ...looped, ...plantedRemoval]))).toEqual([
    "4: plant: setup before the try that removes the folder",
  ]);
});

test("the cleanup scan counts only a finally after the session is made, and not its catch blocks", () => {
  // A session made again after the finally that killed the first one has no
  // finally of its own.
  const remade = [
    "try {",
    '  session = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });',
    "} finally {",
    "  await session?.kill();",
    "}",
    'session = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });',
  ];
  expect(cleanupGaps(plantedTest(remade))).toEqual(["7: plant: session is not killed in a finally"]);
  // A catch inside the finally runs only when its try throws.
  const killedInCatch = [
    "try {",
    '  session = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });',
    "} finally {",
    "  try {",
    '    tmux(["kill-server"], { stdio: "pipe", server: socketName });',
    "  } catch {",
    "    await session?.kill();",
    "  }",
    "}",
  ];
  expect(cleanupGaps(plantedTest(killedInCatch))).toEqual(["3: plant: session is not killed in a finally"]);
  const removedInCatch = [
    "try {",
    '  writeFileSync(join(dir, "a"), "");',
    "} finally {",
    "  try {",
    "    await session?.kill();",
    "  } catch (error) {",
    "    rmSync(dir, { recursive: true, force: true });",
    "  }",
    "}",
  ];
  expect(cleanupGaps(plantedTest([...plantedFolder, ...removedInCatch]))).toEqual([
    "4: plant: setup before the try that removes the folder",
  ]);
});

test("the cleanup scan skips a catch on one line and a finally inside a catch", () => {
  const made = [
    "try {",
    '  session = await TmuxSession.create({ cmd: "sleep 30", startupWaitMs: 0, socketName });',
  ];
  const wrote = [
    "try {",
    '  writeFileSync(join(dir, "a"), "");',
  ];
  const kill = "await session?.kill();";
  const removal = "rmSync(dir, { recursive: true, force: true });";
  // A finally inside a catch runs only when that catch does.
  const finallyInCatch = (cleanup: string) => [
    "} finally {",
    "  try {",
    "    process.env.TMPDIR = savedTmpdir;",
    "  } catch {",
    "    try {",
    "    } finally {",
    `      ${cleanup}`,
    "    }",
    "  }",
    "}",
  ];
  const oneLineCatch = (cleanup: string) => [
    "} finally {",
    "  try {",
    "    process.env.TMPDIR = savedTmpdir;",
    `  } catch (error) { ${cleanup} }`,
    "}",
  ];
  const topLevelCatch = [
    "} catch {",
    "  try {",
    "  } finally {",
    `    ${kill}`,
    "  }",
    "}",
  ];
  for (const cleanup of [finallyInCatch(kill), oneLineCatch(kill), topLevelCatch]) {
    expect(cleanupGaps(plantedTest([...made, ...cleanup])), cleanup.join("\n")).toEqual([
      "3: plant: session is not killed in a finally",
    ]);
  }
  for (const cleanup of [finallyInCatch(removal), oneLineCatch(removal)]) {
    expect(cleanupGaps(plantedTest([...plantedFolder, ...wrote, ...cleanup])), cleanup.join("\n")).toEqual([
      "4: plant: setup before the try that removes the folder",
    ]);
  }
  // A catch on one line ends there, and the cleanup after it still counts.
  const afterOneLineCatch = [
    "} finally {",
    "  try {",
    "    process.env.TMPDIR = savedTmpdir;",
    "  } catch {}",
    `  ${kill}`,
    "}",
  ];
  expect(cleanupGaps(plantedTest([...made, ...afterOneLineCatch]))).toEqual([]);
  // A finally after a catch in the finally runs on every path.
  const finallyAfterCatch = [
    "} finally {",
    "  try {",
    "    process.env.TMPDIR = savedTmpdir;",
    "  } catch {",
    "  } finally {",
    `    ${removal}`,
    "  }",
    "}",
  ];
  expect(cleanupGaps(plantedTest([...plantedFolder, ...wrote, ...finallyAfterCatch]))).toEqual([]);
});

test("the cleanup scan checks a test indented inside a loop", () => {
  const looped = [
    "for (const name of names) {",
    '  test(`plant ${name}`, () => {',
    '    const dir = mkdtempSync(join(tmpdir(), "fx-plant-"));',
    '    writeFileSync(join(dir, "a"), "");',
    "  });",
    "}",
  ];
  expect(cleanupGaps(looped.join("\n"))).toEqual(["4: plant ${name}: setup before the try that removes the folder"]);
});

test("every test in this file removes its folder and kills its sessions on every path", () => {
  expect(cleanupGaps(readFileSync(import.meta.path, "utf8"))).toEqual([]);
});

test("terminalModeWithoutPendin clears only Darwin PENDIN (0x20000000) and keeps every other bit and field exact", () => {
  const before =
    "gfmt1:cflag=4b00:iflag=6b02:lflag=5cf:oflag=3:discard=f:dsusp=19:eof=4:eol=0:eol2=ff:erase=7f:intr=3:kill=15:lnext=16:min=1:quit=1c:reprint=12:start=11:status=14:stop=13:susp=1a:time=0:werase=17:ispeed=38400:ospeed=38400";
  const withPendin = before.replace("lflag=5cf", "lflag=200005cf");
  expect(terminalModeWithoutPendin(withPendin)).toBe(before);
  expect(terminalModeWithoutPendin(before)).toBe(before);
  expect(terminalModeWithoutPendin("gfmt1:lflag=20000000:oflag=3")).toBe("gfmt1:lflag=0:oflag=3");

  // Every other lflag bit must still cause a mismatch: -icanon (0x100),
  // -echo (0x8), -isig (0x80), adjacent high bit (0x40000000), and bit 32+.
  for (const leaked of ["200004cf", "200005c7", "2000054f", "600005cf", "1200005cf"]) {
    expect(terminalModeWithoutPendin(before.replace("lflag=5cf", `lflag=${leaked}`))).not.toBe(before);
  }

  // Every other stty -g field must still cause a mismatch.
  for (const [orig, changed] of [
    ["cflag=4b00", "cflag=4b01"],
    ["iflag=6b02", "iflag=6b00"],
    ["oflag=3", "oflag=2"],
    ["min=1", "min=0"],
    ["time=0", "time=1"],
    ["ispeed=38400", "ispeed=9600"],
    ["ospeed=38400", "ospeed=9600"],
  ]) {
    expect(terminalModeWithoutPendin(withPendin.replace(orig, changed))).not.toBe(before);
  }

  // Linux stty -g (non-gfmt1) passes through unchanged.
  const linux = "4500:5:bf:8a3b:3:1c:7f:15:4:0:1:0:11:13:1a:0:12:f:17:16:0:0:0:0:0:0:0:0:0:0:0:0:0:0:0:0";
  expect(terminalModeWithoutPendin(linux)).toBe(linux);
  expect(terminalModeWithoutPendin("4500:5:bf:200005cf:3")).toBe("4500:5:bf:200005cf:3");
});

test("sendInterruptEscapePair does not send a third Escape when the confirm repaint takes 350ms", async () => {
  const sent: string[] = [];
  let secondSentAt = 0;
  const fake = {
    async sendKeys(keys: string) {
      sent.push(keys);
      if (sent.length === 2) secondSentAt = Date.now();
    },
    async waitForText() {
      return "esc again to interrupt";
    },
    async waitForPane(predicate: (pane: string) => boolean) {
      const pane = await this.capturePane();
      if (!predicate(pane)) throw new Error("unexpected pane state");
      return pane;
    },
    async capturePane() {
      return secondSentAt > 0 && Date.now() - secondSentAt >= 350
        ? "Cancelled"
        : "esc again to interrupt";
    },
  };
  await TmuxSession.prototype.sendInterruptEscapePair.call(fake as unknown as TmuxSession, 2_000);
  expect(sent).toEqual(["Escape", "Escape"]);
});

test("sendInterruptEscapePair retries once when the second Escape re-arms and waits for the hint to clear", async () => {
  const sent: string[] = [];
  let pollsAfterThird = 0;
  let cleared = false;
  const fake = {
    async sendKeys(keys: string) {
      sent.push(keys);
    },
    async waitForText() {
      return "esc again to interrupt";
    },
    async waitForPane(predicate: (pane: string) => boolean) {
      for (let attempt = 0; attempt < 10; attempt += 1) {
        const pane = await this.capturePane();
        if (predicate(pane)) return pane;
        await Promise.resolve();
      }
      throw new Error("timed out waiting for pane");
    },
    async capturePane() {
      if (sent.length >= 3) {
        pollsAfterThird += 1;
        if (pollsAfterThird >= 3) {
          cleared = true;
          return "Cancelled";
        }
      }
      return "esc again to interrupt";
    },
  };
  await TmuxSession.prototype.sendInterruptEscapePair.call(fake as unknown as TmuxSession, 2_000);
  expect(sent).toEqual(["Escape", "Escape", "Escape"]);
  expect(pollsAfterThird).toBe(3);
  expect(cleared).toBe(true);
});
