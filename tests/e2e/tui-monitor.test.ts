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
  // The footer counts the running monitor on its right side, once the
  // full-access notice there has gone, not in the model line, and its start
  // row reads as a monitor's, not a shell run's.
  const started = await shell.session.waitForPane((pane) => /^full access · gpt-5 {2,}1 monitor · main ↓$/.test(footerRow(pane)), 10_000);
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
    const wide = await shell.session.waitForPane((pane) => footerRow(pane).endsWith("1 subagent working · 1 monitor · main ↓"), 15_000);
    expect(footerRow(wide)).toMatch(/^full access · gpt-5 {2,}1 subagent working · 1 monitor · main ↓$/);
    // Too short for both whole: both drop the verb, and neither hides the other.
    await shell.session.resizeWindow(44, 48);
    const short = await shell.session.waitForPane((pane) => footerRow(pane).endsWith("1 subagent · 1 monitor · main ↓"), 15_000);
    expect(footerRow(short)).toMatch(/^gpt-5 +1 subagent · 1 monitor · main ↓$/);
    expect(shell.stderrText()).toBe("");
  } finally {
    child.release("CHILD_DONE");
  }
});

scenario("the counts drop their verb before they cut a long model name", async (profile) => {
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
    await shell.session.waitForPane((pane) => footerRow(pane).endsWith("1 subagent working · 1 monitor · main ↓"), 15_000);
    // Fifty columns would cut the model name beside both whole counts.
    await shell.session.resizeWindow(50, 48);
    const short = await shell.session.waitForPane((pane) => footerRow(pane).endsWith("1 subagent · 1 monitor · main ↓"), 15_000);
    expect(footerRow(short)).toMatch(/^gpt-6-astra +1 subagent · 1 monitor · main ↓$/);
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

scenario("a crash leaves the monitors for the agent to start again, and a normal quit keeps them too", async (profile) => {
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
  expect(record.next_id).toBe(2);
  expect(record.monitors).toEqual([{ id: "monitor-1", label: "quiet", command: QUIET }]);
  const oldPid = await pidOf(profile);
  await first.crash();
  // Nothing of a killed fx can stop its command, so the test does. The
  // terminal's hang-up may have ended it already.
  try {
    signalProcess(oldPid, "SIGKILL");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ESRCH") throw error;
  }

  // The resumed session tells the agent, which starts the command again.
  profile.script("were running in this session before it closed", [
    () => fakeGatewayToolCall("m2", "monitor", { action: "start", command: QUIET, label: "quiet" }),
    () => fakeGatewayFinalText("QUIET_RESTARTED"),
  ]);
  const second = await profile.launch({ args: ["--resume", id], env: TRACED });
  await second.session.waitForText("QUIET_RESTARTED", 30_000);
  expect(await second.session.capturePane()).toContain("previous monitors were stopped when this session closed");
  const restarted = profile.gateway.requests.map((request) => request.body).find((body) => body.includes("were running in this session before it closed"))!;
  expect(restarted).toContain("sleep 600");
  expect(monitorTrace(profile, "event=restart_noted count=1")).toHaveLength(1);
  // The restarted monitor gets a fresh monitor-2 id rather than reusing monitor-1.
  expect(monitorTrace(profile, "event=start id=monitor-2")).toHaveLength(1);
  // The file holds the first run's pid until the restarted command writes its own.
  const newPid = await pidOf(profile, oldPid);
  expect(newPid).not.toBe(oldPid);
  expect(processAlive(newPid)).toBe(true);

  // A quit the user chose ends the command and keeps the record for the next resume.
  await second.quit();
  expect(processAlive(newPid)).toBe(false);
  expect(existsSync(recordPath(profile, id))).toBe(true);
  const kept = JSON.parse(readFileSync(recordPath(profile, id), "utf8"));
  expect(kept.monitors).toEqual([{ id: "monitor-2", label: "quiet", command: QUIET }]);
});

scenario("a crashed session opened from the /resume picker tells the agent which monitors ended", async (profile) => {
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

  // A new fx opens the crashed session from the picker, not with --resume.
  profile.answer("were running in this session before it closed", "NOTE_FROM_PICKER");
  const second = await profile.launch({ env: TRACED });
  await second.session.sendText("/resume");
  await second.session.waitForPane((pane) => pane.includes("Sessions") && pane.includes("Watch the quiet job."), 30_000);
  await second.session.sendKeys("Enter");
  await second.session.waitForText("NOTE_FROM_PICKER", 30_000);
  expect(await second.session.capturePane()).toContain("previous monitors were stopped when this session closed");
  expect(monitorTrace(profile, "event=restart_noted count=1")).toHaveLength(1);
  // Once the note posted and no monitors run, the record is cleared so it never posts twice.
  expect(existsSync(recordPath(profile, id))).toBe(false);
});

scenario("quitting with /exit keeps the monitor record and fx -r sends the restart note with no command running", async (profile) => {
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

  // Relaunch with `fx -r <id>`: first request holds the note with monitor-1, label, command, and until; no command runs.
  const requestsBefore = profile.gateway.requests.length;
  profile.answer("were running in this session before it closed", "NOTED_AFTER_EXIT");
  const second = await profile.launch({ args: ["-r", id], env: TRACED });
  await second.session.waitForReplyAndTurnEnd("NOTED_AFTER_EXIT", 30_000);
  const firstResumeReq = profile.gateway.requests[requestsBefore]!.body;
  expect(firstResumeReq).toContain("were running in this session before it closed");
  expect(firstResumeReq).toContain("monitor-1");
  expect(firstResumeReq).toContain("pr-42");
  expect(firstResumeReq).toContain("sleep 600");
  expect(firstResumeReq).toContain("merged");
  expect(processAlive(pid)).toBe(false);
  expect(existsSync(recordPath(profile, id))).toBe(false);
  await second.quit();
});

scenario("a monitor started right before quit (under 1 second) is flushed into the record and noted on fx -r", async (profile) => {
  profile.script("Watch fast start.", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "quick" }),
    () => fakeGatewayFinalText("QUICK_STARTED"),
  ]);
  const first = await profile.launch({ env: TRACED });
  await first.session.sendText("Watch fast start.");
  await first.session.waitForReplyAndTurnEnd("QUICK_STARTED", 30_000);
  const id = first.current()!;
  // Quit immediately without waiting for the 1-second periodic save.
  await first.quit();
  expect(existsSync(recordPath(profile, id))).toBe(true);
  const record = JSON.parse(readFileSync(recordPath(profile, id), "utf8"));
  expect(record.monitors).toEqual([{ id: "monitor-1", label: "quick", command: QUIET }]);

  const requestsBefore = profile.gateway.requests.length;
  profile.answer("were running in this session before it closed", "FLUSHED_NOTED");
  const second = await profile.launch({ args: ["-r", id], env: TRACED });
  await second.session.waitForReplyAndTurnEnd("FLUSHED_NOTED", 30_000);
  const req = profile.gateway.requests[requestsBefore]!.body;
  expect(req).toContain("monitor-1");
  expect(req).toContain("quick");
  expect(req).toContain("sleep 600");
  await second.quit();
});

scenario("a monitor stopped before quit does not appear in the restart note", async (profile) => {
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
  expect(profile.gateway.requests.slice(requestsBefore).some((r) => r.body.includes("were running in this session before it closed"))).toBe(false);
  await second.quit();
});

scenario("/resume to another session and back stops the monitors and sends the restart note on return", async (profile) => {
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

  // Resume back to Alpha through /resume picker: Alpha gets its restart note.
  const requestsBefore = profile.gateway.requests.length;
  profile.answer("were running in this session before it closed", "ALPHA_RETURN_NOTED");
  expect(await shell.resume("Session Alpha")).toBe(alphaId);
  await shell.session.waitForReplyAndTurnEnd("ALPHA_RETURN_NOTED", 30_000);
  const noteReq = profile.gateway.requests.slice(requestsBefore).find((r) => r.body.includes("were running in this session before it closed"))!;
  expect(noteReq.body).toContain("monitor-1");
  expect(noteReq.body).toContain("alpha-job");
  expect(noteReq.body).toContain("sleep 600");
  await shell.quit();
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

scenario("a new conversation stops the monitors of the old one, keeps their record, and resuming back sends the note", async (profile) => {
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
  await waitFor(() => monitorTrace(profile, "event=session_changed count=1").length === 1, "the monitor to be stopped");
  await waitFor(() => !processAlive(pid), "the command to end");
  expect(existsSync(recordPath(profile, id))).toBe(true);
  expect(await shell.session.capturePane()).toContain("monitors of the earlier conversation were stopped");

  // Resuming back delivers the restart note with monitor-1, label, and command.
  const requestsBefore = profile.gateway.requests.length;
  profile.answer("were running in this session before it closed", "BACK_FROM_NEW");
  expect(await shell.resume("Watch the quiet job.")).toBe(id);
  await shell.session.waitForReplyAndTurnEnd("BACK_FROM_NEW", 30_000);
  const noteReq = profile.gateway.requests.slice(requestsBefore).find((r) => r.body.includes("were running in this session before it closed"))!;
  expect(noteReq.body).toContain("monitor-1");
  expect(noteReq.body).toContain("quiet");
  expect(noteReq.body).toContain("sleep 600");
  await shell.quit();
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

scenario("an old saved record with shell-N ids still resumes into the restart note", async (profile) => {
  const first = await profile.launch({ env: TRACED });
  await first.prompt("Seed session.", "SEEDED");
  const id = first.current()!;
  await first.quit();

  // Write a legacy record using a shell-N id and no next_id or until.
  mkdirSync(join(profile.home, ".fx", "monitors", id), { recursive: true, mode: 0o700 });
  writeFileSync(recordPath(profile, id), JSON.stringify({
    monitors: [{ id: "shell-2", label: "legacy", command: QUIET }],
  }));
  writeFileSync(join(profile.home, ".fx", "monitors", id, "shell-2.log"), "old output\n");

  profile.script("were running in this session before it closed", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "legacy" }),
    () => fakeGatewayFinalText("LEGACY_RESTARTED"),
  ]);
  const second = await profile.launch({ args: ["--resume", id], env: TRACED });
  await second.session.waitForText("LEGACY_RESTARTED", 30_000);
  const restarted = profile.gateway.requests.map((request) => request.body).find((body) => body.includes("were running in this session before it closed"))!;
  expect(restarted).toContain("legacy");
  expect(restarted).toContain("shell-2");
  expect(monitorTrace(profile, "event=restart_noted count=1")).toHaveLength(1);
  // shell-2 does not skew monitor-N numbering, so the new monitor starts at monitor-1.
  expect(monitorTrace(profile, "event=start id=monitor-1")).toHaveLength(1);
  await second.quit();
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
  await shell.session.waitForText("No monitors are running.", 10_000);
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
    monitors: [{ id: "mon-1", label: "legacy poller", command: QUIET }],
  }));
  const note = "were running in this session before it closed";
  profile.script(note, [
    () => fakeGatewayToolCall("restart", "monitor", { action: "start", command: QUIET, label: "legacy poller" }),
    () => fakeGatewayFinalText("POLLER_RESTARTED"),
  ]);
  const resumed = await profile.launch({ args: ["--resume", id], env: TRACED });
  await resumed.session.waitForReplyAndTurnEnd("POLLER_RESTARTED", 30_000);
  const request = profile.gateway.requests.find(({ body }) => body.includes(note));
  expect(request?.body).toContain("mon-1");
  expect(request?.body).toContain("legacy poller");
  expect(monitorTrace(profile, "event=start id=monitor-2")).toHaveLength(1);
  await resumed.quit();
});

// A record from an fx that named monitors after their label holds ids such as
// `1-415-867-5309-call-back`. It still resumes into the restart note, and no
// such id reaches the trace.
scenario("a saved record with label ids resumes into the restart note, and the trace holds none of them", async (profile) => {
  const first = await profile.launch({ env: TRACED });
  await first.prompt("Seed session.", "SEEDED");
  const id = first.current()!;
  await first.quit();

  mkdirSync(join(profile.home, ".fx", "monitors", id), { recursive: true, mode: 0o700 });
  writeFileSync(recordPath(profile, id), JSON.stringify({
    monitors: [
      { id: "1-415-867-5309-call-back", label: PHONE_PROMPT, every: "1d", prompt: PHONE_PROMPT },
      { id: "secret-token-sk-live", label: SECRET_COMMAND, command: QUIET },
    ],
  }));
  writeFileSync(join(profile.home, ".fx", "monitors", id, "secret-token-sk-live.log"), "old output\n");

  profile.script("were running in this session before it closed", [
    () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "again" }),
    () => fakeGatewayFinalText("LABEL_IDS_RESTARTED"),
  ]);
  const second = await profile.launch({ args: ["--resume", id], env: { FX_TRACE_SCOPES: undefined } as unknown as Record<string, string> });
  await second.session.waitForText("LABEL_IDS_RESTARTED", 30_000);
  const restarted = profile.gateway.requests.map((request) => request.body).find((body) => body.includes("were running in this session before it closed"))!;
  expect(restarted).toContain("call back about the refund");
  expect(monitorTrace(profile, "event=restart_noted count=2")).toHaveLength(1);
  // Label ids do not skew monitor-N numbering, so the new monitor starts at monitor-1.
  expect(monitorTrace(profile, "event=start id=monitor-1")).toHaveLength(1);
  await second.quit();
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

test.skipIf(!tmuxAvailable())("Ctrl+G ends the monitors, and the restarted fx tells the agent to start them again", async () => {
  // An installed copy that the fake upgrade replaces with a wrapper around the built fx.
  const installDir = realpathSync(mkdtempSync(join(tmpdir(), "fx-monitor-install-")));
  const installedFx = join(installDir, "fx");
  copyFileSync(FX_BIN, installedFx);
  chmodSync(installedFx, 0o755);
  const profile = new Profile("upgrade-ctrl-g", installedFx);
  const argvLog = join(profile.root, "upgrade-argv.log");
  const release = startUpgradeServer(profile.root, argvLog, { revision: "1111111111111111111111111111111111111111" });
  let passed = false;
  try {
    profile.settings({ update_channel: "dev", ...ON });
    profile.script("Watch the quiet job.", [
      () => fakeGatewayToolCall("m1", "monitor", { action: "start", command: QUIET, label: "quiet" }),
      () => fakeGatewayFinalText("QUIET_STARTED"),
    ]);
    profile.script("were running in this session before it closed", [() => fakeGatewayFinalText("RESTART_NOTED")]);
    const shell = await profile.launch({
      env: { ...TRACED, FX_AUTO_UPGRADE: "1", FX_TEST_UPGRADE_BASE_URL: release.baseUrl, FX_TEST_UPGRADE_CHECK_INTERVAL_MS: "200" },
    });
    await shell.session.sendText("Watch the quiet job.");
    await shell.session.waitForText("QUIET_STARTED", 30_000);
    const id = shell.current()!;
    await waitFor(() => existsSync(recordPath(profile, id)), "the monitor record");
    const oldPid = await pidOf(profile);
    await shell.session.waitForText("update ready: ctrl+g to reload", UPGRADE_TIMEOUT);
    await shell.session.sendHexBytes(["07"]);
    // The agent hears about it in the restarted fx, with no prompt typed.
    await shell.session.waitForText("RESTART_NOTED", UPGRADE_TIMEOUT);
    expect(readFileSync(argvLog, "utf8")).toContain("--upgrade-relaunch");
    // The restart killed the command: fx does not leave one running.
    expect(processAlive(oldPid)).toBe(false);
    expect(monitorTrace(profile, "event=restart_noted count=1")).toHaveLength(1);
    passed = true;
  } finally {
    release.stop();
    await profile.close(!passed);
    rmSync(installDir, { recursive: true, force: true });
  }
}, UPGRADE_TIMEOUT * 2);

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
// another cadence or another prompt asks again (`vercel-labs/fx/116`).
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
  await shell.session.waitForText("2 monitors", 30_000);
  expect(stopIdOf(toolResult(profile, "r1"))).not.toBe("");
  expect(stopIdOf(toolResult(profile, "c1"))).not.toBe("");

  // Without explicit labels the list uses IDs and shows each job separately.
  await shell.session.sendText("/monitor");
  await shell.session.waitForText("Activities 2", 30_000);
  const rows = await shell.session.capturePane();
  expect(rows).toMatch(/^  monitor-1 {2,}monitor {2,}\+1 415 867 5309.* {2,}waiting {2,}every 1d$/m);
  expect(rows).toMatch(/^  monitor-2 {2,}monitor {2,}SECRET_TOKEN=sk_live.* {2,}running {2,}\d+s$/m);
  const listed = rows.replace(/\s+/g, " ");
  await shell.session.sendKeys("Escape");
  await shell.session.waitForText("2 monitors", 30_000);

  await shell.session.sendText("Stop both.");
  await shell.session.waitForReplyAndTurnEnd("BOTH_STOPPED", 30_000);
  await shell.session.sendText("/monitor list");
  await shell.session.waitForText("No monitors are running.", 30_000);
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

scenario("/monitor opens an inline menu with list, 40-column fit, hover preview, confirmed stop, and empty state", async (profile) => {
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
  await shell.session.waitForText("2 monitors", 30_000);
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
    await shell.session.waitForText("2 monitors · main ↓", 10_000);
  }

  // 1. /monitor opens the inline menu at 100 columns without writing a transcript notice.
  await shell.session.sendText("/monitor");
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
  expect(preview).not.toContain("enter open");
  await shell.session.sendKeys("Enter");
  await shell.session.sendKeys("DC");
  await shell.session.waitForText("press delete again to stop this monitor", 10_000);
  expect(processAlive(pid)).toBe(true);
  await shell.session.sendKeys("DC");
  await shell.session.waitForText("Monitor monitor-1 stopped.", 30_000);
  await shell.session.waitForText("Activities 1", 30_000);
  await waitFor(() => !processAlive(pid), "monitor-1 process to exit after menu stop", 30_000);
  const afterStopPane = await shell.session.capturePane();
  const menuLinesAfterStop = afterStopPane.slice(afterStopPane.indexOf("Activities 1"));
  expect(menuLinesAfterStop).not.toContain("fx main CI");
  expect(menuLinesAfterStop).toMatch(/^  daily check {2,}monitor {2,}Review open PRs.* {2,}waiting {2,}every 1d$/m);
  expect(afterStopPane).toMatch(/^─ monitor-2 ─+\n  kind: reminder\n  status: next in \d+s$/m);

  // Esc closes the menu, typed /monitor stop monitor-2 still works, and /monitor list shows the empty state.
  await shell.session.sendKeys("Escape");
  await shell.session.waitForText("1 monitor", 30_000);
  await shell.session.sendText("/monitor stop monitor-2");
  await shell.session.waitForText("Monitor monitor-2 stopped.", 30_000);
  await shell.session.sendText("/monitor list");
  await shell.session.waitForText("No monitors are running.", 30_000);
  const emptyPane = await shell.session.capturePane();
  expect(emptyPane).toContain("[Monitors]");
  expect(emptyPane).toContain("No monitors are running.");
  expect(emptyPane.slice(emptyPane.indexOf("Activities 0"))).not.toMatch(/^  .+ {2,}monitor {2,}/m);
  expect(emptyPane).not.toContain("monitor: No monitors are running.");
  await shell.session.sendKeys("Escape");
  await shell.quit();
});

scenario("/monitor menu refreshes event counts in the preview while the list shows elapsed time", async (profile) => {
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

scenario("quit and resume keeps scheduled command and reminder details in the restart note", async (profile) => {
  profile.script("Start schedule and reminder.", [
    () => fakeGatewayToolCall("s1", "monitor", { action: "start", every: "5m", command: "echo ping", label: "ping" }),
    () => fakeGatewayToolCall("s2", "monitor", { action: "start", every: "1d", prompt: "Daily review", label: "review" }),
    () => fakeGatewayFinalText("BOTH_LIVE"),
  ]);
  profile.answer("were running in this session before it closed", "RESUMED_SCHED");
  const first = await profile.launch({ env: TRACED });
  await first.session.sendText("Start schedule and reminder.");
  await first.session.waitForReplyAndTurnEnd("BOTH_LIVE", 30_000);
  const id = first.current()!;
  await first.quit();
  const savedJson = readFileSync(recordPath(profile, id), "utf8");
  expect(savedJson).toContain('"every": "5m"');
  expect(savedJson).toContain('"every": "1d"');
  expect(savedJson).toContain('"prompt": "Daily review"');
  expect(savedJson).toContain('"next_run_ms":');

  const requestsBefore = profile.gateway.requests.length;
  const second = await profile.launch({ args: ["-r", id], env: TRACED });
  await second.session.waitForReplyAndTurnEnd("RESUMED_SCHED", 30_000);
  const resumedBody = profile.gateway.requests.slice(requestsBefore).map((r) => r.body).join("\n");
  expect(resumedBody).toContain("5m");
  expect(resumedBody).toContain("1d");
  expect(resumedBody).toContain("Daily review");
  expect(resumedBody).toContain("next_run_ms");
  await second.quit();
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
  await shell.session.waitForText("1 monitor", 30_000);

  await shell.session.sendText(`/permissions remember deny monitor ${JSON.stringify(args)}`);
  await shell.session.waitForText("Remember deny for this saved session", 30_000);
  await shell.session.sendKeys("Enter");
  await shell.session.waitForReplyAndTurnEnd("SAW_REMINDER_DENIED", 30_000);

  const deniedReqs = monitorRequests(profile).filter((b) => b.includes("monitor ended: permission rule now denies this monitor"));
  expect(deniedReqs).toHaveLength(1);
  const countAtStop = monitorRequests(profile).length;
  await shell.session.sendText("/monitor");
  await shell.session.waitForText("No monitors are running.", 30_000);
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
    await shell.session.waitForText("1 monitor", 30_000);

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
