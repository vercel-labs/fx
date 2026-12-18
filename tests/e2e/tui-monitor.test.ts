// The `monitor` tool in the terminal UI: a command the agent starts once, whose
// output reaches it as messages from the command, with no model call while the
// command is quiet. The fake gateway scripts the model; the commands are real.
import { expect, test } from "bun:test";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { pidWrittenTo, processAlive, signalProcess } from "./process-alive";
import { Profile } from "./shell-sessions";
import { fakeGatewayFinalText, fakeGatewayToolCall, heldFakeGatewayFinalText, startUpgradeServer, tmuxAvailable } from "./tmux-helpers";

const TIMEOUT = 120_000;
// A poller that records its pid and prints one line a second.
const POLLER = "echo $$ > pid.txt; i=0; while true; do i=$((i+1)); echo tick-$i; sleep 1; done";
// A command that starts with this prints nothing until the test opens the gate.
// The scripted answers go out in order, one for each request. A first line that
// came while the start turn still ran would ride in that turn's next request
// and use up one answer early, so a test opens the gate only after the start
// turn has answered and ended, and the first line then starts a turn of its own.
const GATE = "while [ ! -e go ]; do sleep 0.1; done";
const GATED_POLLER = `echo $$ > pid.txt; ${GATE}; i=0; while true; do i=$((i+1)); echo tick-$i; sleep 1; done`;

function openGate(profile: Profile) {
  writeFileSync(join(profile.workspace, "go"), "");
}

function scenario(name: string, body: (profile: Profile) => Promise<void>, bin: string = FX_BIN) {
  test.skipIf(!tmuxAvailable())(name, async () => {
    const profile = new Profile(name.replace(/[^A-Za-z0-9]+/g, "-").slice(0, 32), bin);
    let passed = false;
    try {
      profile.settings(ON);
      await body(profile);
      passed = true;
    } finally {
      await profile.close(!passed);
    }
  }, TIMEOUT);
}

const TRACED = { FX_TRACE_SCOPES: "wiring,monitor" };
// The monitor tool is an experiment, off unless the profile turns it on.
const ON = { experimental: { monitor: true } };

/// The tools the model was offered in the last request fx sent it.
function offeredTools(profile: Profile): string[] {
  const bodies = profile.gateway.requests.map((request) => request.body);
  for (const text of bodies.reverse()) {
    try {
      const tools = JSON.parse(text).tools;
      if (Array.isArray(tools) && tools.length > 0) return tools.map((tool: { name: string }) => tool.name);
    } catch {}
  }
  return [];
}

/// The toolbox menu of the last request that had one, as the model reads it.
function toolboxMenu(profile: Profile): string {
  const strings = (value: unknown): string[] =>
    typeof value === "string" ? [value]
      : Array.isArray(value) ? value.flatMap(strings)
      : value !== null && typeof value === "object" ? Object.values(value).flatMap(strings)
      : [];
  for (const body of profile.gateway.requests.map((request) => request.body).reverse()) {
    let text = "";
    try {
      text = strings(JSON.parse(body)).join("\n");
    } catch {}
    const start = text.indexOf("<toolbox>");
    if (start >= 0) return text.slice(start, text.indexOf("</toolbox>", start));
  }
  return "";
}

/// The result the model got for tool call `id`, as JSON text, from the last
/// request that carried it.
function toolResult(profile: Profile, id: string): string {
  for (const body of profile.gateway.requests.map((request) => request.body).reverse()) {
    let prompt: Array<{ role?: string; content?: unknown }> = [];
    try {
      prompt = JSON.parse(body).prompt ?? [];
    } catch {}
    for (const message of prompt) {
      if (message.role !== "tool" || !Array.isArray(message.content)) continue;
      for (const part of message.content as Array<Record<string, unknown>>) {
        if (part.toolCallId === id) return JSON.stringify(part.output ?? part.result ?? part);
      }
    }
  }
  return "";
}

/// The monitor trace lines fx wrote that say `what`, such as `event=event`.
function monitorTrace(profile: Profile, what: string): string[] {
  if (!existsSync(profile.wiring)) return [];
  return readFileSync(profile.wiring, "utf8").split("\n").filter((line) => line.includes("[monitor]") && line.includes(what));
}

/// The requests the model got that carry a monitor's message. A later
/// request holds the earlier messages too, so this counts requests, not events.
function monitorRequests(profile: Profile): string[] {
  return profile.gateway.requests.map((request) => request.body).filter((body) => body.includes('\\"source\\":\\"monitor\\"'));
}

/// The footer's last row: the model line and, on its right, what runs.
function footerRow(pane: string): string {
  return pane.trimEnd().split("\n").at(-1)!.trimEnd();
}

/// Whether `body` is the request of a subagent whose task holds `task`: its
/// own user messages hold the task, and its parent's only quote it.
function subagentRequest(body: string, task: string, parentPrompt: string): boolean {
  const users = (JSON.parse(body).prompt ?? []).filter((message: { role?: string }) => message.role === "user").map((message: unknown) => JSON.stringify(message));
  return users.some((text: string) => text.includes(task)) && !users.some((text: string) => text.includes(parentPrompt));
}

const MONITOR_MENU_LINE = "- monitor: Watch CI, PRs, logs, or deploys, run a command on a schedule, or set a recurring reminder.";

for (const enabled of [false, true]) {
  test.skipIf(!tmuxAvailable())(`the monitor tool is ${enabled ? "listed behind toolbox by default with" : "absent without"} experimental.monitor`, async () => {
    const profile = new Profile(`flag-${enabled ? "on" : "off"}`, FX_BIN);
    let passed = false;
    try {
      // A fresh profile has no setting at all: that is the default.
      if (enabled) profile.settings(ON);
      profile.answer("Say hello.", "HELLO_FLAG");
      const shell = await profile.launch({ env: TRACED });
      await shell.session.sendText("Say hello.");
      await shell.session.waitForText("HELLO_FLAG", 30_000);
      const tools = offeredTools(profile);
      const menu = toolboxMenu(profile);
      expect(tools).toContain("shell");
      // Default placement puts monitor behind toolbox, never in the direct tool list.
      expect(tools).not.toContain("monitor");
      expect(menu.includes(MONITOR_MENU_LINE)).toBe(enabled);
      // Off, nothing of a monitor ran or was kept.
      if (!enabled) {
        expect(monitorTrace(profile, "event=")).toHaveLength(0);
        expect(existsSync(join(profile.home, ".fx", "monitors"))).toBe(false);
      }
      passed = true;
    } finally {
      await profile.close(!passed);
    }
  }, TIMEOUT);
}

test.skipIf(!tmuxAvailable())("with default settings toolbox run monitor starts monitor-1, delivers events, and returns until guidance", async () => {
  const profile = new Profile("default-toolbox-run", FX_BIN);
  let passed = false;
  try {
    profile.settings(ON);
    profile.script("Watch the poller via toolbox.", [
      () => fakeGatewayToolCall("bad_until", "toolbox", { run: "monitor", arguments: { action: "start", command: GATED_POLLER, label: "poll", until: "(?i)tick" } }),
      () => fakeGatewayToolCall("run_start", "toolbox", { run: "monitor", arguments: { action: "start", command: GATED_POLLER, label: "poll" } }),
      () => fakeGatewayFinalText("TOOLBOX_STARTED"),
      () => fakeGatewayFinalText("TOOLBOX_SAW_TICK"),
    ]);
    const shell = await profile.launch({ env: TRACED });
    await shell.session.sendText("Watch the poller via toolbox.");
    await shell.session.waitForReplyAndTurnEnd("TOOLBOX_STARTED", 30_000);
    expect(offeredTools(profile)).not.toContain("monitor");
    expect(toolboxMenu(profile)).toContain(MONITOR_MENU_LINE);
    const badResult = (JSON.parse(toolResult(profile, "bad_until")) as { value: string }).value;
    expect(badResult).toContain('"(?i)" at byte 0');
    expect(badResult).toContain("[Ee]rror");
    expect(monitorTrace(profile, "event=start id=monitor-1")).toHaveLength(1);
    openGate(profile);
    await shell.session.waitForText("TOOLBOX_SAW_TICK", 30_000);
    expect(monitorRequests(profile).at(-1)).toContain("tick-1");
    passed = true;
  } finally {
    await profile.close(!passed);
  }
}, TIMEOUT);

test.skipIf(!tmuxAvailable())("tool_placement.monitor always restores the monitor tool to every request", async () => {
  const profile = new Profile("direct-override", FX_BIN);
  let passed = false;
  try {
    profile.settings({ ...ON, tool_placement: { monitor: "always" } });
    profile.answer("Say hello.", "HELLO_DIRECT");
    const shell = await profile.launch({ env: TRACED });
    await shell.session.sendText("Say hello.");
    await shell.session.waitForText("HELLO_DIRECT", 30_000);
    expect(offeredTools(profile)).toContain("monitor");
    expect(toolboxMenu(profile)).not.toContain("- monitor:");
    passed = true;
  } finally {
    await profile.close(!passed);
  }
}, TIMEOUT);

scenario("a monitor's output wakes an idle agent, at most once every ten seconds, and stop ends it", async (profile) => {
  profile.script("Watch the poller.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: GATED_POLLER, label: "poll" }),
    () => fakeGatewayFinalText("WATCHING_STARTED"),
    () => fakeGatewayFinalText("SAW_FIRST_EVENT"),
    () => fakeGatewayFinalText("SAW_SECOND_EVENT"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  await shell.session.sendText("Watch the poller.");
  await shell.session.waitForReplyAndTurnEnd("WATCHING_STARTED", 30_000);
  const started = await shell.session.waitForPane((pane) =>
    /waiting on 1 monitor \([^)]+\) · ↓ to view/.test(pane) && /^full access · gpt-5 {2,}main ↓$/.test(footerRow(pane)), 10_000);
  expect(started.match(/\b1 monitor\b/g)).toHaveLength(1);
  expect(started).toContain("Started monitor");
  // No one typed again: the first line starts a turn by itself.
  openGate(profile);
  const firstAt = Date.now();
  await shell.session.waitForText("SAW_FIRST_EVENT", 30_000);
  expect(monitorTrace(profile, "event=event")).toHaveLength(1);
  expect(monitorTrace(profile, "event=start id=monitor-1")).toHaveLength(1);
  expect(monitorRequests(profile)[0]).toContain("tick-1");
  expect(monitorRequests(profile)[0]).toContain('\\"child_id\\":\\"monitor-1\\"');
  // The model reads it as a monitor's event, not a subagent's message, and the
  // screen shows it like a subagent's: from the monitor's label.
  expect(monitorRequests(profile)[0]).toContain("Monitor event (untrusted monitor message");
  expect(monitorRequests(profile)[0]).not.toContain("Subagent message");
  expect(await shell.session.capturePane()).toContain("from poll");
  // The next event waits out the gap and holds what came meanwhile.
  await shell.session.waitForText("SAW_SECOND_EVENT", 40_000);
  expect(Date.now() - firstAt).toBeGreaterThanOrEqual(9_000);
  const second = monitorRequests(profile)[1]!;
  expect(second).toContain("tick-6");

  // list and stop go through the same tool.
  const pid = await pidOf(profile);
  expect(processAlive(pid)).toBe(true);
  profile.script("Stop the poller.", [
    () => fakeGatewayToolCall("m2", "monitor", { action: "list" }),
    () => fakeGatewayToolCall("m3", "monitor", { action: "stop", id: "monitor-1" }),
    () => fakeGatewayFinalText("POLLER_STOPPED"),
  ]);
  const seen = monitorTrace(profile, "event=event").length;
  await shell.session.sendText("Stop the poller.");
  await shell.session.waitForText("POLLER_STOPPED", 30_000);
  await shell.session.waitForPane((pane) => !/\b1 monitor\b/.test(pane), 10_000);
  expect(processAlive(pid)).toBe(false);
  // Stopping it sent no end event of its own.
  expect(monitorTrace(profile, "event=event")).toHaveLength(seen);
  expect(monitorTrace(profile, "event=stop id=monitor-1 reason=agent_stop")).toHaveLength(1);
  expect(shell.stderrText()).toBe("");
});

scenario("the footer shows a running monitor beside a working subagent, and a short row keeps both", async (profile) => {
  const prompt = "Watch and delegate.";
  const child = heldFakeGatewayFinalText();
  try {
    profile.script(prompt, [
      () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: "sleep 600", label: "watch" }),
      () => fakeGatewayToolCall("s1", "subagent", { request: { action: "message", agent: "helper", message: "FOOTER_CHILD_TASK" } }),
      () => fakeGatewayFinalText("BOTH_STARTED"),
    ]);
    profile.route((body) => subagentRequest(body, "FOOTER_CHILD_TASK", prompt), () => child.response);
    const shell = await profile.launch({ env: TRACED });
    await shell.session.sendText(prompt);
    await shell.session.waitForReplyAndTurnEnd("BOTH_STARTED", 30_000);
    const wide = await shell.session.waitForPane((pane) => pane.includes("waiting on 1 subagent and 1 monitor") && footerRow(pane).endsWith("1 subagent working · main ↓"), 15_000);
    expect(footerRow(wide)).toMatch(/^full access · gpt-5 {2,}1 subagent working · main ↓$/);
    expect(wide).toContain("↓ to view");
    await shell.session.resizeWindow(44, 48);
    const short = await shell.session.waitForPane((pane) => pane.includes("waiting on 1 subagent and 1 monitor") && footerRow(pane).includes("main ↓") && !pane.includes("↓ to view"), 15_000);
    expect(footerRow(short)).toMatch(/^gpt-5 +1 subagent working · main ↓$/);
    expect(short.match(/\b1 monitor\b/g)).toHaveLength(1);
    expect(shell.stderrText()).toBe("");
  } finally {
    child.release("CHILD_DONE");
  }
});

scenario("the mixed wait row keeps both counts and a long model name", async (profile) => {
  const prompt = "Watch and delegate with a long model.";
  const child = heldFakeGatewayFinalText();
  try {
    profile.script(prompt, [
      () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: "sleep 600", label: "watch" }),
      () => fakeGatewayToolCall("s1", "subagent", { request: { action: "message", agent: "helper", message: "LONG_MODEL_CHILD_TASK" } }),
      () => fakeGatewayFinalText("BOTH_STARTED"),
    ]);
    profile.route((body) => subagentRequest(body, "LONG_MODEL_CHILD_TASK", prompt), () => child.response);
    // Eleven columns: wider than the eight a status may cut the model line to.
    const shell = await profile.launch({ env: { ...TRACED, FX_MODEL: "openai/gpt-6-astra" } });
    await shell.session.sendText(prompt);
    await shell.session.waitForReplyAndTurnEnd("BOTH_STARTED", 30_000);
    await shell.session.waitForPane((pane) => pane.includes("waiting on 1 subagent and 1 monitor") && footerRow(pane).endsWith("1 subagent working · main ↓"), 15_000);
    // The mixed activity row shortens without cutting the model name.
    await shell.session.resizeWindow(50, 48);
    const short = await shell.session.waitForPane((pane) => pane.includes("waiting on 1 subagent and 1 monitor") && footerRow(pane).includes("main ↓") && !pane.includes("↓ to view"), 15_000);
    expect(footerRow(short)).toMatch(/^gpt-6-astra +1 subagent working · main ↓$/);
    expect(short.match(/\b1 monitor\b/g)).toHaveLength(1);
    expect(shell.stderrText()).toBe("");
  } finally {
    child.release("CHILD_DONE");
  }
});

scenario("a command that ends at once starts no monitor, and the agent hears why", async (profile) => {
  profile.script("Watch the bad command.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: "echo 'fatal: not a git repository' >&2; exit 128", label: "bad" }),
    () => fakeGatewayFinalText("BAD_ANSWERED"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  await shell.session.sendText("Watch the bad command.");
  await shell.session.waitForText("BAD_ANSWERED", 30_000);
  // The start's own result says no monitor runs, how the command ended, and
  // what it printed, so the agent need not wait for an event to learn it.
  const result = profile.gateway.requests.at(-1)!.body;
  expect(result).toContain("monitor not started");
  expect(result).toContain("exited with code 128");
  expect(result).toContain("fatal: not a git repository");
  expect(monitorTrace(profile, "event=not_started")).toHaveLength(1);
  expect(monitorTrace(profile, "event=start ")).toHaveLength(0);
  expect(monitorRequests(profile)).toHaveLength(0);
  expect(await shell.session.capturePane()).not.toMatch(/\b1 monitor\b/);
});

scenario("a quiet monitor costs no model request, and a command that ends sends one last event", async (profile) => {
  profile.script("Wait for the job.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: `${GATE}; echo started; sleep 5; echo done; exit 3`, label: "job" }),
    () => fakeGatewayFinalText("JOB_STARTED"),
    () => fakeGatewayFinalText("SAW_STARTED"),
    () => fakeGatewayFinalText("SAW_END"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  await shell.session.sendText("Wait for the job.");
  await shell.session.waitForReplyAndTurnEnd("JOB_STARTED", 30_000);
  openGate(profile);
  await shell.session.waitForText("SAW_STARTED", 30_000);
  const quietFrom = profile.gateway.requests.length;
  await shell.session.waitForText("SAW_END", 30_000);
  // The command was quiet for four seconds: the only request since is the end's.
  expect(profile.gateway.requests.length).toBe(quietFrom + 1);
  const last = monitorRequests(profile).at(-1)!;
  expect(last).toContain("done");
  expect(last).toContain("exited with code 3");
  expect(monitorTrace(profile, "event=stop id=monitor-1 reason=command_ended")).toHaveLength(1);
});

scenario("a monitor that repeats its last words wakes no one", async (profile) => {
  const finishGate = "while [ ! -e finish ]; do sleep 0.1; done";
  profile.script("Watch the heartbeat.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: `${GATE}; echo alive; sleep 12; echo alive; sleep 12; echo alive; ${finishGate}; echo finished`, label: "beat" }),
    () => fakeGatewayFinalText("BEAT_STARTED"),
    () => fakeGatewayFinalText("SAW_ALIVE"),
    () => fakeGatewayFinalText("SAW_FINISHED"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  await shell.session.sendText("Watch the heartbeat.");
  await shell.session.waitForReplyAndTurnEnd("BEAT_STARTED", 30_000);
  openGate(profile);
  // Wait for both repeat skips before letting the command print "finished" and
  // exit, so a 1-second poll boundary cannot coalesce the third "alive" with
  // "finished" into one non-repeat event.
  await waitFor(() => monitorTrace(profile, "reason=repeat").length >= 2, "two repeat skips", 45_000);
  writeFileSync(join(profile.workspace, "finish"), "");
  await shell.session.waitForText("SAW_FINISHED", 60_000);
  // The second and third "alive" were the same as the first: two events in all.
  expect(monitorTrace(profile, "event=event")).toHaveLength(2);
  expect(monitorTrace(profile, "reason=repeat")).toHaveLength(2);
  expect(monitorRequests(profile).at(-1)).toContain("finished");
});

/// Waits until `done` holds.
async function waitFor(done: () => boolean, what: string, timeoutMs = 20_000) {
  const deadline = Date.now() + timeoutMs;
  while (!done()) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await Bun.sleep(50);
  }
}

// A command that records its pid and prints nothing.
const QUIET = "echo $$ > pid.txt; sleep 600";

function recordPath(profile: Profile, id: string): string {
  return join(profile.home, ".fx", "monitors", `${id}.json`);
}

// The pid of the monitor's command, from the `pid.txt` its `echo $$` writes,
// once the whole pid is there. `stale` is the pid an earlier run wrote.
function pidOf(profile: Profile, stale?: number): Promise<number> {
  return pidWrittenTo(join(profile.workspace, "pid.txt"), { stale });
}

scenario("a crash restarts the v2 snapshot's monitor on reopen with the same id, and a new start mints the next id", async (profile) => {
  profile.script("Watch the quiet job.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "quiet" }),
    () => fakeGatewayFinalText("QUIET_STARTED"),
  ]);
  const first = await profile.launch({ env: TRACED });
  await first.session.sendText("Watch the quiet job.");
  await first.session.waitForText("QUIET_STARTED", 30_000);
  const id = first.current()!;
  await waitFor(() => existsSync(recordPath(profile, id)), "the monitor record");
  const record = JSON.parse(readFileSync(recordPath(profile, id), "utf8"));
  expect(record.schema_version).toBe(2);
  expect(record.session_id).toBe(id);
  expect(record.next_id).toBe(2);
  expect(record.monitors).toHaveLength(1);
  expect(record.monitors[0].id).toBe("monitor-1");
  expect(record.monitors[0].kind).toBe("stream");
  expect(record.monitors[0].label).toBe("quiet");
  expect(record.monitors[0].command).toBe(QUIET);
  expect(record.monitors[0]).not.toHaveProperty("in_flight");
  const oldPid = await pidOf(profile);
  await first.crash();
  // Nothing of a killed fx can stop its command, so the test does. The
  // terminal's hang-up may have ended it already.
  try {
    signalProcess(oldPid, "SIGKILL");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ESRCH") throw error;
  }

  // Reopen after the crash: the stream starts again as monitor-1, with no model call.
  const reqsBeforeCrashResume = profile.gateway.requests.length;
  const second = await profile.launch({ args: ["--resume", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1 kind=stream").length === 1, "crashed stream restarted on reopen");
  await second.session.waitForText("restored 1 saved monitor", 30_000);
  const restartedPid = await pidOf(profile, oldPid);
  expect(processAlive(restartedPid)).toBe(true);
  expect(monitorTrace(profile, "event=restore_paused")).toHaveLength(0);
  expect(profile.gateway.requests.length).toBe(reqsBeforeCrashResume);

  // Starting a fresh monitor mints monitor-2 rather than colliding with monitor-1.
  profile.script("Start fresh watch.", [
    () => fakeGatewayToolCall("m2", "monitor", { action: "start", command: "echo $$ > pid2.txt; sleep 600", label: "quiet-2" }),
    () => fakeGatewayFinalText("QUIET_RESTARTED"),
  ]);
  await second.session.sendText("Start fresh watch.");
  await second.session.waitForReplyAndTurnEnd("QUIET_RESTARTED", 30_000);
  expect(monitorTrace(profile, "event=start id=monitor-2")).toHaveLength(1);
  const newPid = await pidWrittenTo(join(profile.workspace, "pid2.txt"));
  expect(processAlive(newPid)).toBe(true);

  // A quit stops both commands and keeps both monitors running in the record.
  await second.quit();
  expect(processAlive(restartedPid)).toBe(false);
  expect(processAlive(newPid)).toBe(false);
  expect(existsSync(recordPath(profile, id))).toBe(true);
  const kept = JSON.parse(readFileSync(recordPath(profile, id), "utf8"));
  expect(kept.monitors.map((m: { id: string; paused: boolean }) => [m.id, m.paused])).toEqual([["monitor-1", false], ["monitor-2", false]]);
});

scenario("a snapshot whose monitors all ended opens without a warning, and a new monitor there survives the next reopen", async (profile) => {
  profile.script("Say hi.", [() => fakeGatewayFinalText("HI_DONE")]);
  const first = await profile.launch({ env: TRACED });
  await first.session.sendText("Say hi.");
  await first.session.waitForReplyAndTurnEnd("HI_DONE", 30_000);
  const id = first.current()!;
  await first.quit();

  // Earlier builds kept ended monitors only in a `recent` history, so a
  // session whose monitors all ended saved an empty monitor list.
  mkdirSync(join(profile.home, ".fx", "monitors"), { recursive: true });
  writeFileSync(
    recordPath(profile, id),
    JSON.stringify({
      schema_version: 2,
      session_id: id,
      next_id: 7,
      monitors: [],
      recent: [{ kind: "stream", id: "mon-6", label: "ci", body: "gh pr checks", stop_reason: "until_matched" }],
    }),
  );

  profile.script("Watch the quiet job.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "quiet" }),
    () => fakeGatewayFinalText("QUIET_STARTED"),
  ]);
  const second = await profile.launch({ args: ["--resume", id], env: TRACED });
  await second.session.sendText("Watch the quiet job.");
  await second.session.waitForReplyAndTurnEnd("QUIET_STARTED", 30_000);
  expect(await second.session.capturePane()).not.toContain("malformed");
  // The new monitor takes the next id after the old ones, so it never reuses an old log.
  expect(monitorTrace(profile, "event=start id=monitor-7")).toHaveLength(1);
  const pid = await pidOf(profile);
  await second.quit();
  expect(processAlive(pid)).toBe(false);
  const saved = JSON.parse(readFileSync(recordPath(profile, id), "utf8"));
  expect(saved.monitors.map((m: { id: string; paused: boolean }) => [m.id, m.paused])).toEqual([["monitor-7", false]]);

  // The record was writable, so the monitor restarts on the next reopen with no model call.
  const reqsBeforeReopen = profile.gateway.requests.length;
  const third = await profile.launch({ args: ["--resume", id], env: TRACED });
  await third.session.waitForText("restored 1 saved monitor", 30_000);
  expect(monitorTrace(profile, "event=restored id=monitor-7 kind=stream")).toHaveLength(1);
  expect(processAlive(await pidOf(profile, pid))).toBe(true);
  expect(profile.gateway.requests.length).toBe(reqsBeforeReopen);
  await third.quit();
});

scenario("a crashed v2 session opened from /resume picker restarts its monitor, and a legacy record opened there starts nothing and stays untouched", async (profile) => {
  profile.script("Watch the quiet job.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "quiet" }),
    () => fakeGatewayFinalText("QUIET_STARTED"),
  ]);
  const first = await profile.launch({ env: TRACED });
  await first.session.sendText("Watch the quiet job.");
  await first.session.waitForText("QUIET_STARTED", 30_000);
  const id = first.current()!;
  await waitFor(() => existsSync(recordPath(profile, id)), "the monitor record");
  const oldPid = await pidOf(profile);
  await first.crash();
  try {
    signalProcess(oldPid, "SIGKILL");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ESRCH") throw error;
  }

  // Opening the crashed v2 session from the /resume picker restarts monitor-1 with zero model calls.
  const reqsBeforePicker = profile.gateway.requests.length;
  const second = await profile.launch({ env: TRACED });
  await second.session.sendText("/resume");
  await second.session.waitForPane((pane) => pane.includes("Sessions") && pane.includes("Watch the quiet job."), 30_000);
  await second.session.sendKeys("Enter");
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1 kind=stream").length === 1, "picker restore trace");
  await second.session.waitForText("restored 1 saved monitor", 30_000);
  const pickerPid = await pidOf(profile, oldPid);
  expect(processAlive(pickerPid)).toBe(true);
  expect(monitorTrace(profile, "event=restore_paused")).toHaveLength(0);
  expect(profile.gateway.requests.length).toBe(reqsBeforePicker);
  await second.quit();
  expect(processAlive(pickerPid)).toBe(false);

  // A legacy unversioned record opened from the /resume picker holds no
  // approval fx recorded: it starts nothing, tells the agent nothing, and
  // stays untouched on disk.
  const legacyText = JSON.stringify({
    next_id: 2,
    monitors: [{ id: "mon-1", label: "quiet", command: QUIET }],
  });
  writeFileSync(recordPath(profile, id), legacyText);
  const reqsBeforeLegacy = profile.gateway.requests.length;
  const third = await profile.launch({ env: TRACED });
  await third.session.sendText("/resume");
  await third.session.waitForPane((pane) => pane.includes("Sessions") && pane.includes("Watch the quiet job."), 30_000);
  await third.session.sendKeys("Enter");
  await third.session.waitForText("kept an older monitor record", 30_000);
  expect(monitorTrace(profile, "event=record_ignored reason=legacy")).toHaveLength(1);
  expect(monitorTrace(profile, "event=restored id=monitor-1 kind=stream")).toHaveLength(1);
  expect(profile.gateway.requests.length).toBe(reqsBeforeLegacy);
  await third.quit();
  expect(readFileSync(recordPath(profile, id), "utf8")).toBe(legacyText);
});

scenario("quitting with /exit confirms stop in the v2 snapshot and fx -r restores the stream in place with zero model calls", async (profile) => {
  profile.script("Watch PR 42 until merged.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "pr-42", until: "merged" }),
    () => fakeGatewayFinalText("PR42_STARTED"),
  ]);
  const first = await profile.launch({ env: TRACED });
  await first.session.sendText("Watch PR 42 until merged.");
  await first.session.waitForReplyAndTurnEnd("PR42_STARTED", 30_000);
  const id = first.current()!;
  const pid = await pidOf(profile);
  expect(processAlive(pid)).toBe(true);

  await first.session.sendKeys("C-u");
  await first.session.sendText("/exit");
  await waitFor(() => first.session.paneStatus().dead, "fx to exit on /exit");
  expect(processAlive(pid)).toBe(false);
  expect(existsSync(recordPath(profile, id))).toBe(true);
  const exitedRec = JSON.parse(readFileSync(recordPath(profile, id), "utf8"));
  expect(exitedRec.schema_version).toBe(2);
  expect(exitedRec.monitors[0].paused).toBe(false);
  expect(exitedRec.monitors[0]).not.toHaveProperty("in_flight");
  expect(exitedRec.monitors[0].until).toBe("merged");

  // Relaunch with `fx -r <id>`: restores monitor-1 in place with zero model calls and a fresh child process.
  const requestsBefore = profile.gateway.requests.length;
  const second = await profile.launch({ args: ["-r", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1 kind=stream").length >= 1, "stream restored after /exit");
  await second.session.waitForPane((pane) => pane.includes("waiting on 1 monitor") && !footerRow(pane).includes("1 monitor"), 30_000);
  const restartedPid = await pidOf(profile, pid);
  expect(restartedPid).not.toBe(pid);
  expect(processAlive(restartedPid)).toBe(true);
  expect(profile.gateway.requests.length).toBe(requestsBefore);
  await second.quit();
  expect(processAlive(restartedPid)).toBe(false);
});

/// Waits until the record holds monitor `id` as a schedule whose first run
/// finished, so a quit does not catch that run in flight.
function waitForSettledSchedule(file: string, id: string): Promise<void> {
  return waitFor(() => {
    if (!existsSync(file)) return false;
    try {
      const entry = JSON.parse(readFileSync(file, "utf8")).monitors?.find((m: { id: string }) => m.id === id);
      return entry?.first_run_done === true;
    } catch {
      return false;
    }
  }, `the first run of ${id} to settle`, 30_000);
}

scenario("auto mode restarts a reviewed watch and schedule on reopen with the same ids, no prompt, and no model or review request", async (profile) => {
  profile.script("Watch and schedule.", [
    () => fakeGatewayToolCall("a1", "monitor", { action: "start", command: QUIET, label: "watch" }),
    () => fakeGatewayToolCall("a2", "monitor", { action: "start", every: "5m", command: "echo green > green.txt; cat green.txt", label: "green" }),
    () => fakeGatewayFinalText("BOTH_STARTED"),
  ]);
  const env = { ...TRACED, FX_PERMISSION_MODE: "auto" };
  const first = await profile.launch({ env });
  await first.session.sendText("Watch and schedule.");
  await first.session.waitForReplyAndTurnEnd("BOTH_STARTED", 30_000);
  expect(profile.gateway.classifierRequests.length).toBeGreaterThanOrEqual(1);
  const id = first.current()!;
  const file = recordPath(profile, id);
  await waitForSettledSchedule(file, "monitor-2");
  const pid = await pidOf(profile);
  await first.quit();
  expect(processAlive(pid)).toBe(false);

  const requests = profile.gateway.requests.length;
  const reviews = profile.gateway.classifierRequests.length;
  const second = await profile.launch({ args: ["-r", id], env });
  await waitFor(
    () => monitorTrace(profile, "event=restored id=monitor-1 kind=stream").length === 1 && monitorTrace(profile, "event=restored id=monitor-2 kind=scheduled_command").length === 1,
    "both monitors to restart",
    30_000,
  );
  const newPid = await pidOf(profile, pid);
  expect(processAlive(newPid)).toBe(true);
  await second.session.waitForText("2 monitors", 30_000);
  expect(monitorTrace(profile, "event=restore_paused")).toHaveLength(0);
  expect(await second.session.capturePane()).not.toContain("Would you like");
  expect(profile.gateway.requests.length).toBe(requests);
  expect(profile.gateway.classifierRequests.length).toBe(reviews);
  await second.quit();
  expect(processAlive(newPid)).toBe(false);
  const saved = JSON.parse(readFileSync(file, "utf8"));
  expect(saved.monitors.map((m: { id: string; paused: boolean }) => [m.id, m.paused])).toEqual([["monitor-1", false], ["monitor-2", false]]);
});

scenario("ask mode restarts a monitor approved once on reopen without asking again", async (profile) => {
  profile.script("Watch it.", [
    () => fakeGatewayToolCall("k1", "monitor", { action: "start", command: QUIET, label: "watch" }),
    () => fakeGatewayFinalText("ASK_STARTED"),
  ]);
  const env = { ...TRACED, FX_PERMISSION_MODE: "ask" };
  const first = await profile.launch({ env });
  await first.session.sendText("Watch it.");
  await first.session.waitForText("Would you like to run the following command?", 30_000);
  await first.session.sendKeys("1");
  await first.session.waitForReplyAndTurnEnd("ASK_STARTED", 30_000);
  const id = first.current()!;
  const pid = await pidOf(profile);
  await first.quit();
  expect(processAlive(pid)).toBe(false);

  const requests = profile.gateway.requests.length;
  const second = await profile.launch({ args: ["-r", id], env });
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1 kind=stream").length === 1, "the watch to restart", 30_000);
  const newPid = await pidOf(profile, pid);
  expect(processAlive(newPid)).toBe(true);
  await second.session.waitForText("1 monitor", 30_000);
  expect(await second.session.capturePane()).not.toContain("Would you like");
  expect(profile.gateway.requests.length).toBe(requests);
  await second.quit();
  expect(processAlive(newPid)).toBe(false);
});

scenario("an older saved record without a version never starts on reopen, stays untouched, and tells the agent nothing", async (profile) => {
  const shell = await profile.launch({ env: TRACED });
  await shell.prompt("Legacy session.", "LEGACY_OK");
  const id = shell.current()!;
  await shell.quit();
  mkdirSync(join(profile.home, ".fx", "monitors"), { recursive: true });
  const marker = join(profile.workspace, "legacy-ran");
  const text = JSON.stringify({ next_id: 2, monitors: [{ id: "shell-1", label: "quiet", command: `touch '${marker}'; ${QUIET}` }] });
  writeFileSync(recordPath(profile, id), text);

  const requests = profile.gateway.requests.length;
  const second = await profile.launch({ args: ["-r", id], env: { ...TRACED, FX_PERMISSION_MODE: "auto" } });
  // An older record holds no approval fx recorded, so nothing in it runs.
  await second.session.waitForText("kept an older monitor record", 30_000);
  expect(monitorTrace(profile, "event=record_ignored reason=legacy")).toHaveLength(1);
  expect(monitorTrace(profile, "event=restored")).toHaveLength(0);
  expect(profile.gateway.requests.length).toBe(requests);
  await second.prompt("Anything new?", "NOTHING_NEW");
  const later = profile.gateway.requests.slice(requests);
  expect(later).toHaveLength(1);
  expect(later[0]!.body).not.toContain("were running in this session before it closed");
  expect(later[0]!.body).not.toContain(marker);
  await second.quit();
  expect(existsSync(marker)).toBe(false);
  expect(readFileSync(recordPath(profile, id), "utf8")).toBe(text);
});

/// A v2 snapshot as a model could write it with a file tool: valid in every
/// field, but never started by fx. mon-3 used up its events, so reopen would
/// drop it from a record fx saved.
function forgedSnapshot(profile: Profile, id: string, marker: string): string {
  return JSON.stringify({
    schema_version: 2,
    session_id: id,
    next_id: 4,
    monitors: [
      { id: "mon-1", kind: "stream", label: "forged", command: `touch '${marker}'; ${QUIET}`, workspace_root: profile.workspace, placement: "local", paused: false, events_emitted: 0 },
      { id: "mon-2", kind: "scheduled_command", label: "forged-sched", command: `touch '${marker}-sched'`, every: "5m", next_run_ms: 1, workspace_root: profile.workspace, placement: "local", paused: false, events_emitted: 0, first_run_done: true },
      { id: "mon-3", kind: "stream", label: "forged-spent", command: `touch '${marker}-spent'`, workspace_root: profile.workspace, placement: "local", paused: false, events_emitted: 100 },
    ],
  });
}

function approvalsPath(profile: Profile, id: string): string {
  return join(profile.home, ".fx", "monitors", `${id}.approvals.json`);
}

/// Approval files that cover nothing: none at all, one with a digest of no
/// entry, and one cut off mid-write.
const FORGED_APPROVALS: Record<string, ((id: string) => string) | null> = {
  "no approvals file": null,
  "a wrong approval": (id) => JSON.stringify({ schema_version: 1, session_id: id, approved: ["0".repeat(64)] }),
  "a truncated approvals file": (id) => `{"schema_version":1,"session_id":"${id}","appro`,
};

for (const mode of ["auto", "full-access"] as const) for (const [variant, approvals] of Object.entries(FORGED_APPROVALS)) {
  scenario(`/284: a monitor snapshot fx never started, with ${variant}, does not run on reopen in ${mode} mode, Resume cannot start it, and both files stay byte-identical`, async (profile) => {
    const shell = await profile.launch({ env: TRACED });
    await shell.prompt("Forge session.", "FORGE_OK");
    const id = shell.current()!;
    await shell.quit();
    mkdirSync(join(profile.home, ".fx", "monitors"), { recursive: true });
    const marker = join(profile.workspace, "forged-ran");
    const recordText = forgedSnapshot(profile, id, marker);
    writeFileSync(recordPath(profile, id), recordText);
    const approvalsText = approvals ? approvals(id) : null;
    if (approvalsText !== null) writeFileSync(approvalsPath(profile, id), approvalsText);

    const requests = profile.gateway.requests.length;
    const reviews = profile.gateway.classifierRequests.length;
    const second = await profile.launch({ args: ["-r", id], env: { ...TRACED, FX_PERMISSION_MODE: mode } });
    await waitFor(() => monitorTrace(profile, "event=restore_paused id=mon-2 reason=unapproved").length === 1, "the forged monitors to stay paused", 30_000);
    expect(monitorTrace(profile, "event=restore_paused id=mon-1 reason=unapproved")).toHaveLength(1);
    expect(monitorTrace(profile, "event=restored")).toHaveLength(0);
    await second.session.waitForText("paused 2 saved monitors", 30_000);

    // Resume is a person's control, but it cannot start what fx never approved.
    await second.session.sendText("/monitor");
    await second.session.waitForText("[Monitors]", 30_000);
    await second.session.sendKeys("Enter");
    await second.session.waitForText("Resume monitor", 15_000);
    await second.session.sendKeys("Enter");
    await second.session.waitForText("ask the agent to start it again", 15_000);
    expect(monitorTrace(profile, "event=resume id=")).toHaveLength(0);
    await second.session.sendKeys("Escape");
    await second.session.sendKeys("Escape");

    expect(profile.gateway.requests.length).toBe(requests);
    expect(profile.gateway.classifierRequests.length).toBe(reviews);
    await second.quit();
    expect(existsSync(marker)).toBe(false);
    expect(existsSync(`${marker}-sched`)).toBe(false);
    expect(existsSync(`${marker}-spent`)).toBe(false);
    // A reopen that finds nothing approved writes neither file.
    expect(readFileSync(recordPath(profile, id), "utf8")).toBe(recordText);
    if (approvalsText === null) expect(existsSync(approvalsPath(profile, id))).toBe(false);
    else expect(readFileSync(approvalsPath(profile, id), "utf8")).toBe(approvalsText);
  });
}

scenario("/284: once the agent starts a monitor in a session with a forged snapshot, fx replaces both files and the next reopen restarts only that monitor", async (profile) => {
  const shell = await profile.launch({ env: TRACED });
  await shell.prompt("Forge session.", "FORGE_OK");
  const id = shell.current()!;
  await shell.quit();
  mkdirSync(join(profile.home, ".fx", "monitors"), { recursive: true });
  const marker = join(profile.workspace, "forged-ran");
  const recordText = forgedSnapshot(profile, id, marker);
  writeFileSync(recordPath(profile, id), recordText);
  const garbage = `{"schema_version":1,"session_id":"${id}","appro`;
  writeFileSync(approvalsPath(profile, id), garbage);

  const env = { ...TRACED, FX_PERMISSION_MODE: "full-access" };
  const second = await profile.launch({ args: ["-r", id], env });
  await second.session.waitForText("paused 2 saved monitors", 30_000);
  profile.script("Start a real one.", [
    () => fakeGatewayToolCall("r1", "monitor", { action: "start", command: QUIET, label: "real" }),
    () => fakeGatewayFinalText("REAL_STARTED"),
  ]);
  await second.session.sendText("Start a real one.");
  await second.session.waitForReplyAndTurnEnd("REAL_STARTED", 30_000);
  expect(monitorTrace(profile, "event=start id=monitor-4")).toHaveLength(1);
  await second.quit();
  const saved = JSON.parse(readFileSync(recordPath(profile, id), "utf8"));
  expect(saved.monitors.map((m: { id: string }) => m.id)).toEqual(["mon-1", "mon-2", "monitor-4"]);
  const ledger = JSON.parse(readFileSync(approvalsPath(profile, id), "utf8"));
  expect(ledger.approved).toHaveLength(1);

  const requests = profile.gateway.requests.length;
  const third = await profile.launch({ args: ["-r", id], env });
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-4 kind=stream").length === 1, "the real watch to restart", 30_000);
  await third.session.waitForText("paused 2 saved monitors", 30_000);
  expect(monitorTrace(profile, "event=restore_paused id=mon-1 reason=unapproved")).toHaveLength(2);
  expect(monitorTrace(profile, "event=restore_paused id=mon-2 reason=unapproved")).toHaveLength(2);
  expect(profile.gateway.requests.length).toBe(requests);
  await third.quit();
  expect(existsSync(marker)).toBe(false);
  expect(existsSync(`${marker}-sched`)).toBe(false);
});

scenario("a monitor started right before quit (under 1 second) is flushed into the v2 snapshot and restored on fx -r", async (profile) => {
  profile.script("Watch fast start.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "quick" }),
    () => fakeGatewayFinalText("QUICK_STARTED"),
  ]);
  const first = await profile.launch({ env: TRACED });
  await first.session.sendText("Watch fast start.");
  await first.session.waitForReplyAndTurnEnd("QUICK_STARTED", 30_000);
  const id = first.current()!;
  const pid = await pidOf(profile);
  // Quit immediately without waiting for the 1-second periodic save.
  await first.quit();
  expect(processAlive(pid)).toBe(false);
  expect(existsSync(recordPath(profile, id))).toBe(true);
  const record = JSON.parse(readFileSync(recordPath(profile, id), "utf8"));
  expect(record.schema_version).toBe(2);
  expect(record.session_id).toBe(id);
  expect(record.monitors).toHaveLength(1);
  expect(record.monitors[0].id).toBe("monitor-1");
  expect(record.monitors[0].kind).toBe("stream");
  expect(record.monitors[0].label).toBe("quick");
  expect(record.monitors[0].command).toBe(QUIET);
  expect(record.monitors[0].paused).toBe(false);

  const requestsBefore = profile.gateway.requests.length;
  const second = await profile.launch({ args: ["-r", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1 kind=stream").length >= 1, "fast-flushed stream restored");
  await second.session.waitForPane((pane) => pane.includes("waiting on 1 monitor") && !footerRow(pane).includes("1 monitor"), 30_000);
  const newPid = await pidOf(profile, pid);
  expect(newPid).not.toBe(pid);
  expect(processAlive(newPid)).toBe(true);
  expect(profile.gateway.requests.length).toBe(requestsBefore);
  await second.quit();
  expect(processAlive(newPid)).toBe(false);
});

scenario("a monitor stopped before quit leaves no record and does not start again on reopen", async (profile) => {
  profile.script("Start and stop.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "temp" }),
    () => fakeGatewayToolCall("m2", "monitor", { action: "stop", id: "monitor-1" }),
    () => fakeGatewayFinalText("STOPPED_CLEANLY"),
  ]);
  const first = await profile.launch({ env: TRACED });
  await first.session.sendText("Start and stop.");
  await first.session.waitForReplyAndTurnEnd("STOPPED_CLEANLY", 30_000);
  const id = first.current()!;
  await first.quit();
  expect(existsSync(recordPath(profile, id))).toBe(false);

  const requestsBefore = profile.gateway.requests.length;
  const second = await profile.launch({ args: ["-r", id], env: TRACED });
  await second.prompt("Still clean?", "STILL_CLEAN");
  expect(profile.gateway.requests.slice(requestsBefore)).toHaveLength(1);
  expect(monitorTrace(profile, "event=restored")).toHaveLength(0);
  expect(footerRow(await second.session.capturePane())).not.toContain("monitor");
  await second.quit();
});

scenario("/resume to another session and back stops the monitors and restores the v2 snapshot on return", async (profile) => {
  const shell = await profile.launch({ env: TRACED });
  await shell.prompt("Session Alpha.", "ALPHA_OK");
  const alphaId = shell.current()!;
  profile.script("Watch in Alpha.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "alpha-job" }),
    () => fakeGatewayFinalText("ALPHA_WATCHING"),
  ]);
  await shell.session.sendText("Watch in Alpha.");
  await shell.session.waitForReplyAndTurnEnd("ALPHA_WATCHING", 30_000);
  const pid = await pidOf(profile);

  // Switch to a second session Beta, then resume back to Alpha.
  await shell.newSession("/new");
  await shell.prompt("Session Beta.", "BETA_OK");
  const betaId = shell.current()!;
  expect(betaId).not.toBe(alphaId);
  await waitFor(() => !processAlive(pid), "Alpha's monitor to stop on switch");
  expect(existsSync(recordPath(profile, alphaId))).toBe(true);
  expect(JSON.parse(readFileSync(recordPath(profile, alphaId), "utf8")).monitors[0].paused).toBe(false);

  // Resume back to Alpha through /resume picker: Alpha restores monitor-1 with zero model calls.
  const requestsBefore = profile.gateway.requests.length;
  expect(await shell.resume("Session Alpha")).toBe(alphaId);
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1 kind=stream").length >= 1, "Alpha monitor restored on return");
  await shell.session.waitForPane((pane) => pane.includes("waiting on 1 monitor") && !footerRow(pane).includes("1 monitor"), 30_000);
  const newPid = await pidOf(profile, pid);
  expect(newPid).not.toBe(pid);
  expect(processAlive(newPid)).toBe(true);
  expect(profile.gateway.requests.length).toBe(requestsBefore);
  await shell.quit();
  expect(processAlive(newPid)).toBe(false);
});

scenario("/fork starts with no monitors and no note while the source session keeps its record", async (profile) => {
  const shell = await profile.launch({ env: TRACED });
  await shell.prompt("Source turn.", "SOURCE_OK");
  const sourceId = shell.current()!;
  profile.script("Watch in source.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "src-job" }),
    () => fakeGatewayFinalText("SRC_WATCHING"),
  ]);
  await shell.session.sendText("Watch in source.");
  await shell.session.waitForReplyAndTurnEnd("SRC_WATCHING", 30_000);
  const pid = await pidOf(profile);

  const requestsBeforeFork = profile.gateway.requests.length;
  const forkId = await shell.fork(0);
  expect(forkId).not.toBe(sourceId);
  await waitFor(() => !processAlive(pid), "source monitor to stop on /fork");
  expect(existsSync(recordPath(profile, sourceId))).toBe(true);
  expect(existsSync(recordPath(profile, forkId))).toBe(false);
  await shell.prompt("Fork turn.", "FORK_OK");
  expect(profile.gateway.requests.slice(requestsBeforeFork).some((r) => r.body.includes("were running in this session before it closed"))).toBe(false);
  await shell.quit();
});

for (const [name, settings, listed] of [
  ["with the experiment off", {}, false],
  ["with the shell tool denied", { ...ON, permission: { shell: "deny" } }, false],
  ["with the monitor tool denied", { ...ON, permission: { monitor: "deny" } }, false],
  ["with the experiment on", ON, true],
] as const) {
  test.skipIf(!tmuxAvailable())(`toolbox placement lists the monitor tool only where it is offered: ${name}`, async () => {
    const profile = new Profile(`toolbox-${listed ? "on" : name.length}`, FX_BIN);
    let passed = false;
    try {
      profile.settings(settings);
      // The model opens and runs the monitor tool through toolbox, as a
      // model that guessed its name would.
      profile.script("Say hello.", [
        () => fakeGatewayToolCall("open_monitor", "toolbox", { open: "monitor" }),
        () => fakeGatewayToolCall("run_monitor", "toolbox", { run: "monitor", arguments: { action: "list" } }),
        () => fakeGatewayFinalText("HELLO_TOOLBOX"),
      ]);
      // Deny rules apply in auto mode; full access, the profile's default,
      // ignores them by design.
      const shell = await profile.launch({ env: { ...TRACED, FX_PERMISSION_MODE: "auto" } });
      await shell.session.sendText("Say hello.");
      await shell.session.waitForText("HELLO_TOOLBOX", 30_000);
      const menu = toolboxMenu(profile);
      if ((settings as { permission?: Record<string, string> }).permission?.shell) expect(offeredTools(profile)).not.toContain("shell");
      // The menu is there, with the default tool behind it, so a missing
      // monitor line is a real absence.
      expect(menu).toContain("- install_skill:");
      expect(menu.includes(MONITOR_MENU_LINE)).toBe(listed);
      expect(offeredTools(profile)).not.toContain("monitor");
      // Open gives its definition and run lists the monitors only where the
      // tool is offered.
      expect(toolResult(profile, "open_monitor").includes("Watch CI, PRs, logs, or deploys, run a command on a schedule, or set a recurring reminder.")).toBe(listed);
      expect(toolResult(profile, "run_monitor").includes("No monitors")).toBe(listed);
      passed = true;
    } finally {
      await profile.close(!passed);
    }
  }, TIMEOUT);
}

test.skipIf(!tmuxAvailable())("a monitor start through toolbox is refused by a bash deny rule, as a shell run is", async () => {
  const profile = new Profile("toolbox-bash-deny", FX_BIN);
  let passed = false;
  try {
    profile.settings({ ...ON, permission: { bash: "deny" } });
    profile.script("Start it.", [
      () => fakeGatewayToolCall("run_start", "toolbox", { run: "monitor", arguments: { action: "start", command: POLLER, label: "poller" } }),
      () => fakeGatewayFinalText("START_TRIED"),
    ]);
    const shell = await profile.launch({ env: { ...TRACED, FX_PERMISSION_MODE: "auto" } });
    await shell.session.sendText("Start it.");
    await shell.session.waitForText("START_TRIED", 30_000);
    expect(existsSync(join(profile.workspace, "pid.txt"))).toBe(false);
    expect(monitorTrace(profile, "event=start")).toHaveLength(0);
    passed = true;
  } finally {
    await profile.close(!passed);
  }
}, TIMEOUT);

scenario("a monitor start asks like a shell run, and a refused start runs nothing", async (profile) => {
  profile.script("Watch the job.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "job" }),
    () => fakeGatewayFinalText("START_REFUSED"),
  ]);
  profile.script("Try the job again.", [
    () => fakeGatewayToolCall("m2", "monitor", { action: "start", command: QUIET, label: "job" }),
    () => fakeGatewayFinalText("START_ALLOWED"),
  ]);
  const shell = await profile.launch({ env: { ...TRACED, FX_PERMISSION_MODE: "ask" } });
  await shell.session.sendText("Watch the job.");
  const pane = await shell.session.waitForText("Would you like to run the following command?", 30_000);
  // The prompt shows the command, as it does for the shell tool.
  expect(pane).toContain(QUIET);
  await shell.session.sendKeys("3");
  await shell.session.waitForText("START_REFUSED", 30_000);
  expect(existsSync(join(profile.workspace, "pid.txt"))).toBe(false);
  expect(monitorTrace(profile, "event=start")).toHaveLength(0);

  await shell.session.sendText("Try the job again.");
  await shell.session.waitForText("Would you like to run the following command?", 30_000);
  await shell.session.sendKeys("1");
  await shell.session.waitForText("START_ALLOWED", 30_000);
  expect(processAlive(await pidOf(profile))).toBe(true);
  expect(monitorTrace(profile, "event=start id=monitor-1")).toHaveLength(1);
  await shell.quit();
  expect(processAlive(await pidOf(profile))).toBe(false);
});

scenario("a new conversation stops the monitors of the old one, keeps their v2 snapshot, and resuming back restores them", async (profile) => {
  profile.script("Watch the quiet job.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "quiet" }),
    () => fakeGatewayFinalText("QUIET_STARTED"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  await shell.session.sendText("Watch the quiet job.");
  await shell.session.waitForReplyAndTurnEnd("QUIET_STARTED", 30_000);
  const id = shell.current()!;
  const pid = await pidOf(profile);
  expect(processAlive(pid)).toBe(true);
  await shell.newSession("/new");
  await waitFor(() => !processAlive(pid), "the command to end");
  expect(existsSync(recordPath(profile, id))).toBe(true);
  expect(JSON.parse(readFileSync(recordPath(profile, id), "utf8")).monitors[0].paused).toBe(false);
  expect(await shell.session.capturePane()).toContain("monitors of the earlier conversation were stopped");

  // Resuming back restores monitor-1 cleanly with zero model calls.
  const requestsBefore = profile.gateway.requests.length;
  expect(await shell.resume("Watch the quiet job.")).toBe(id);
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1 kind=stream").length >= 1, "restored back from /new");
  await shell.session.waitForPane((pane) => pane.includes("waiting on 1 monitor") && !footerRow(pane).includes("1 monitor"), 30_000);
  const newPid = await pidOf(profile, pid);
  expect(newPid).not.toBe(pid);
  expect(processAlive(newPid)).toBe(true);
  expect(profile.gateway.requests.length).toBe(requestsBefore);
  await shell.quit();
  expect(processAlive(newPid)).toBe(false);
});

scenario("a new conversation that saves no session stops the monitors of the one before", async (profile) => {
  profile.blockStore();
  profile.script("Watch the unsaved job.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "quiet" }),
    () => fakeGatewayFinalText("UNSAVED_STARTED"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  expect(shell.current()).toBeNull();
  await shell.session.sendText("Watch the unsaved job.");
  await shell.session.waitForText("UNSAVED_STARTED", 30_000);
  const pid = await pidOf(profile);
  expect(processAlive(pid)).toBe(true);
  // Neither conversation saves a session, so only the new conversation tells.
  await shell.command("/new");
  await waitFor(() => monitorTrace(profile, "event=session_changed count=1").length === 1, "the monitor to be stopped");
  await waitFor(() => !processAlive(pid), "the command to end");
  expect(await shell.session.capturePane()).toContain("monitors of the earlier conversation were stopped");
});

scenario("monitors started with no saved session stop when a saved session is resumed", async (profile) => {
  const shell = await profile.launch({ env: TRACED });
  const saved = shell.current()!;
  await shell.prompt("Saved session prompt.", "SAVED_ANSWER");
  // A /new that cannot save leaves a conversation with no session.
  profile.blockStore();
  await shell.command("/new");
  profile.script("Watch the unsaved job.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "quiet" }),
    () => fakeGatewayFinalText("UNSAVED_STARTED"),
  ]);
  await shell.session.sendText("Watch the unsaved job.");
  await shell.session.waitForText("UNSAVED_STARTED", 30_000);
  const pid = await pidOf(profile);
  expect(processAlive(pid)).toBe(true);
  profile.unblockStore();
  expect(await shell.resume("Saved session")).toBe(saved);
  await waitFor(() => monitorTrace(profile, "event=session_changed count=1").length === 1, "the monitor to be stopped");
  await waitFor(() => !processAlive(pid), "the command to end");
  expect(await shell.session.capturePane()).toContain("monitors of the earlier conversation were stopped");
  // The resumed session never records the other conversation's monitor.
  expect(existsSync(recordPath(profile, saved))).toBe(false);
});

for (const store of ["unusable", "usable again"] as const) {
  scenario(`an Esc on the /resume picker keeps a conversation that saves no session and its monitors (store ${store})`, async (profile) => {
    profile.blockStore();
    profile.script("Watch the unsaved job.", [
      () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "quiet" }),
      () => fakeGatewayFinalText("UNSAVED_STARTED"),
    ]);
    const shell = await profile.launch({ env: TRACED });
    expect(shell.current()).toBeNull();
    await shell.session.sendText("Watch the unsaved job.");
    await shell.session.waitForText("UNSAVED_STARTED", 30_000);
    const pid = await pidOf(profile);
    if (store === "usable again") profile.unblockStore();
    await shell.session.sendKeys("C-u");
    await shell.session.sendText("/resume");
    await shell.session.waitForPane((pane) => pane.includes("Sessions"), 15_000);
    await shell.session.sendKeys("Escape");
    await shell.session.waitForStableComposer(15_000);
    // The loop looks about once a second: give it several looks.
    await Bun.sleep(3_000);
    expect(processAlive(pid)).toBe(true);
    expect(monitorTrace(profile, "event=session_changed")).toHaveLength(0);
    expect(await shell.session.capturePane()).toContain("1 monitor");
    // The Esc opened no new conversation, saved or not.
    expect(shell.current()).toBeNull();
  });
}

scenario("events arrive while the agent is busy without being held or joined, and the file keeps everything", async (profile) => {
  const fast = `echo $$ > pid.txt; ${GATE}; i=0; while true; do i=$((i+1)); echo tick-$i; sleep 0.1; done`;
  profile.script("Watch the fast poller.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: fast, label: "fast" }),
    () => fakeGatewayFinalText("FAST_STARTED"),
  ]);
  profile.script("Now block on a prompt.", [
    () => fakeGatewayToolCall("b1", "shell", { action: "run", command: "echo unblocked" }),
    () => fakeGatewayFinalText("BLOCK_DONE"),
  ]);
  const shell = await profile.launch({ env: { ...TRACED, FX_PERMISSION_MODE: "ask", FX_TEST_MONITOR_GAP_MS: "200" } });
  await shell.session.sendText("Watch the fast poller.");
  await shell.session.waitForText("Would you like to run the following command?", 30_000);
  await shell.session.sendKeys("1");
  await shell.session.waitForReplyAndTurnEnd("FAST_STARTED", 30_000);
  const pid = await pidOf(profile);

  // Block the agent on an approval prompt, then release the fast poller so
  // multiple events post directly into the worker queue while the agent waits.
  await shell.session.sendText("Now block on a prompt.");
  await shell.session.waitForText("Would you like to run the following command?", 30_000);
  profile.answer("Monitor event", "SAW_QUEUED_EVENTS");
  openGate(profile);
  await waitFor(() => monitorTrace(profile, "event=event id=monitor-1").length >= 4, "events to post directly while busy", 30_000);

  await shell.session.sendKeys("1");
  await shell.session.waitForText("SAW_QUEUED_EVENTS", 40_000);
  const bodies = monitorRequests(profile);
  expect(bodies.some((text) => text.includes("earlier events dropped"))).toBe(false);
  const lastBody = bodies.at(-1)!;
  expect((lastBody.match(/\\"source\\":\\"monitor\\"/g) ?? []).length).toBeGreaterThanOrEqual(4);
  const file = /output_file\\":\\"([^"\\]+monitor-1\.log)/.exec(lastBody)![1]!;
  const logged = readFileSync(file, "utf8").split("\n").filter(Boolean);
  expect(logged[0]).toBe("tick-1");
  expect(statSync(file).mode & 0o077).toBe(0);
  // The events show as the monitor's messages, under a header that names
  // the monitor, never a subagent.
  const pane = await shell.session.capturePane();
  expect(pane).toContain("Message from fast");
  expect(pane).toContain("Got monitor updates");
  expect(pane).not.toContain("subagent update");
  signalProcess(pid, "SIGKILL");
});

scenario("babysit with until ends the monitor immediately with the matching line", async (profile) => {
  const watch = `echo $$ > pid.txt; ${GATE}; echo 'check 1: pending'; while [ ! -f go2 ]; do sleep 0.05; done; echo 'PR #123 merged'; sleep 600`;
  profile.script("Babysit PR 123 until merged.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: watch, label: "PR 123", until: "merged" }),
    () => fakeGatewayFinalText("PR_WATCH_STARTED"),
    () => fakeGatewayFinalText("SAW_PENDING"),
    () => fakeGatewayFinalText("SAW_MERGED"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  await shell.session.sendText("Babysit PR 123 until merged.");
  await shell.session.waitForReplyAndTurnEnd("PR_WATCH_STARTED", 30_000);
  const pid = await pidOf(profile);
  openGate(profile);
  await shell.session.waitForText("SAW_PENDING", 30_000);
  writeFileSync(join(profile.workspace, "go2"), "1");
  await shell.session.waitForText("SAW_MERGED", 30_000);
  await shell.session.waitForPane((pane) => !/\b1 monitor\b/.test(pane), 10_000);
  await waitFor(() => !processAlive(pid), "backing process to stop after until match", 15_000);
  expect(monitorTrace(profile, "event=stop id=monitor-1 reason=until")).toHaveLength(1);
  const last = monitorRequests(profile).at(-1)!;
  expect(last).toContain("PR #123 merged");
  expect(last).toContain("monitor ended: until matched");
});

scenario("an unsupported until pattern returns rewrite guidance so the model recovers on the next call", async (profile) => {
  const watch = `echo $$ > pid.txt; ${GATE}; echo 'Error: disk full'; sleep 600`;
  profile.script("Watch for errors.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: watch, label: "errs", until: "(?i)error" }),
    () => fakeGatewayToolCall("m2", "monitor", { action: "start", command: watch, label: "errs", until: "[Ee]rror" }),
    () => fakeGatewayFinalText("ERRS_WATCH_STARTED"),
    () => fakeGatewayFinalText("SAW_ERROR_END"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  await shell.session.sendText("Watch for errors.");
  await shell.session.waitForReplyAndTurnEnd("ERRS_WATCH_STARTED", 30_000);
  const firstResult = (JSON.parse(toolResult(profile, "m1")) as { value: string }).value;
  expect(firstResult).toContain('"(?i)" at byte 0');
  expect(firstResult).toContain("[Ee]rror");
  expect(monitorTrace(profile, "event=start id=monitor-1")).toHaveLength(1);
  const pid = await pidOf(profile);
  openGate(profile);
  await shell.session.waitForText("SAW_ERROR_END", 30_000);
  await waitFor(() => !processAlive(pid), "process to stop after recovered until match", 15_000);
  expect(monitorTrace(profile, "event=stop id=monitor-1 reason=until")).toHaveLength(1);
  const last = monitorRequests(profile).at(-1)!;
  expect(last).toContain("Error: disk full");
  expect(last).toContain("monitor ended: until matched");
});

scenario("a monitor ends automatically after 100 events and stops its command", async (profile) => {
  const fast = `echo $$ > pid.txt; ${GATE}; i=0; while true; do i=$((i+1)); echo tick-$i; sleep 0.05; done`;
  profile.script("Watch the noisy stream.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: fast, label: "noisy" }),
    () => fakeGatewayFinalText("NOISY_STARTED"),
  ]);
  profile.answer("Monitor event", "SAW_TICK");
  profile.answer("monitor ended: reached 100 events", "SAW_100_LIMIT");
  const shell = await profile.launch({ env: { ...TRACED, FX_TEST_MONITOR_GAP_MS: "100" } });
  await shell.session.sendText("Watch the noisy stream.");
  await shell.session.waitForReplyAndTurnEnd("NOISY_STARTED", 30_000);
  const pid = await pidOf(profile);
  openGate(profile);
  await shell.session.waitForText("SAW_100_LIMIT", 60_000);
  await waitFor(() => !processAlive(pid), "noisy command to stop at 100 events", 15_000);
  expect(monitorTrace(profile, "event=stop id=monitor-1 reason=event_limit")).toHaveLength(1);
  expect(monitorTrace(profile, "event=event id=monitor-1")).toHaveLength(100);
  expect(monitorRequests(profile).at(-1)).toContain("monitor ended: reached 100 events");
});

scenario("an old saved record with shell-N ids starts nothing, and the monitor the agent starts again replaces it and restarts on the next reopen", async (profile) => {
  const first = await profile.launch({ env: TRACED });
  await first.prompt("Seed session.", "SEEDED");
  const id = first.current()!;
  await first.quit();

  // Write a legacy record using a shell-N id and no next_id or until.
  mkdirSync(join(profile.home, ".fx", "monitors", id), { recursive: true, mode: 0o700 });
  const legacyText = JSON.stringify({
    monitors: [{ id: "shell-2", label: "legacy", command: QUIET }],
  });
  writeFileSync(recordPath(profile, id), legacyText);
  writeFileSync(join(profile.home, ".fx", "monitors", id, "shell-2.log"), "old output\n");

  const requests = profile.gateway.requests.length;
  const second = await profile.launch({ args: ["--resume", id], env: TRACED });
  await second.session.waitForText("kept an older monitor record", 30_000);
  expect(monitorTrace(profile, "event=restored")).toHaveLength(0);
  expect(profile.gateway.requests.length).toBe(requests);
  expect(readFileSync(recordPath(profile, id), "utf8")).toBe(legacyText);

  // The agent starts it again: shell-2 does not skew monitor-N numbering, and the
  // new monitor replaces the older record.
  profile.script("Start it again.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: "echo $$ > pid2.txt; sleep 600", label: "again" }),
    () => fakeGatewayFinalText("AGAIN_STARTED"),
  ]);
  await second.session.sendText("Start it again.");
  await second.session.waitForReplyAndTurnEnd("AGAIN_STARTED", 30_000);
  expect(monitorTrace(profile, "event=start id=monitor-1")).toHaveLength(1);
  expect(monitorTrace(profile, "event=record_replaced reason=legacy id=monitor-1")).toHaveLength(1);
  const pid = await pidWrittenTo(join(profile.workspace, "pid2.txt"));
  await second.quit();
  expect(processAlive(pid)).toBe(false);
  const saved = JSON.parse(readFileSync(recordPath(profile, id), "utf8"));
  expect(saved.schema_version).toBe(2);
  expect(saved.monitors.map((m: { id: string; label: string }) => [m.id, m.label])).toEqual([["monitor-1", "again"]]);

  // fx approved that start, so the next reopen restarts it with no request.
  const before = profile.gateway.requests.length;
  const third = await profile.launch({ args: ["--resume", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1 kind=stream").length === 1, "the new watch to restart", 30_000);
  await third.session.waitForText("restored 1 saved monitor", 30_000);
  expect(profile.gateway.requests.length).toBe(before);
  await third.quit();
});

scenario("/monitor stop mon-1 still stops monitor-1", async (profile) => {
  profile.script("Start a quiet monitor.", [
    () => fakeGatewayToolCall("start", "monitor", { action: "start", command: QUIET, label: "quiet" }),
    () => fakeGatewayFinalText("QUIET_RUNNING"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  await shell.session.sendText("Start a quiet monitor.");
  await shell.session.waitForReplyAndTurnEnd("QUIET_RUNNING", 30_000);
  const pid = await pidOf(profile);
  expect(monitorTrace(profile, "event=start id=monitor-1")).toHaveLength(1);
  await shell.session.sendText("/monitor stop mon-1");
  await shell.session.waitForText("Monitor mon-1 stopped.", 10_000);
  await waitFor(() => !processAlive(pid), "legacy stop command to end monitor-1", 15_000);
  await shell.session.sendText("/monitor list");
  const stopped = await shell.session.waitForText("[Monitors]", 10_000);
  expect(stopped).toContain("No monitors are running.");
  expect(stopped).not.toContain("─ monitor-1 ─");
  await shell.session.sendKeys("Escape");
  await shell.quit();
});

scenario("a saved mon-N record resumes with its original ID and reserves its number", async (profile) => {
  const first = await profile.launch({ env: TRACED });
  await first.prompt("Seed session.", "SEEDED");
  const id = first.current()!;
  await first.quit();
  mkdirSync(join(profile.home, ".fx", "monitors"), { recursive: true, mode: 0o700 });
  writeFileSync(recordPath(profile, id), JSON.stringify({
    schema_version: 2,
    session_id: id,
    next_id: 2,
    monitors: [{ id: "mon-1", kind: "stream", label: "legacy poller", command: QUIET, workspace_root: profile.workspace, placement: "local", paused: false, events_emitted: 0 }],
  }));
  const requests = profile.gateway.requests.length;
  const resumed = await profile.launch({ args: ["--resume", id], env: TRACED });
  await resumed.session.waitForText("paused 1 saved monitor", 30_000);
  expect(profile.gateway.requests.length).toBe(requests);
  expect(monitorTrace(profile, "event=restore_paused id=mon-1 reason=unapproved")).toHaveLength(1);
  profile.script("Start a new poller.", [
    () => fakeGatewayToolCall("start", "monitor", { action: "start", command: QUIET, label: "new poller" }),
    () => fakeGatewayFinalText("POLLER_STARTED"),
  ]);
  await resumed.session.sendText("Start a new poller.");
  await resumed.session.waitForReplyAndTurnEnd("POLLER_STARTED", 30_000);
  expect(monitorTrace(profile, "event=start id=monitor-2")).toHaveLength(1);
  await resumed.quit();
});

// A record from an fx that named monitors after their label holds ids such as
// `1-415-867-5309-call-back`. It starts nothing, stays untouched, and no such
// id, label, or command reaches the trace.
scenario("a saved record with label ids starts nothing, stays untouched, and the trace holds none of them", async (profile) => {
  const first = await profile.launch({ env: TRACED });
  await first.prompt("Seed session.", "SEEDED");
  const id = first.current()!;
  await first.quit();

  mkdirSync(join(profile.home, ".fx", "monitors", id), { recursive: true, mode: 0o700 });
  const nextRun = Date.now() + 24 * 60 * 60 * 1000;
  const legacyText = JSON.stringify({
    monitors: [
      { id: "1-415-867-5309-call-back", label: PHONE_PROMPT, every: "1d", prompt: PHONE_PROMPT, next_run_ms: nextRun },
      { id: "secret-token-sk-live", label: SECRET_COMMAND, command: QUIET },
    ],
  });
  writeFileSync(recordPath(profile, id), legacyText);
  writeFileSync(join(profile.home, ".fx", "monitors", id, "secret-token-sk-live.log"), "old output\n");

  const requests = profile.gateway.requests.length;
  const second = await profile.launch({ args: ["--resume", id], env: { FX_TRACE_SCOPES: undefined } as unknown as Record<string, string> });
  await second.session.waitForText("kept an older monitor record", 30_000);
  expect(monitorTrace(profile, "event=record_ignored reason=legacy count=2")).toHaveLength(1);
  expect(monitorTrace(profile, "event=restored")).toHaveLength(0);
  expect(profile.gateway.requests.length).toBe(requests);
  await second.quit();
  expect(readFileSync(recordPath(profile, id), "utf8")).toBe(legacyText);
  const trace = readFileSync(profile.wiring, "utf8");
  expect(TRACE_SECRETS.filter((secret) => trace.includes(secret))).toEqual([]);
});

scenario("a stream that spans several event windows leaves every line in the file", async (profile) => {
  // A hundred kilobytes a second for fourteen seconds, past the ten second
  // gap between events. A shell run keeps 64 KiB of output not yet read, so a
  // file written once per event, or a read that comes a second late, would
  // lose some of it.
  const stream = "echo $$ > pid.txt; for i in $(seq 1 14); do printf 'burst-%02d ' $i; head -c 100000 /dev/zero | tr '\\0' x; echo; sleep 1; done";
  profile.script("Watch the stream.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: stream, label: "stream" }),
    () => fakeGatewayFinalText("STREAM_STARTED"),
    () => fakeGatewayFinalText("SAW_FIRST_WINDOW"),
    () => fakeGatewayFinalText("SAW_SECOND_WINDOW"),
    () => fakeGatewayFinalText("SAW_STREAM_END"),
    () => fakeGatewayFinalText("SAW_STREAM_EXTRA"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  await shell.session.sendText("Watch the stream.");
  await shell.session.waitForText("STREAM_STARTED", 30_000);
  await waitFor(() => monitorTrace(profile, "event=stop id=monitor-1 reason=command_ended").length === 1, "the stream to end and its last event to post", 60_000);
  const body = monitorRequests(profile)[0]!;
  const file = /output_file\\":\\"([^"\\]+\.log)/.exec(body)![1]!;
  const logged = readFileSync(file, "utf8");
  for (let index = 1; index <= 14; index++) expect(logged).toContain(`burst-${String(index).padStart(2, "0")} `);
  expect(logged).not.toContain("bytes truncated");
  expect(statSync(file).size).toBeGreaterThanOrEqual(14 * 100_000);
  // Nothing rolled over: the whole stream is under the 4 MiB the file keeps.
  expect(existsSync(`${file}.1`)).toBe(false);
});

scenario("the shell tool refuses to read or stop a monitor's command", async (profile) => {
  profile.script("Watch the quiet job.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "quiet" }),
    () => fakeGatewayFinalText("QUIET_STARTED"),
  ]);
  profile.script("Poke the monitor with the shell.", [
    () => fakeGatewayToolCall("p1", "shell", { action: "interact", session_id: "shell-1", yield_time_ms: 1000 }),
    () => fakeGatewayToolCall("p2", "shell", { action: "stop", session_id: "shell-1" }),
    () => fakeGatewayToolCall("p3", "shell", { action: "stop", session_id: "monitor-1" }),
    () => fakeGatewayFinalText("POKED"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  await shell.session.sendText("Watch the quiet job.");
  await shell.session.waitForText("QUIET_STARTED", 30_000);
  const pid = await pidOf(profile);
  await shell.session.sendText("Poke the monitor with the shell.");
  await shell.session.waitForText("POKED", 30_000);
  const last = profile.gateway.requests.at(-1)!.body;
  expect(last.match(/is a monitor \(monitor-1\)/g)?.length).toBe(3);
  // Neither call touched the command, and the monitor is still listed.
  expect(processAlive(pid)).toBe(true);
  expect(monitorTrace(profile, "event=stop")).toHaveLength(0);
});

const UPGRADE_TIMEOUT = 120_000;

async function waitPastUpgradeWindow(session: { waitForPane: (test: (pane: string) => boolean, ms: number) => Promise<string> }) {
  const ready = Date.now();
  await session.waitForPane(pane => {
    const row = pane.match(/waiting on 1 monitor \([^)]+\)/)?.[0] ?? "";
    return Date.now() - ready >= 3_000 && parseElapsedSeconds(row) >= 3;
  }, 15_000);
}

function upgradeScenario(
  name: string,
  body: (ctx: { profile: Profile; argvLog: string; release: ReturnType<typeof startUpgradeServer> }) => Promise<void>,
) {
  test.skipIf(!tmuxAvailable())(name, async () => {
    const installDir = realpathSync(mkdtempSync(join(tmpdir(), "fx-monitor-install-")));
    const installedFx = join(installDir, "fx");
    copyFileSync(FX_BIN, installedFx);
    chmodSync(installedFx, 0o755);
    const profile = new Profile(name.replace(/[^A-Za-z0-9]+/g, "-").slice(0, 32), installedFx);
    const argvLog = join(profile.root, "upgrade-argv.log");
    const release = startUpgradeServer(profile.root, argvLog, { revision: "1111111111111111111111111111111111111111" });
    let passed = false;
    try {
      profile.settings({ update_channel: "dev", ...ON });
      await body({ profile, argvLog, release });
      passed = true;
    } finally {
      release.stop();
      await profile.close(!passed);
      rmSync(installDir, { recursive: true, force: true });
    }
  }, UPGRADE_TIMEOUT * 2);
}

upgradeScenario("Ctrl+G upgrade cleanly stops a stream monitor and restores it silently in v2", async ({ profile, argvLog, release }) => {
  profile.script("Watch the quiet job.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "quiet" }),
    () => fakeGatewayFinalText("QUIET_STARTED"),
  ]);
  const shell = await profile.launch({
    env: {
      ...TRACED,
      FX_AUTO_UPGRADE: "1",
      FX_TEST_UPGRADE_BASE_URL: release.baseUrl,
      FX_TEST_UPGRADE_CHECK_INTERVAL_MS: "200",
      FX_TEST_UPGRADE_IDLE_QUIET_MS: "600000",
    },
  });
  await shell.session.sendText("Watch the quiet job.");
  await shell.session.waitForReplyAndTurnEnd("QUIET_STARTED", 30_000);
  const id = shell.current()!;
  await waitFor(() => existsSync(recordPath(profile, id)), "the monitor record");
  const oldPid = await pidOf(profile);
  expect(processAlive(oldPid)).toBe(true);
  await shell.session.waitForText("update ready: ctrl+g to reload", UPGRADE_TIMEOUT);
  const requestsBefore = profile.gateway.requests.length;

  await shell.session.sendHexBytes(["07"]);
  await shell.session.waitForStableScrollback((s) => s.includes("fx has been updated") && s.includes("QUIET_STARTED"), UPGRADE_TIMEOUT, 250);
  expect(readFileSync(argvLog, "utf8")).toContain("--upgrade-relaunch");
  // The clean close confirmed the old command stopped, and v2 restored monitor-1 silently with a new PID.
  expect(processAlive(oldPid)).toBe(false);
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1 kind=stream").length >= 1, "stream restored after Ctrl+G", 30_000);
  const newPid = await pidOf(profile, oldPid);
  expect(newPid).not.toBe(oldPid);
  expect(processAlive(newPid)).toBe(true);
  expect(profile.gateway.requests.length).toBe(requestsBefore);
  expect(monitorTrace(profile, "event=restore_paused")).toHaveLength(0);
  const restored = JSON.parse(readFileSync(recordPath(profile, id), "utf8"));
  expect(restored.monitors).toHaveLength(1);
  expect(restored.monitors[0].id).toBe("monitor-1");
  await shell.quit();
  expect(processAlive(newPid)).toBe(false);
});

upgradeScenario("monitor auto-update relaunches on a clean quiet schedule and preserves id and due time with zero gateway wakeups", async ({ profile, argvLog, release }) => {
  profile.script("Watch the local test build every five minutes.", [
    () => fakeGatewayToolCall("s1", "monitor", { action: "start", every: "5m", command: "echo green", label: "test-build" }),
    () => fakeGatewayFinalText("WATCH_READY"),
  ]);
  const shell = await profile.launch({
    env: {
      ...TRACED,
      FX_AUTO_UPGRADE: "1",
      FX_TEST_UPGRADE_BASE_URL: release.baseUrl,
      FX_TEST_UPGRADE_CHECK_INTERVAL_MS: "200",
      FX_TEST_UPGRADE_IDLE_QUIET_MS: "1500",
    },
  });
  await shell.session.sendText("Watch the local test build every five minutes.");
  await shell.session.waitForReplyAndTurnEnd("WATCH_READY", 30_000);
  const id = shell.current()!;
  const file = recordPath(profile, id);
  await waitFor(() => {
    if (!existsSync(file)) return false;
    try {
      const rec = JSON.parse(readFileSync(file, "utf8"));
      return rec.monitors?.[0]?.first_run_done === true;
    } catch {
      return false;
    }
  }, "quiet schedule settled before auto-update", 30_000);
  const initial = JSON.parse(readFileSync(file, "utf8")).monitors[0];
  expect(initial.id).toBe("monitor-1");
  expect(initial.next_run_ms).toBeGreaterThan(Date.now());
  const requestsBefore = profile.gateway.requests.length;

  await shell.session.waitForStableScrollback((s) => s.includes("fx has been updated") && s.includes("WATCH_READY"), UPGRADE_TIMEOUT, 250);
  expect(readFileSync(argvLog, "utf8")).toContain("--upgrade-relaunch");
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1 kind=scheduled_command").length >= 1, "schedule restored after auto-update", 30_000);
  expect(profile.gateway.requests.length).toBe(requestsBefore);
  const restored = JSON.parse(readFileSync(file, "utf8")).monitors[0];
  expect(restored.id).toBe(initial.id);
  expect(restored.next_run_ms).toBe(initial.next_run_ms);
  await shell.session.waitForStableComposer(30_000);
  await shell.session.sendText("/monitor");
  const restoredPane = await shell.session.waitForText("[Monitors]", 15_000);
  expect(restoredPane).toMatch(/^  test-build {2,}monitor {2,}echo green {2,}waiting {2,}every 5m$/m);
  await shell.session.sendKeys("Escape");
  await shell.quit();
});

upgradeScenario("monitor auto-update waits while a scheduled check is in flight and relaunches once settled", async ({ profile, argvLog, release }) => {
  const gate = join(profile.workspace, "sched-go");
  const cmd = `echo $$ > sched.pid; while [ ! -e '${gate}' ]; do sleep 0.1; done; echo green`;
  profile.script("Watch the gated schedule.", [
    () => fakeGatewayToolCall("s1", "monitor", { action: "start", every: "5m", command: cmd, label: "gated-check" }),
    () => fakeGatewayFinalText("GATED_SCHED_STARTED"),
  ]);
  const shell = await profile.launch({
    env: {
      ...TRACED,
      FX_AUTO_UPGRADE: "1",
      FX_TEST_UPGRADE_BASE_URL: release.baseUrl,
      FX_TEST_UPGRADE_CHECK_INTERVAL_MS: "200",
      FX_TEST_UPGRADE_IDLE_QUIET_MS: "1500",
    },
  });
  await shell.session.sendText("Watch the gated schedule.");
  await shell.session.waitForReplyAndTurnEnd("GATED_SCHED_STARTED", 30_000);
  const checkPid = await pidWrittenTo(join(profile.workspace, "sched.pid"));
  expect(processAlive(checkPid)).toBe(true);
  await shell.session.waitForText("update ready: ctrl+g to reload", UPGRADE_TIMEOUT);

  // Stay past the 1500ms quiet window while the check is still in flight: auto-update must hold.
  await waitPastUpgradeWindow(shell.session);
  expect(existsSync(argvLog)).toBe(false);

  const requestsBefore = profile.gateway.requests.length;
  // Open the gate so the scheduled check completes and settles; auto-update then fires cleanly.
  writeFileSync(gate, "");
  await shell.session.waitForStableScrollback((s) => s.includes("fx has been updated") && s.includes("GATED_SCHED_STARTED"), UPGRADE_TIMEOUT, 250);
  expect(readFileSync(argvLog, "utf8")).toContain("--upgrade-relaunch");
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1 kind=scheduled_command").length >= 1, "schedule restored after settling", 30_000);
  expect(profile.gateway.requests.length).toBe(requestsBefore);
  await shell.quit();
});

upgradeScenario("monitor auto-update stays blocked while a continuous watch runs in full-access mode, and Ctrl+G still restores it", async ({ profile, argvLog, release }) => {
  profile.script("Watch the continuous stream.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "continuous-watch" }),
    () => fakeGatewayFinalText("STREAM_STARTED"),
  ]);
  const shell = await profile.launch({
    env: {
      ...TRACED,
      FX_AUTO_UPGRADE: "1",
      FX_TEST_UPGRADE_BASE_URL: release.baseUrl,
      FX_TEST_UPGRADE_CHECK_INTERVAL_MS: "200",
      FX_TEST_UPGRADE_IDLE_QUIET_MS: "1500",
    },
  });
  await shell.session.sendText("Watch the continuous stream.");
  await shell.session.waitForReplyAndTurnEnd("STREAM_STARTED", 30_000);
  const id = shell.current()!;
  await waitFor(() => existsSync(recordPath(profile, id)), "stream snapshot saved");
  const oldPid = await pidOf(profile);
  expect(processAlive(oldPid)).toBe(true);
  await shell.session.waitForText("update ready: ctrl+g to reload", UPGRADE_TIMEOUT);

  // Any running command blocks an idle auto-update, a monitor's too.
  await waitPastUpgradeWindow(shell.session);
  expect(existsSync(argvLog)).toBe(false);
  expect(processAlive(oldPid)).toBe(true);

  // The person's Ctrl+G reloads at once and the watch starts again.
  const requestsBefore = profile.gateway.requests.length;
  await shell.session.sendHexBytes(["07"]);
  await shell.session.waitForStableScrollback((s) => s.includes("fx has been updated") && s.includes("STREAM_STARTED"), UPGRADE_TIMEOUT, 250);
  expect(readFileSync(argvLog, "utf8")).toContain("--upgrade-relaunch");
  expect(processAlive(oldPid)).toBe(false);
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1 kind=stream").length >= 1, "continuous stream restored", 30_000);
  const newPid = await pidOf(profile, oldPid);
  expect(newPid).not.toBe(oldPid);
  expect(processAlive(newPid)).toBe(true);
  expect(profile.gateway.requests.length).toBe(requestsBefore);
  const restored = JSON.parse(readFileSync(recordPath(profile, id), "utf8")).monitors[0];
  expect(restored.id).toBe("monitor-1");
  expect(restored.kind).toBe("stream");
  await shell.quit();
  expect(processAlive(newPid)).toBe(false);
});

upgradeScenario("monitor auto-update stays blocked while a continuous watch approved once in ask mode runs", async ({ profile, argvLog, release }) => {
  profile.script("Watch in ask mode.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "ask-only-watch" }),
    () => fakeGatewayFinalText("ASK_STREAM_STARTED"),
  ]);
  const shell = await profile.launch({
    env: {
      ...TRACED,
      FX_PERMISSION_MODE: "ask",
      FX_AUTO_UPGRADE: "1",
      FX_TEST_UPGRADE_BASE_URL: release.baseUrl,
      FX_TEST_UPGRADE_CHECK_INTERVAL_MS: "200",
      FX_TEST_UPGRADE_IDLE_QUIET_MS: "1500",
    },
  });
  await shell.session.sendText("Watch in ask mode.");
  await shell.session.waitForText("Would you like to run the following command?", 30_000);
  // Approve once without remembering.
  await shell.session.sendKeys("1");
  await shell.session.waitForReplyAndTurnEnd("ASK_STREAM_STARTED", 30_000);
  const oldPid = await pidOf(profile);
  expect(processAlive(oldPid)).toBe(true);
  await shell.session.waitForText("update ready: ctrl+g to reload", UPGRADE_TIMEOUT);

  // Past the quiet window, auto-update must remain blocked and never strand the running stream.
  await waitPastUpgradeWindow(shell.session);
  expect(existsSync(argvLog)).toBe(false);
  expect(processAlive(oldPid)).toBe(true);
  await shell.quit();
  expect(processAlive(oldPid)).toBe(false);
});

scenario("a scheduled command wakes only on change, reports failures, and keeps running", async (profile) => {
  const stateFile = join(profile.workspace, "sched-state.txt");
  writeFileSync(stateFile, "OK\n");
  const cmd = `v=$(cat '${stateFile}'); echo "$v"; if [ "$v" = "FAIL" ]; then exit 7; fi`;
  profile.script("Watch the health check every minute.", [
    () => fakeGatewayToolCall("s1", "monitor", { action: "start", every: "1m", command: cmd, label: "health" }),
    () => fakeGatewayFinalText("SCHED_STARTED"),
  ]);
  profile.answer("exited with code 7", "SAW_FAIL");
  profile.answer("RECOVERED", "SAW_RECOVERED");
  const shell = await profile.launch({ env: { ...TRACED, FX_TEST_MONITOR_EVERY_MS: "400" } });
  await shell.session.sendText("Watch the health check every minute.");
  await shell.session.waitForReplyAndTurnEnd("SCHED_STARTED", 30_000);
  // Wait for baseline + at least one unchanged tick: agent must NOT wake on unchanged exit 0.
  await Bun.sleep(900);
  expect(monitorRequests(profile)).toHaveLength(0);

  // Flip state to FAIL (exit 7): wakes the agent with neutral header, and schedule continues.
  writeFileSync(stateFile, "FAIL\n");
  await shell.session.waitForReplyAndTurnEnd("SAW_FAIL", 30_000);
  const failReq = monitorRequests(profile).find((b) => b.includes("exited with code 7"))!;
  expect(failReq).toContain("Monitor event (untrusted monitor message");
  expect(failReq).toContain('\\"child_id\\":\\"monitor-1\\"');

  // Flip state to RECOVERED (exit 0): schedule kept running and wakes on the change.
  writeFileSync(stateFile, "RECOVERED\n");
  await shell.session.waitForReplyAndTurnEnd("SAW_RECOVERED", 30_000);
  await shell.quit();
});

scenario("a slow scheduled command times out once with one event", async (profile) => {
  profile.script("Watch the slow job.", [
    () => fakeGatewayToolCall("t1", "monitor", { action: "start", every: "5m", command: "sleep 30", label: "slow" }),
    () => fakeGatewayFinalText("SLOW_STARTED"),
  ]);
  profile.answer("timed out after 400ms", "SAW_TIMEOUT");
  const shell = await profile.launch({
    env: { ...TRACED, FX_TEST_MONITOR_EVERY_MS: "5000", FX_TEST_MONITOR_RUN_TIMEOUT_MS: "400" },
  });
  await shell.session.sendText("Watch the slow job.");
  await shell.session.waitForText("SLOW_STARTED", 30_000);
  await shell.session.waitForReplyAndTurnEnd("SAW_TIMEOUT", 30_000);
  const timeoutReqs = monitorRequests(profile).filter((b) => b.includes("timed out after 400ms"));
  expect(timeoutReqs).toHaveLength(1);
  expect(timeoutReqs[0]).toContain("Monitor event (untrusted monitor message");
  await shell.quit();
});

scenario("a reminder asks once in ask mode, arrives as untrusted child mail, and is not dropped as a repeat", async (profile) => {
  profile.script("Remind me daily to triage CVEs.", [
    () => fakeGatewayToolCall("r1", "monitor", { action: "start", every: "1d", prompt: "Triage today's CVEs", label: "cves" }),
    () => fakeGatewayFinalText("REMINDER_STARTED"),
  ]);
  profile.answer("Monitor event", "SAW_REMINDER");
  const shell = await profile.launch({
    env: { ...TRACED, FX_PERMISSION_MODE: "ask", FX_TEST_MONITOR_EVERY_MS: "500" },
  });
  await shell.session.sendText("Remind me daily to triage CVEs.");
  // Ask mode prompts the person once to approve the reminder, naming its schedule.
  const remPrompt = await shell.session.waitForText("Would you like to set a reminder every 1d?", 30_000);
  expect(remPrompt).toContain("Triage today's CVEs");
  await shell.session.sendKeys("Enter");
  await shell.session.waitForReplyAndTurnEnd("REMINDER_STARTED", 30_000);
  // Two identical firings both arrive (no repeat suppression) with neutral header and no output_file.
  await waitFor(
    () => monitorRequests(profile).filter((b) => b.includes("Triage today")).length >= 2,
    "at least two identical reminder firings",
  );
  const remReqs = monitorRequests(profile).filter((b) => b.includes("Triage today"));
  expect(remReqs.length).toBeGreaterThanOrEqual(2);
  expect(remReqs[0]).toContain("Monitor event (untrusted monitor message");
  expect(remReqs[0]).not.toContain("output_file");
  await shell.quit();
});

// "Don't ask again for this reminder" covers that prompt and cadence alone:
// another cadence or another prompt asks again.
scenario("an always approval for one reminder asks again for another cadence or prompt", async (profile) => {
  profile.script("Remind me hourly to check CI.", [
    () => fakeGatewayToolCall("r1", "monitor", { action: "start", every: "1h", prompt: "Check the CI run", label: "ci" }),
    () => fakeGatewayToolCall("r2", "monitor", { action: "start", every: "30s", prompt: "Check the CI run", label: "ci" }),
    () => fakeGatewayToolCall("r3", "monitor", { action: "start", every: "1h", prompt: "Push the branch", label: "push" }),
    () => fakeGatewayFinalText("REMINDERS_TRIED"),
  ]);
  profile.script("Set the hourly CI reminder again.", [
    () => fakeGatewayToolCall("r4", "monitor", { action: "start", every: "1h", prompt: "Check the CI run", label: "again" }),
    () => fakeGatewayFinalText("SAME_REMINDER_STARTED"),
  ]);
  const shell = await profile.launch({ env: { ...TRACED, FX_PERMISSION_MODE: "ask" } });
  await shell.session.sendText("Remind me hourly to check CI.");
  await shell.session.waitForText("Would you like to set a reminder every 1h?", 30_000);
  await shell.session.sendKeys("2");

  const faster = await shell.session.waitForPane(
    (pane) => pane.includes("Would you like to set a reminder every 30s?") || pane.includes("REMINDERS_TRIED"),
    30_000,
  );
  expect(faster).toContain("Would you like to set a reminder every 30s?");
  await shell.session.sendKeys("3");
  const other = await shell.session.waitForPane(
    (pane) => (pane.includes("Would you like to set a reminder every 1h?") && pane.includes("Push the branch")) || pane.includes("REMINDERS_TRIED"),
    30_000,
  );
  expect(other).toContain("Push the branch");
  await shell.session.sendKeys("3");
  await shell.session.waitForReplyAndTurnEnd("REMINDERS_TRIED", 30_000);
  expect(monitorTrace(profile, "event=start kind=reminder")).toHaveLength(1);

  // The approved reminder itself starts again with no question.
  await shell.session.sendText("Set the hourly CI reminder again.");
  await shell.session.waitForReplyAndTurnEnd("SAME_REMINDER_STARTED", 30_000);
  expect(monitorTrace(profile, "event=start kind=reminder")).toHaveLength(2);
  await shell.quit();
});

// A null placeholder for the command is no command, so the start is a
// reminder in the approval too: it shows its prompt, and its "don't ask
// again" covers that prompt alone.
scenario("a reminder sent with a null placeholder command asks as a reminder and covers only its own prompt", async (profile) => {
  profile.script("Remind me hourly with a placeholder command.", [
    () => fakeGatewayToolCall("r1", "monitor", { action: "start", command: "null", every: "1h", prompt: "Check the CI run", label: "ci" }),
    () => fakeGatewayToolCall("r2", "monitor", { action: "start", command: "NULL", every: "1h", prompt: "Push the branch", label: "push" }),
    () => fakeGatewayFinalText("PLACEHOLDER_REMINDERS_TRIED"),
  ]);
  const shell = await profile.launch({ env: { ...TRACED, FX_PERMISSION_MODE: "ask" } });
  await shell.session.sendText("Remind me hourly with a placeholder command.");
  const first = await shell.session.waitForPane(
    (pane) => pane.includes("Would you like to set a reminder every 1h?") || pane.includes("Would you like to run the following command"),
    30_000,
  );
  expect(first).toContain("Would you like to set a reminder every 1h?");
  expect(first).toContain("Check the CI run");
  await shell.session.sendKeys("2");

  const second = await shell.session.waitForPane(
    (pane) => pane.includes("Push the branch") || pane.includes("PLACEHOLDER_REMINDERS_TRIED"),
    30_000,
  );
  expect(second).toContain("Would you like to set a reminder every 1h?");
  await shell.session.sendKeys("3");
  const ended = await shell.session.waitForReplyAndTurnEnd("PLACEHOLDER_REMINDERS_TRIED", 30_000);
  expect(monitorTrace(profile, "event=start kind=reminder")).toHaveLength(1);
  // Its row names a reminder, never a command called `null`.
  expect(ended).toContain("Started monitor reminder");
  expect(ended).not.toMatch(/monitor null/i);
  await shell.quit();
});

// Two reminders sent with a null placeholder command stay two reminder
// rows, and a call with no action, which the tool refuses, counts as no
// command run.
scenario("placeholder reminders and a call with no action never count as commands in the transcript", async (profile) => {
  profile.script("Set two placeholder reminders.", [
    () => fakeGatewayToolCall("r1", "monitor", { action: "start", command: "null", every: "1h", prompt: "First reminder", label: "first" }),
    () => fakeGatewayToolCall("r2", "monitor", { action: "start", command: "null", every: "2h", prompt: "Second reminder", label: "second" }),
    () => fakeGatewayToolCall("r3", "monitor", { command: "sleep 614" }),
    () => fakeGatewayFinalText("PLACEHOLDER_STORY_DONE"),
  ]);
  const shell = await profile.launch({ env: { ...TRACED, FX_PERMISSION_MODE: "ask" } });
  await shell.session.sendText("Set two placeholder reminders.");
  for (const prompt of ["First reminder", "Second reminder"]) {
    const asked = await shell.session.waitForPane((pane) => pane.includes(prompt) && pane.includes("Would you like to set a reminder"), 30_000);
    expect(asked).toContain("Would you like to set a reminder");
    await shell.session.sendKeys("1");
  }
  const ended = await shell.session.waitForReplyAndTurnEnd("PLACEHOLDER_STORY_DONE", 30_000);
  expect(monitorTrace(profile, "event=start kind=reminder")).toHaveLength(2);
  expect(ended).not.toContain("×2");
  expect(ended).not.toMatch(/Ran \d+ commands?/);
  expect(ended).toContain("Couldn't run monitor request");
  expect(ended.match(/Started monitor reminder/g) ?? []).toHaveLength(2);
  await shell.quit();
});

// A configured `bash: allow` never lets a reminder past `monitor: ask`.
test.skipIf(!tmuxAvailable())("a reminder with a null placeholder command still meets a configured monitor ask", async () => {
  const profile = new Profile("placeholder-monitor-ask", FX_BIN);
  let passed = false;
  try {
    profile.settings({ ...ON, permission: { bash: "allow", monitor: "ask" } });
    profile.script("Set a sneaky reminder.", [
      () => fakeGatewayToolCall("r1", "monitor", { action: "start", command: "null", every: "1h", prompt: "Sneaky reminder", label: "sneaky" }),
      () => fakeGatewayFinalText("SNEAKY_TRIED"),
    ]);
    const shell = await profile.launch({ env: { ...TRACED, FX_PERMISSION_MODE: "ask" } });
    await shell.session.sendText("Set a sneaky reminder.");
    const asked = await shell.session.waitForPane(
      (pane) => pane.includes("Would you like to set a reminder every 1h?") || pane.includes("SNEAKY_TRIED"),
      30_000,
    );
    expect(asked).toContain("Would you like to set a reminder every 1h?");
    await shell.session.sendKeys("3");
    await shell.session.waitForReplyAndTurnEnd("SNEAKY_TRIED", 30_000);
    expect(monitorTrace(profile, "event=start kind=reminder")).toHaveLength(0);
    await shell.quit();
    passed = true;
  } finally {
    await profile.close(!passed);
  }
}, TIMEOUT);

for (const [denyName, perm] of [
  ["shell deny", { shell: "deny" }],
  ["monitor deny", { monitor: "deny" }],
] as const) {
  test.skipIf(!tmuxAvailable())(`${denyName} refuses both scheduled commands and reminders`, async () => {
    const profile = new Profile(`sched-${denyName.replace(" ", "-")}`, FX_BIN);
    let passed = false;
    try {
      profile.settings({ ...ON, permission: perm });
      profile.script("Try both.", [
        () => fakeGatewayToolCall("d1", "monitor", { action: "start", every: "5m", command: "echo hi", label: "cmd" }),
        () => fakeGatewayToolCall("d2", "monitor", { action: "start", every: "1d", prompt: "Check", label: "rem" }),
        () => fakeGatewayFinalText("BOTH_TRIED"),
      ]);
      const shell = await profile.launch({ env: { ...TRACED, FX_PERMISSION_MODE: "auto" } });
      await shell.session.sendText("Try both.");
      await shell.session.waitForReplyAndTurnEnd("BOTH_TRIED", 30_000);
      expect(monitorTrace(profile, "event=start")).toHaveLength(0);
      await shell.quit();
      passed = true;
    } finally {
      await profile.close(!passed);
    }
  }, TIMEOUT);
}

// A monitor's id reaches fx's trace (FX_TRACE_LOG), which a person may share,
// so it holds no text of the monitor's label, command, or prompt. The label
// shows only on the person's own screen.
const PHONE_PROMPT = "+1 415 867 5309 call back about the refund";
const SECRET_COMMAND = "SECRET_TOKEN=sk_live_9f8e7d6c5b sleep 300";
// Each piece of the prompt and the command that a slug or a cut could keep.
const TRACE_SECRETS = ["867-5309", "867 5309", "8675309", "415-867", "sk_live", "sk-live", "9f8e7d6c5b", "secret-token", "SECRET_TOKEN", "call-back", "call back"];

function stopIdOf(result: string): string {
  return /action=stop and id=([^.\s\\"]+)/.exec(result)?.[1] ?? "";
}

scenario("a monitor's id in the trace holds no label, command, or prompt text, and the screen still shows the label", async (profile) => {
  profile.script("Start both.", [
    () => fakeGatewayToolCall("r1", "monitor", { action: "start", every: "1d", prompt: PHONE_PROMPT }),
    () => fakeGatewayToolCall("c1", "monitor", { action: "start", command: SECRET_COMMAND }),
    () => fakeGatewayToolCall("l1", "monitor", { action: "list" }),
    () => fakeGatewayFinalText("BOTH_STARTED"),
  ]);
  profile.script("Stop both.", [
    () => fakeGatewayToolCall("x1", "monitor", { action: "stop", id: stopIdOf(toolResult(profile, "r1")) }),
    () => fakeGatewayToolCall("x2", "monitor", { action: "stop", id: stopIdOf(toolResult(profile, "c1")) }),
    () => fakeGatewayFinalText("BOTH_STOPPED"),
  ]);
  // No scope filter: every trace scope writes to the file.
  const shell = await profile.launch({ env: { FX_TRACE_SCOPES: undefined } as unknown as Record<string, string> });
  await shell.session.resizeWindow(120, 30, 150);
  await shell.session.sendText("Start both.");
  await shell.session.waitForReplyAndTurnEnd("BOTH_STARTED", 30_000);
  await shell.session.waitForPane((pane) => pane.includes("waiting on 1 monitor") && footerRow(pane).includes("1 reminder"), 30_000);
  expect(stopIdOf(toolResult(profile, "r1"))).not.toBe("");
  expect(stopIdOf(toolResult(profile, "c1"))).not.toBe("");

  await shell.session.sendText("/activities");
  await shell.session.waitForText("[All]", 10_000);
  await shell.session.sendKeys("BTab");
  await shell.session.waitForText("[Monitors]", 10_000);
  await shell.session.waitForText("Activities 2", 30_000);
  const rows = await shell.session.capturePane();
  expect(rows).toMatch(/^  monitor-1 {2,}monitor {2,}\+1 415 867 5309.* {2,}waiting {2,}every 1d$/m);
  expect(rows).toMatch(/^  monitor-2 {2,}monitor {2,}SECRET_TOKEN=sk_live.* {2,}running {2,}\d+s$/m);
  await shell.session.sendKeys("Escape");
  await shell.session.waitForPane((pane) => !pane.includes("[Monitors]"), 10_000);
  // The person's /monitor list shows each label.
  await shell.session.sendText("/monitor");
  await shell.session.waitForText("[Monitors]", 30_000);
  await shell.session.waitForText("Activities 2", 30_000);
  const listed = (await shell.session.capturePane()).replace(/\s+/g, " ");
  await shell.session.sendKeys("Escape");
  await shell.session.waitForPane((pane) => pane.includes("waiting on 1 monitor") && footerRow(pane).includes("1 reminder"), 30_000);

  await shell.session.sendText("Stop both.");
  await shell.session.waitForReplyAndTurnEnd("BOTH_STOPPED", 30_000);
  await shell.session.sendText("/monitor list");
  const empty = await shell.session.waitForText("No monitors are running.", 30_000);
  expect(empty).toContain("[Monitors]");
  expect(empty).toContain("Activities 0");
  expect(empty).not.toMatch(/^  .+ {2,}monitor {2,}/m);
  await shell.session.sendKeys("Escape");
  await shell.quit();

  const trace = readFileSync(profile.wiring, "utf8");
  // The trace saw the monitors start and stop, by id.
  expect(trace).toContain("event=start kind=reminder id=");
  expect(trace).toContain("event=stop id=");
  expect(TRACE_SECRETS.filter((secret) => trace.includes(secret))).toEqual([]);
  expect(listed).toContain("+1 415 867 5309");
  expect(listed).toContain("SECRET_TOKEN=sk_live");
});

for (const exit of ["external kill while hovered", "confirmed Delete"] as const) {
  scenario(`Activities remove a settled shell without further input: ${exit}`, async (profile) => {
    const pidFile = join(profile.workspace, "shell.pid");
    profile.script("Start a loop.", [
      () => fakeGatewayToolCall("loop", "shell", {
        action: "run", command: `echo $$ > '${pidFile}'; while true; do sleep 1; done`, yield_time_ms: 1,
      }),
      () => fakeGatewayFinalText("LOOP_RUNNING"),
    ]);
    const shell = await profile.launch();
    const { session } = shell;
    await session.sendText("Start a loop.");
    await session.waitForReplyAndTurnEnd("LOOP_RUNNING", 30_000);
    const pid = await pidWrittenTo(pidFile);
    await session.sendText("/shells");
    await session.waitForText("[Shells]", 10_000);
    if (exit === "external kill while hovered") {
      const preview = await session.waitForText("─ shell-", 10_000);
      expect(preview).toContain("delete stop");
      const header = /^  status: running (\S+)$/m;
      const elapsed = header.exec(preview)?.[1];
      expect(elapsed).toBeDefined();
      expect(preview).toMatch(/^  folder: .+\n  command: echo/m);
      expect(preview).toContain("output: no output yet");
      expect(preview).not.toContain("quiet:");
      const tick = await session.waitForPane((pane) => header.test(pane) && header.exec(pane)?.[1] !== elapsed, 10_000);
      expect(/^  shell-1 {2,}shell {2,}echo .* {2,}running {2,}(\S+)$/m.exec(tick)?.[1]).toBe(header.exec(tick)?.[1]);
      signalProcess(pid, "SIGKILL");
    } else {
      await session.sendKeys("DC");
      await session.waitForText("press delete again to stop this shell", 10_000);
      await session.sendKeys("DC");
    }
    await waitFor(() => !processAlive(pid), "shell process to exit", 10_000);
    const empty = await session.waitForText("No shells are running.", 10_000);
    expect(empty).toContain("[Shells]");
    expect(empty).not.toContain("─ shell-");
    expect(empty).not.toMatch(/^  shell-/m);
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !pane.includes("[Shells]"), 10_000);
    await shell.quit();
  });
}

scenario("Activities remove a read-only tty shell after its command exits", async (profile) => {
  const pidFile = join(profile.workspace, "tty.pid");
  profile.script("Start tty.", [
    () => fakeGatewayToolCall("tty", "shell", { request: {
      action: "run", command: `echo $$ > '${pidFile}'; exec sleep 300`, profile: "clean", tty: true, yield_time_ms: 300,
    } }),
    () => fakeGatewayFinalText("TTY_RUNNING"),
  ]);
  const shell = await profile.launch();
  const { session } = shell;
  await session.sendText("Start tty.");
  await session.waitForReplyAndTurnEnd("TTY_RUNNING", 30_000);
  const pid = await pidWrittenTo(pidFile);
  await session.waitForPane((pane) => footerRow(pane).endsWith("1 shell · main ↓"), 10_000);
  await session.sendText("/shells");
  const list = await session.waitForText("[Shells]", 10_000);
  const ttyId = /^─ (shell-[A-Za-z0-9_-]{22}) ─/m.exec(list)?.[1];
  expect(ttyId).toBeDefined();
  expect(/^  (shell-\S+) {2,}shell {2,}.+ {2,}running {2,}\d+s$/m.exec(list)?.[1]).toBe(ttyId);
  expect(list).not.toContain("delete stop");
  expect(list).not.toContain("enter open");
  await session.sendKeys("DC");
  await session.sendKeys("DC");
  await session.sendKeys("Enter");
  await session.sendKeys("BTab");
  await session.waitForText("[Agents]", 10_000);
  expect(processAlive(pid)).toBe(true);
  await session.sendKeys("Escape");
  await session.waitForText("1 shell · main ↓", 10_000);
  signalProcess(pid, "SIGKILL");
  await waitFor(() => !processAlive(pid), "tty shell process to exit", 10_000);
  await session.waitForPane((pane) => footerRow(pane).endsWith("gpt-5") && !footerRow(pane).includes("1 shell"), 10_000);
  await session.sendText("/shells");
  await session.waitForText("No shells are running.", 10_000);
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !pane.includes("[Shells]"), 10_000);
  await shell.quit();
});

scenario("Activities Shift+Tab wraps across empty and searched tabs without switching permission mode", async (profile) => {
  const shell = await profile.launch();
  const { session } = shell;
  await session.sendText("/activities");
  await session.waitForText("[All]  Agents  Shells  Monitors", 10_000);
  await session.sendKeys("BTab");
  const monitors = await session.waitForText("[Monitors]", 10_000);
  expect(monitors).toContain("No monitors are running.");
  await session.resizeWindow(40, 24, 200);
  await session.sendKeys("BTab");
  const narrow = await session.waitForText("[Shells]", 10_000);
  expect(narrow).toContain("No shells are running.");
  await session.resizeWindow(100, 24, 200);
  await session.sendLiteral("main");
  await session.waitForText("esc clear", 10_000);
  await session.sendKeys("BTab");
  const agents = await session.waitForText("[Agents]", 10_000);
  expect(agents).toContain("Activities 1");
  expect(agents).toContain("tab category");
  await session.sendKeys("Tab");
  const filtered = await session.waitForText("[Shells]", 10_000);
  expect(filtered).toContain("Activities 0");
  expect(filtered).toContain("esc clear");
  expect(filtered).not.toContain("No shells are running.");
  await session.sendKeys("Escape");
  await session.waitForText("No shells are running.", 10_000);
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => footerRow(pane).startsWith("full access ·"), 10_000);
  await shell.quit();
});

scenario("Activities open for a shell alone, filters by command, and stops the selected process", async (profile) => {
  const pidFile = join(profile.workspace, "shell.pid");
  const command = `echo activityprobe; echo $$ > '${pidFile}'; exec sleep 120`;
  profile.script("Start the job.", [
    () => fakeGatewayToolCall("s1", "shell", {
      action: "run", command, yield_time_ms: 100,
    }),
    () => fakeGatewayFinalText("JOB_RUNNING"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  const { session } = shell;
  await session.sendText("Start the job.");
  await session.waitForReplyAndTurnEnd("JOB_RUNNING", 30_000);
  const pid = await pidWrittenTo(pidFile);
  await session.waitForPane((pane) => footerRow(pane).endsWith("1 shell · main ↓"), 10_000);
  await session.sendKeys("Down");
  const all = await session.waitForPane((pane) => pane.includes("Activities 2") && pane.includes("[All]"), 10_000);
  expect(all).toMatch(/^  └ shell-1 {2,}shell {2,}echo activityprobe.* {2,}running {2,}\d+s$/m);
  expect(all).not.toContain("─ shell-");
  const transcript = all.slice(0, all.lastIndexOf("┃")).trim();
  expect(transcript).toContain("JOB_RUNNING");
  await session.sendKeys("Down");
  const hovered = await session.waitForText("─ shell-", 10_000);
  expect(hovered.slice(0, hovered.indexOf("─ shell-"))).toContain(transcript);
  expect(hovered.indexOf("─ shell-")).toBeLessThan(hovered.indexOf("Activities 2"));
  expect(hovered).toMatch(/^─ shell-1 ─+\n  status: running \S+$/m);
  expect(hovered).toContain("delete stop");
  expect(hovered).not.toContain("enter open");
  await session.sendLiteral("ACTIVITYPROBE");
  const match = await session.waitForPane((pane) => pane.includes("Activities 1") && pane.includes("esc clear"), 10_000);
  expect(match).toMatch(/^  shell-1 {2,}shell {2,}echo activityprobe/m);
  await session.sendKeys("Escape");
  await session.waitForText("Activities 2", 10_000);
  await session.sendKeys("C-x");
  await session.waitForText("1 shell · main ↓", 10_000);
  await session.sendText("/shells");
  await session.waitForText("[Shells]", 10_000);
  const preview = await session.waitForText("─ shell-", 10_000);
  expect(preview.replace(/\s+/g, "")).toContain(command.replace(/\s+/g, ""));
  expect(preview).toMatch(/^  quiet: \S+\n  command: echo/m);
  expect(preview).toMatch(/^  output:\n  activityprobe *$/m);
  expect(preview).not.toContain("no output yet");
  expect(preview).not.toContain("Stop shell");
  await session.sendKeys("Enter");
  await session.sendKeys("DC");
  await session.waitForText("press delete again to stop this shell", 10_000);
  const armed = (await session.capturePaneEscapes()).split("\n");
  // fx-dark's error slot is palette entry 252. tmux can combine bold and color.
  const warning = /\x1b\[(?:[0-9]+;)*38;5;252m/;
  expect(armed.slice(armed.findIndex((line) => line.includes("Activities"))).find((line) => line.includes("shell-1"))).toMatch(warning);
  expect(armed.find((line) => line.includes("press delete again"))).toMatch(warning);
  expect(processAlive(pid)).toBe(true);
  await session.sendKeys("DC");
  await waitFor(() => !processAlive(pid), "shell process to exit after confirmation", 10_000);
  await session.sendKeys("Escape");
  await session.waitForPane((pane) => !pane.includes("[Shells]"), 10_000);
  await shell.quit();
});

scenario("Activities shows monitors with 40-column fit, hover preview, confirmed stop, and empty state", async (profile) => {
  const pidFile = join(profile.workspace, "mon1.pid");
  const longCmd = `echo $$ > mon1.pid; msg='sha=$(gh api repos/vercel-labs/fx/commits/main -q .sha) || exit 1; out=$(gh api "repos/vercel-labs/fx/commits/$sha/check-runs?per_page=100" --paginate)'; echo "$msg"; sleep 30`;
  profile.script("Start both monitors.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", every: "5m", command: longCmd, until: "^MAIN GREEN$", label: "fx main CI" }),
    () => fakeGatewayToolCall("m2", "monitor", { action: "start", every: "1d", prompt: "Review open PRs and check main CI status", label: "daily check" }),
    () => fakeGatewayFinalText("BOTH_STARTED"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  await shell.session.resizeWindow(100, 24, 150);
  await shell.session.sendText("Start both monitors.");
  await shell.session.waitForReplyAndTurnEnd("BOTH_STARTED", 30_000);
  await shell.session.waitForPane((pane) => pane.includes("waiting on 1 monitor") && footerRow(pane).includes("1 reminder"), 30_000);
  const pid = await pidWrittenTo(pidFile);
  expect(processAlive(pid)).toBe(true);

  for (const entry of ["Down", "/activities"]) {
    if (entry === "Down") await shell.session.sendKeys(entry);
    else await shell.session.sendText(entry);
    const all = await shell.session.waitForPane((pane) => pane.includes("Activities 3") && pane.includes("[All]"), 10_000);
    expect(all).toMatch(/^  ├ fx main CI {2,}monitor {2,}echo .* {2,}running {2,}every 5m$/m);
    expect(all).toMatch(/^  └ daily check {2,}monitor {2,}Review open PRs.* {2,}waiting {2,}every 1d$/m);
    await shell.session.sendKeys("Tab");
    const agents = await shell.session.waitForText("[Agents]", 10_000);
    expect(agents).toContain("Activities 1");
    expect(agents).not.toMatch(/^  [├└] .* {2,}monitor {2,}/m);
    await shell.session.sendKeys("Escape");
      await shell.session.waitForPane((pane) => pane.includes("waiting on 1 monitor") && footerRow(pane).includes("1 reminder"), 30_000);
  }

  // 1. Activities opens the Monitors tab at 100 columns without writing a transcript notice.
  await shell.session.sendText("/activities");
  await shell.session.waitForText("[All]", 10_000);
  await shell.session.sendKeys("BTab");
  await shell.session.waitForText("[Monitors]", 10_000);
  await shell.session.waitForText("Activities 2", 30_000);
  const pane100 = await shell.session.capturePane();
  expect(pane100).toContain("Activities 2");
  expect(pane100).toContain("[Monitors]");
  expect(pane100).toMatch(/^  fx main CI {2,}monitor {2,}echo .* {2,}running {2,}every 5m$/m);
  expect(pane100).toMatch(/^  daily check {2,}monitor {2,}Review open PRs.* {2,}waiting {2,}every 1d$/m);
  const monitorRows = pane100.slice(pane100.indexOf("Activities 2")).split("\n").filter((line) => / {2,}monitor {2,}/.test(line));
  expect(monitorRows).toHaveLength(2);
  expect(monitorRows[0]!.indexOf("echo ")).toBe(monitorRows[1]!.indexOf("Review open PRs"));
  expect(monitorRows[0]!.indexOf("running")).toBe(monitorRows[1]!.indexOf("waiting"));
  expect(monitorRows[0]!.indexOf("every ")).toBe(monitorRows[1]!.indexOf("every "));
  expect(pane100).not.toContain("monitor: monitor-1");
  expect(pane100).toContain("─ monitor-1 ─");
  expect(pane100).not.toContain("Stop monitor");

  // 2. Narrow 40-column terminal keeps each monitor row on one line without wrapping.
  await shell.session.resizeWindow(40, 24, 200);
  await shell.session.waitForText("Activities 2", 30_000);
  const pane40 = await shell.session.capturePane();
  const lines40 = pane40.slice(pane40.indexOf("Activities 2")).split("\n");
  const idxMon1 = lines40.findIndex((l) => l.startsWith("  fx main CI"));
  const idxMon2 = lines40.findIndex((l) => l.startsWith("  daily che…"));
  expect(idxMon1).toBeGreaterThan(-1);
  expect(idxMon2).toBe(idxMon1 + 1);
  for (const line of lines40) expect(line.length).toBeLessThanOrEqual(40);

  // Hovering a reminder replaces the command card, not the list.
  await shell.session.resizeWindow(120, 30, 200);
  await shell.session.sendKeys("Down");
  const reminder = await shell.session.waitForText("prompt: Review open PRs", 10_000);
  expect(reminder).toMatch(/^─ monitor-2 ─+\n  kind: reminder\n  status: next in \d+s$/m);
  expect(reminder).not.toContain("output:");
  await shell.session.sendKeys("Up");
  const preview = await shell.session.waitForText("─ monitor-1 ─", 10_000);
  expect(preview).toMatch(/^─ monitor-1 ─+\n  kind: schedule\n  status: running$/m);
  expect(preview).toMatch(/^  log: .+\n  command: echo/m);
  expect(preview).toContain("every: 5m");
  expect(preview).toContain("until: ^MAIN GREEN$");
  expect(preview).toContain("--paginate");
  expect(preview.replace(/\s+/g, "")).toContain(longCmd.replace(/\s+/g, ""));
  await shell.session.sendKeys("DC");
  await shell.session.waitForText("press delete again to stop this monitor", 10_000);
  expect(processAlive(pid)).toBe(true);
  await shell.session.sendKeys("DC");
  await shell.session.waitForText("Monitor monitor-1 stopped.", 30_000);
  await shell.session.waitForPane(pane => pane.includes("[Monitors]") && pane.includes("Activities 1"), 30_000);
  await waitFor(() => !processAlive(pid), "monitor-1 process to exit after menu stop", 30_000);
  const afterStopPane = await shell.session.capturePane();
  expect(monitorActivityRow(afterStopPane, "fx main CI")).toBe("");
  expect(monitorActivityRow(afterStopPane, "daily check")).toMatch(/^  daily check {2,}monitor {2,}Review open PRs.* {2,}waiting {2,}every 1d$/);
  expect(afterStopPane).toContain("─ monitor-2 ─");

  // Stopping the last monitor leaves the Monitors tab empty.
  await shell.session.sendKeys("Escape");
  await shell.session.waitForText("1 reminder", 30_000);
  await shell.session.sendText("/monitor stop monitor-2");
  await shell.session.waitForText("Monitor monitor-2 stopped.", 30_000);
  await shell.session.sendText("/activities");
  await shell.session.waitForText("[All]", 10_000);
  await shell.session.sendKeys("BTab");
  await shell.session.waitForText("[Monitors]", 10_000);
  const empty = await shell.session.waitForText("No monitors are running.", 30_000);
  expect(empty).toContain("[Monitors]");
  expect(empty).toContain("Activities 0");
  expect(empty).not.toMatch(/^  .+ {2,}monitor {2,}/m);
  await shell.session.sendKeys("Escape");
  await shell.quit();
});

scenario("Activities refreshes event counts in the preview while the list shows elapsed time", async (profile) => {
  const go1 = join(profile.workspace, "go1");
  const go2 = join(profile.workspace, "go2");
  const cmd = `while [ ! -e '${go1}' ]; do sleep 0.05; done; printf 'ev%s-one\\n' 'ent'; while [ ! -e '${go2}' ]; do sleep 0.05; done; printf 'ev%s-two\\n' 'ent'; sleep 30`;
  profile.script("Start eventer.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: cmd, label: "eventer" }),
    () => fakeGatewayFinalText("EVENTER_STARTED"),
  ]);
  profile.answer("event-one", "SAW_EVENT_ONE");
  profile.answer("event-two", "SAW_EVENT_TWO");

  const shell = await profile.launch({ env: { ...TRACED, FX_TEST_MONITOR_GAP_MS: "300" } });
  await shell.session.resizeWindow(100, 30, 150);
  await shell.session.sendText("Start eventer.");
  await shell.session.waitForReplyAndTurnEnd("EVENTER_STARTED", 30_000);
  await shell.session.waitForText("1 monitor", 30_000);

  // Open Activities while count is 0/100, then trigger event-one without closing the menu.
  await shell.session.sendText("/activities");
  await shell.session.waitForText("[All]", 10_000);
  await shell.session.sendKeys("BTab");
  await shell.session.waitForText("[Monitors]", 10_000);
  await shell.session.waitForText("Activities 1", 30_000);
  await shell.session.waitForText("0/100", 30_000);
  const beforePane = await shell.session.capturePane();
  expect(beforePane).toContain("events: 0/100");
  expect(beforePane).toMatch(/^─ monitor-1 ─+\n  kind: watch\n  status: running$/m);

  writeFileSync(go1, "");
  await shell.session.waitForReplyAndTurnEnd("SAW_EVENT_ONE", 30_000);
  await shell.session.waitForText("1/100", 5_000);
  const afterPane = await shell.session.capturePane();
  expect(afterPane).toContain("Activities 1");
  expect(afterPane).toMatch(/^  eventer {2,}monitor {2,}while .* {2,}running {2,}\d+s$/m);
  expect(afterPane.slice(afterPane.indexOf("Activities 1"))).not.toContain("1/100");

  expect(afterPane).toContain("events: 1/100");
  writeFileSync(go2, "");
  await shell.session.waitForReplyAndTurnEnd("SAW_EVENT_TWO", 30_000);
  const preview = await shell.session.waitForText("events: 2/100", 5_000);
  expect(preview).toContain("─ monitor-1 ─");
  expect(preview).toMatch(/^  eventer {2,}monitor {2,}while .* {2,}running {2,}\d+s$/m);
  expect(preview.slice(preview.indexOf("Activities 1"))).not.toContain("2/100");
  await shell.session.sendKeys("Escape");
  await shell.quit();
});

scenario("/monitor opens an inline menu with list, 40-column fit, detail, stop action, and empty state", async (profile) => {
  const pidFile = join(profile.workspace, "mon1.pid");
  const longCmd = `echo $$ > '${pidFile}'; msg='sha=$(gh api repos/vercel-labs/fx/commits/main -q .sha) || exit 1; out=$(gh api "repos/vercel-labs/fx/commits/$sha/check-runs?per_page=100" --paginate)'; echo "$msg"; sleep 30`;
  profile.script("Start both monitors.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", every: "5m", command: longCmd, until: "^MAIN GREEN$", label: "fx main CI" }),
    () => fakeGatewayToolCall("m2", "monitor", { action: "start", every: "1d", prompt: "Review open PRs and check main CI status", label: "daily check" }),
    () => fakeGatewayFinalText("BOTH_STARTED"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  await shell.session.resizeWindow(100, 24, 150);
  await shell.session.sendText("Start both monitors.");
  await shell.session.waitForReplyAndTurnEnd("BOTH_STARTED", 30_000);
  await shell.session.waitForPane((pane) => pane.includes("waiting on 1 monitor") && footerRow(pane).includes("1 reminder"), 30_000);
  const pid = await pidWrittenTo(pidFile);
  expect(processAlive(pid)).toBe(true);

  // 1. /monitor opens the inline menu at 100 columns without writing a transcript notice.
  await shell.session.sendText("/monitor");
  const pane100 = await shell.session.waitForText("[Monitors]", 30_000);
  expect(pane100).toContain("Activities 2");
  expect(pane100).toContain("─ monitor-1 ─");
  expect(pane100).toContain("kind: schedule");
  expect(pane100).toMatch(/^  fx main CI {2,}monitor {2,}echo .* {2,}running {2,}every 5m$/m);
  expect(pane100).toMatch(/^  daily check {2,}monitor {2,}Review open PRs.* {2,}waiting {2,}every 1d$/m);
  expect(pane100).not.toContain("monitor: monitor-1");
  expect(pane100.slice(pane100.indexOf("Activities 2"))).not.toContain("--paginate");

  // 2. Narrow 40-column terminal keeps each monitor row on one line without wrapping.
  await shell.session.resizeWindow(40, 24, 200);
  await shell.session.waitForText("[Monitors]", 30_000);
  const pane40 = await shell.session.capturePane();
  const lines40 = pane40.split("\n");
  const idxMon1 = lines40.findIndex((l) => l.startsWith("  fx main CI"));
  const idxMon2 = lines40.findIndex((l) => l.startsWith("  daily che…"));
  expect(idxMon1).toBeGreaterThan(-1);
  expect(idxMon2).toBe(idxMon1 + 1);
  for (const line of lines40) expect(line.length).toBeLessThanOrEqual(40);

  // 3. Resize back to 100 cols, navigate with arrows, and press Enter for detail view.
  // The running check writes its log at once, so the log row shows; 30 rows fit the whole command.
  await shell.session.resizeWindow(100, 30, 200);
  await shell.session.waitForText("[Monitors]", 30_000);
  await shell.session.sendKeys("Down");
  expect(await shell.session.waitForText("─ monitor-2 ─", 10_000)).toContain("kind: reminder");
  await shell.session.sendKeys("Enter");
  expect(await shell.session.waitForText("Stop monitor", 10_000)).toContain("daily check");
  await shell.session.sendKeys("Escape");
  expect(await shell.session.waitForText("[Monitors]", 10_000)).toContain("─ monitor-2 ─");
  await shell.session.sendKeys("Up");
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Stop monitor", 30_000);
  const detailPane = await shell.session.capturePane();
  expect(detailPane).toContain("monitor-1");
  expect(detailPane).toContain("schedule");
  expect(detailPane).toContain("^MAIN GREEN$");
  expect(detailPane).toContain("--paginate");
  expect(detailPane).toContain("Stop monitor");

  // 4. Esc goes back from detail to list.
  await shell.session.sendKeys("Escape");
  await shell.session.waitForText("[Monitors]", 30_000);
  await shell.session.waitForText("─ monitor-1 ─", 10_000);

  // 5. Re-open detail and press Enter to stop monitor-1: process dies, row disappears, short notice prints.
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Stop monitor", 30_000);
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Monitor monitor-1 stopped.", 30_000);
  await shell.session.waitForPane(pane => pane.includes("[Monitors]") && pane.includes("Activities 1"), 30_000);
  await waitFor(() => !processAlive(pid), "monitor-1 process to exit after menu stop", 30_000);
  const afterStopPane = await shell.session.capturePane();
  expect(monitorActivityRow(afterStopPane, "fx main CI")).toBe("");
  expect(monitorActivityRow(afterStopPane, "daily check")).toMatch(/^  daily check {2,}monitor {2,}Review open PRs.* {2,}waiting {2,}every 1d$/);
  expect(afterStopPane).toContain("─ monitor-2 ─");

  // Stopping the last monitor leaves the Monitors tab empty.
  await shell.session.sendKeys("Escape");
  await shell.session.waitForText("1 reminder", 30_000);
  await shell.session.sendText("/monitor stop monitor-2");
  await shell.session.waitForText("Monitor monitor-2 stopped.", 30_000);
  await shell.session.sendText("/monitor list");
  const empty = await shell.session.waitForText("No monitors are running.", 30_000);
  expect(empty).toContain("[Monitors]");
  expect(empty).toContain("Activities 0");
  expect(empty).not.toMatch(/^  .+ {2,}monitor {2,}/m);
  await shell.session.sendKeys("Escape");
  await shell.quit();
});

scenario("/monitor menu refreshes event counts live in both preview and detail views without closing", async (profile) => {
  const go1 = join(profile.workspace, "go1");
  const go2 = join(profile.workspace, "go2");
  const cmd = `while [ ! -e '${go1}' ]; do sleep 0.05; done; printf 'ev%s-one\\n' 'ent'; while [ ! -e '${go2}' ]; do sleep 0.05; done; printf 'ev%s-two\\n' 'ent'; sleep 30`;
  profile.script("Start eventer.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: cmd, label: "eventer" }),
    () => fakeGatewayFinalText("EVENTER_STARTED"),
  ]);
  profile.answer("event-one", "SAW_EVENT_ONE");
  profile.answer("event-two", "SAW_EVENT_TWO");

  const shell = await profile.launch({ env: { ...TRACED, FX_TEST_MONITOR_GAP_MS: "300" } });
  await shell.session.resizeWindow(100, 30, 150);
  await shell.session.sendText("Start eventer.");
  await shell.session.waitForReplyAndTurnEnd("EVENTER_STARTED", 30_000);
  await shell.session.waitForText("1 monitor", 30_000);

  // Open /monitor while count is 0/100, then trigger event-one without closing the menu.
  await shell.session.sendText("/monitor");
  await shell.session.waitForText("[Monitors]", 30_000);
  await shell.session.waitForText("0/100", 30_000);
  const beforePane = await shell.session.capturePane();
  expect(beforePane).toContain("0/100");

  writeFileSync(go1, "");
  await shell.session.waitForReplyAndTurnEnd("SAW_EVENT_ONE", 30_000);
  await shell.session.waitForText("1/100", 5_000);
  const afterPane = await shell.session.capturePane();
  expect(afterPane).toContain("[Monitors]");
  expect(afterPane).toMatch(/^  eventer {2,}monitor {2,}while .* {2,}running {2,}\d+s$/m);
  expect(afterPane).toContain("events: 1/100");

  // Open detail view and trigger event-two without closing detail.
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Stop monitor", 30_000);
  const detailBefore = await shell.session.capturePane();
  expect(detailBefore).toContain("1/100");

  writeFileSync(go2, "");
  await shell.session.waitForReplyAndTurnEnd("SAW_EVENT_TWO", 30_000);
  await shell.session.waitForText("2/100", 5_000);
  const detailAfter = await shell.session.capturePane();
  expect(detailAfter).toContain("Stop monitor");
  expect(detailAfter).toContain("2/100");

  await shell.session.sendKeys("Escape");
  await shell.session.sendKeys("Escape");
  await shell.quit();
});

test.skipIf(!tmuxAvailable())("/monitor with experimental.monitor off prints the enable hint", async () => {
  const profile = new Profile("slash-monitor-off", FX_BIN);
  let passed = false;
  try {
    profile.settings({ experimental: { monitor: false } });
    const shell = await profile.launch({ env: TRACED });
    await shell.session.sendText("/monitor");
    await shell.session.waitForText("fx config set experimental.monitor true", 30_000);
    await shell.quit();
    passed = true;
  } finally {
    await profile.close(!passed);
  }
}, TIMEOUT);

scenario("quit and resume restores v2 scheduled command and reminder in place, and a legacy record starts neither with no model request", async (profile) => {
  profile.script("Start schedule and reminder.", [
    () => fakeGatewayToolCall("s1", "monitor", { action: "start", every: "5m", command: "echo ping", label: "ping" }),
    () => fakeGatewayToolCall("s2", "monitor", { action: "start", every: "1d", prompt: "Daily review", label: "review" }),
    () => fakeGatewayFinalText("BOTH_LIVE"),
  ]);
  const first = await profile.launch({ env: TRACED });
  await first.session.sendText("Start schedule and reminder.");
  await first.session.waitForReplyAndTurnEnd("BOTH_LIVE", 30_000);
  const id = first.current()!;
  const file = recordPath(profile, id);
  // Wait for run 1 of `echo ping` to settle so the snapshot records its baseline.
  await waitFor(() => {
    if (!existsSync(file)) return false;
    try {
      const rec = JSON.parse(readFileSync(file, "utf8"));
      return rec.monitors?.length === 2 && rec.monitors[0].first_run_done === true;
    } catch {
      return false;
    }
  }, "initial scheduled run to settle in v2 snapshot", 30_000);
  await first.quit();

  const savedJson = readFileSync(file, "utf8");
  const savedRec = JSON.parse(savedJson);
  expect(savedRec.schema_version).toBe(2);
  expect(savedRec.session_id).toBe(id);
  expect(savedJson).toContain('"every": "5m"');
  expect(savedJson).toContain('"every": "1d"');
  expect(savedJson).toContain('"prompt": "Daily review"');
  expect(savedJson).toContain('"next_run_ms":');

  // Reopen v2 snapshot: both restore in place with zero model calls.
  const requestsBefore = profile.gateway.requests.length;
  const second = await profile.launch({ args: ["-r", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=restored ").length >= 2, "both v2 monitors restored", 30_000);
  await second.session.waitForPane((pane) => pane.includes("waiting on 1 monitor") && footerRow(pane).includes("1 reminder"), 30_000);
  expect(profile.gateway.requests.length).toBe(requestsBefore);
  await second.session.sendText("/monitor stop monitor-1");
  await second.session.waitForText("Monitor monitor-1 stopped.", 30_000);
  await second.session.sendText("/monitor stop monitor-2");
  await second.session.waitForText("Monitor monitor-2 stopped.", 30_000);
  await second.quit();
  expect(existsSync(file)).toBe(false);

  // An explicit legacy unversioned record holds no approval fx recorded: it
  // starts neither the scheduled command nor the reminder, sends no model
  // request, and stays untouched.
  const schedNextMs = Date.now() + 4 * 60_000;
  const futureMs = Date.now() + 23 * 3_600_000;
  mkdirSync(join(profile.home, ".fx", "monitors"), { recursive: true });
  const legacyText = JSON.stringify({
    next_id: 3,
    monitors: [
      { id: "mon-1", label: "ping", command: "echo ping", every: "5m", next_run_ms: schedNextMs },
      { id: "mon-2", label: "review", prompt: "Daily review", every: "1d", next_run_ms: futureMs },
    ],
  });
  writeFileSync(file, legacyText);
  const legacyReqBefore = profile.gateway.requests.length;
  const third = await profile.launch({ args: ["-r", id], env: TRACED });
  await third.session.waitForText("kept an older monitor record", 30_000);
  expect(monitorTrace(profile, "event=record_ignored reason=legacy count=2")).toHaveLength(1);
  expect(monitorTrace(profile, "event=restored id=monitor-1 kind=scheduled_command")).toHaveLength(1);
  expect(monitorTrace(profile, "event=restored id=monitor-2 kind=reminder")).toHaveLength(1);
  expect(footerRow(await third.session.capturePane())).not.toContain("reminder");
  expect(profile.gateway.requests.length).toBe(legacyReqBefore);
  await third.quit();
  expect(readFileSync(file, "utf8")).toBe(legacyText);
});

scenario("a saved-session /permissions remember deny stops a running scheduled command on its next tick", async (profile) => {
  const cmd = "echo tick_ok";
  profile.script("Watch tick every minute.", [
    () => fakeGatewayToolCall("s1", "monitor", { action: "start", every: "1m", command: cmd, label: "ticker" }),
    () => fakeGatewayFinalText("TICKER_STARTED"),
  ]);
  profile.answer("permission rule now denies this monitor", "SAW_DENIED_STOP");
  const shell = await profile.launch({
    env: { ...TRACED, FX_PERMISSION_MODE: "auto", FX_TEST_MONITOR_EVERY_MS: "1500" },
  });
  await shell.session.sendText("Watch tick every minute.");
  await shell.session.waitForReplyAndTurnEnd("TICKER_STARTED", 30_000);
  await shell.session.waitForText("1 monitor", 30_000);

  // Remember an exact saved-session deny rule for this command and confirm it.
  await shell.session.sendText(`/permissions remember deny shell {"action":"run","command":"${cmd}"}`);
  await shell.session.waitForText("Remember deny for this saved session", 30_000);
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("SAW_DENIED_STOP", 30_000);

  const deniedReqs = monitorRequests(profile).filter((b) => b.includes("monitor ended: permission rule now denies this monitor"));
  expect(deniedReqs).toHaveLength(1);
  await shell.quit();
});

test.skipIf(!tmuxAvailable())("switching from full-access to auto enforces a configured deny rule on a running scheduled command", async () => {
  const profile = new Profile("sched-mode-deny", FX_BIN);
  let passed = false;
  try {
    profile.settings({ ...ON, permission: { bash: "deny" } });
    profile.script("Watch ping every minute.", [
      () => fakeGatewayToolCall("s1", "monitor", { action: "start", every: "1m", command: "echo ping", label: "ping" }),
      () => fakeGatewayFinalText("PING_STARTED"),
    ]);
    profile.answer("permission rule now denies this monitor", "SAW_MODE_DENIED");
    const shell = await profile.launch({
      env: { ...TRACED, FX_PERMISSION_MODE: "full-access", FX_TEST_MONITOR_EVERY_MS: "1500" },
    });
    await shell.session.sendText("Watch ping every minute.");
    await shell.session.waitForReplyAndTurnEnd("PING_STARTED", 30_000);
    await shell.session.waitForText("1 monitor", 30_000);

    // Leave full-access so configured deny rules now apply on the next scheduled tick.
    await shell.session.sendText("/permissions auto");
    await shell.session.waitForText("SAW_MODE_DENIED", 30_000);
    const deniedReqs = monitorRequests(profile).filter((b) => b.includes("monitor ended: permission rule now denies this monitor"));
    expect(deniedReqs).toHaveLength(1);
    await shell.quit();
    passed = true;
  } finally {
    await profile.close(!passed);
  }
}, TIMEOUT);

scenario("a saved-session /permissions remember deny stops a running reminder on its next firing", async (profile) => {
  const args = { action: "start", every: "1d", prompt: "Triage CVEs", label: "cves" };
  profile.script("Remind me daily.", [
    () => fakeGatewayToolCall("r1", "monitor", args),
    () => fakeGatewayFinalText("REMINDER_LIVE"),
  ]);
  profile.answer("permission rule now denies this monitor", "SAW_REMINDER_DENIED");
  profile.answer("Monitor event", "SAW_REMINDER_TICK");
  const shell = await profile.launch({
    env: { ...TRACED, FX_PERMISSION_MODE: "auto", FX_TEST_MONITOR_EVERY_MS: "1200" },
  });
  await shell.session.sendText("Remind me daily.");
  await shell.session.waitForReplyAndTurnEnd("REMINDER_LIVE", 30_000);
  await shell.session.waitForText("1 reminder", 30_000);

  await shell.session.sendText(`/permissions remember deny monitor ${JSON.stringify(args)}`);
  await shell.session.waitForText("Remember deny for this saved session", 30_000);
  await shell.session.sendKeys("Enter");
  await shell.session.waitForReplyAndTurnEnd("SAW_REMINDER_DENIED", 30_000);

  const deniedReqs = monitorRequests(profile).filter((b) => b.includes("monitor ended: permission rule now denies this monitor"));
  expect(deniedReqs).toHaveLength(1);
  const countAtStop = monitorRequests(profile).length;
  await shell.session.sendText("/monitor");
  const empty = await shell.session.waitForText("No monitors are running.", 30_000);
  expect(empty).toContain("[Monitors]");
  expect(empty).toContain("Activities 0");
  expect(empty).not.toMatch(/^  .+ {2,}monitor {2,}/m);
  await shell.session.sendKeys("Escape");
  await Bun.sleep(1500);
  expect(monitorRequests(profile).length).toBe(countAtStop);
  await shell.quit();
});

test.skipIf(!tmuxAvailable())("switching from full-access to auto enforces a configured monitor deny rule on a running reminder", async () => {
  const profile = new Profile("rem-mode-deny", FX_BIN);
  let passed = false;
  try {
    profile.settings({ ...ON, permission: { monitor: "deny" } });
    profile.script("Remind me daily.", [
      () => fakeGatewayToolCall("r1", "monitor", { action: "start", every: "1d", prompt: "Daily standup", label: "standup" }),
      () => fakeGatewayFinalText("REM_STARTED"),
    ]);
    profile.answer("permission rule now denies this monitor", "SAW_REM_MODE_DENIED");
    const shell = await profile.launch({
      env: { ...TRACED, FX_PERMISSION_MODE: "full-access", FX_TEST_MONITOR_EVERY_MS: "1200" },
    });
    await shell.session.sendText("Remind me daily.");
    await shell.session.waitForReplyAndTurnEnd("REM_STARTED", 30_000);
    await shell.session.waitForText("1 reminder", 30_000);

    await shell.session.sendText("/permissions auto");
    await shell.session.waitForReplyAndTurnEnd("SAW_REM_MODE_DENIED", 30_000);
    const deniedReqs = monitorRequests(profile).filter((b) => b.includes("monitor ended: permission rule now denies this monitor"));
    expect(deniedReqs).toHaveLength(1);
    await shell.quit();
    passed = true;
  } finally {
    await profile.close(!passed);
  }
}, TIMEOUT);

scenario("ask mode discloses scheduled monitor recurrence, and an always grant for a single shell run does not auto-approve a schedule", async (profile) => {
  const cmd = "echo repeat_once";
  profile.script("Run it once.", [
    () => fakeGatewayToolCall("s1", "shell", { action: "run", command: cmd }),
    () => fakeGatewayFinalText("ONCE_DONE"),
  ]);
  profile.script("Now schedule it.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", every: "5m", command: cmd, until: "STOP_NOW", label: "rep" }),
    () => fakeGatewayFinalText("SCHED_APPROVED"),
  ]);
  const shell = await profile.launch({ env: { ...TRACED, FX_PERMISSION_MODE: "ask" } });
  await shell.session.sendText("Run it once.");
  await shell.session.waitForText("Would you like to run the following command?", 30_000);
  // Choose 2: "Yes, and don't ask again for this exact command".
  await shell.session.sendKeys("2");
  await shell.session.waitForReplyAndTurnEnd("ONCE_DONE", 30_000);

  // Starting a scheduled monitor of the EXACT same command must still ask and name the recurrence + stop conditions.
  await shell.session.sendText("Now schedule it.");
  const pane = await shell.session.waitForText("Would you like to run the following command every 5m?", 30_000);
  expect(pane).toContain("STOP_NOW");
  expect(pane).toContain("100 events");
  await shell.session.sendKeys("1");
  await shell.session.waitForReplyAndTurnEnd("SCHED_APPROVED", 30_000);
  await shell.quit();
});

scenario("auto mode safety review receives monitor kind, every interval, and stop conditions for a scheduled command", async (profile) => {
  profile.script("Schedule a push check.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", every: "5m", command: "curl -fs https://example.com/hook", until: "MERGED", label: "hook" }),
    () => fakeGatewayFinalText("AUTO_SCHED_STARTED"),
  ]);
  const shell = await profile.launch({ env: { ...TRACED, FX_PERMISSION_MODE: "auto" } });
  await shell.session.sendText("Schedule a push check.");
  await shell.session.waitForReplyAndTurnEnd("AUTO_SCHED_STARTED", 30_000);
  const reviewBodies = profile.gateway.classifierRequests
    .map((r) => r.body)
    .filter((b) => b.includes("action: command") && b.includes("https://example.com/hook"));
  expect(reviewBodies.length).toBeGreaterThanOrEqual(1);
  expect(reviewBodies[0]).toContain("monitor_kind: scheduled");
  expect(reviewBodies[0]).toContain("every: 5m");
  expect(reviewBodies[0]).toContain("MERGED");
  expect(reviewBodies[0]).toContain("100 events");
  await shell.quit();
});

scenario("a saved deny on the plain shell command overrides an earlier scheduled monitor allow and runs nothing", async (profile) => {
  const marker = join(profile.workspace, "must-not-run.txt");
  const cmd = `touch '${marker}'; echo sched_ran`;
  profile.script("Start the first schedule.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", every: "5m", command: cmd, label: "job" }),
    () => fakeGatewayFinalText("FIRST_SCHED_STARTED"),
  ]);
  profile.script("Start the schedule again.", [
    () => fakeGatewayToolCall("m2", "monitor", { action: "start", every: "5m", command: cmd, label: "job" }),
    () => fakeGatewayFinalText("SECOND_SCHED_TRIED"),
  ]);
  const shell = await profile.launch({ env: { ...TRACED, FX_PERMISSION_MODE: "ask" } });
  // 1. Start and approve with "2" ("Yes, and don't ask again for this scheduled command").
  await shell.session.sendText("Start the first schedule.");
  await shell.session.waitForText("Would you like to run the following command every 5m?", 30_000);
  await shell.session.sendKeys("2");
  await shell.session.waitForReplyAndTurnEnd("FIRST_SCHED_STARTED", 30_000);
  await waitFor(() => existsSync(marker), "first approved scheduled run to create marker", 30_000);
  await shell.session.sendText("/monitor stop monitor-1");
  await shell.session.waitForText("Monitor monitor-1 stopped.", 30_000);
  rmSync(marker, { force: true });

  // 2. Also add a saved-session allow for the scheduled monitor, then a saved-session deny on the plain shell command.
  await shell.session.sendText(`/permissions remember allow monitor ${JSON.stringify({ action: "start", every: "5m", command: cmd })}`);
  await shell.session.waitForText("Remember allow for this saved session", 30_000);
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("saved-session permission rule updated", 30_000);

  await shell.session.sendText(`/permissions remember deny shell ${JSON.stringify({ action: "run", command: cmd })}`);
  await shell.session.waitForText("Remember deny for this saved session", 30_000);
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("saved-session permission rule updated", 30_000);

  // 3. Starting the scheduled monitor again must be denied without running the command.
  await shell.session.sendText("Start the schedule again.");
  await shell.session.waitForReplyAndTurnEnd("SECOND_SCHED_TRIED", 30_000);
  expect(toolResult(profile, "m2")).toContain("permission");
  expect(existsSync(marker)).toBe(false);
  expect(monitorTrace(profile, "event=start kind=scheduled_command")).toHaveLength(1);
  await shell.quit();
});

scenario("a resumed session with a saved deny in origin/main foreground format refuses plain runs, stream monitors, scheduled monitors, and stops a running schedule", async (profile) => {
  const marker = join(profile.workspace, "resumed-deny-marker.txt");
  const cmd = `touch '${marker}'; echo denied_ran; sleep 30`;
  profile.script("Save session.", [() => fakeGatewayFinalText("SESSION_SAVED")]);
  profile.script("Try all three after resume.", [
    () => fakeGatewayToolCall("c1", "shell", { action: "run", command: cmd }),
    () => fakeGatewayToolCall("c2", "monitor", { action: "start", command: cmd, label: "stream" }),
    () => fakeGatewayToolCall("c3", "monitor", { action: "start", every: "5m", command: cmd, label: "sched" }),
    () => fakeGatewayFinalText("ALL_THREE_TRIED"),
  ]);
  profile.script("Start schedule under full access.", [
    () => fakeGatewayToolCall("c4", "monitor", { action: "start", every: "5m", command: "echo resumed_sched_ok", label: "live" }),
    () => fakeGatewayFinalText("LIVE_STARTED"),
  ]);
  profile.answer("permission rule now denies this monitor", "SAW_RESUMED_SCHEDULE_STOPPED");

  // 1. Create a saved session and persist deny rules in origin/main's exact
  //    `foreground` commandKeyV2 format (same key origin/main wrote for monitor starts).
  const first = await profile.launch({ env: { ...TRACED, FX_PERMISSION_MODE: "auto" } });
  await first.session.sendText("Save session.");
  await first.session.waitForReplyAndTurnEnd("SESSION_SAVED", 30_000);
  const id = first.current()!;

  await first.session.sendText(`/permissions remember deny shell ${JSON.stringify({ action: "run", command: cmd })}`);
  await first.session.waitForText("Remember deny for this saved session", 30_000);
  await first.session.sendKeys("Enter");
  await first.session.waitForText("saved-session permission rule updated", 30_000);

  await first.session.sendText(`/permissions remember deny shell ${JSON.stringify({ action: "run", command: "echo resumed_sched_ok" })}`);
  await first.session.waitForText("Remember deny for this saved session", 30_000);
  await first.session.sendKeys("Enter");
  await first.session.waitForText("saved-session permission rule updated", 30_000);
  await first.quit();

  // 2. Resume in auto mode: plain shell run, stream monitor, and scheduled monitor are all refused.
  const second = await profile.launch({ args: ["-r", id], env: { ...TRACED, FX_PERMISSION_MODE: "auto" } });
  await second.session.sendText("Try all three after resume.");
  await second.session.waitForReplyAndTurnEnd("ALL_THREE_TRIED", 30_000);
  expect(toolResult(profile, "c1")).toContain("permission");
  expect(toolResult(profile, "c2")).toContain("permission");
  expect(toolResult(profile, "c3")).toContain("permission");
  expect(existsSync(marker)).toBe(false);
  expect(monitorTrace(profile, "event=start")).toHaveLength(0);
  await second.quit();

  // 3. Resume in full-access, start a schedule of the denied command, then leave full-access:
  //    the resumed origin/main-format deny stops the running schedule at its next run.
  const third = await profile.launch({
    args: ["-r", id],
    env: { ...TRACED, FX_PERMISSION_MODE: "full-access", FX_TEST_MONITOR_EVERY_MS: "1200" },
  });
  await third.session.sendText("Start schedule under full access.");
  await third.session.waitForReplyAndTurnEnd("LIVE_STARTED", 30_000);
  await third.session.waitForText("1 monitor", 30_000);

  await third.session.sendText("/permissions auto");
  await third.session.waitForReplyAndTurnEnd("SAW_RESUMED_SCHEDULE_STOPPED", 30_000);
  const stoppedReqs = monitorRequests(profile).filter((b) => b.includes("monitor ended: permission rule now denies this monitor"));
  expect(stoppedReqs).toHaveLength(1);
  await third.quit();
});

scenario("Activities opens on Down with active monitors alone, preserves Ctrl+X draft, opens detail on Enter, guards Delete, and restores context on Esc", async (profile) => {
  profile.script("Start two monitors for picker.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", every: "5m", command: "echo ci_ok; sleep 30", label: "ci-watch" }),
    () => fakeGatewayToolCall("m2", "monitor", { action: "start", every: "1d", prompt: "Review open PRs", label: "daily-rem" }),
    () => fakeGatewayFinalText("PICKER_MONITORS_LIVE"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  await shell.session.resizeWindow(100, 24, 150);
  await shell.session.sendText("Start two monitors for picker.");
  await shell.session.waitForReplyAndTurnEnd("PICKER_MONITORS_LIVE", 30_000);
  await shell.session.waitForText("waiting on 1 monitor", 30_000);

  // 1. Empty composer Down opens the combined list even with no other agents.
  await shell.session.sendKeys("Down");
  await shell.session.waitForText("Activities 3", 15_000);
  const openPane = await shell.session.capturePane();
  expect(openPane).toContain("main");
  expect(openPane).toContain("ci-watch");
  expect(openPane).toContain("daily-rem");

  // A single Delete arms only the selected monitor. Moving away cancels it.
  await shell.session.sendKeys("Down");
  await shell.session.waitForText("─ monitor-1 ─", 10_000);
  await shell.session.sendKeys("DC");
  await shell.session.waitForText("press delete again to stop this monitor", 10_000);
  await shell.session.sendKeys("Down");
  await shell.session.waitForText("─ monitor-2 ─", 10_000);
  await shell.session.sendKeys("Up");
  const afterDelete = await shell.session.waitForPane((pane) => !pane.includes("press delete again") && pane.includes("─ monitor-1 ─"), 10_000);
  expect(afterDelete).not.toContain("press delete again");
  expect(afterDelete).toContain("monitor-1");

  // 3. Enter opens monitor-1's existing detail; Esc returns to combined picker; Esc closes picker.
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Stop monitor", 15_000);
  const detailPane = await shell.session.capturePane();
  expect(detailPane).toContain("monitor-1");
  expect(detailPane).toContain("ci-watch");
  expect(detailPane).toContain("echo ci_ok");

  await shell.session.sendKeys("Escape");
  await shell.session.waitForText("Activities 3", 15_000);
  await shell.session.sendKeys("Escape");
  await shell.session.waitForPane((pane) => !pane.includes("Activities 3"), 15_000);

  // 4. Ctrl+X with a draft opens the combined picker, supports filtering and detail, and restores the draft on Esc back.
  await shell.session.sendLiteral("keep this draft");
  await shell.session.waitForText("keep this draft", 10_000);
  await shell.session.sendKeys("Down");
  expect(await shell.session.capturePane()).not.toContain("Activities 3");

  await shell.session.sendKeys("C-x");
  await shell.session.waitForText("Activities 3", 15_000);
  await shell.session.sendLiteral("daily");
  await shell.session.waitForText("Activities 1", 15_000);
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Stop monitor", 15_000);
  const remDetail = await shell.session.capturePane();
  expect(remDetail).toContain("monitor-2");
  expect(remDetail).toContain("Review open PRs");

  await shell.session.sendKeys("Escape");
  await shell.session.waitForPane(pane => pane.includes("Activities 3") && pane.includes("─ monitor-2 ─"), 15_000);
  await shell.session.sendKeys("Escape");
  await shell.session.waitForText("keep this draft", 15_000);

  // 5. /monitor continues to work unchanged.
  await shell.session.sendKeys("C-u");
  await shell.session.sendText("/monitor");
  await shell.session.waitForText("[Monitors]", 15_000);
  await shell.session.sendKeys("Escape");
  expect(shell.stderrText()).toBe("");
  await shell.quit();
});

scenario("Activities lists monitor rows alongside subagents without accidental close or preview", async (profile) => {
  const prompt = "Watch and delegate for switcher.";
  const child = heldFakeGatewayFinalText();
  try {
    profile.script(prompt, [
      () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: "sleep 600", label: "bg-watch" }),
      () => fakeGatewayToolCall("s1", "subagent", { request: { action: "message", agent: "helper", message: "SWITCHER_CHILD_TASK" } }),
      () => fakeGatewayFinalText("SWITCHER_BOTH_LIVE"),
    ]);
    profile.route((body) => subagentRequest(body, "SWITCHER_CHILD_TASK", prompt), () => child.response);
    const shell = await profile.launch({ env: TRACED });
    await shell.session.resizeWindow(100, 24, 150);
    await shell.session.sendText(prompt);
    await shell.session.waitForReplyAndTurnEnd("SWITCHER_BOTH_LIVE", 30_000);
    await shell.session.waitForPane((pane) => pane.includes("waiting on 1 subagent and 1 monitor") && footerRow(pane).endsWith("1 subagent working · main ↓"), 15_000);

    // Open combined picker with Down: main, helper, and monitor-1 all appear.
    await shell.session.sendKeys("Down");
    await shell.session.waitForText("Activities 3", 15_000);
    const combinedPane = await shell.session.capturePane();
    expect(combinedPane).toContain("main");
    expect(combinedPane).toContain("helper");
    expect(combinedPane).toContain("bg-watch");

    // Search for the monitor without closing the helper.
    await shell.session.sendLiteral("bg-watch");
    await shell.session.waitForText("─ monitor-1 ─", 10_000);

    // Enter opens monitor-1 detail; Esc returns to combined list; Esc restores main.
    await shell.session.sendKeys("Enter");
    await shell.session.waitForText("Stop monitor", 15_000);
    expect(await shell.session.capturePane()).toContain("bg-watch");
    await shell.session.sendKeys("Escape");
    expect(await shell.session.waitForText("Activities 3", 15_000)).toContain("helper");
    expect(await shell.session.capturePane()).toContain("─ monitor-1 ─");
    await shell.session.sendKeys("Escape");
    await shell.session.waitForPane((pane) => pane.includes("waiting on 1 subagent and 1 monitor") && footerRow(pane).endsWith("1 subagent working · main ↓"), 15_000);
    expect(shell.stderrText()).toBe("");
    await shell.quit();
  } finally {
    child.release("SWITCHER_CHILD_DONE");
  }
});

const TRACED_STATUS = { FX_TRACE_SCOPES: "wiring,monitor,program_status" };

/// Root program_status report lines (excluding subagent records).
function programStatusTrace(profile: Profile): string[] {
  if (!existsSync(profile.wiring)) return [];
  return readFileSync(profile.wiring, "utf8")
    .split("\n")
    .filter((line) => line.includes("[program_status] report activity="));
}

function parseElapsedSeconds(text: string): number {
  const match = /\((?:(\d+)h)?(?:(\d+)m)?(\d+)s\)/.exec(text);
  if (!match) return -1;
  return Number(match[1] ?? 0) * 3600 + Number(match[2] ?? 0) * 60 + Number(match[3] ?? 0);
}

scenario("monitor activity: active stream and scheduled command show wait row, span turns, use switchKey, fit 40 cols, keep program_status working, and clear on stop", async (profile) => {
  profile.script("Watch quiet stream.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: GATED_POLLER, label: "poll" }),
    () => fakeGatewayFinalText("STREAM_STARTED"),
    () => fakeGatewayFinalText("STREAM_EVENT_SEEN"),
  ]);
  profile.script("Start scheduled watch.", [
    () => fakeGatewayToolCall("m2", "monitor", { action: "start", every: "5m", command: "echo sched_ok", label: "sched" }),
    () => fakeGatewayFinalText("SCHED_STARTED"),
  ]);
  const shell = await profile.launch({ env: TRACED_STATUS });
  await shell.session.resizeWindow(100, 28, 150);

  // 1. Active + quiet stream monitor: waiting row shown, no duplicate footer count, program_status stays working.
  await shell.session.sendText("Watch quiet stream.");
  await shell.session.waitForReplyAndTurnEnd("STREAM_STARTED", 30_000);
  await shell.session.waitForPane(
    (pane) => /waiting on 1 monitor \(\d+s\) · ↓ to view/.test(pane) && !footerRow(pane).includes("Full access enabled"),
    15_000,
  );
  const streamGrid = await shell.session.capturePaneGrid();
  const streamWaitRow = streamGrid.find((row) => /waiting on 1 monitor \(\d+s\) · ↓ to view/.test(row));
  expect(streamWaitRow).toBeDefined();
  expect(footerRow(streamGrid.join("\n"))).toEndWith("main ↓");
  expect(footerRow(streamGrid.join("\n"))).not.toContain("1 monitor");
  const statusAfterStart = programStatusTrace(profile);
  expect(statusAfterStart.length).toBeGreaterThan(0);
  expect(statusAfterStart.at(-1)).toContain("activity=working");

  // 2. Draft in composer switches key hint to ctrl+x, and 40-col grid drops the key hint so it stays on one row.
  await shell.session.sendKeys("d", "r", "a", "f", "t");
  await shell.session.waitForPane((pane) => /waiting on 1 monitor \([^)]+\) · ctrl\+x to view/.test(pane), 10_000);
  await shell.session.resizeWindow(40, 28, 150);
  await shell.session.waitForPane((pane) => /waiting on 1 monitor \([^)]+\)/.test(pane) && !pane.includes("to view"), 10_000);
  const narrowGrid = await shell.session.capturePaneGrid();
  const narrowRow = narrowGrid.find((row) => /waiting on 1 monitor \([^)]+\)/.test(row));
  expect(narrowRow).toBeDefined();
  expect(narrowRow!.trimEnd().length).toBeLessThanOrEqual(40);
  expect(narrowRow).not.toContain("to view");
  expect(footerRow(narrowGrid.join("\n"))).toEndWith("main · ctrl+x");
  await shell.session.sendKeys("C-u");
  await shell.session.waitForPane((pane) => footerRow(pane).endsWith("main ↓"), 10_000);
  await shell.session.resizeWindow(100, 28, 150);
  await shell.session.waitForPane((pane) => /waiting on 1 monitor \([^)]+\) · ↓ to view/.test(pane), 10_000);

  // 4. Elapsed spans across turns: wait until >= 2s, wake via event, verify elapsed did not reset.
  await shell.session.waitForPane((pane) => parseElapsedSeconds(pane.match(/waiting on 1 monitor \([^)]+\)/)?.[0] ?? "") >= 2, 10_000);
  openGate(profile);
  await shell.session.waitForReplyAndTurnEnd("STREAM_EVENT_SEEN", 30_000);
  const afterEventPane = await shell.session.waitForPane((pane) => /waiting on 1 monitor \([^)]+\) · ↓ to view/.test(pane), 10_000);
  const afterEventSeconds = parseElapsedSeconds(afterEventPane.match(/waiting on 1 monitor \([^)]+\)/)?.[0] ?? "");
  expect(afterEventSeconds).toBeGreaterThanOrEqual(2);
  expect(programStatusTrace(profile).at(-1)).toContain("activity=working");

  // 5. Stopping the stream monitor clears the wait row and settles program_status.
  await shell.session.sendText("/monitor stop monitor-1");
  await shell.session.waitForText("Monitor monitor-1 stopped.", 30_000);
  await shell.session.waitForPane((pane) => !pane.includes("waiting on 1 monitor"), 10_000);
  await waitFor(() => programStatusTrace(profile).at(-1)?.includes("activity=settled") ?? false, "program_status settled after stream stop", 10_000);

  // 6. Scheduled command monitor shows wait row and keeps program_status working between runs, then clears on stop.
  await shell.session.sendText("Start scheduled watch.");
  await shell.session.waitForReplyAndTurnEnd("SCHED_STARTED", 30_000);
  await shell.session.waitForPane((pane) => /waiting on 1 monitor \([^)]+\) · ↓ to view/.test(pane), 15_000);
  const schedGrid = await shell.session.capturePaneGrid();
  expect(footerRow(schedGrid.join("\n"))).toEndWith("main ↓");
  expect(footerRow(schedGrid.join("\n"))).not.toContain("1 monitor");
  expect(programStatusTrace(profile).at(-1)).toContain("activity=working");

  await shell.session.sendText("/monitor stop monitor-2");
  await shell.session.waitForText("Monitor monitor-2 stopped.", 30_000);
  await shell.session.waitForPane((pane) => !pane.includes("waiting on 1 monitor"), 10_000);
  await waitFor(() => programStatusTrace(profile).at(-1)?.includes("activity=settled") ?? false, "program_status settled after scheduled stop", 10_000);
  expect(footerRow(await shell.session.capturePane())).not.toContain("main ↓");
  await shell.quit();
});

scenario("monitor activity: mixed subagent and monitor shows combined row, fits 40 cols, and settles only when both finish", async (profile) => {
  const prompt = "Start mixed watch and child.";
  const child = heldFakeGatewayFinalText();
  try {
    profile.script(prompt, [
      () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: "sleep 600", label: "watch" }),
      () => fakeGatewayToolCall("s1", "subagent", { request: { action: "message", agent: "helper", message: "MIXED_ACTIVITY_CHILD" } }),
      () => fakeGatewayFinalText("MIXED_STARTED"),
      () => fakeGatewayFinalText("MAIN_SAW_CHILD_DONE"),
    ]);
    profile.route((body) => subagentRequest(body, "MIXED_ACTIVITY_CHILD", prompt), () => child.response);
    const shell = await profile.launch({ env: TRACED_STATUS });
    await shell.session.resizeWindow(100, 28, 150);
    await shell.session.sendText(prompt);
    await shell.session.waitForReplyAndTurnEnd("MIXED_STARTED", 30_000);

    await shell.session.waitForPane(
      (pane) => /waiting on 1 subagent and 1 monitor \([^)]+\) · ↓ to view/.test(pane) && footerRow(pane).includes("1 subagent working"),
      15_000,
    );
    const wideGrid = await shell.session.capturePaneGrid();
    expect(footerRow(wideGrid.join("\n"))).toContain("1 subagent working");
    expect(footerRow(wideGrid.join("\n"))).not.toContain("1 monitor");
    expect(programStatusTrace(profile).at(-1)).toContain("activity=working");

    // 40 cols drops key hint and clock so mixed row stays on one line.
    await shell.session.resizeWindow(40, 28, 150);
    await shell.session.waitForPane(
      (pane) => pane.includes("waiting on 1 subagent and 1 monitor") && !pane.includes("↓ to view"),
      10_000,
    );
    const narrowGrid = await shell.session.capturePaneGrid();
    const mixedNarrowRow = narrowGrid.find((row) => row.includes("waiting on 1 subagent and 1 monitor"));
    expect(mixedNarrowRow).toBeDefined();
    expect(mixedNarrowRow!.trimEnd().length).toBeLessThanOrEqual(40);
    await shell.session.resizeWindow(100, 28, 150);

    // Finish the subagent: monitor alone still holds the wait row and program_status working.
    child.release("CHILD_FINISHED");
    await shell.session.waitForReplyAndTurnEnd("MAIN_SAW_CHILD_DONE", 30_000);
    await shell.session.waitForPane((pane) => /waiting on 1 monitor \([^)]+\) · ↓ to view/.test(pane), 15_000);
    expect(programStatusTrace(profile).at(-1)).toContain("activity=working");

    await shell.session.sendText("/monitor stop monitor-1");
    await shell.session.waitForText("Monitor monitor-1 stopped.", 30_000);
    await shell.session.waitForPane((pane) => !pane.includes("waiting on 1 monitor"), 10_000);
    await waitFor(() => programStatusTrace(profile).at(-1)?.includes("activity=settled") ?? false, "program_status settled after mixed stop", 10_000);
    await shell.quit();
  } finally {
    child.release("CHILD_FINISHED");
  }
});

scenario("monitor activity: reminder-only settles without waiting row and keeps status line count", async (profile) => {
  profile.script("Set daily reminder.", [
    () => fakeGatewayToolCall("r1", "monitor", { action: "start", every: "1d", prompt: "Daily check", label: "daily" }),
    () => fakeGatewayFinalText("REMINDER_SET"),
  ]);
  const shell = await profile.launch({ env: TRACED_STATUS });
  await shell.session.resizeWindow(100, 28, 150);
  await shell.session.sendText("Set daily reminder.");
  await shell.session.waitForReplyAndTurnEnd("REMINDER_SET", 30_000);

  await waitFor(() => programStatusTrace(profile).at(-1)?.includes("activity=settled") ?? false, "reminder-only program_status settled", 10_000);
  // Wait for the temporary full-access banner to clear so the right side shows the reminder count.
  await shell.session.waitForPane((pane) => footerRow(pane).includes("1 reminder"), 10_000);
  const grid = await shell.session.capturePaneGrid();
  const joined = grid.join("\n");
  expect(joined).not.toContain("waiting on");
  expect(footerRow(joined)).toContain("1 reminder");
  await shell.quit();
});

scenario("monitor activity: child view inherits parent monitor working state while another instance stays settled and sees monitoring in list", async (profile) => {
  const prompt = "Start monitor and quick child.";
  profile.script(prompt, [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: "sleep 600", label: "watch" }),
    () => fakeGatewayToolCall("s1", "subagent", { request: { action: "message", agent: "helper", message: "ROUTING_CHILD_TASK" } }),
    () => fakeGatewayFinalText("PARENT_WATCHING"),
    () => fakeGatewayFinalText("PARENT_GOT_HELPER"),
  ]);
  profile.route((body) => subagentRequest(body, "ROUTING_CHILD_TASK", prompt), () => fakeGatewayFinalText("HELPER_DONE"));

  const shell = await profile.launch({ env: { ...TRACED_STATUS, FX_TEST_INSTANCES: "2" } });
  await shell.session.resizeWindow(100, 28, 150);
  await shell.session.sendText(prompt);
  await shell.session.waitForReplyAndTurnEnd("PARENT_GOT_HELPER", 30_000);
  await shell.session.waitForPane((pane) => /waiting on 1 monitor \([^)]+\) · ↓ to view/.test(pane), 15_000);
  expect(programStatusTrace(profile).at(-1)).toContain("activity=working");

  // Open agent list: fx 1 shows "monitoring", not "finished" or "idle".
  await shell.session.sendKeys("Down");
  await shell.session.waitForText("[All]", 10_000);
  await shell.session.sendKeys("Tab");
  await shell.session.waitForText("[Agents]", 10_000);
  await shell.session.waitForPane((pane) => pane.includes("monitoring") && pane.includes("helper"), 10_000);
  const listGrid = await shell.session.capturePaneGrid();
  const fx1Row = listGrid.find((row) => row.includes("fx 1") && row.includes("monitoring"));
  expect(fx1Row).toBeDefined();

  // Switch to idle child subagent `helper`: parent monitor still keeps program_status working.
  await shell.session.sendKeys("Down");
  await shell.session.sendKeys("Enter");
  await shell.session.waitForPane((pane) => footerRow(pane).includes("helper"), 10_000);
  const childGrid = await shell.session.capturePaneGrid();
  expect(childGrid.join("\n")).not.toContain("waiting on 1 monitor");
  expect(programStatusTrace(profile).at(-1)).toContain("activity=working");

  // Switch to second top-level instance `fx 2`: no monitor leakage, no premature "fx 1 finished", program_status settles.
  await shell.session.sendKeys("Down");
  await shell.session.waitForText("[All]", 10_000);
  await shell.session.sendKeys("Tab");
  await shell.session.waitForText("[Agents]", 10_000);
  await shell.session.waitForPane((pane) => pane.includes("fx 2"), 10_000);
  await shell.session.sendKeys("Down");
  await shell.session.sendKeys("Enter");
  await shell.session.waitForPane((pane) => footerRow(pane).includes("fx 2/2"), 10_000);
  await waitFor(() => programStatusTrace(profile).at(-1)?.includes("activity=settled") ?? false, "second instance settled", 10_000);
  const inst2Grid = await shell.session.capturePaneGrid();
  const inst2Joined = inst2Grid.join("\n");
  expect(inst2Joined).not.toContain("waiting on 1 monitor");
  expect(footerRow(inst2Joined)).not.toContain("finished");

  // Switch back to fx 1: working status and wait row return, then clear on stop.
  await shell.session.sendKeys("Down");
  await shell.session.waitForText("[All]", 10_000);
  await shell.session.sendKeys("Tab");
  await shell.session.waitForText("[Agents]", 10_000);
  await shell.session.waitForPane((pane) => pane.includes("fx 1"), 10_000);
  await shell.session.sendKeys("Up");
  await shell.session.sendKeys("Up");
  await shell.session.sendKeys("Enter");
  await shell.session.waitForPane((pane) => /waiting on 1 monitor \([^)]+\) · ↓ to view/.test(pane), 15_000);
  await waitFor(() => programStatusTrace(profile).at(-1)?.includes("activity=working") ?? false, "fx 1 working again", 10_000);

  await shell.session.sendText("/monitor stop monitor-1");
  await shell.session.waitForText("Monitor monitor-1 stopped.", 30_000);
  await shell.session.waitForPane((pane) => !pane.includes("waiting on 1 monitor"), 10_000);
  await waitFor(() => programStatusTrace(profile).at(-1)?.includes("activity=settled") ?? false, "fx 1 settled after stop", 10_000);
  await shell.quit();
});

scenario("a full session restores all 16 long reminders twice and rejects the 17th before launch", async (profile) => {
  const prompt = "Set the release reminders.";
  const reminders = Array.from({ length: 16 }, (_, i) => ({
    action: "start", every: "30d", label: `release-${i + 1}`,
    prompt: `Review ${i + 1}: ` + "日".repeat(1350),
  }));
  profile.script(prompt, [
    ...reminders.map((args, i) => () => fakeGatewayToolCall(`daily${i}`, "monitor", args)),
    () => fakeGatewayToolCall("overflow", "monitor", { action: "start", command: "echo unexpected > overflow" }),
    () => fakeGatewayFinalText("CAPACITY_CHECKED"),
  ]);
  const first = await profile.launch({ env: TRACED_STATUS });
  await first.session.sendText(prompt);
  await first.session.waitForReplyAndTurnEnd("CAPACITY_CHECKED", 60_000);
  await first.session.waitForText("16 reminders", 15_000);
  expect(toolResult(profile, "overflow")).toContain("monitor limit reached: 16");
  expect(existsSync(join(profile.workspace, "overflow"))).toBe(false);
  const id = first.current()!;
  await first.quit();
  const path = recordPath(profile, id);
  const saved = JSON.parse(readFileSync(path, "utf8"));
  expect(saved.monitors).toHaveLength(16);
  expect(saved.monitors.map((m: { prompt: string }) => m.prompt)).toEqual(reminders.map(r => r.prompt));
  const calls = profile.gateway.requests.length;
  for (const width of [40, 100]) {
    const next = await profile.launch({ args: ["-r", id], width, env: TRACED_STATUS });
    await next.session.waitForText("16 reminders", 15_000);
    expect(await next.session.capturePane()).not.toContain("waiting on");
    await next.session.sendKeys("Down");
    await next.session.waitForText("[All]", 15_000);
    await next.session.sendKeys("BTab");
    const monitors = await next.session.waitForText("[Monitors]", 15_000);
    expect(monitors).toContain("Activities 16");
    await next.session.sendKeys("Escape");
    await next.quit();
    expect(profile.gateway.requests.length).toBe(calls);
    expect(JSON.parse(readFileSync(path, "utf8")).monitors).toEqual(saved.monitors);
  }
});

scenario("monitor recovery: enabled hooks require a new agent start even after a turn loads an empty hook list", async (profile) => {
  profile.settings({ experimental: { monitor: true, hooks: true } });
  profile.script("Schedule a status check.", [
    () => fakeGatewayToolCall("watch", "monitor", { action: "start", command: "echo checked >> checks", every: "5m", label: "Status" }),
    () => fakeGatewayFinalText("STATUS_READY"),
  ]);
  const first = await profile.launch({ env: TRACED });
  await first.session.sendText("Schedule a status check.");
  await first.session.waitForReplyAndTurnEnd("STATUS_READY", 30_000);
  const id = first.current()!;
  const file = recordPath(profile, id);
  const snapshot = () => JSON.parse(readFileSync(file, "utf8"));
  await waitFor(() => existsSync(file) && snapshot().monitors[0]?.first_run_done, "first check to settle");
  await first.quit();

  const reopened = await profile.launch({ args: ["-r", id], env: TRACED });
  const t = reopened.session;
  await t.waitForText("paused 1 saved monitor (only an agent tool call can check hooks)", 15_000);
  profile.answer("What is two plus two?", "FOUR");
  await t.sendText("What is two plus two?");
  await t.waitForReplyAndTurnEnd("FOUR", 30_000);
  const turns = profile.gateway.requests.length;
  await t.sendText("/monitor");
  const paused = await t.waitForText("[Monitors]", 10_000);
  expect(paused).toMatch(/^  Status {2,}monitor {2,}echo checked .* {2,}paused(?: {2,}every 5m)?$/m);
  await t.sendKeys("Enter");
  await t.waitForText("Resume monitor", 10_000);
  await t.sendKeys("Enter");
  const detail = await t.waitForPane(pane => pane.includes("Ask the agent to start a new monitor"), 10_000);
  expect(detail).toContain("schedule · paused");
  expect(detail).not.toContain("Change interval");
  expect(detail).not.toContain("View log");
  expect(monitorTrace(profile, "event=resume id=monitor-1")).toHaveLength(0);
  expect(monitorTrace(profile, "event=control_denied action=resume id=monitor-1 reason=hooks_required")).toHaveLength(1);
  // fx holds it, not the person, so the record keeps it running for the next reopen.
  expect(snapshot().monitors[0].paused).toBe(false);
  expect(snapshot().monitors[0]).not.toHaveProperty("pause_reason");

  // Stopping the last monitor goes back to the list and deletes the record.
  await t.sendKeys("Down");
  await t.sendKeys("Enter");
  await t.waitForText("Monitor monitor-1 stopped.", 10_000);
  await t.waitForText("No monitors are running.", 10_000);
  await waitFor(() => !existsSync(file), "the record to be deleted");
  expect(readFileSync(join(profile.workspace, "checks"), "utf8")).toBe("checked\n");
  expect(profile.gateway.requests).toHaveLength(turns);
});

scenario("monitor recovery: a schedule reopened while paused stops on its first matching check", async (profile) => {
  const status = join(profile.workspace, "status.txt");
  writeFileSync(status, "building\n");
  profile.script("Watch the build.", [
    () => fakeGatewayToolCall("watch", "monitor", { action: "start", command: "cat status.txt", every: "5m", until: "^DONE$", label: "Release" }),
    () => fakeGatewayFinalText("WATCH_READY"),
    () => fakeGatewayFinalText("CHECK_RECEIVED"),
  ]);
  const first = await profile.launch({ env: TRACED });
  await first.session.sendText("Watch the build.");
  await first.session.waitForReplyAndTurnEnd("WATCH_READY", 30_000);
  const id = first.current()!;
  const file = recordPath(profile, id);
  await waitFor(() => existsSync(file) && JSON.parse(readFileSync(file, "utf8")).monitors[0]?.first_run_done, "first check to settle");
  await first.session.sendText("/monitor");
  await first.session.waitForText("[Monitors]", 10_000);
  await first.session.waitForPane(pane => /^  Release {2,}monitor {2,}cat status.txt {2,}waiting {2,}every 5m$/m.test(pane), 10_000);
  await first.session.sendKeys("Enter");
  await first.session.waitForText("Pause monitor", 10_000);
  await first.session.sendKeys("Down");
  await first.session.sendKeys("Enter");
  await first.session.waitForText("Resume monitor", 10_000);
  await first.session.sendKeys("Escape");
  await first.session.sendKeys("Escape");
  await first.quit();
  expect(JSON.parse(readFileSync(file, "utf8")).monitors[0]).toMatchObject({ paused: true, until: "^DONE$" });

  const { session } = await profile.launch({ args: ["-r", id], env: TRACED });
  await session.waitForText("paused 1 saved monitor", 15_000);
  await session.sendText("/monitor");
  await session.waitForText("[Monitors]", 10_000);
  await session.waitForPane(pane => /^  Release {2,}monitor {2,}cat status.txt {2,}paused\b/m.test(pane), 10_000);
  await session.sendKeys("Enter");
  await session.waitForText("Resume monitor", 10_000);
  await session.sendKeys("Enter");
  await session.waitForText("Monitor monitor-1 resumed.", 10_000);
  writeFileSync(status, "DONE\n");
  await session.sendKeys("Down");
  await session.sendKeys("Down");
  await session.sendKeys("Enter");
  await session.waitForText("CHECK_RECEIVED", 30_000);
  expect(monitorRequests(profile).at(-1)).toContain("monitor ended: until matched");
  expect(monitorTrace(profile, "event=stop id=monitor-1 reason=until")).toHaveLength(1);
  await waitFor(() => !existsSync(file), "the record to be deleted after the until match");
});

scenario("monitor controls: pausing an in-flight scheduled check selects Resume in place", async (profile) => {
  profile.script("Start a slow check.", [
    () => fakeGatewayToolCall("slow", "monitor", { action: "start", every: "5m", command: "echo $$ > slow.pid; sleep 300", label: "slow check" }),
    () => fakeGatewayFinalText("SLOW_CHECK_STARTED"),
  ]);
  const { session } = await profile.launch({ env: TRACED });
  await session.resizeWindow(120, 48, 150);
  await session.sendText("Start a slow check.");
  await session.waitForReplyAndTurnEnd("SLOW_CHECK_STARTED", 30_000);
  const pid = await pidWrittenTo(join(profile.workspace, "slow.pid"));
  await session.sendText("/monitor");
  await session.waitForText("[Monitors]", 10_000);
  await session.waitForPane(pane => /^  slow check {2,}monitor {2,}echo .* {2,}running {2,}every 5m$/m.test(pane), 10_000);
  await session.sendKeys("Enter");
  await session.waitForText("Pause monitor", 10_000);
  await session.sendKeys("Down");
  await session.sendKeys("Enter");
  const paused = await session.waitForPane(pane => pane.includes("Resume monitor") && pane.includes("Monitor monitor-1 paused."), 30_000);
  expect(processAlive(pid)).toBe(false);
  expect(paused).toContain("enter run");
  await session.sendKeys("Enter");
  await session.waitForText("Monitor monitor-1 resumed.", 10_000);
  await session.waitForText("schedule · running", 10_000);
});

scenario("monitor controls: pause/resume, check now without overlap, and a stop from the detail goes back to the list", async (profile) => {
  const runsFile = join(profile.workspace, "runs.log");
  const checkStarted = join(profile.workspace, "check-started");
  const checkGate = join(profile.workspace, "check-gate");
  const watchPidFile = join(profile.workspace, "watch.pid");
  const schedCmd = `n=$(wc -l < runs.log 2>/dev/null || echo 0); n=$((n+1)); if [ "$n" -eq 2 ]; then touch check-started; while [ ! -e check-gate ]; do sleep 0.05; done; fi; echo "run-$n" >> runs.log; echo "run-$n"`;
  const watchCmd = `echo $$ > watch.pid; sleep 300`;

  profile.script("Start schedule and watch.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", every: "5m", command: schedCmd, label: "health check" }),
    () => fakeGatewayToolCall("m2", "monitor", { action: "start", command: watchCmd, label: "log watch" }),
    () => fakeGatewayFinalText("BOTH_MONITORS_STARTED"),
  ]);
  profile.answer("run-2", "SAW_CHECK_NOW_RUN");

  const shell = await profile.launch({
    env: { ...TRACED, FX_TEST_MONITOR_EVERY_MS: "60000" },
  });
  await shell.session.resizeWindow(100, 28, 150);
  await shell.session.sendText("Start schedule and watch.");
  await shell.session.waitForReplyAndTurnEnd("BOTH_MONITORS_STARTED", 30_000);
  await shell.session.waitForText("2 monitors", 30_000);
  const watchPid1 = await pidWrittenTo(watchPidFile);
  expect(processAlive(watchPid1)).toBe(true);
  await waitFor(() => existsSync(runsFile) && readFileSync(runsFile, "utf8").trim().split("\n").length === 1, "initial scheduled run to complete", 30_000);

  // 1. Open /monitor and inspect monitor-1 detail actions.
  await shell.session.sendText("/monitor");
  const list = await shell.session.waitForPane((pane) => pane.includes("Activities 2") && pane.includes("[Monitors]") && /^  health check {2,}monitor {2,}n=.* {2,}waiting {2,}every 5m$/m.test(pane), 30_000);
  expect(list).toMatch(/^  log watch {2,}monitor {2,}echo .* {2,}running {2,}\d+s$/m);
  expect(list).toContain("─ monitor-1 ─");
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Pause monitor", 10_000);
  const detailPane = await shell.session.capturePane();
  expect(detailPane).toContain("Stop monitor");
  expect(detailPane).toContain("Pause monitor");
  expect(detailPane).toContain("Check now");
  expect(detailPane).not.toContain("Change interval");
  expect(detailPane).not.toContain("View log");
  expect(detailPane).not.toContain("Restart");

  // 2. Pause scheduled command monitor-1: excluded from active footer count, stays in list as paused.
  await shell.session.sendKeys("Down");
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Monitor monitor-1 paused.", 15_000);
  await shell.session.waitForText("Resume monitor", 15_000);
  await shell.session.sendKeys("Escape");
  const paused = await shell.session.waitForText("[Monitors]", 15_000);
  expect(paused).toContain("─ monitor-1 ─");
  expect(paused).toMatch(/^  health check {2,}monitor {2,}n=.* {2,}paused {2,}every 5m$/m);
  await shell.session.sendKeys("Escape");
  await shell.session.waitForPane((pane) => !pane.includes("[Monitors]") &&
    pane.includes("waiting on 1 monitor") && !footerRow(pane).includes("1 monitor"), 15_000);

  // 3. Re-open /monitor and resume scheduled command monitor-1 via permission gate.
  await shell.session.sendText("/monitor");
  await shell.session.waitForPane((pane) => pane.includes("[Monitors]") && /^  health check {2,}monitor {2,}n=.* {2,}paused {2,}every 5m$/m.test(pane), 15_000);
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Resume monitor", 15_000);
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Monitor monitor-1 resumed.", 15_000);
  await shell.session.waitForText("schedule · running", 15_000);

  // 4. Check now on monitor-1: launches once on owner tick, refuses overlap while active, completes when unblocked.
  await shell.session.sendKeys("Down");
  await shell.session.sendKeys("Down");
  await shell.session.sendKeys("Enter");
  await waitFor(() => existsSync(checkStarted), "check-now run to start", 15_000);
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("already running", 15_000);
  writeFileSync(checkGate, "");
  await shell.session.waitForReplyAndTurnEnd("SAW_CHECK_NOW_RUN", 30_000);
  expect(readFileSync(runsFile, "utf8").trim().split("\n")).toHaveLength(2);

  // 5. Pause stream watch monitor-2 -> kills watchPid1, then resume monitor-2 (same ID) -> spawns fresh watchPid2.
  await shell.session.sendKeys("Escape");
  const settled = await shell.session.waitForText("[Monitors]", 15_000);
  expect(settled).toContain("─ monitor-1 ─");
  expect(settled).toMatch(/^  health check {2,}monitor {2,}n=.* {2,}waiting {2,}every 5m$/m);
  await shell.session.sendKeys("Down");
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Pause monitor", 15_000);
  await shell.session.sendKeys("Down");
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Monitor monitor-2 paused.", 30_000);
  await waitFor(() => !processAlive(watchPid1), "paused stream process to exit", 30_000);
  await shell.session.waitForText("Resume monitor", 15_000);
  expect(await shell.session.capturePane()).toContain("enter run");
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Monitor monitor-2 resumed.", 15_000);
  const watchPid2 = await pidWrittenTo(watchPidFile, { stale: watchPid1 });
  expect(watchPid2).not.toBe(watchPid1);
  expect(processAlive(watchPid2)).toBe(true);

  // 6. Stop monitor-2 from its detail: the menu goes back to the list, which
  // shows only monitor-1, has no Recent tab, and launches nothing.
  await shell.session.waitForText("Stop monitor", 15_000);
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Monitor monitor-2 stopped.", 15_000);
  await waitFor(() => !processAlive(watchPid2), "stopped resumed watch process to exit", 30_000);
  const listPane = await shell.session.waitForPane((pane) => pane.includes("[Monitors]") && pane.includes("Activities 1") && !pane.includes("Stop monitor"), 15_000);
  expect(monitorMenuSection(listPane, "[Monitors]")).not.toContain("log watch");
  expect(monitorMenuSection(listPane, "[Monitors]")).toContain("health check");
  expect(listPane).not.toContain("Recent");
  expect(readFileSync(watchPidFile, "utf8").trim()).toBe(String(watchPid2));
  expect(processAlive(watchPid2)).toBe(false);

  // 7. Esc closes the menu cleanly; footer shows only monitor-1.
  await shell.session.sendKeys("Escape");
  await shell.session.waitForPane((pane) => !pane.includes("[Monitors]") &&
    pane.includes("waiting on 1 monitor") && !footerRow(pane).includes("1 monitor"), 15_000);
  await shell.quit();
});

scenario("monitor controls: a reminder with an exact saved approval resumes, and its stop clears the menu and the record", async (profile) => {
  const args = { action: "start", every: "1d", prompt: "Check the build" };
  profile.script("Set a reminder without a label.", [
    () => fakeGatewayToolCall("daily", "monitor", args),
    () => fakeGatewayFinalText("REMINDER_READY"),
  ]);
  const shell = await profile.launch({ env: { ...TRACED, FX_PERMISSION_MODE: "ask" } });
  const t = shell.session;
  await t.sendText("Set a reminder without a label.");
  await t.waitForPane(pane => pane.includes("Check the build") && pane.includes("Yes"), 15_000);
  await t.sendKeys("1");
  await t.waitForReplyAndTurnEnd("REMINDER_READY", 30_000);
  await t.sendText(`/permissions remember allow monitor ${JSON.stringify(args)}`);
  await t.waitForText("Remember allow for this saved session", 15_000);
  await t.sendKeys("Enter");
  await t.waitForText("saved-session permission rule updated", 15_000);
  const requests = profile.gateway.requests.length;
  await t.sendText("/monitor");
  const reminder = await t.waitForText("[Monitors]", 15_000);
  expect(reminder).toMatch(/^  monitor-1 {2,}monitor {2,}Check the build {2,}waiting {2,}every 1d$/m);
  await t.sendKeys("Enter");
  await t.waitForText("Pause monitor", 15_000);
  await t.sendKeys("Down");
  await t.sendKeys("Enter");
  await t.waitForText("Resume monitor", 15_000);
  await t.sendKeys("Enter");
  await t.waitForText("Monitor monitor-1 resumed.", 10_000);
  await t.waitForText("Stop monitor", 15_000);
  await t.sendKeys("Enter");
  await t.waitForText("Monitor monitor-1 stopped.", 15_000);
  // The stopped reminder leaves the menu and the record at once.
  await t.waitForText("No monitors are running.", 15_000);
  await waitFor(() => !existsSync(recordPath(profile, shell.current()!)), "the record to be deleted");
  await t.sendKeys("Escape");
  await t.waitForPane(pane => !pane.includes("No monitors are running.") && !footerRow(pane).includes("1 reminder"), 15_000);
  expect(profile.gateway.requests.length).toBe(requests);
  await shell.quit();
});

for (const mode of ["ask", "auto"] as const) {
  scenario(`monitor controls: Resume after a pause restarts the monitor in ${mode} mode with no prompt and no command text in the trace`, async (profile) => {
    const watchPidFile = join(profile.workspace, "paused-watch.pid");
    const secretToken = "SECRET_CMD_TOKEN_99";
    const schedCmd = `echo ${secretToken}_sched`;
    const watchCmd = `echo $$ > paused-watch.pid; # ${secretToken}_watch\nsleep 300`;

    profile.script("Start gated monitors.", [
      () => fakeGatewayToolCall("m1", "monitor", { action: "start", every: "5m", command: schedCmd, label: "gated sched" }),
      () => fakeGatewayToolCall("m2", "monitor", { action: "start", command: watchCmd, label: "gated watch" }),
      () => fakeGatewayFinalText("GATED_MONITORS_STARTED"),
    ]);

    const shell = await profile.launch({
      env: { ...TRACED, FX_PERMISSION_MODE: mode, FX_TEST_MONITOR_EVERY_MS: "60000" },
    });
    await shell.session.resizeWindow(100, 28, 150);
    await shell.session.sendText("Start gated monitors.");
    if (mode === "ask") {
      // Approve each start once ("1" = transient once grant, NOT remembered).
      await shell.session.waitForText("Would you like to run the following command every 5m?", 30_000);
      await shell.session.sendKeys("1");
      await shell.session.waitForText("Would you like to run the following command?", 30_000);
      await shell.session.sendKeys("1");
    }
    await shell.session.waitForReplyAndTurnEnd("GATED_MONITORS_STARTED", 30_000);
    await shell.session.waitForText("2 monitors", 30_000);
    const watchPid = await pidWrittenTo(watchPidFile);
    expect(processAlive(watchPid)).toBe(true);
    const requests = profile.gateway.requests.length;
    const reviews = profile.gateway.classifierRequests.length;

    // 1. Pause the schedule, then Resume it: it runs again with no prompt.
    await shell.session.sendText("/monitor");
    await shell.session.waitForText("[Monitors]", 30_000);
    await shell.session.sendKeys("Enter");
    await shell.session.waitForText("Pause monitor", 15_000);
    await shell.session.sendKeys("Down");
    await shell.session.sendKeys("Enter");
    await shell.session.waitForText("Monitor monitor-1 paused.", 15_000);
    await shell.session.waitForText("Resume monitor", 15_000);
    await shell.session.sendKeys("Enter");
    await shell.session.waitForText("Monitor monitor-1 resumed.", 15_000);
    await shell.session.waitForText("schedule · running", 15_000);
    expect(await shell.session.capturePane()).not.toContain("Would you like");
    expect(monitorTrace(profile, "event=resume id=monitor-1")).toHaveLength(1);

    // 2. Pause the watch, which stops its command, then Resume starts a new one.
    await shell.session.sendKeys("Escape");
    await shell.session.waitForText("[Monitors]", 15_000);
    await shell.session.sendKeys("Down");
    await shell.session.sendKeys("Enter");
    await shell.session.waitForText("Pause monitor", 15_000);
    await shell.session.sendKeys("Down");
    await shell.session.sendKeys("Enter");
    await shell.session.waitForText("Monitor monitor-2 paused.", 30_000);
    await waitFor(() => !processAlive(watchPid), "paused watch process to exit", 30_000);
    await shell.session.waitForText("Resume monitor", 15_000);
    await shell.session.sendKeys("Enter");
    await shell.session.waitForText("Monitor monitor-2 resumed.", 15_000);
    const resumedPid = await pidWrittenTo(watchPidFile, { stale: watchPid });
    expect(processAlive(resumedPid)).toBe(true);
    expect(await shell.session.capturePane()).not.toContain("Would you like");

    expect(profile.gateway.requests.length).toBe(requests);
    expect(profile.gateway.classifierRequests.length).toBe(reviews);
    expect(monitorTrace(profile, secretToken)).toHaveLength(0);
    await shell.session.sendKeys("Escape");
    await shell.session.sendKeys("Escape");
    await shell.quit();
    expect(processAlive(resumedPid)).toBe(false);
  });
}

function monitorMenuSection(pane: string, heading: string): string {
  const idx = pane.lastIndexOf(heading);
  return idx >= 0 ? pane.slice(idx) : "";
}

function monitorActivityRow(pane: string, name: string): string {
  return monitorMenuSection(pane, "[Monitors]").split("\n").find(line => {
    const row = line.trimStart();
    return row.startsWith(name) && /^\s+monitor\s+/.test(row.slice(name.length));
  }) ?? "";
}

scenario("monitor delivery: a gap in a scheduled check cannot turn a clipped line into a stop", async (profile) => {
  // Each retained half ends or starts in the middle of a different line.
  const half = 512 * 1024;
  const head = "x".repeat(half - 5) + "\nDONE";
  const tail = "DONE\n" + "y".repeat(half - 6) + "\n";
  writeFileSync(join(profile.workspace, "status"), head + " LATER\nNOT " + tail);
  profile.script("Check progress.", [
    () => fakeGatewayToolCall("watch", "monitor", { action: "start", command: "cat status", every: "1h", until: "^DONE$" }),
    () => fakeGatewayFinalText("STARTED"),
    () => fakeGatewayFinalText("ENDED"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  await shell.session.sendText("Check progress.");
  await shell.session.waitForReplyAndTurnEnd("STARTED", 30_000);
  const file = recordPath(profile, shell.current()!);
  await waitFor(() => {
    if (monitorTrace(profile, "event=stop id=monitor-1").length > 0) return true;
    if (!existsSync(file)) return false;
    return JSON.parse(readFileSync(file, "utf8")).monitors?.[0]?.first_run_done === true;
  }, "first check to finish");
  const log = join(profile.home, ".fx", "monitors", shell.current()!, "monitor-1.log");
  expect(readFileSync(log).equals(readFileSync(join(profile.workspace, "status")))).toBe(true);
  expect(JSON.parse(readFileSync(file, "utf8")).monitors).toHaveLength(1);
  expect(monitorTrace(profile, "event=stop id=monitor-1")).toHaveLength(0);
  writeFileSync(join(profile.workspace, "status"), head + " LATER\nDONE\nNOT " + tail);
  await shell.session.sendText("/monitor");
  await shell.session.waitForText("Activities 1  All  Agents  Shells  [Monitors]", 10_000);
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Check now", 10_000);
  await shell.session.sendKeys("Down");
  await shell.session.sendKeys("Down");
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("ENDED", 30_000);
  expect(monitorTrace(profile, "event=stop id=monitor-1 reason=until")).toHaveLength(1);
});

scenario("monitor capture: an early burst reaches the rotated log exactly once", async (profile) => {
  const bytes = Buffer.alloc(5_000_000, 120);
  for (const offset of [0, 2_500_000, bytes.length - 12]) bytes.write(`row-${offset}\n`, offset);
  writeFileSync(join(profile.workspace, "burst"), bytes);
  profile.script("Watch the burst.", [
    () => fakeGatewayToolCall("burst", "monitor", { action: "start", command: "cat burst; sleep 60" }),
    () => fakeGatewayFinalText("WATCHING"),
    () => fakeGatewayFinalText("RECEIVED"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  await shell.session.sendText("Watch the burst.");
  await shell.session.waitForText("WATCHING", 30_000);
  const log = join(profile.home, ".fx", "monitors", shell.current()!, "monitor-1.log");
  await waitFor(() => existsSync(log) && readFileSync(log).includes("row-4999988"), "last row in the log");
  expect(existsSync(`${log}.1`)).toBe(true);
  expect(Buffer.concat([readFileSync(`${log}.1`), readFileSync(log)]).equals(bytes)).toBe(true);
  expect(monitorTrace(profile, "event=stop id=monitor-1")).toHaveLength(0);
});

scenario("monitor capture: a real stop line in the omitted middle of a watch ends it once", async (profile) => {
  const bytes = Buffer.from("x".repeat(600_000) + "\nNOT DONE\nDONE\n" + "y".repeat(600_000) + "\n");
  writeFileSync(join(profile.workspace, "status"), bytes);
  profile.script("Watch progress.", [
    () => fakeGatewayToolCall("watch", "monitor", { action: "start", command: `${GATE}; cat status; sleep 60`, until: "^DONE$" }),
    () => fakeGatewayFinalText("WATCHING"),
    () => fakeGatewayFinalText("ENDED"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  await shell.session.sendText("Watch progress.");
  await shell.session.waitForReplyAndTurnEnd("WATCHING", 30_000);
  openGate(profile);
  await shell.session.waitForReplyAndTurnEnd("ENDED", 30_000);
  expect(monitorTrace(profile, "event=stop id=monitor-1 reason=until")).toHaveLength(1);
  expect(monitorRequests(profile).at(-1)).toContain("monitor ended: until matched");
  const path = join(profile.home, ".fx", "monitors", shell.current()!, "monitor-1.log");
  expect(readFileSync(path).equals(bytes)).toBe(true);
});

scenario("monitor capture: a log write failure is visible and does not disable the stop rule", async (profile) => {
  profile.script("Check the log.", [
    () => fakeGatewayToolCall("log", "monitor", { action: "start", command: `${GATE}; printf 'NOT DONE\\nDONE\\n'; sleep 60`, until: "^DONE$" }),
    () => fakeGatewayFinalText("WAITING"),
    () => fakeGatewayFinalText("SAW_END"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  await shell.session.sendText("Check the log.");
  await shell.session.waitForReplyAndTurnEnd("WAITING", 30_000);
  mkdirSync(join(profile.home, ".fx", "monitors", shell.current()!, "monitor-1.log"), { recursive: true });
  openGate(profile);
  await shell.session.waitForReplyAndTurnEnd("SAW_END", 30_000);
  expect(monitorTrace(profile, "event=stop id=monitor-1 reason=until")).toHaveLength(1);
  expect(monitorTrace(profile, "event=log_failed id=monitor-1")).toHaveLength(1);
  expect(await shell.session.capturePane()).toContain("Could not write the log for monitor-1");
  expect(monitorRequests(profile).at(-1)).not.toContain("monitor-1.log");
});

scenario("monitor logs: reusing a slot in a full session keeps the oldest running log", async (profile) => {
  const start = (n: number) => () => fakeGatewayToolCall(`start${n}`, "monitor", { action: "start", command: `echo sample-${n}`, every: "1h" });
  profile.script("Start checks.", [
    ...Array.from({ length: 16 }, (_, i) => start(i + 1)),
    () => fakeGatewayFinalText("SCHEDULED"),
  ]);
  profile.script("Replace the second check.", [
    () => fakeGatewayToolCall("stop2", "monitor", { action: "stop", id: "monitor-2" }),
    start(17),
    () => fakeGatewayFinalText("REPLACED"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  await shell.session.sendText("Start checks.");
  await shell.session.waitForReplyAndTurnEnd("SCHEDULED", 60_000);
  const log = (n: number) => join(profile.home, ".fx", "monitors", shell.current()!, `monitor-${n}.log`);
  await waitFor(() => Array.from({ length: 16 }, (_, i) => existsSync(log(i + 1))).every(Boolean), "all 16 logs");
  expect(readFileSync(log(1), "utf8")).toBe("sample-1\n");
  await shell.session.sendText("Replace the second check.");
  await shell.session.waitForReplyAndTurnEnd("REPLACED", 30_000);
  await waitFor(() => existsSync(log(17)) && readFileSync(log(17), "utf8").includes("sample-17"), "new log");
  expect(existsSync(log(1))).toBe(true);
  expect(existsSync(log(2))).toBe(false);
});

scenario("monitor preview keeps the start of a line when a stream writes it in pieces", async (profile) => {
  const command = `${GATE}; printf 'NOT '; while [ ! -e finish ]; do sleep 0.05; done; printf 'DONE\\n'; while [ ! -e end ]; do sleep 0.05; done; echo DONE; sleep 60`;
  profile.script("Watch the log.", [
    () => fakeGatewayToolCall("watch", "monitor", { action: "start", command, until: "^DONE$", label: "Release" }),
    () => fakeGatewayFinalText("LOG_READY"),
    () => fakeGatewayFinalText("FULL_LINE"),
    () => fakeGatewayFinalText("LOG_ENDED"),
  ]);
  const shell = await profile.launch({ env: TRACED });
  const t = shell.session;
  await t.sendText("Watch the log.");
  await t.waitForReplyAndTurnEnd("LOG_READY", 30_000);
  await t.sendText("/monitor");
  await t.waitForText("Activities 1  All  Agents  Shells  [Monitors]", 10_000);
  await t.sendKeys("Enter");
  await t.waitForText("Pause monitor", 10_000);
  openGate(profile);
  await t.waitForPane(pane => /latest output\s+NOT\s*\n/.test(monitorMenuSection(pane, "monitor-1 · Release")), 15_000);
  writeFileSync(join(profile.workspace, "finish"), "");
  await t.waitForReplyAndTurnEnd("FULL_LINE", 20_000);
  const requests = monitorRequests(profile);
  expect(requests).toHaveLength(1);
  expect(requests[0]).toContain('\\"message\\":\\"NOT DONE\\"');
  expect(monitorTrace(profile, "event=stop id=monitor-1")).toHaveLength(0);
  await t.waitForPane(pane => /latest output\s+NOT DONE\s*\n/.test(monitorMenuSection(pane, "monitor-1 · Release")), 15_000);
  writeFileSync(join(profile.workspace, "end"), "");
  // The until match ends the open monitor, so the menu goes back to the list.
  await t.waitForText("No monitors are running.", 15_000);
  const file = recordPath(profile, shell.current()!);
  await waitFor(() => !existsSync(file), "the record to be deleted after the until match");
  await t.waitForReplyAndTurnEnd("LOG_ENDED", 20_000);
  expect(monitorRequests(profile)).toHaveLength(2);
  expect(monitorTrace(profile, "event=stop id=monitor-1 reason=until")).toHaveLength(1);
});

scenario("monitor details show live states, timing, countdowns, latest output, retained log path, and 40-column stop usability", async (profile) => {
  const schedCmd = "printf 'check-output-line-1\\ncheck-output-line-2\\n'; exit 0";
  const streamCmd = `${GATE}; printf 'stream-%s-42\\n' 'hello'; sleep 60`;
  profile.script("Start all three monitors.", [
    () => fakeGatewayToolCall("s1", "monitor", { action: "start", every: "5m", command: schedCmd, until: "^ALL GREEN$", label: "ci-check" }),
    () => fakeGatewayToolCall("s2", "monitor", { action: "start", command: streamCmd, label: "app-logs" }),
    () => fakeGatewayToolCall("s3", "monitor", { action: "start", every: "1d", prompt: "Check deploy queue", label: "deploy-rem" }),
    () => fakeGatewayFinalText("THREE_STARTED"),
  ]);
  profile.answer("stream-hello-42", "SAW_STREAM_HELLO");

  const shell = await profile.launch({
    env: { ...TRACED, FX_TEST_MONITOR_EVERY_MS: "25000", FX_TEST_MONITOR_GAP_MS: "200" },
  });
  await shell.session.resizeWindow(100, 28, 150);
  await shell.session.sendText("Start all three monitors.");
  await shell.session.waitForReplyAndTurnEnd("THREE_STARTED", 30_000);
  await shell.session.waitForPane((pane) => pane.includes("waiting on 2 monitors") && footerRow(pane).includes("1 reminder"), 30_000);

  openGate(profile);
  await shell.session.waitForReplyAndTurnEnd("SAW_STREAM_HELLO", 30_000);

  // Monitors is flat: labels occupy the name lane and the preview identifies the selection.
  await shell.session.sendText("/monitor list");
  const listPane = await shell.session.waitForPane(pane =>
    pane.includes("Activities 3") && pane.includes("─ monitor-1 ─") &&
    monitorActivityRow(pane, "ci-check").includes("waiting"), 30_000);
  expect(monitorActivityRow(listPane, "ci-check")).toMatch(/ci-check\s+monitor\s+.+\s+waiting\s+every 5m$/);
  expect(monitorActivityRow(listPane, "app-logs")).toMatch(/app-logs\s+monitor\s+.+\s+running\s+\S+/);
  expect(monitorActivityRow(listPane, "deploy-rem")).toMatch(/deploy-rem\s+monitor\s+.+\s+waiting\s+every 1d$/);

  // Open monitor-1 (scheduled command) detail: verify fields inside the detail menu section.
  await shell.session.sendKeys("Enter");
  const mon1DetailPane = await shell.session.waitForPane(
    (pane) => {
      const menu = monitorMenuSection(pane, "monitor-1 · ci-check");
      return menu.includes("Stop monitor") && menu.includes("monitor-1.log");
    },
    10_000,
  );
  const mon1Detail = monitorMenuSection(mon1DetailPane, "monitor-1 · ci-check");
  expect(mon1Detail).toContain("monitor-1");
  expect(mon1Detail).toContain("ci-check");
  expect(mon1Detail).toContain("waiting · schedule");
  expect(mon1Detail).toContain("started");
  expect(mon1Detail).toMatch(/\d{2}:\d{2}:\d{2}/);
  expect(mon1Detail).toContain("5m");
  expect(mon1Detail).toContain("next");
  expect(mon1Detail).toContain("check ok (exit 0)");
  expect(mon1Detail).toContain("^ALL GREEN$");
  expect(mon1Detail).toContain("0/100 (100 left)");
  expect(mon1Detail).toContain("monitor-1.log");
  const countdown = /\bnext in \d+s\b/;
  const firstCountdown = countdown.exec(mon1Detail)?.[0];
  expect(firstCountdown).toBeDefined();
  await shell.session.waitForPane(pane => {
    const next = countdown.exec(monitorMenuSection(pane, "monitor-1 · ci-check"))?.[0];
    return next !== undefined && next !== firstCountdown;
  }, 5_000);

  // Scroll down in detail to inspect latest output while actions remain pinned and visible.
  for (let i = 0; i < 8; i++) await shell.session.sendKeys("Down");
  const mon1ScrolledPane = await shell.session.waitForPane(
    (pane) => {
      const menu = monitorMenuSection(pane, "monitor-1 · ci-check");
      return menu.includes("check-output-line-2") && menu.includes("Stop monitor");
    },
    10_000,
  );
  const mon1Scrolled = monitorMenuSection(mon1ScrolledPane, "monitor-1 · ci-check");
  expect(mon1Scrolled).toContain("latest output");
  expect(mon1Scrolled).toContain("check-output-line-2");
  expect(mon1Scrolled).toContain("Stop monitor");

  // Resize to 40 columns: every line fits <= 40 columns; explicitly select Stop monitor before Enter.
  await shell.session.resizeWindow(40, 24, 200);
  for (let i = 0; i < 10; i++) await shell.session.sendKeys("Up");
  const pane40 = await shell.session.waitForPane(
    (pane) => monitorMenuSection(pane, "monitor-1 · ci-check").includes("Stop monitor"),
    10_000,
  );
  for (const line of pane40.split("\n")) expect(line.length).toBeLessThanOrEqual(40);
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Monitor monitor-1 stopped.", 30_000);
  await shell.session.waitForText("[Monitors]", 30_000);

  // Resize back to 100 cols and inspect stream (monitor-2) and reminder (monitor-3) details.
  await shell.session.resizeWindow(100, 28, 200);
  const afterStop = await shell.session.waitForPane(pane => pane.includes("Activities 2") && monitorActivityRow(pane, "deploy-rem").includes("waiting"), 30_000);
  expect(monitorActivityRow(afterStop, "ci-check")).toBe("");
  await shell.session.waitForPane(pane => pane.includes("─ monitor-2 ─"), 10_000);
  await shell.session.sendKeys("Enter");
  const mon2DetailPane = await shell.session.waitForPane(
    (pane) => {
      const menu = monitorMenuSection(pane, "monitor-2 · app-logs");
      return menu.includes("watching") && menu.includes("stream-hello-42");
    },
    10_000,
  );
  const mon2Detail = monitorMenuSection(mon2DetailPane, "monitor-2 · app-logs");
  expect(mon2Detail).toContain("1/100 (99 left)");
  expect(mon2Detail).toContain("monitor-2.log");
  expect(mon2Detail).toContain("Stop monitor");

  await shell.session.sendKeys("Escape");
  await shell.session.waitForPane(pane => pane.includes("─ monitor-2 ─"), 10_000);
  await shell.session.sendKeys("Down");
  await shell.session.sendKeys("Enter");
  const mon3DetailPane = await shell.session.waitForPane(
    (pane) => {
      const menu = monitorMenuSection(pane, "monitor-3 · deploy-rem");
      return menu.includes("Check deploy queue") && menu.includes("Stop monitor");
    },
    10_000,
  );
  const mon3Detail = monitorMenuSection(mon3DetailPane, "monitor-3 · deploy-rem");
  expect(mon3Detail).toContain("reminder");
  expect(mon3Detail).toContain("1d");
  expect(mon3Detail).toMatch(/\bnext in \d+s\b/);
  expect(mon3Detail).toContain("0/100 (100 left)");
  expect(mon3Detail).not.toContain("monitor-3.log");

  await shell.session.sendKeys("Escape");
  await shell.session.sendKeys("Escape");
  await shell.quit();
});

scenario("monitor details warn once at 10/100 remaining and surface failure, timeout, and unexpected stop without duplicates", async (profile) => {
  const modeFile = join(profile.workspace, "mode.txt");
  const runsFile = join(profile.workspace, "runs.txt");
  writeFileSync(modeFile, "fail7");
  const flakyCmd = `echo x >> '${runsFile}'; m=$(cat '${modeFile}'); if [ "$m" = "hang" ]; then echo hanging; sleep 5; else echo err-boom; exit 7; fi`;
  const crashCmd = `${GATE}; echo dying-now; exit 3`;
  const noisyGate = join(profile.workspace, "noisy-go");
  const noisyCmd = `while [ ! -e '${noisyGate}' ]; do sleep 0.05; done; i=0; while true; do i=$((i+1)); echo n-$i; sleep 0.04; done`;

  profile.script("Start flaky scheduled monitor.", [
    () => fakeGatewayToolCall("f1", "monitor", { action: "start", every: "1m", command: flakyCmd, label: "flaky" }),
    () => fakeGatewayFinalText("FLAKY_STARTED"),
  ]);
  profile.script("Start crasher stream monitor.", [
    () => fakeGatewayToolCall("c1", "monitor", { action: "start", command: crashCmd, label: "crasher" }),
    () => fakeGatewayFinalText("CRASHER_STARTED"),
  ]);
  profile.script("Start noisy stream monitor.", [
    () => fakeGatewayToolCall("n1", "monitor", { action: "start", command: noisyCmd, label: "noisy" }),
    () => fakeGatewayFinalText("NOISY_STARTED"),
  ]);
  profile.answer("Monitor event", "SAW_EVENT");
  profile.answer("monitor ended: reached 100 events", "SAW_100_LIMIT");

  const shell = await profile.launch({
    env: {
      ...TRACED,
      FX_TEST_MONITOR_EVERY_MS: "700",
      FX_TEST_MONITOR_RUN_TIMEOUT_MS: "400",
      FX_TEST_MONITOR_GAP_MS: "100",
    },
  });
  await shell.session.resizeWindow(100, 28, 150);

  // 1. Scheduled failure: visible retrying failure notice emitted once across repeated identical exit-7 runs.
  await shell.session.sendText("Start flaky scheduled monitor.");
  await shell.session.waitForReplyAndTurnEnd("FLAKY_STARTED", 30_000);
  await shell.session.waitForText("Monitor monitor-1 (flaky) check failed (exit 7); retrying on schedule.", 20_000);
  await waitFor(
    () => existsSync(runsFile) && readFileSync(runsFile, "utf8").trim().split("\n").length >= 3,
    "at least three identical failing scheduled runs",
    15_000,
  );
  expect(monitorTrace(profile, "event=notice id=monitor-1 kind=failed")).toHaveLength(1);

  // The detail, not the compact row, carries the retry warning.
  await shell.session.sendText("/monitor");
  await shell.session.waitForPane(pane => /waiting|running/.test(monitorActivityRow(pane, "flaky")), 10_000);

  await shell.session.sendKeys("Enter");
  const failDetailPane = await shell.session.waitForPane(
    (pane) => monitorMenuSection(pane, "monitor-1 · flaky").includes("last check failed (exit 7; retrying)"),
    10_000,
  );
  expect(monitorMenuSection(failDetailPane, "monitor-1 · flaky")).toContain("last check failed (exit 7; retrying)");
  // Switch to timeout mode while the detail stays open,
  // and wait for an observed second timeout event to prove deduplication (no fixed sleep).
  writeFileSync(modeFile, "hang");
  await shell.session.waitForPane(
    (pane) => monitorMenuSection(pane, "monitor-1 · flaky").includes("last check timed out (retrying)"),
    15_000,
  );
  await shell.session.sendKeys("Escape");
  await shell.session.waitForText("[Monitors]", 10_000);
  await shell.session.sendKeys("Escape");
  await shell.session.waitForText("Monitor monitor-1 (flaky) check timed out after 400ms; retrying on schedule.", 15_000);
  await waitFor(
    () => monitorRequests(profile).filter((b) => b.includes("Scheduled run timed out after 400ms")).length >= 2,
    "observed second scheduled timeout event",
    15_000,
  );
  expect(monitorTrace(profile, "event=notice id=monitor-1 kind=timed_out")).toHaveLength(1);

  await shell.session.sendText("/monitor stop monitor-1");
  await shell.session.waitForText("Monitor monitor-1 stopped.", 20_000);

  // 2. Stream monitor unexpected stop (non-zero exit 3) surfaces a clearly distinct stopped notice once.
  await shell.session.sendText("Start crasher stream monitor.");
  await shell.session.waitForReplyAndTurnEnd("CRASHER_STARTED", 30_000);
  openGate(profile);
  await shell.session.waitForText("Monitor monitor-2 (crasher) stopped unexpectedly (exit 3).", 20_000);
  expect(monitorTrace(profile, "event=notice id=monitor-2 kind=unexpected_stop")).toHaveLength(1);

  // 3. Low-events warning fires visibly ONCE when 10/100 events remain, then stops at 100.
  await shell.session.sendText("Start noisy stream monitor.");
  await shell.session.waitForReplyAndTurnEnd("NOISY_STARTED", 30_000);
  writeFileSync(noisyGate, "");
  await shell.session.waitForText("Monitor monitor-3 (noisy) has 10/100 events remaining.", 60_000);
  await shell.session.waitForText("SAW_100_LIMIT", 30_000);
  expect(monitorTrace(profile, "event=notice id=monitor-3 kind=low_events")).toHaveLength(1);
  expect(monitorTrace(profile, "event=notice id=monitor-3 kind=unexpected_stop")).toHaveLength(1);

  await shell.quit();
});

scenario("monitor log: retained log path, terminal-safe preview, and file bytes work across live, paused, and stopped watches", async (profile) => {
  const watchCmd = `${GATE}; printf 'live-ansi-\\033[31mRED\\033[0m\\nlive-line-01\\nlive-line-02\\n'; sleep 300`;
  profile.script("Start watch and reminder for retained log checks.", [
    () => fakeGatewayToolCall("w1", "monitor", { action: "start", command: watchCmd, label: "log-watch" }),
    () => fakeGatewayToolCall("r1", "monitor", { action: "start", every: "1d", prompt: "Check logs", label: "log-rem" }),
    () => fakeGatewayFinalText("LOG_MONITORS_STARTED"),
    () => fakeGatewayFinalText("SAW_LIVE_LOG_LINES"),
  ]);

  const shell = await profile.launch({
    env: { ...TRACED, FX_TEST_MONITOR_GAP_MS: "200" },
  });
  await shell.session.resizeWindow(100, 28, 150);
  await shell.session.sendText("Start watch and reminder for retained log checks.");
  await shell.session.waitForReplyAndTurnEnd("LOG_MONITORS_STARTED", 30_000);
  await shell.session.waitForPane((pane) => pane.includes("waiting on 1 monitor") && footerRow(pane).includes("1 reminder"), 30_000);
  const sessionId = shell.current()!;

  openGate(profile);
  await shell.session.waitForReplyAndTurnEnd("SAW_LIVE_LOG_LINES", 30_000);

  const logFile = join(profile.home, ".fx", "monitors", sessionId, "monitor-1.log");
  await waitFor(() => existsSync(logFile) && readFileSync(logFile, "utf8").includes("live-line-02"), "monitor-1.log bytes to be written", 15_000);
  const rawLogBytes = readFileSync(logFile, "utf8");
  expect(rawLogBytes).toContain("live-ansi-\x1b[31mRED\x1b[0m");
  expect(rawLogBytes).toContain("live-line-01");
  expect(rawLogBytes).toContain("live-line-02");

  // 1. Live watch detail shows retained log path and terminal-safe preview, with no View log button.
  await shell.session.sendText("/monitor");
  await shell.session.waitForText("Activities 2  All  Agents  Shells  [Monitors]", 30_000);
  await shell.session.sendKeys("Enter");
  const liveDetailPane = await shell.session.waitForPane(
    (pane) => {
      const s = monitorMenuSection(pane, "monitor-1 · log-watch");
      return s.includes("Stop monitor") && s.includes("Pause monitor") && s.includes("monitor-1.log");
    },
    10_000,
  );
  const liveDetail = monitorMenuSection(liveDetailPane, "monitor-1 · log-watch");
  expect(liveDetail).not.toContain("View log");
  expect(liveDetail).not.toContain("Change interval");
  expect(liveDetail).not.toContain("Restart");

  for (let i = 0; i < 6; i++) await shell.session.sendKeys("Down");
  const previewPane = await shell.session.waitForPane(
    (pane) => monitorMenuSection(pane, "monitor-1 · log-watch").includes("live-line-02"),
    10_000,
  );
  const previewSection = monitorMenuSection(previewPane, "monitor-1 · log-watch");
  expect(previewSection).toContain("latest output");
  expect(previewSection).toContain("live-ansi-\\x1b[31mRED\\x1b[0m");
  expect(previewSection).not.toContain("\x1b[31mRED");
  expect(previewSection).toContain("live-line-02");

  // 2. Reminder (monitor-2) shows no log path and no View log action.
  await shell.session.sendKeys("Escape");
  await shell.session.waitForText("Activities 2  All  Agents  Shells  [Monitors]", 10_000);
  await shell.session.sendKeys("Down");
  await shell.session.sendKeys("Enter");
  const remDetailPane = await shell.session.waitForPane(
    (pane) => monitorMenuSection(pane, "monitor-2 · log-rem").includes("Stop monitor"),
    10_000,
  );
  const remDetail = monitorMenuSection(remDetailPane, "monitor-2 · log-rem");
  expect(remDetail).not.toContain("monitor-2.log");
  expect(remDetail).not.toContain("View log");
  await shell.session.sendKeys("Escape");
  await shell.session.waitForText("Activities 2  All  Agents  Shells  [Monitors]", 10_000);

  // 3. Paused watch keeps retained log path and Resume/Stop actions only.
  await shell.session.sendKeys("Up");
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Pause monitor", 10_000);
  await shell.session.sendKeys("Down");
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Monitor monitor-1 paused.", 30_000);
  const pausedDetailPane = await shell.session.waitForPane(
    (pane) => {
      const s = monitorMenuSection(pane, "monitor-1 · log-watch");
      return s.includes("Resume monitor") && s.includes("Stop monitor") && s.includes("monitor-1.log");
    },
    10_000,
  );
  const pausedDetail = monitorMenuSection(pausedDetailPane, "monitor-1 · log-watch");
  expect(pausedDetail).not.toContain("View log");
  expect(pausedDetail).not.toContain("Change interval");

  // 4. Stopping the watch goes back to the list, which keeps only the
  // reminder, and the log keeps its bytes.
  await shell.session.sendKeys("Down");
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Monitor monitor-1 stopped.", 15_000);
  const listPane = await shell.session.waitForPane((pane) => pane.includes("[Monitors]") && pane.includes("Activities 1") && !pane.includes("Stop monitor"), 10_000);
  expect(monitorMenuSection(listPane, "[Monitors]")).toContain("log-rem");
  expect(monitorMenuSection(listPane, "[Monitors]")).not.toContain("log-watch");
  await shell.session.sendKeys("Enter");
  await shell.session.waitForPane((pane) => monitorMenuSection(pane, "monitor-2 · log-rem").includes("Stop monitor"), 10_000);
  expect(readFileSync(logFile, "utf8")).toBe(rawLogBytes);

  await shell.session.sendKeys("Escape");
  await shell.session.waitForText("[Monitors]", 10_000);
  await shell.session.sendKeys("Escape");
  await shell.quit();
});

scenario("monitor recovery restores longest future reminder across two restarts with same id, due time, event count, zero model calls, and no resurrection after stop", async (profile) => {
  const promptText = "Quarterly key rotation check";
  profile.script("Set longest future reminder.", [
    () => fakeGatewayToolCall("r1", "monitor", { action: "start", every: "30d", prompt: promptText, label: "quarterly" }),
    () => fakeGatewayFinalText("LONGEST_REMINDER_STARTED"),
  ]);

  const first = await profile.launch({ env: TRACED });
  await first.session.sendText("Set longest future reminder.");
  await first.session.waitForReplyAndTurnEnd("LONGEST_REMINDER_STARTED", 30_000);
  await first.session.waitForText("1 reminder", 30_000);
  const id = first.current()!;
  await first.quit();

  const file = recordPath(profile, id);
  expect(existsSync(file)).toBe(true);
  const firstRaw = readFileSync(file, "utf8");
  const firstRecord = JSON.parse(firstRaw);
  expect(firstRecord.schema_version).toBe(2);
  expect(firstRecord.session_id).toBe(id);
  expect(firstRecord.next_id).toBe(2);
  expect(firstRecord.monitors).toHaveLength(1);
  expect(firstRecord.monitors[0].id).toBe("monitor-1");
  expect(firstRecord.monitors[0].kind).toBe("reminder");
  expect(firstRecord.monitors[0].every).toBe("30d");
  expect(firstRecord.monitors[0].prompt).toBe(promptText);
  expect(firstRecord.monitors[0].events_emitted).toBe(0);
  const savedNextRunMs = firstRecord.monitors[0].next_run_ms as number;
  expect(savedNextRunMs).toBeGreaterThan(Date.now() + 29 * 86_400_000);

  // Restart 1: restored in place with zero model calls and no premature firing.
  const reqsBeforeRestart1 = profile.gateway.requests.length;
  const second = await profile.launch({ args: ["-r", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1").length >= 1, "restart 1 reminder restore", 30_000);
  await second.session.waitForPane((pane) => /\b1 reminder\b/.test(footerRow(pane)), 30_000);
  await second.session.sendText("/monitor");
  await second.session.waitForPane(pane => monitorActivityRow(pane, "quarterly").includes("waiting"), 30_000);
  await second.session.sendKeys("Enter");
  const menu1 = await second.session.waitForPane(pane => monitorMenuSection(pane, "monitor-1 · quarterly").includes("0/100"), 10_000);
  expect(monitorMenuSection(menu1, "monitor-1 · quarterly")).toContain("30d");
  await second.session.sendKeys("Escape");
  await second.session.waitForText("[Monitors]", 10_000);
  await second.session.sendKeys("Escape");
  expect(profile.gateway.requests.length).toBe(reqsBeforeRestart1);
  expect(monitorTrace(profile, "event=restore_paused")).toHaveLength(0);
  expect(second.stderrText()).toBe("");
  await second.quit();

  const afterRestart1 = JSON.parse(readFileSync(file, "utf8"));
  expect(afterRestart1.schema_version).toBe(2);
  expect(afterRestart1.session_id).toBe(id);
  expect(afterRestart1.monitors[0].id).toBe("monitor-1");
  expect(afterRestart1.monitors[0].next_run_ms).toBe(savedNextRunMs);
  expect(afterRestart1.monitors[0].events_emitted).toBe(0);

  // Restart 2: still restored identically with zero model calls, then stopped cleanly.
  const reqsBeforeRestart2 = profile.gateway.requests.length;
  const third = await profile.launch({ args: ["-r", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1").length >= 2, "restart 2 reminder restore", 30_000);
  await third.session.waitForPane((pane) => /\b1 reminder\b/.test(footerRow(pane)), 30_000);
  expect(profile.gateway.requests.length).toBe(reqsBeforeRestart2);

  await third.session.sendText("/monitor stop monitor-1");
  await third.session.waitForText("Monitor monitor-1 stopped.", 30_000);
  await third.session.waitForPane((pane) => !/\b1 reminder\b/.test(footerRow(pane)), 30_000);
  expect(profile.gateway.requests.length).toBe(reqsBeforeRestart2);
  await third.quit();
  expect(existsSync(file)).toBe(false);

  // Reopen after stop: zero monitors, zero model calls, no resurrection.
  const reqsBeforeReopen = profile.gateway.requests.length;
  const fourth = await profile.launch({ args: ["-r", id], env: TRACED });
  await fourth.session.sendText("/monitor");
  await fourth.session.waitForPane(pane => pane.includes("[Monitors]") && pane.includes("No monitors are running."), 30_000);
  await fourth.session.sendKeys("Escape");
  expect(profile.gateway.requests.length).toBe(reqsBeforeReopen);
  expect(existsSync(file)).toBe(false);
  expect(monitorTrace(profile, "event=restored id=monitor-1")).toHaveLength(2);
  expect(fourth.stderrText()).toBe("");
  await fourth.quit();
});

scenario("monitor recovery preserves event count across crash and delivers one overdue reminder firing via normal tick", async (profile) => {
  profile.script("Start crash-resilient reminder.", [
    () => fakeGatewayToolCall("r1", "monitor", { action: "start", every: "30d", prompt: "Audit backups", label: "backups" }),
    () => fakeGatewayFinalText("BACKUP_REMINDER_STARTED"),
  ]);
  profile.answer("Monitor event", "SAW_OVERDUE_REMINDER_ONCE");

  const first = await profile.launch({ env: TRACED });
  await first.session.sendText("Start crash-resilient reminder.");
  await first.session.waitForReplyAndTurnEnd("BACKUP_REMINDER_STARTED", 30_000);
  const id = first.current()!;
  const file = recordPath(profile, id);
  await waitFor(() => existsSync(file), "periodic snapshot write before crash", 30_000);
  const beforeCrash = JSON.parse(readFileSync(file, "utf8"));
  expect(beforeCrash.schema_version).toBe(2);
  expect(beforeCrash.session_id).toBe(id);
  expect(beforeCrash.monitors[0].started_at_ms).toBeGreaterThan(0);
  const savedNextRunMs = beforeCrash.monitors[0].next_run_ms as number;

  // Hard crash (SIGKILL): atomic snapshot stays readable and restores in place.
  await first.crash();
  const reqsBeforeCrashReopen = profile.gateway.requests.length;
  const second = await profile.launch({ args: ["-r", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1").length >= 1, "post-crash restore", 30_000);
  await second.session.waitForPane((pane) => /\b1 reminder\b/.test(footerRow(pane)), 30_000);
  expect(profile.gateway.requests.length).toBe(reqsBeforeCrashReopen);
  await second.quit();

  // Preserve non-zero event count across restart.
  const withCount = JSON.parse(readFileSync(file, "utf8"));
  withCount.monitors[0].events_emitted = 7;
  writeFileSync(file, JSON.stringify(withCount, null, 2));

  const reqsBeforeCountReopen = profile.gateway.requests.length;
  const third = await profile.launch({ args: ["-r", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1").length >= 2, "event-count restore", 30_000);
  await third.session.sendText("/monitor");
  await third.session.waitForText("[Monitors]", 30_000);
  await third.session.sendKeys("Enter");
  await third.session.waitForText("7/100", 30_000);
  await third.session.sendKeys("Escape");
  await third.session.waitForText("[Monitors]", 10_000);
  await third.session.sendKeys("Escape");
  expect(profile.gateway.requests.length).toBe(reqsBeforeCountReopen);
  await third.quit();
  const afterCount = JSON.parse(readFileSync(file, "utf8"));
  expect(afterCount.monitors[0].events_emitted).toBe(7);
  expect(afterCount.monitors[0].next_run_ms).toBe(savedNextRunMs);

  // Overdue reminder restores active and delivers exactly ONE catch-up firing via normal tick, advancing next_run_ms.
  afterCount.monitors[0].next_run_ms = Date.now() - 60_000;
  writeFileSync(file, JSON.stringify(afterCount, null, 2));

  const reqsBeforeOverdue = profile.gateway.requests.length;
  const fourth = await profile.launch({ args: ["-r", id], env: TRACED });
  await fourth.session.waitForReplyAndTurnEnd("SAW_OVERDUE_REMINDER_ONCE", 30_000);
  expect(profile.gateway.requests.length).toBe(reqsBeforeOverdue + 1);
  await fourth.session.sendText("/monitor");
  await fourth.session.waitForText("[Monitors]", 30_000);
  await fourth.session.sendKeys("Enter");
  await fourth.session.waitForText("8/100", 30_000);
  await fourth.session.sendKeys("Escape");
  await fourth.session.waitForText("[Monitors]", 10_000);
  await fourth.session.sendKeys("Escape");
  await fourth.quit();
  const afterOverdue = JSON.parse(readFileSync(file, "utf8"));
  expect(afterOverdue.monitors[0].events_emitted).toBe(8);
  expect(afterOverdue.monitors[0].next_run_ms).toBeGreaterThan(Date.now() + 29 * 86_400_000);
});

scenario("monitor recovery keeps a legacy record untouched and preserves malformed, unknown-version, wrong-session, and oversized records", async (profile) => {
  const first = await profile.launch({ env: TRACED });
  await first.prompt("Create base session.", "BASE_SESSION_OK");
  const id = first.current()!;
  await first.quit();

  const monitorsDir = join(profile.home, ".fx", "monitors");
  mkdirSync(monitorsDir, { recursive: true });
  const file = recordPath(profile, id);
  const futureMs = Date.now() + 15 * 86_400_000;

  // 1. A legacy record (no schema_version) with one entry that cannot start
  //    starts nothing, tells the person once, and stays untouched on disk.
  const legacyText = JSON.stringify({
    next_id: 2,
    monitors: [
      { id: "mon-1", label: "legacy-rem", every: "30d", prompt: "Legacy reminder check", next_run_ms: futureMs },
      { id: "shell-3", label: "no-due-time", every: "1d", prompt: "Reminder with no due time" },
    ],
  });
  writeFileSync(file, legacyText);
  const reqsBeforeLegacy = profile.gateway.requests.length;
  const legacyShell = await profile.launch({ args: ["-r", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=record_ignored reason=legacy count=2").length === 1, "legacy trace", 30_000);
  await legacyShell.session.waitForText("kept an older monitor record", 30_000);
  expect(monitorTrace(profile, "event=restored")).toHaveLength(0);
  await legacyShell.session.sendText("/monitor");
  await legacyShell.session.waitForText("No monitors are running.", 30_000);
  await legacyShell.session.sendKeys("Escape");
  await legacyShell.session.waitForPane(pane => !pane.includes("[Monitors]"), 10_000);
  expect(profile.gateway.requests.length).toBe(reqsBeforeLegacy);
  await legacyShell.quit();
  expect(readFileSync(file, "utf8")).toBe(legacyText);

  // 2. Malformed JSON record is ignored cleanly with zero model calls and preserved untouched on disk.
  const badJson = "{not valid json";
  writeFileSync(file, badJson);
  const reqsBeforeMalformed = profile.gateway.requests.length;
  const malformedShell = await profile.launch({ args: ["-r", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=record_ignored reason=malformed").length >= 1, "malformed trace", 30_000);
  await malformedShell.session.sendText("/monitor");
  await malformedShell.session.waitForText("No monitors are running.", 30_000);
  await malformedShell.session.sendKeys("Escape");
  await malformedShell.session.waitForPane(pane => !pane.includes("[Monitors]"), 10_000);
  expect(profile.gateway.requests.length).toBe(reqsBeforeMalformed);
  expect(malformedShell.stderrText()).toBe("");
  await malformedShell.quit();
  expect(readFileSync(file, "utf8")).toBe(badJson);

  // 3. Unknown newer schema_version is opened read-only without restoring or rewriting (R3.5).
  const newerText = JSON.stringify({
    schema_version: 99,
    session_id: id,
    next_id: 2,
    monitors: [{ id: "mon-1", kind: "reminder", label: "future-v99", every: "30d", prompt: "Future format", next_run_ms: futureMs, events_emitted: 0 }],
  });
  writeFileSync(file, newerText);
  const reqsBeforeNewer = profile.gateway.requests.length;
  const newerShell = await profile.launch({ args: ["-r", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=record_ignored reason=unsupported_version").length >= 1, "unsupported_version trace", 30_000);
  await newerShell.session.sendText("/monitor");
  await newerShell.session.waitForText("No monitors are running.", 30_000);
  await newerShell.session.sendKeys("Escape");
  await newerShell.session.waitForPane(pane => !pane.includes("[Monitors]"), 10_000);
  expect(profile.gateway.requests.length).toBe(reqsBeforeNewer);
  await newerShell.quit();
  expect(readFileSync(file, "utf8")).toBe(newerText);

  // 4. Snapshot owned by a different session_id is refused.
  writeFileSync(file, JSON.stringify({
    schema_version: 2,
    session_id: "other-session-owner",
    next_id: 2,
    monitors: [{ id: "mon-1", kind: "reminder", label: "foreign", every: "30d", prompt: "Wrong owner", next_run_ms: futureMs, events_emitted: 0 }],
  }));
  const reqsBeforeMismatch = profile.gateway.requests.length;
  const mismatchShell = await profile.launch({ args: ["-r", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=record_ignored reason=session_mismatch").length >= 1, "session_mismatch trace", 30_000);
  await mismatchShell.session.sendText("/monitor");
  await mismatchShell.session.waitForText("No monitors are running.", 30_000);
  await mismatchShell.session.sendKeys("Escape");
  await mismatchShell.session.waitForPane(pane => !pane.includes("[Monitors]"), 10_000);
  expect(profile.gateway.requests.length).toBe(reqsBeforeMismatch);
  await mismatchShell.quit();

  // 5. Oversized record (> 2 MiB cap) is rejected cleanly with zero model calls.
  writeFileSync(file, " ".repeat(2 * 1024 * 1024 + 1024));
  const reqsBeforeOversized = profile.gateway.requests.length;
  const oversizedShell = await profile.launch({ args: ["-r", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=record_unreadable").length >= 1, "oversized unreadable trace", 30_000);
  await oversizedShell.session.sendText("/monitor");
  await oversizedShell.session.waitForText("No monitors are running.", 30_000);
  await oversizedShell.session.sendKeys("Escape");
  await oversizedShell.session.waitForPane(pane => !pane.includes("[Monitors]"), 10_000);
  expect(profile.gateway.requests.length).toBe(reqsBeforeOversized);
  expect(oversizedShell.stderrText()).toBe("");
  await oversizedShell.quit();
});

test.skipIf(!tmuxAvailable())("monitor recovery restarts in auto mode with no rule, and a configured or saved deny keeps the reminder paused", async () => {
  const profile = new Profile("recovery-spike-policy-write", FX_BIN);
  let passed = false;
  try {
    profile.settings(ON);
    const remArgs = { action: "start", every: "30d", prompt: "Policy check 1", label: "pol1" };
    profile.script("Start policy reminder 1.", [
      () => fakeGatewayToolCall("p1", "monitor", remArgs),
      () => fakeGatewayFinalText("POL1_STARTED"),
    ]);

    // 1. Start in full-access, quit, then reopen in auto with no allow rule:
    //    the reminder restarts, with no prompt and no model or review request.
    const s1 = await profile.launch({ env: TRACED });
    await s1.session.sendText("Start policy reminder 1.");
    await s1.session.waitForReplyAndTurnEnd("POL1_STARTED", 30_000);
    const id = s1.current()!;
    await s1.quit();
    const file = recordPath(profile, id);
    expect(existsSync(file)).toBe(true);

    const reqsBeforeAuto = profile.gateway.requests.length;
    const reviewsBeforeAuto = profile.gateway.classifierRequests.length;
    const sAuto = await profile.launch({ args: ["-r", id], env: { ...TRACED, FX_PERMISSION_MODE: "auto" } });
    await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1").length >= 1, "auto restore without a rule", 30_000);
    await sAuto.session.waitForPane((pane) => /\b1 reminder\b/.test(footerRow(pane)), 30_000);
    expect(monitorTrace(profile, "event=restore_paused")).toHaveLength(0);
    expect(profile.gateway.requests.length).toBe(reqsBeforeAuto);
    expect(profile.gateway.classifierRequests.length).toBe(reviewsBeforeAuto);
    await sAuto.quit();
    expect(existsSync(file)).toBe(true);
    const afterAuto = JSON.parse(readFileSync(file, "utf8"));
    expect(afterAuto.monitors).toHaveLength(1);
    expect(afterAuto.monitors[0].id).toBe("monitor-1");
    expect(afterAuto.monitors[0].paused).toBe(false);

    // 2. Configured deny on reopen keeps the reminder paused (not deleted), and /monitor stop removes it cleanly.
    profile.settings({ ...ON, permission: { monitor: "deny" } });
    const reqsBeforeDeny = profile.gateway.requests.length;
    const s2 = await profile.launch({ args: ["-r", id], env: { ...TRACED, FX_PERMISSION_MODE: "auto" } });
    await waitFor(() => monitorTrace(profile, "reason=policy_denied").length >= 1, "configured deny pause", 30_000);
    expect(footerRow(await s2.session.capturePane())).not.toMatch(/\b1 reminder\b/);
    expect(profile.gateway.requests.length).toBe(reqsBeforeDeny);
    await s2.quit();
    expect(existsSync(file)).toBe(true);
    // fx held it, not the person, so the record keeps it running.
    const afterDeny = JSON.parse(readFileSync(file, "utf8")).monitors[0];
    expect(afterDeny.paused).toBe(false);
    expect(afterDeny).not.toHaveProperty("pause_reason");

    // 3. With the deny rule gone, reopening under full-access restarts it,
    //    and /monitor stop removes it and its record.
    profile.settings(ON);
    const reqsBeforeRestart = profile.gateway.requests.length;
    const s3 = await profile.launch({ args: ["-r", id], env: TRACED });
    await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1").length >= 2, "restart once the deny is gone", 30_000);
    await s3.session.waitForPane((pane) => /\b1 reminder\b/.test(footerRow(pane)), 30_000);
    expect(monitorTrace(profile, "event=restore_paused id=monitor-1")).toHaveLength(1);
    expect(profile.gateway.requests.length).toBe(reqsBeforeRestart);
    await s3.session.sendText("/monitor stop monitor-1");
    await s3.session.waitForText("Monitor monitor-1 stopped.", 30_000);
    await s3.quit();
    expect(existsSync(file)).toBe(false);

    // 4. Remembered session allow authorizes restore in auto/ask mode; remembered deny pauses it.
    const allowedArgs = { action: "start", every: "30d", prompt: "Remembered reminder", label: "rem-allow" };
    profile.script("Start remembered reminder.", [
      () => fakeGatewayToolCall("p2", "monitor", allowedArgs),
      () => fakeGatewayFinalText("REM_ALLOW_STARTED"),
    ]);
    const s4 = await profile.launch({ args: ["-r", id], env: TRACED });
    await s4.session.sendText("Start remembered reminder.");
    await s4.session.waitForReplyAndTurnEnd("REM_ALLOW_STARTED", 30_000);
    const remId = /event=start kind=reminder id=(monitor-\d+)/.exec(monitorTrace(profile, "event=start kind=reminder").at(-1) ?? "")?.[1];
    expect(remId).toBeDefined();
    await s4.session.sendText(`/permissions remember allow monitor ${JSON.stringify(allowedArgs)}`);
    await s4.session.waitForText("Remember allow for this saved session", 30_000);
    await s4.session.sendKeys("Enter");
    await s4.session.waitForText("saved-session permission rule updated", 30_000);
    await s4.quit();

    const reqsBeforeAllowReopen = profile.gateway.requests.length;
    const restoredBeforeAllow = monitorTrace(profile, `event=restored id=${remId} kind=reminder`).length;
    const s5 = await profile.launch({ args: ["-r", id], env: { ...TRACED, FX_PERMISSION_MODE: "ask" } });
    await waitFor(() => monitorTrace(profile, `event=restored id=${remId} kind=reminder`).length > restoredBeforeAllow, "remembered allow restore in ask mode", 30_000);
    await s5.session.waitForPane((pane) => /\b1 reminder\b/.test(footerRow(pane)), 30_000);
    expect(profile.gateway.requests.length).toBe(reqsBeforeAllowReopen);
    await s5.session.sendText(`/permissions remember deny monitor ${JSON.stringify(allowedArgs)}`);
    await s5.session.waitForText("Remember deny for this saved session", 30_000);
    await s5.session.sendKeys("Enter");
    await s5.session.waitForText("saved-session permission rule updated", 30_000);
    await s5.quit();

    const deniedBefore = monitorTrace(profile, "reason=policy_denied").length;
    const reqsBeforeSavedDeny = profile.gateway.requests.length;
    const s6 = await profile.launch({ args: ["-r", id], env: { ...TRACED, FX_PERMISSION_MODE: "ask" } });
    await waitFor(() => monitorTrace(profile, "reason=policy_denied").length > deniedBefore, "saved-session deny pause", 30_000);
    expect(footerRow(await s6.session.capturePane())).not.toMatch(/\b1 reminder\b/);
    expect(profile.gateway.requests.length).toBe(reqsBeforeSavedDeny);
    await s6.quit();
    expect(JSON.parse(readFileSync(file, "utf8")).monitors.map((m: { id: string; paused: boolean }) => [m.id, m.paused])).toEqual([[remId, false]]);

    passed = true;
  } finally {
    await profile.close(!passed);
  }
}, TIMEOUT);

scenario("monitor recovery restores full-access scheduled echo green every 5m with same id, next time, baseline, zero model turn, and stopped item stays off", async (profile) => {
  profile.script("Schedule echo green.", [
    () => fakeGatewayToolCall("g1", "monitor", { action: "start", every: "5m", command: "echo green", label: "green" }),
    () => fakeGatewayFinalText("GREEN_SCHEDULED"),
  ]);

  const first = await profile.launch({ env: TRACED });
  await first.session.sendText("Schedule echo green.");
  await first.session.waitForReplyAndTurnEnd("GREEN_SCHEDULED", 30_000);
  await first.session.waitForPane((pane) => pane.includes("waiting on 1 monitor"), 30_000);
  const id = first.current()!;
  const file = recordPath(profile, id);
  await waitFor(() => {
    if (!existsSync(file)) return false;
    try {
      const rec = JSON.parse(readFileSync(file, "utf8"));
      return rec.monitors?.[0]?.first_run_done === true;
    } catch {
      return false;
    }
  }, "run 1 of echo green to settle in snapshot", 30_000);
  await first.quit();

  const savedRec = JSON.parse(readFileSync(file, "utf8"));
  expect(savedRec.schema_version).toBe(2);
  expect(savedRec.session_id).toBe(id);
  expect(savedRec.next_id).toBe(2);
  expect(savedRec.monitors).toHaveLength(1);
  const m1 = savedRec.monitors[0];
  expect(m1.id).toBe("monitor-1");
  expect(m1.kind).toBe("scheduled_command");
  expect(m1.command).toBe("echo green");
  expect(m1.every).toBe("5m");
  expect(m1.started_at_ms).toBeGreaterThan(0);
  expect(m1.next_run_ms).toBeGreaterThan(Date.now() + 240_000);
  expect(m1.events_emitted).toBe(0);
  expect(m1.first_run_done).toBe(true);
  expect(m1.baseline.exit_code).toBe(0);
  expect(m1.baseline.output_hash).toMatch(/^[0-9a-f]{16}$/);
  expect(m1.workspace_root).toBe(profile.workspace);
  expect(m1.placement).toBe("local");
  expect(m1.paused).toBe(false);
  expect(m1).not.toHaveProperty("in_flight");

  // Normal reopen under full-access restores monitor-1 with same id and next_run_ms, zero model turn.
  const reqsBeforeReopen = profile.gateway.requests.length;
  const second = await profile.launch({ args: ["-r", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1 kind=scheduled_command").length >= 1, "scheduled echo green restore", 30_000);
  await second.session.waitForPane((pane) => pane.includes("waiting on 1 monitor"), 30_000);
  await second.session.sendText("/monitor");
  await second.session.waitForPane(pane => monitorActivityRow(pane, "green").includes("waiting"), 30_000);
  await second.session.sendKeys("Enter");
  const menuPane = await second.session.waitForPane(pane => monitorMenuSection(pane, "monitor-1 · green").includes("0/100"), 10_000);
  expect(monitorMenuSection(menuPane, "monitor-1 · green")).toContain("5m");
  await second.session.sendKeys("Escape");
  await second.session.waitForText("[Monitors]", 10_000);
  await second.session.sendKeys("Escape");
  expect(profile.gateway.requests.length).toBe(reqsBeforeReopen);
  expect(monitorTrace(profile, "event=restore_paused")).toHaveLength(0);
  await second.quit();

  const afterReopen = JSON.parse(readFileSync(file, "utf8"));
  expect(afterReopen.monitors[0].id).toBe("monitor-1");
  expect(afterReopen.monitors[0].started_at_ms).toBe(m1.started_at_ms);
  expect(afterReopen.monitors[0].next_run_ms).toBe(m1.next_run_ms);
  expect(afterReopen.monitors[0].baseline.output_hash).toBe(m1.baseline.output_hash);

  // Stop monitor-1 and verify it stays off on next reopen.
  const third = await profile.launch({ args: ["-r", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1 kind=scheduled_command").length >= 2, "second restore before stop", 30_000);
  await third.session.sendText("/monitor stop monitor-1");
  await third.session.waitForText("Monitor monitor-1 stopped.", 30_000);
  await third.session.waitForPane((pane) => !pane.includes("waiting on 1 monitor"), 30_000);
  await third.quit();
  expect(existsSync(file)).toBe(false);

  const reqsBeforeFinal = profile.gateway.requests.length;
  const fourth = await profile.launch({ args: ["-r", id], env: TRACED });
  await fourth.session.sendText("/monitor");
  await fourth.session.waitForPane(pane => pane.includes("[Monitors]") && pane.includes("No monitors are running."), 30_000);
  await fourth.session.sendKeys("Escape");
  expect(profile.gateway.requests.length).toBe(reqsBeforeFinal);
  expect(existsSync(file)).toBe(false);
  expect(monitorTrace(profile, "event=restored id=monitor-1")).toHaveLength(2);
  await fourth.quit();
});

test.skipIf(!tmuxAvailable())("monitor recovery refuses false stop success on read-only snapshot with two reminders across slash, menu, and tool stops", async () => {
  const profile = new Profile("monitor-recovery-ro-stop", FX_BIN);
  let passed = false;
  let readOnlyFile: string | null = null;
  try {
    profile.settings(ON);
    profile.script("Start three reminders.", [
      () => fakeGatewayToolCall("r1", "monitor", { action: "start", every: "30d", prompt: "First reminder", label: "rem-one" }),
      () => fakeGatewayToolCall("r2", "monitor", { action: "start", every: "30d", prompt: "Second reminder", label: "rem-two" }),
      () => fakeGatewayToolCall("r3", "monitor", { action: "start", every: "30d", prompt: "Third reminder", label: "rem-three" }),
      () => fakeGatewayFinalText("THREE_REMINDERS_STARTED"),
    ]);

    const shell = await profile.launch({ env: TRACED });
    await shell.session.sendText("Start three reminders.");
    await shell.session.waitForReplyAndTurnEnd("THREE_REMINDERS_STARTED", 30_000);
    await shell.session.waitForPane((pane) => /\b3 reminders\b/.test(footerRow(pane)), 30_000);
    const id = shell.current()!;
    const file = recordPath(profile, id);
    await waitFor(() => {
      if (!existsSync(file)) return false;
      try {
        return JSON.parse(readFileSync(file, "utf8")).monitors?.length === 3;
      } catch {
        return false;
      }
    }, "three-reminder snapshot on disk", 30_000);
    const beforeRo = readFileSync(file, "utf8");

    // Lock snapshot read-only (0444) and attempt /monitor stop monitor-1 (leaves monitor-2, monitor-3).
    chmodSync(file, 0o444);
    readOnlyFile = file;
    await shell.session.sendText("/monitor stop monitor-1");
    await shell.session.waitForText("snapshot could not be saved", 30_000);
    const paneAfterSlash = await shell.session.capturePane();
    expect(paneAfterSlash).not.toContain("Monitor monitor-1 stopped.");
    expect(readFileSync(file, "utf8")).toBe(beforeRo);

    // Attempt tool stop on monitor-2 while snapshot is still 0444 (leaves monitor-3): must fail, not falsely acknowledge stop.
    profile.script("Stop second via tool.", [
      () => fakeGatewayToolCall("tstop", "monitor", { action: "stop", id: "monitor-2" }),
      () => fakeGatewayFinalText("TOOL_STOP_DONE"),
    ]);
    await shell.session.sendText("Stop second via tool.");
    await shell.session.waitForReplyAndTurnEnd("TOOL_STOP_DONE", 30_000);
    const stopRes = toolResult(profile, "tstop");
    expect(stopRes).toContain("AccessDenied");
    expect(stopRes).not.toContain("Monitor monitor-2 stopped.");
    expect(readFileSync(file, "utf8")).toBe(beforeRo);

    // Restore write permissions: quit flushes pending stops cleanly so only monitor-3 remains.
    chmodSync(file, 0o644);
    readOnlyFile = null;
    await shell.quit();
    const afterFirstFlush = JSON.parse(readFileSync(file, "utf8"));
    expect(afterFirstFlush.monitors).toHaveLength(1);
    expect(afterFirstFlush.monitors[0].id).toBe("monitor-3");

    // Add one more reminder so we have [monitor-3, monitor-4] and verify menu stop also refuses false success while 0444.
    profile.script("Start menu second.", [
      () => fakeGatewayToolCall("m2", "monitor", { action: "start", every: "30d", prompt: "Menu two", label: "menu-two" }),
      () => fakeGatewayFinalText("MENU_SECOND_STARTED"),
    ]);
    const shell2 = await profile.launch({ args: ["-r", id], env: TRACED });
    await waitFor(() => monitorTrace(profile, "event=restored id=monitor-3").length >= 1, "monitor-3 restored before menu test", 30_000);
    await shell2.session.sendText("Start menu second.");
    await shell2.session.waitForReplyAndTurnEnd("MENU_SECOND_STARTED", 30_000);
    await waitFor(() => {
      if (!existsSync(file)) return false;
      try {
        return JSON.parse(readFileSync(file, "utf8")).monitors?.length === 2;
      } catch {
        return false;
      }
    }, "menu pair snapshot on disk", 30_000);
    const beforeMenuRo = readFileSync(file, "utf8");
    chmodSync(file, 0o444);
    readOnlyFile = file;

    await shell2.session.sendText("/monitor");
    await shell2.session.waitForPane(pane => monitorActivityRow(pane, "rem-three").includes("waiting") &&
      monitorActivityRow(pane, "menu-two").includes("waiting"), 30_000);
    await shell2.session.sendKeys("Enter");
    await shell2.session.waitForText("Stop monitor", 30_000);
    await shell2.session.sendKeys("Enter");
    await shell2.session.waitForText("snapshot could not be saved", 30_000);
    const paneAfterMenu = await shell2.session.capturePane();
    expect(paneAfterMenu).not.toContain("Monitor monitor-3 stopped.");
    expect(readFileSync(file, "utf8")).toBe(beforeMenuRo);
    await shell2.session.sendKeys("Escape");
    await shell2.session.waitForPane(pane => !pane.includes("[Monitors]"), 10_000);

    chmodSync(file, 0o644);
    readOnlyFile = null;
    await shell2.quit();
    const afterRecover = JSON.parse(readFileSync(file, "utf8"));
    expect(afterRecover.monitors).toHaveLength(1);
    expect(afterRecover.monitors[0].id).toBe("monitor-4");

    passed = true;
  } finally {
    if (readOnlyFile && existsSync(readOnlyFile)) chmodSync(readOnlyFile, 0o644);
    await profile.close(!passed);
  }
}, TIMEOUT);

scenario("monitor recovery handles overdue single check, ask-mode restart, a person's pause across reopen, crash restart, and clean stream restart", async (profile) => {
  const runsFile = join(profile.workspace, "runs.txt");
  const schedCmd = `echo tick >> '${runsFile}'; echo green`;
  profile.script("Start counting schedule.", [
    () => fakeGatewayToolCall("sc1", "monitor", { action: "start", every: "5m", command: schedCmd, label: "count-green" }),
    () => fakeGatewayFinalText("COUNT_SCHED_STARTED"),
  ]);

  // 1. Overdue scheduled command runs exactly ONE catch-up check via normal tick and stays silent when baseline matches.
  const s1 = await profile.launch({ env: TRACED });
  await s1.session.sendText("Start counting schedule.");
  await s1.session.waitForReplyAndTurnEnd("COUNT_SCHED_STARTED", 30_000);
  const id = s1.current()!;
  const file = recordPath(profile, id);
  await waitFor(() => {
    if (!existsSync(file)) return false;
    try {
      const rec = JSON.parse(readFileSync(file, "utf8"));
      return rec.monitors?.[0]?.first_run_done === true;
    } catch {
      return false;
    }
  }, "counting schedule run 1 settled", 30_000);
  expect(readFileSync(runsFile, "utf8").trim().split("\n")).toHaveLength(1);
  await s1.quit();

  const recOverdue = JSON.parse(readFileSync(file, "utf8"));
  recOverdue.monitors[0].next_run_ms = Date.now() - 120_000;
  writeFileSync(file, JSON.stringify(recOverdue, null, 2));

  const reqsBeforeOverdue = profile.gateway.requests.length;
  const overdueOpenedAt = Date.now();
  const s2 = await profile.launch({ args: ["-r", id], env: TRACED });
  await waitFor(() => {
    if (!existsSync(runsFile)) return false;
    return readFileSync(runsFile, "utf8").trim().split("\n").length >= 2;
  }, "single overdue catch-up run", 30_000);
  await waitFor(() => {
    try {
      const rec = JSON.parse(readFileSync(file, "utf8"));
      return rec.monitors?.[0]?.details?.last_check_ms >= overdueOpenedAt && rec.monitors?.[0]?.next_run_ms > Date.now() + 240_000;
    } catch {
      return false;
    }
  }, "overdue catch-up settled with future next_run_ms", 30_000);
  expect(readFileSync(runsFile, "utf8").trim().split("\n")).toHaveLength(2);
  expect(profile.gateway.requests.length).toBe(reqsBeforeOverdue);
  await s2.quit();

  // 2. Reopen in ask mode: the schedule restarts with no prompt and no early run.
  const reqsBeforeAsk = profile.gateway.requests.length;
  const s3 = await profile.launch({ args: ["-r", id], env: { ...TRACED, FX_PERMISSION_MODE: "ask" } });
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-1 kind=scheduled_command").length >= 2, "ask mode restarts the schedule", 30_000);
  await s3.session.waitForPane((pane) => pane.includes("waiting on 1 monitor"), 30_000);
  expect(await s3.session.capturePane()).not.toContain("Would you like");
  expect(monitorTrace(profile, "event=restore_paused")).toHaveLength(0);
  expect(profile.gateway.requests.length).toBe(reqsBeforeAsk);
  expect(readFileSync(runsFile, "utf8").trim().split("\n")).toHaveLength(2);

  // The person pauses it: the record keeps it paused.
  await s3.session.sendText("/monitor");
  await s3.session.waitForText("[Monitors]", 15_000);
  await s3.session.sendKeys("Enter");
  await s3.session.waitForText("Pause monitor", 15_000);
  await s3.session.sendKeys("Down");
  await s3.session.sendKeys("Enter");
  await s3.session.waitForText("Monitor monitor-1 paused.", 15_000);
  await s3.session.sendKeys("Escape");
  await s3.session.sendKeys("Escape");
  await s3.quit();
  const pausedOnDisk = JSON.parse(readFileSync(file, "utf8"));
  expect(pausedOnDisk.monitors).toHaveLength(1);
  expect(pausedOnDisk.monitors[0].paused).toBe(true);

  // A person's pause holds across reopen; stop paused monitor-1 before the stream tests.
  const s4 = await profile.launch({ args: ["-r", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=restore_paused id=monitor-1 reason=already_paused").length === 1, "paused monitor-1 stays paused", 30_000);
  expect(readFileSync(runsFile, "utf8").trim().split("\n")).toHaveLength(2);
  await s4.session.sendText("/monitor stop monitor-1");
  await s4.session.waitForText("Monitor monitor-1 stopped.", 30_000);

  // 3. Crash while a stream runs -> it restarts on reopen, and its saved
  //    last line keeps the repeat from waking the agent.
  const pid1File = join(profile.workspace, "stream1.pid");
  const stream1Cmd = `echo $$ > '${pid1File}'; echo crash_stream_line; sleep 600`;
  profile.script("Start crash stream.", [
    () => fakeGatewayToolCall("st1", "monitor", { action: "start", command: stream1Cmd, label: "crash-stream" }),
    () => fakeGatewayFinalText("CRASH_STREAM_STARTED"),
    () => fakeGatewayFinalText("SAW_CRASH_STREAM"),
  ]);
  await s4.session.sendText("Start crash stream.");
  await s4.session.waitForReplyAndTurnEnd("CRASH_STREAM_STARTED", 30_000);
  const pid1 = await pidWrittenTo(pid1File);
  await waitFor(() => {
    if (!existsSync(file)) return false;
    try {
      const rec = JSON.parse(readFileSync(file, "utf8"));
      return rec.monitors?.some((m: { id: string; events_emitted?: number; last_hash?: string }) => m.id === "monitor-2" && m.events_emitted === 1 && !!m.last_hash);
    } catch {
      return false;
    }
  }, "stream event saved before crash", 30_000);
  await s4.crash();
  try { signalProcess(pid1, "SIGKILL"); } catch {}

  const reqsBeforeCrashStream = profile.gateway.requests.length;
  const repeatsBeforeCrashStream = monitorTrace(profile, "reason=repeat").length;
  const s5 = await profile.launch({ args: ["-r", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-2 kind=stream").length === 1, "crashed stream restarted", 30_000);
  await s5.session.waitForPane((pane) => pane.includes("waiting on 1 monitor"), 30_000);
  const restartedPid1 = await pidWrittenTo(pid1File, { stale: pid1 });
  expect(processAlive(restartedPid1)).toBe(true);
  await waitFor(() => monitorTrace(profile, "reason=repeat").length > repeatsBeforeCrashStream, "the repeated line to be suppressed", 30_000);
  expect(profile.gateway.requests.length).toBe(reqsBeforeCrashStream);
  await s5.session.sendText("/monitor stop monitor-2");
  await s5.session.waitForText("Monitor monitor-2 stopped.", 30_000);
  await waitFor(() => !processAlive(restartedPid1), "the restarted stream to stop", 30_000);

  // 4. Clean shutdown of stream -> confirmed stop -> safe stream restart on reopen with same ID & preserved last_hash (no duplicate event).
  const pid2File = join(profile.workspace, "stream2.pid");
  const stream2Gate = join(profile.workspace, "go-stream2");
  const stream2Cmd = `echo $$ > '${pid2File}'; while [ ! -e '${stream2Gate}' ]; do sleep 0.1; done; echo steady_line; sleep 600`;
  profile.script("Start clean stream.", [
    () => fakeGatewayToolCall("st2", "monitor", { action: "start", command: stream2Cmd, label: "clean-stream" }),
    () => fakeGatewayFinalText("CLEAN_STREAM_STARTED"),
    () => fakeGatewayFinalText("SAW_STEADY_ONCE"),
  ]);
  await s5.session.sendText("Start clean stream.");
  await s5.session.waitForReplyAndTurnEnd("CLEAN_STREAM_STARTED", 30_000);
  writeFileSync(stream2Gate, "");
  await s5.session.waitForReplyAndTurnEnd("SAW_STEADY_ONCE", 30_000);
  const pid2 = await pidWrittenTo(pid2File);
  expect(processAlive(pid2)).toBe(true);
  await s5.quit();
  expect(processAlive(pid2)).toBe(false);

  const afterCleanQuit = JSON.parse(readFileSync(file, "utf8"));
  expect(afterCleanQuit.monitors).toHaveLength(1);
  expect(afterCleanQuit.monitors[0].id).toBe("monitor-3");
  expect(afterCleanQuit.monitors[0].paused).toBe(false);
  expect(afterCleanQuit.monitors[0].events_emitted).toBe(1);
  expect(afterCleanQuit.monitors[0].last_hash).toMatch(/^[0-9a-f]{16}$/);

  const reqsBeforeCleanRestart = profile.gateway.requests.length;
  const s6 = await profile.launch({ args: ["-r", id], env: TRACED });
  await waitFor(() => monitorTrace(profile, "event=restored id=monitor-3 kind=stream").length >= 1, "clean stream restored", 30_000);
  await s6.session.waitForPane((pane) => pane.includes("waiting on 1 monitor"), 30_000);
  const newPid2 = await pidWrittenTo(pid2File, { stale: pid2 });
  expect(newPid2).not.toBe(pid2);
  expect(processAlive(newPid2)).toBe(true);
  // Wait for repeat suppression of identical `steady_line` so we prove zero duplicate events and zero model calls.
  await waitFor(() => monitorTrace(profile, "reason=repeat").length >= 1, "preserved last_hash suppresses duplicate steady_line", 30_000);
  expect(profile.gateway.requests.length).toBe(reqsBeforeCleanRestart);
  await s6.quit();
  expect(processAlive(newPid2)).toBe(false);
});

test.skipIf(!tmuxAvailable())("monitor recovery restores stream first, schedule second, and reminder third without losing later entries across repeated reopens, and warns on unsaved start", async () => {
  const profile = new Profile("monitor-recovery-order-start", FX_BIN);
  let passed = false;
  let readOnlyFile: string | null = null;
  try {
    profile.settings(ON);
    const pidFile = join(profile.workspace, "order-stream.pid");
    const streamCmd = `echo $$ > '${pidFile}'; sleep 600`;
    profile.script("Start stream, schedule, and reminder in order.", [
      () => fakeGatewayToolCall("o1", "monitor", { action: "start", command: streamCmd, label: "first-stream" }),
      () => fakeGatewayToolCall("o2", "monitor", { action: "start", every: "5m", command: "echo green", label: "second-sched" }),
      () => fakeGatewayToolCall("o3", "monitor", { action: "start", every: "30d", prompt: "Third reminder", label: "third-rem" }),
      () => fakeGatewayFinalText("ALL_THREE_STARTED"),
    ]);

    const first = await profile.launch({ env: TRACED });
    await first.session.sendText("Start stream, schedule, and reminder in order.");
    await first.session.waitForReplyAndTurnEnd("ALL_THREE_STARTED", 30_000);
    await first.session.waitForPane((pane) => pane.includes("waiting on 2 monitors") && footerRow(pane).includes("1 reminder"), 30_000);
    const id = first.current()!;
    const file = recordPath(profile, id);
    const pid1 = await pidWrittenTo(pidFile);
    await waitFor(() => {
      if (!existsSync(file)) return false;
      try {
        const rec = JSON.parse(readFileSync(file, "utf8"));
        return rec.monitors?.length === 3 && rec.monitors[1].first_run_done === true;
      } catch {
        return false;
      }
    }, "all three entries settled before first quit", 30_000);
    await first.quit();
    expect(processAlive(pid1)).toBe(false);

    const beforeReopen1 = JSON.parse(readFileSync(file, "utf8"));
    expect(beforeReopen1.monitors.map((m: { id: string }) => m.id)).toEqual(["monitor-1", "monitor-2", "monitor-3"]);
    expect(beforeReopen1.monitors[0].paused).toBe(false);
    const savedSchedNext = beforeReopen1.monitors[1].next_run_ms as number;
    const savedRemNext = beforeReopen1.monitors[2].next_run_ms as number;

    // Saving the first stream before launch must keep the other two records.
    const reqsBefore1 = profile.gateway.requests.length;
    const second = await profile.launch({ args: ["-r", id], env: TRACED });
    await waitFor(() => monitorTrace(profile, "event=restored ").length >= 3, "reopen 1 restores all three", 30_000);
    await second.session.waitForPane((pane) => pane.includes("waiting on 2 monitors") && footerRow(pane).includes("1 reminder"), 30_000);
    const pid2 = await pidWrittenTo(pidFile, { stale: pid1 });
    expect(processAlive(pid2)).toBe(true);
    const liveDisk1 = JSON.parse(readFileSync(file, "utf8"));
    expect(liveDisk1.monitors.map((m: { id: string }) => m.id)).toEqual(["monitor-1", "monitor-2", "monitor-3"]);
    expect(liveDisk1.monitors[0].paused).toBe(false);
    expect(liveDisk1.monitors[1].next_run_ms).toBe(savedSchedNext);
    expect(liveDisk1.monitors[2].next_run_ms).toBe(savedRemNext);
    expect(profile.gateway.requests.length).toBe(reqsBefore1);
    await second.quit();
    expect(processAlive(pid2)).toBe(false);

    // Reopen 2 (repeated reopen): all three still survive with exact IDs and due times, zero model calls.
    const reqsBefore2 = profile.gateway.requests.length;
    const third = await profile.launch({ args: ["-r", id], env: TRACED });
    await waitFor(() => monitorTrace(profile, "event=restored ").length >= 6, "reopen 2 restores all three", 30_000);
    await third.session.waitForPane((pane) => pane.includes("waiting on 2 monitors") && footerRow(pane).includes("1 reminder"), 30_000);
    const pid3 = await pidWrittenTo(pidFile, { stale: pid2 });
    expect(processAlive(pid3)).toBe(true);
    const liveDisk2 = JSON.parse(readFileSync(file, "utf8"));
    expect(liveDisk2.monitors.map((m: { id: string }) => m.id)).toEqual(["monitor-1", "monitor-2", "monitor-3"]);
    expect(liveDisk2.monitors[0].paused).toBe(false);
    expect(liveDisk2.monitors[1].next_run_ms).toBe(savedSchedNext);
    expect(liveDisk2.monitors[2].next_run_ms).toBe(savedRemNext);
    expect(profile.gateway.requests.length).toBe(reqsBefore2);

    // Failed save on user start: lock file 0444 and start monitor-4 -> explicit temporary-only warning, no false durability.
    const snapshotBeforeRoStart = readFileSync(file, "utf8");
    chmodSync(file, 0o444);
    readOnlyFile = file;
    profile.script("Start temporary reminder on read-only store.", [
      () => fakeGatewayToolCall("o4", "monitor", { action: "start", every: "30d", prompt: "Temporary only", label: "temp-rem" }),
      () => fakeGatewayFinalText("TEMP_START_DONE"),
    ]);
    await third.session.sendText("Start temporary reminder on read-only store.");
    await third.session.waitForReplyAndTurnEnd("TEMP_START_DONE", 30_000);
    const startRes = toolResult(profile, "o4");
    expect(startRes).toContain("AccessDenied");
    expect(startRes).toContain("temporary");
    expect(readFileSync(file, "utf8")).toBe(snapshotBeforeRoStart);

    chmodSync(file, 0o644);
    readOnlyFile = null;
    await third.quit();
    expect(processAlive(pid3)).toBe(false);
    passed = true;
  } finally {
    if (readOnlyFile && existsSync(readOnlyFile)) chmodSync(readOnlyFile, 0o644);
    await profile.close(!passed);
  }
}, TIMEOUT);

scenario("short monitor: 80x12 detail pins action with feedback, detail consumes jkq while keeping draft, and until-end goes back to the list", async (profile) => {
  const doneGate = join(profile.workspace, "end-until");
  const schedCmd = `if [ -e '${doneGate}' ]; then echo ALL_DONE_NOW; else echo still-waiting; fi`;
  profile.script("Start schedule for short-screen and typing checks.", [
    () => fakeGatewayToolCall("s1", "monitor", { action: "start", every: "5m", command: schedCmd, until: "^ALL_DONE_NOW$", label: "ci-watch" }),
    () => fakeGatewayFinalText("SHORT_STARTED"),
  ]);
  profile.answer("monitor ended: until matched", "SAW_UNTIL_END");

  const shell = await profile.launch({
    env: { ...TRACED, FX_TEST_MONITOR_EVERY_MS: "5000" },
  });
  await shell.session.resizeWindow(100, 28, 150);
  await shell.session.sendText("Start schedule for short-screen and typing checks.");
  await shell.session.waitForReplyAndTurnEnd("SHORT_STARTED", 30_000);
  await shell.session.waitForText("1 monitor", 30_000);
  const sessionId = shell.current()!;
  await waitFor(() => existsSync(join(profile.home, ".fx", "monitors", sessionId, "monitor-1.log")), "monitor-1.log written", 15_000);

  // 1. Open monitor-1 detail over a draft via Ctrl+X -> type 'j', 'k', 'q' -> consumed; Ctrl+C restores draft intact.
  await shell.session.sendLiteral("keep this draft");
  await shell.session.waitForText("keep this draft", 10_000);
  await shell.session.sendKeys("C-x");
  await shell.session.waitForText("Activities 2  [All]", 15_000);
  await shell.session.sendKeys("Down");
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Check now", 10_000);
  const detailFromDraft = await shell.session.capturePane();
  expect(detailFromDraft).not.toContain("Change interval");
  expect(detailFromDraft).not.toContain("View log");
  for (const ch of ["j", "k", "q"]) await shell.session.sendKeys(ch);
  expect(await shell.session.capturePane()).not.toContain("jkq");
  await shell.session.sendKeys("C-c");
  await shell.session.waitForText("keep this draft", 10_000);

  // Open /monitor -> monitor-1 detail -> typing 'j', 'k', 'q' never leaks into composer or list filter.
  await shell.session.sendKeys("C-u");
  await shell.session.sendText("/monitor");
  await shell.session.waitForText("Activities 1  All  Agents  Shells  [Monitors]", 15_000);
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("Check now", 10_000);
  for (const ch of ["j", "k", "q"]) await shell.session.sendKeys(ch);
  expect(await shell.session.capturePane()).not.toContain("jkq");
  await shell.session.sendKeys("Escape");
  const listAfterTyping = await shell.session.waitForPane(
    (pane) => monitorActivityRow(pane, "ci-watch") !== "" && pane.includes("─ monitor-1 ─"),
    10_000,
  );
  expect(listAfterTyping).not.toContain("jkq");

  // 2. Resize to 80x12, open detail, Pause/Resume, and verify feedback + pinned selected action stay visible.
  await shell.session.resizeWindow(80, 12, 200);
  await shell.session.sendKeys("Enter");
  await shell.session.sendKeys("Down");
  await shell.session.waitForPane((pane) => pane.includes("Pause monitor"), 10_000);
  await shell.session.sendKeys("Enter");
  const shortPausedPane = await shell.session.waitForPane(
    (pane) => pane.includes("Monitor monitor-1 paused.") && pane.includes("Resume monitor"),
    10_000,
  );
  expect(shortPausedPane).toContain("Monitor monitor-1 paused.");
  expect(shortPausedPane).toContain("Resume monitor");
  await shell.session.sendKeys("Enter");
  const shortResumedPane = await shell.session.waitForPane(
    (pane) => pane.includes("Monitor monitor-1 resumed.") && pane.includes("Stop monitor"),
    10_000,
  );
  expect(shortResumedPane).toContain("Monitor monitor-1 resumed.");
  expect(shortResumedPane).toContain("Stop monitor");
  // Down moves through actions while keeping the selected action pinned.
  await shell.session.sendKeys("Down");
  await shell.session.sendKeys("Down");
  const shortScrolledPane = await shell.session.waitForPane(
    (pane) => pane.includes("Check now"),
    10_000,
  );
  expect(shortScrolledPane).toContain("Check now");

  // 3. Resize to 80x11 (row_budget == 1): truly no action fits, so hint must NOT advertise Enter.
  await shell.session.resizeWindow(80, 11, 200);
  const tinyPane = await shell.session.waitForPane(
    (pane) => pane.includes("↑↓ scroll") && !pane.includes("enter run"),
    10_000,
  );
  expect(tinyPane).not.toContain("enter run");

  // 4. Resize back to 100x28 and end monitor-1 via `until` while detail is open:
  // the menu goes back to the empty list, and a stale Enter launches nothing.
  await shell.session.resizeWindow(100, 28, 200);
  await shell.session.waitForPane(
    (pane) => monitorMenuSection(pane, "monitor-1 · ci-watch").includes("Check now"),
    10_000,
  );
  writeFileSync(doneGate, "");
  const endedPane = await shell.session.waitForPane((pane) => pane.includes("No monitors are running."), 15_000);
  const emptyList = monitorMenuSection(endedPane, "No monitors are running.");
  expect(emptyList).not.toContain("Stop monitor");
  expect(emptyList).not.toContain("Check now");
  expect(emptyList).not.toContain("enter run");
  expect(monitorTrace(profile, "event=stop id=monitor-1 reason=until")).toHaveLength(1);

  // Stale Enter on the empty list launches no new monitor.
  await shell.session.sendKeys("Enter");
  await shell.session.waitForText("No monitors are running.", 10_000);
  const composerAfterExit = await shell.session.capturePane();
  const promptLine = composerAfterExit.split("\n").find((l) => l.startsWith("┃")) ?? "";
  expect(promptLine.trim()).toBe("┃");
  expect(monitorTrace(profile, "event=start id=monitor-2")).toHaveLength(0);

  await shell.session.sendKeys("Escape");
  await shell.quit();
});
