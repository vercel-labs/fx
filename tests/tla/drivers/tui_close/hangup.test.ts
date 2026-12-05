// Drives the built fx through HangupClose.tla's closed window with an
// instance's turn running and main idle.
//
// TLC checks the model first: under hangup-design-a.cfg every running turn
// resumes clean (RunningResumes), and under hangup-current.cfg, fx before the
// change, a hang-up while only another agent runs breaks that rule. The real
// run then puts fx in that state: main idle, an instance's request held at the
// fake gateway, and the window closed. fx starts with SIGHUP blocked, so it sees
// only its terminal hanging up (`App.closeOnHangup`), not the signal's closer.
// The next launch opens the instance's session, and its request must go out
// again, as RunningResumes says.
//
//   bun test ./tests/tla/drivers/tui_close/hangup.test.ts
//
// Needs tmux, python3, Java with tla2tools.jar, and a built fx (FX_TLA_BIN or
// zig-out/bin/fx).
import { expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { TLA_ROOT, runTlc } from "../lib/tlc";
import { artifacts, binary, shellQuote, targetHelpers, targetModule } from "../lib/context";

const TIMEOUT = 30_000;
const INSTANCE_PROMPT = "Instance task held when the window closes.";
const RESUMED_TEXT = "INSTANCE_TURN_RESUMED";
const BLOCK_SIGHUP =
  "python3 -c 'import os, signal, sys; signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGHUP}); os.execvp(sys.argv[1], sys.argv[1:])'";

function canRun(): boolean {
  try {
    execFileSync("tmux", ["-V"], { stdio: "ignore" });
    execFileSync("python3", ["--version"], { stdio: "ignore" });
    return true;
  } catch {
    return false;
  }
}

function within<T>(event: Promise<T>, label: string, ms = TIMEOUT): Promise<T> {
  return Promise.race([
    event,
    new Promise<T>((_, reject) => setTimeout(() => reject(new Error(`timed out waiting for ${label}`)), ms)),
  ]);
}

function sessionWithPrompt(saved: any, home: string, prompt: string): string | null {
  if (!existsSync(saved.storeRoot(home))) return null;
  for (const id of saved.savedSessionIds(home)) {
    const text = readFileSync(join(saved.sessionDir(home, id), "log.jsonl"), "utf8");
    if (text.includes(prompt)) return id;
  }
  return null;
}

test.skipIf(!canRun())("a closed window resumes an instance's turn that ran while main was idle", async () => {
  const dir = join(artifacts, "hangup-tlc");
  const design = await runTlc(join(dir, "design-a"), "HangupClose", "hangup-design-a.cfg", ["HangupClose.tla", "hangup-design-a.cfg"], join(TLA_ROOT, "tui_close"));
  expect(design.exitCode).toBe(0);
  expect(design.violated).toBeNull();
  const current = await runTlc(join(dir, "current"), "HangupClose", "hangup-current.cfg", ["HangupClose.tla", "hangup-current.cfg"], join(TLA_ROOT, "tui_close"));
  expect(current.violated).toBe("RunningResumes");

  const helpers = await targetHelpers();
  const saved = await targetModule("saved-sessions.ts");
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-hangup-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }));
  let instanceRequests = 0;
  let heldNow = () => {};
  const held = new Promise<void>((resolve) => (heldNow = resolve));
  let resumedNow = () => {};
  const resumed = new Promise<void>((resolve) => (resumedNow = resolve));
  const gateway = helpers.startDynamicFakeGateway(async (body: string) => {
    if (body.includes(INSTANCE_PROMPT)) {
      instanceRequests += 1;
      if (instanceRequests === 1) {
        heldNow();
        return new Promise<Response>(() => {});
      }
      resumedNow();
      return helpers.fakeGatewayFinalText(RESUMED_TEXT);
    }
    return helpers.fakeGatewayFinalText("UNRELATED");
  });
  const env = {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-tui-hangup-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    NO_COLOR: "1",
  };
  let session: any = null;
  try {
    session = await helpers.TmuxSession.create({
      cmd: `${BLOCK_SIGHUP} ${shellQuote(binary)}`,
      cwd: workspace,
      env,
      stderrPath: join(root, "stderr.log"),
      width: 100,
      height: 32,
    });
    await session.waitForComposer(TIMEOUT);
    // Another instance takes the screen and starts a turn; main stays idle.
    await session.sendText("/launch");
    await session.waitForComposer(TIMEOUT);
    await session.sendText(INSTANCE_PROMPT);
    await within(held, "the instance's held request");
    const pid = session.processPid();
    await session.kill();
    session = null;
    await within(
      new Promise<void>((resolve) => {
        const tick = setInterval(() => {
          try {
            process.kill(pid, 0);
          } catch {
            clearInterval(tick);
            resolve();
          }
        }, 20);
      }),
      "fx to exit after its window closed",
    );

    const id = sessionWithPrompt(saved, home, INSTANCE_PROMPT);
    expect(id).not.toBeNull();
    session = await helpers.TmuxSession.create({
      cmd: `${shellQuote(binary)} --resume ${shellQuote(id!)}`,
      cwd: workspace,
      env,
      stderrPath: join(root, "resumed-stderr.log"),
      width: 100,
      height: 32,
    });
    await session.waitForComposer(TIMEOUT);
    // RunningResumes: the instance's request goes out again on its own.
    await within(resumed, "the instance's request to resume (RunningResumes)");
    await session.waitForText(RESUMED_TEXT, TIMEOUT);
    expect(instanceRequests).toBe(2);
    expect(readFileSync(join(root, "stderr.log"), "utf8")).toBe("");
    expect(readFileSync(join(root, "resumed-stderr.log"), "utf8")).toBe("");
  } finally {
    if (session) await session.kill();
    gateway.stop();
    rmSync(root, { recursive: true, force: true });
  }
}, TIMEOUT * 4);

// The turn's end after the close's save (`tests/tla/recovery/HeadlessClose.tla`
// NoStepAfterClose, CloseResumes): SIGTERM closes fx while main's request is
// on the wire, and the closer holds after its save. Esc then cancels the turn,
// but its cancelled end holds where the session saves it, so the turn stays
// open and clean for the next launch.
test.skipIf(!canRun())("Esc after a SIGTERM close's save leaves main's turn open and clean", async () => {
  const helpers = await targetHelpers();
  const saved = await targetModule("saved-sessions.ts");
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-late-esc-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }));
  const prompt = "Main task held when Esc comes after the close.";
  let heldNow = () => {};
  const held = new Promise<void>((resolve) => (heldNow = resolve));
  const gateway = helpers.startDynamicFakeGateway(async (body: string) => {
    if (body.includes(prompt)) {
      heldNow();
      return new Promise<Response>(() => {});
    }
    return helpers.fakeGatewayFinalText("UNRELATED");
  });
  const closerHeld = join(root, "closer-held");
  const closerRelease = join(root, "closer-release");
  const trace = join(root, "trace.log");
  const env = {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-tui-late-esc-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    NO_COLOR: "1",
    FX_TRACE_LOG: trace,
    FX_TEST_CLOSER_FINISH_HELD: closerHeld,
    FX_TEST_CLOSER_FINISH_RELEASE: closerRelease,
  };
  const text = (path: string) => (existsSync(path) ? readFileSync(path, "utf8") : "");
  const until = (ready: () => boolean, label: string) =>
    within(
      new Promise<void>((resolve) => {
        const tick = setInterval(() => {
          if (!ready()) return;
          clearInterval(tick);
          resolve();
        }, 20);
      }),
      label,
    );
  // The reason of the turn's `turn_interrupted` line, "completed", or null
  // for a turn left open.
  const turnEnd = (log: string) => {
    let end: string | null = null;
    for (const line of log.split("\n")) {
      if (!line.trim()) continue;
      const entry = JSON.parse(line);
      if (entry.kind === "turn_started") end = null;
      if (entry.kind === "turn_interrupted") end = entry.reason;
      if (entry.kind === "turn_completed") end = "completed";
    }
    return end;
  };
  let session: any = null;
  try {
    session = await helpers.TmuxSession.create({ cmd: shellQuote(binary), cwd: workspace, env, stderrPath: join(root, "stderr.log"), width: 100, height: 32 });
    await session.waitForComposer(TIMEOUT);
    await session.sendText(prompt);
    await within(held, "main's held request");
    const pid = session.processPid();
    process.kill(pid, "SIGTERM");
    await until(() => existsSync(closerHeld), "the closer to hold after its save");
    const id = sessionWithPrompt(saved, home, prompt);
    expect(id).not.toBeNull();
    const logPath = join(saved.sessionDir(home, id!), "log.jsonl");
    await session.sendKeys("Escape");
    await session.sendKeys("Escape");
    // Waits until the cancelled end holds, or the cancel ended the turn.
    const holds = () => text(trace).includes("event=close_hold step=turn_end");
    await until(() => holds() || turnEnd(text(logPath)) !== null, "the cancelled end to hold, or the turn to end");
    const endAtHold = turnEnd(text(logPath));
    writeFileSync(closerRelease, "");
    await until(() => {
      try {
        process.kill(pid, 0);
        return false;
      } catch {
        return true;
      }
    }, "fx to end once the closer goes on");
    const log = text(logPath);
    expect({ rule: "CloseResumes", endAtHold, end: turnEnd(log) }).toEqual({ rule: "CloseResumes", endAtHold: null, end: null });
    expect(holds()).toBe(true);
    expect(text(join(root, "stderr.log"))).not.toContain("panic");
  } finally {
    if (session) await session.kill();
    gateway.stop();
    rmSync(root, { recursive: true, force: true });
  }
}, TIMEOUT * 3);
