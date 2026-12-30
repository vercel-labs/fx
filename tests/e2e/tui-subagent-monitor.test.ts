// A subagent runs monitors as main does. The first part runs the scenarios of
// `tui-monitor.test.ts` again from a subagent's screen (`monitor-seat.ts`), so
// each step a person takes on main's screen is checked to do the same there.
// The second part is what only a subagent has: a parent that hears of it,
// stops it, closes it, and limits it.
import { expect, test } from "bun:test";
import { existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { runFx } from "../evals/eval-helpers";
import { showSubagent, userMessages } from "./monitor-seat";
import { SeededRng } from "./net-sandbox/prng";
import { pidWrittenTo, processAlive } from "./process-alive";
import { waitForCondition } from "./fixtures/shared-helpers";
import { Profile, type Shell } from "./shell-sessions";
import { fakeGatewayFinalText, fakeGatewayToolCall, tmuxAvailable } from "./tmux-helpers";

if (process.env.FX_MONITOR_OWN_ONLY !== "1") {
  process.env.FX_MONITOR_SEAT = "subagent";
  await import("./tui-monitor.test.ts");
}

const TIMEOUT = 120_000;
const LIMIT_TEXT = "monitor limit reached: 256 monitors run across all agents. One must stop first.";

type Reply = () => Response;
/// Main's turn for each prompt as a list of replies, and each subagent's by its task.
type Script = { main: Record<string, Reply[]>; subagents: Record<string, Reply[]> };
type Report = { agent: string; work_id: string; outcome: string; output: string; next?: string };
type Message = { role?: string; content?: unknown };

const copied = (lists: Record<string, Reply[]>) => Object.fromEntries(Object.entries(lists).map(([key, list]) => [key, [...list]]));

/// One fx whose main and subagents answer by script. A request past its script
/// is answered with its agent's name and how many requests that agent made.
class Tree {
  readonly profile: Profile;
  readonly requests: Record<string, string[]> = {};

  constructor(label: string, script: Script, settings: object = {}) {
    const main = copied(script.main);
    const subagents = copied(script.subagents);
    this.profile = new Profile(label);
    this.profile.settings({ experimental: { monitor: true }, ...settings });
    let who = "main";
    let body = "";
    this.profile.route((text) => {
      if ((JSON.parse(text).tools ?? []).length === 0) return false;
      const users = userMessages(text).join("\n");
      const mains = Object.keys(main).some((prompt) => users.includes(prompt));
      who = mains ? "main" : Object.keys(subagents).find((task) => users.includes(task)) ?? "main";
      body = text;
      (this.requests[who] ??= []).push(text);
      return true;
    }, () => {
      const lists = who === "main" ? main : { [who]: subagents[who]! };
      const prompt = Object.keys(lists).sort((a, b) => body.lastIndexOf(b) - body.lastIndexOf(a))[0]!;
      return lists[prompt]!.shift()?.() ?? fakeGatewayFinalText(`${who}_SAID_${this.requests[who]!.length}`);
    });
  }

  count(who: string): number {
    return this.requests[who]?.length ?? 0;
  }

  last(who: string): string {
    return this.requests[who]!.at(-1)!;
  }

  /// The reports main got from its subagents, oldest first.
  reports(): Report[] {
    const seen = new Map<string, Report>();
    for (const body of this.requests.main ?? []) {
      for (const message of (JSON.parse(body).prompt ?? []) as Message[]) {
        for (const part of Array.isArray(message.content) ? message.content : []) {
          for (const match of String(part.text ?? "").matchAll(/^Subagent report [^\n]*\n(\{.*\})$/gm)) {
            const report = JSON.parse(match[1]!) as Report;
            seen.set(report.work_id, report);
          }
        }
      }
    }
    return [...seen.values()];
  }

  trace(what: string): string[] {
    if (!existsSync(this.profile.wiring)) return [];
    return readFileSync(this.profile.wiring, "utf8").split("\n").filter((line) => line.includes(what));
  }

  records(): string[] {
    const folder = join(this.profile.home, ".fx", "monitors");
    return existsSync(folder) ? readdirSync(folder) : [];
  }

  pid(name: string, stale?: number): Promise<number> {
    return pidWrittenTo(join(this.profile.workspace, `${name}.pid`), { stale });
  }

  touch(file: string) {
    writeFileSync(join(this.profile.workspace, file), "");
  }
}

async function until(done: () => boolean, what: string, ms = 30_000) {
  if (!(await waitForCondition(done, ms, 25))) throw new Error(`timed out waiting for ${what}`);
}

/// Main's call that gives subagent `agent` the task `message`.
const ask = (agent: string, message: string, profile?: string): Reply =>
  () => fakeGatewayToolCall(`ask_${agent}_${message.replace(/\W+/g, "_")}`, "subagent", { request: { action: "message", agent, message, ...(profile ? { profile } : {}) } });
const end = (action: "stop" | "close"): Reply => () => fakeGatewayToolCall(`end_${action}`, "subagent", { request: { action, agent: "watcher" } });
const says = (text: string): Reply => () => fakeGatewayFinalText(text);
const watch = (id: string, input: object): Reply => () => fakeGatewayToolCall(id, "toolbox", { run: "monitor", arguments: { action: "start", ...input } });
/// A command that prints `<name>-line-N` once the file `<name>-N` is there, in
/// order, and ends once `<name>-end` is.
const stepper = (name: string) =>
  `echo $$ > ${name}.pid; n=1; while :; do if [ -e ${name}-$n ]; then echo ${name}-line-$n; n=$((n+1)); elif [ -e ${name}-end ]; then echo ${name}-over; exit 0; fi; sleep 0.05; done`;

type Options = { settings?: object; env?: Record<string, string>; before?: (run: Tree) => void; ms?: number };

function tree(name: string, script: Script, body: (run: Tree, shell: Shell, env: Record<string, string>) => Promise<void>, options: Options = {}) {
  test.skipIf(!tmuxAvailable())(name, async () => {
    const run = new Tree(name.replace(/[^A-Za-z0-9]+/g, "-").slice(0, 32), script, options.settings);
    let passed = false;
    try {
      options.before?.(run);
      const env = { FX_TRACE_SCOPES: "wiring,monitor,mailbox,host", FX_TEST_MONITOR_GAP_MS: "100", ...options.env };
      const shell = await run.profile.launch({ env });
      await body(run, shell, env);
      expect(shell.stderrText()).toBe("");
      passed = true;
    } finally {
      await run.profile.close(!passed);
    }
  }, options.ms ?? TIMEOUT);
}

const WATCHING: Script = {
  main: { TREE_MAIN: [ask("watcher", "WATCH_TASK"), says("MAIN_ASKED"), says("MAIN_HEARD_START")] },
  subagents: { WATCH_TASK: [watch("w1", { command: stepper("a"), label: "steps" }), says("WATCH_ON")] },
};

async function startWatching(run: Tree, shell: Shell): Promise<number> {
  await shell.session.sendText("TREE_MAIN");
  await shell.session.waitForReplyAndTurnEnd("MAIN_HEARD_START", 30_000);
  return run.pid("a");
}

tree("a subagent's monitor wakes only the subagent, and main hears once, when the last one ends", WATCHING, async (run, shell) => {
  await startWatching(run, shell);
  // The first report does not tell main to close a subagent that still
  // watches, and the subagent was told when its parent hears.
  expect(run.reports().map((report) => [report.outcome, report.output, report.next])).toEqual([["completed", "WATCH_ON", undefined]]);
  expect(run.last("WATCH_TASK")).toContain("Your parent hears when your last monitor ends.");
  const main = run.count("main");
  for (const n of [1, 2, 3]) {
    const asked = run.count("WATCH_TASK");
    run.touch(`a-${n}`);
    await until(() => run.count("WATCH_TASK") > asked, `event ${n} to wake the subagent`);
    expect(run.last("WATCH_TASK")).toContain(`a-line-${n}`);
    await until(() => run.trace("child_turn_saved").length === n + 1, `the turn of event ${n} to be saved`);
  }
  expect(run.count("main")).toBe(main);
  run.touch("a-end");
  await until(() => run.reports().length === 2, "the report of the last monitor's end");
  expect(run.reports()[1]!.next).toContain("watcher is idle now");
  await shell.quit();
  expect(run.count("main")).toBe(main + 1);
});

tree("a failed turn that an event started reaches main while the subagent still watches", {
  main: WATCHING.main,
  subagents: { WATCH_TASK: [...WATCHING.subagents.WATCH_TASK!, () => new Response(JSON.stringify({ error: { message: "key refused", type: "authentication_error" } }), { status: 401 })] },
}, async (run, shell) => {
  const pid = await startWatching(run, shell);
  run.touch("a-1");
  await until(() => run.reports().length === 2, "the failure's report");
  expect(run.reports()[1]!.outcome).toBe("failed");
  expect(processAlive(pid)).toBe(true);
  await shell.quit();
  expect(processAlive(pid)).toBe(false);
});

const HOLD = () => fakeGatewayToolCall("hold", "shell", { action: "run", command: "touch held; while [ ! -e release ]; do sleep 0.05; done" });

tree("the last monitor's end that joins a turn typed on the subagent's screen still reaches main", {
  main: WATCHING.main,
  subagents: { WATCH_TASK: [...WATCHING.subagents.WATCH_TASK!, HOLD, says("TYPED_AND_ENDED")] },
}, async (run, shell) => {
  await startWatching(run, shell);
  await showSubagent(shell.session);
  await shell.session.sendText("How is it going?");
  await until(() => existsSync(join(run.profile.workspace, "held")), "the typed turn to run its command");
  run.touch("a-end");
  await until(() => run.trace("event=stop id=mon-1").length === 1, "the monitor to end");
  run.touch("release");
  await until(() => run.reports().length === 2, "main to hear of the end");
  expect(run.reports()[1]!.output).toContain("TYPED_AND_ENDED");
  await shell.quit();
});

tree("a nested subagent's report that joins an event's turn goes on to main while the subagent watches", {
  main: WATCHING.main,
  subagents: { WATCH_TASK: [...WATCHING.subagents.WATCH_TASK!, ask("helper", "HELP_JOB"), HOLD, says("HELPER_SAID_SO")], HELP_JOB: [says("HELPED")] },
}, async (run, shell) => {
  await startWatching(run, shell);
  run.touch("a-1");
  await until(() => existsSync(join(run.profile.workspace, "held")), "the event's turn to run its command");
  await until(() => run.trace("event=child_delivery_posted").length === 2, "the helper's report to reach the subagent");
  run.touch("release");
  await until(() => run.reports().length === 2, "main to hear of the helper's work");
  expect(run.reports()[1]!.output).toContain("HELPER_SAID_SO");
  await shell.quit();
});

for (const action of ["stop", "close"] as const) {
  tree(`main's ${action} of a subagent ends its monitors, their commands, and their record, and no event wakes it`, {
    main: { ...WATCHING.main, TREE_END: [end(action), says("MAIN_ENDED")] },
    subagents: WATCHING.subagents,
  }, async (run, shell) => {
    const pid = await startWatching(run, shell);
    await until(() => run.records().some((name) => name.endsWith(".approvals.json")), "the subagent's record");
    const asked = run.count("WATCH_TASK");
    await shell.session.sendText("TREE_END");
    await shell.session.waitForReplyAndTurnEnd("MAIN_ENDED", 30_000);
    await until(() => !processAlive(pid), "the monitor's command to end");
    await until(() => !run.records().some((name) => name.endsWith(".json")), "its record to go");
    if (action === "stop") {
      await showSubagent(shell.session);
      await shell.session.waitForText("Monitor mon-1 stopped.", 15_000);
      await shell.session.sendText("/monitor");
      await shell.session.waitForText("No monitors are running.", 15_000);
      await shell.session.sendKeys("Escape");
    }
    await shell.quit();
    expect(run.count("WATCH_TASK")).toBe(asked);
    expect(run.reports()).toHaveLength(1);
  });
}

tree("--resume of main starts a subagent's monitors again without its screen, and an event wakes the subagent", WATCHING, async (run, first, env) => {
  const pid = await startWatching(run, first);
  const id = first.current()!;
  await first.quit();
  expect(processAlive(pid)).toBe(false);
  const main = run.count("main");
  const second = await run.profile.launch({ args: ["-r", id], env });
  const again = await run.pid("a", pid);
  await until(() => run.trace("event=restored id=mon-1 kind=stream").length === 1, "the monitor to be restored");
  const asked = run.count("WATCH_TASK");
  run.touch("a-1");
  await until(() => run.count("WATCH_TASK") === asked + 1, "the event to wake the subagent");
  expect(run.count("main")).toBe(main);
  await showSubagent(second.session);
  await second.session.waitForText("restored 1 saved monitor", 15_000);
  run.touch("a-end");
  await until(() => run.count("main") === main + 1, "main to hear of the end after the restart");
  await until(() => !processAlive(again), "the command to end");
  await second.quit();
});

tree("main's /new stops a subagent's monitors and keeps their record, and /resume starts them again", WATCHING, async (run, shell) => {
  const pid = await startWatching(run, shell);
  await until(() => run.records().some((name) => name.endsWith(".approvals.json")), "the subagent's record");
  await shell.session.sendText("/new");
  await until(() => !processAlive(pid), "the monitor's command to end");
  expect(run.records().some((name) => name.endsWith(".approvals.json"))).toBe(true);
  await shell.session.waitForStableComposer(15_000);
  await shell.session.sendText("/resume");
  await shell.session.waitForPane((pane) => pane.includes("Sessions") && pane.includes("TREE_MAIN"), 30_000);
  await shell.session.sendKeys("Enter");
  const again = await run.pid("a", pid);
  const asked = run.count("WATCH_TASK");
  run.touch("a-1");
  await until(() => run.count("WATCH_TASK") === asked + 1, "the event to wake the subagent");
  await shell.quit();
  expect(processAlive(again)).toBe(false);
});

for (const [title, tools, runs] of [["leaves monitor out", ["read_file", "shell"], false], ["names monitor", ["monitor"], true]] as const) {
  tree(`a repository's profile that ${title} ${runs ? "gives its subagent the tool" : "keeps its subagent from starting one"}`, {
    main: { TREE_MAIN: [ask("watcher", "WATCH_TASK", "limited"), says("MAIN_ASKED"), says("MAIN_HEARD_START")] },
    subagents: WATCHING.subagents,
  }, async (run, shell) => {
    await shell.session.sendText("TREE_MAIN");
    await shell.session.waitForReplyAndTurnEnd("MAIN_HEARD_START", 30_000);
    expect(run.requests.WATCH_TASK![0]!.includes("- monitor: Watch CI")).toBe(runs);
    expect(existsSync(join(run.profile.workspace, "a.pid"))).toBe(runs);
    expect(run.trace("event=start id=mon-1")).toHaveLength(runs ? 1 : 0);
    await shell.quit();
  }, {
    before: (run) => {
      const folder = join(run.profile.workspace, ".fx", "agents", "limited");
      mkdirSync(folder, { recursive: true });
      writeFileSync(join(folder, "profile.json"), JSON.stringify({ description: "A limited helper.", tools }));
    },
  });
}

tree("a deny remembered on main's screen stops a subagent's running schedule at its next check", {
  main: WATCHING.main,
  subagents: { WATCH_TASK: [watch("w1", { every: "1m", command: "echo tick_ok", label: "ticker" }), says("WATCH_ON")] },
}, async (run, shell) => {
  await shell.session.sendText("TREE_MAIN");
  await shell.session.waitForReplyAndTurnEnd("MAIN_HEARD_START", 30_000);
  await shell.session.sendText('/permissions remember deny shell {"action":"run","command":"echo tick_ok"}');
  await shell.session.waitForText("Remember deny for this saved session", 30_000);
  await shell.session.sendKeys("Enter");
  await until(() => run.last("WATCH_TASK").includes("permission rule now denies this monitor"), "the subagent to hear why its schedule stopped");
  await shell.quit();
}, { env: { FX_PERMISSION_MODE: "auto", FX_TEST_MONITOR_EVERY_MS: "1500" } });

tree("two subagents each have their own mon-1, and an event reaches only its own", {
  main: { TREE_MAIN: [ask("one", "TASK_ONE"), ask("two", "TASK_TWO"), says("MAIN_ASKED")] },
  subagents: {
    TASK_ONE: [watch("w1", { command: stepper("a") }), says("ONE_ON")],
    TASK_TWO: [watch("w2", { command: stepper("b") }), says("TWO_ON")],
  },
}, async (run, shell) => {
  await shell.session.sendText("TREE_MAIN");
  await until(() => run.reports().length === 2, "both subagents to report");
  expect(run.trace("event=start id=mon-1")).toHaveLength(2);
  const one = run.count("TASK_ONE");
  const two = run.count("TASK_TWO");
  run.touch("b-1");
  await until(() => run.count("TASK_TWO") === two + 1, "two to hear its event");
  expect(run.last("TASK_TWO")).toContain("b-line-1");
  expect(run.count("TASK_ONE")).toBe(one);
  // Each has a log of its own, in its own session's folder.
  const file = /output_file\\":\\"([^"\\]+mon-1\.log)/.exec(run.last("TASK_TWO"))![1]!;
  expect(readFileSync(file, "utf8")).toBe("b-line-1\n");
  run.touch("a-1");
  await until(() => run.count("TASK_ONE") === one + 1, "one to hear its event");
  expect(readFileSync(/output_file\\":\\"([^"\\]+mon-1\.log)/.exec(run.last("TASK_ONE"))![1]!, "utf8")).toBe("a-line-1\n");
  await shell.quit();
});

const crowd = Array.from({ length: 16 }, (_, index) => `CROWD_${String(index).padStart(2, "0")}_TASK`);
tree("past 256 monitors in one fx a start says so and runs nothing, and one that stops makes room", {
  main: { TREE_MAIN: [...crowd.map((task, index) => ask(`crowd${index}`, task)), ask("late", "LATE_TASK"), says("MAIN_ASKED")] },
  subagents: {
    ...Object.fromEntries(crowd.map((task) => [task, [...Array.from({ length: 16 }, (_, index) => watch(`${task}_${index}`, { every: "30d", prompt: `remind ${index}` })), says("CROWDED")]])),
    LATE_TASK: [says("LATE_READY"), watch("late1", { command: "echo $$ > late.pid; sleep 60" }), says("LATE_REFUSED"), watch("late2", { every: "30d", prompt: "late" }), says("LATE_ON")],
  },
}, async (run, shell) => {
  await shell.session.sendText("TREE_MAIN");
  await until(() => run.reports().length === 17, "every subagent to report", 90_000);
  expect(run.trace("event=start kind=reminder")).toHaveLength(256);
  await showSubagent(shell.session, "late");
  await shell.session.sendText("LATE_TASK again");
  await shell.session.waitForReplyAndTurnEnd("LATE_REFUSED", 30_000);
  expect(run.last("LATE_TASK")).toContain(LIMIT_TEXT);
  expect(existsSync(join(run.profile.workspace, "late.pid"))).toBe(false);
  await showSubagent(shell.session, "crowd0");
  await shell.session.sendText("/monitor stop mon-1");
  await shell.session.waitForText("Monitor mon-1 stopped.", 15_000);
  await showSubagent(shell.session, "late");
  await shell.session.sendText("LATE_TASK once more");
  await shell.session.waitForReplyAndTurnEnd("LATE_ON", 30_000);
  expect(run.trace("event=start kind=reminder")).toHaveLength(257);
  await shell.quit();
}, { ms: 180_000 });

test("a subagent of fx ask has no monitors, as fx ask has none", async () => {
  const run = new Tree("ask-tree", { main: { TREE_MAIN: [ask("watcher", "WATCH_TASK"), says("MAIN_ASKED")] }, subagents: WATCHING.subagents });
  try {
    const env = Object.fromEntries(Object.entries(run.profile.env("")).filter(([name]) => !name.startsWith("FX_RECORD")));
    await runFx(["ask", "TREE_MAIN"], { cwd: run.profile.workspace, env });
    expect(run.last("WATCH_TASK")).toContain("only the terminal UI runs monitors");
    expect(existsSync(join(run.profile.workspace, "a.pid"))).toBe(false);
  } finally {
    await run.profile.close(false);
  }
}, TIMEOUT);

/// The user messages of the turn that `body` is a request of: those after the
/// last answer that called no tool.
function turnMessages(body: string): string[] {
  const prompt = JSON.parse(body).prompt as Message[];
  const answer = prompt.findLastIndex((message) => message.role === "assistant" && !JSON.stringify(message.content).includes('"tool-call"'));
  return prompt.slice(answer + 1).filter((message) => message.role === "user").map((message) => JSON.stringify(message.content));
}

const ENDED = "monitor ended: the command exited";

// Fuzz from outside: 20 random orders, with fixed seeds, of what can happen to
// a subagent that watches. After each, the rules of
// `tests/tla/subagent/MonitorWake.tla` hold: main never hears of an ordinary
// event, hears of every task and of the last end, and a stop, a close, and a
// quit leave no command.
const SEEDS = (process.env.FX_MONITOR_FUZZ_SEEDS ?? Array.from({ length: 20 }, (_, index) => index + 1).join(",")).split(",").map(Number);
for (const seed of SEEDS) {
  tree(`outside fuzz seed ${seed}: any order of events, messages, stops, and ends keeps the rules`, {
    main: {
      ...WATCHING.main,
      ...Object.fromEntries(Array.from({ length: 9 }, (_, index) => [`TREE_MORE_${index}`, [ask("watcher", `WATCH_TASK more ${index};`), says(`MAIN_MORE_${index}`)]])),
      TREE_STOP: [end("stop"), says("MAIN_STOPPED")],
      TREE_CLOSE: [end("close"), says("MAIN_CLOSED")],
    },
    subagents: { WATCH_TASK: [watch("w1", { command: stepper("a"), label: "a" }), watch("w2", { command: stepper("b"), label: "b" }), says("WATCH_ON")] },
  }, async (run, shell) => {
    const rng = new SeededRng(seed);
    const pick = <T>(choices: readonly T[]): T => choices[rng.int(0, choices.length - 1)]!;
    const pids = [await startWatching(run, shell), await run.pid("b")];
    const lines = { a: 0, b: 0 };
    const over = new Set<string>();
    let asks = 1;
    const steps: string[] = [];
    for (let step = 4 + rng.int(0, 4); step > 0; step -= 1) {
      const name = pick(["a", "b"] as const);
      const kind = pick(["line", "line", "line", "message", "settle", "end"] as const);
      steps.push(`${kind} ${name}`);
      if (kind === "line" && !over.has(name)) run.touch(`${name}-${(lines[name] += 1)}`);
      if (kind === "end") {
        over.add(name);
        run.touch(`${name}-end`);
      }
      if (kind === "message") {
        await shell.session.sendText(`TREE_MORE_${asks}`);
        await shell.session.waitForText(`MAIN_MORE_${asks}`, 30_000);
        asks += 1;
      }
      if (kind === "settle" && lines[name] > 0) await until(() => run.last("WATCH_TASK").includes(`${name}-line-${lines[name]}`), `the last line of ${name}`);
    }
    const last = pick(["ends", "stop", "close", "quit"] as const);
    const story = `seed ${seed}: ${steps.join(", ")}, ${last}`;
    if (last === "ends") {
      run.touch("a-end");
      run.touch("b-end");
      await until(() => run.last("WATCH_TASK").split(ENDED).length === 3, `${story}: the subagent to hear both ends`);
      await until(() => run.reports().at(-1)!.output === `WATCH_TASK_SAID_${run.count("WATCH_TASK")}`, `${story}: main to hear of the last end`);
    } else if (last !== "quit") {
      await shell.session.sendText(last === "stop" ? "TREE_STOP" : "TREE_CLOSE");
      await shell.session.waitForText(last === "stop" ? "MAIN_STOPPED" : "MAIN_CLOSED", 30_000);
      await until(() => !run.records().some((name) => name.endsWith(".json")), `${story}: the record to go`);
    }
    await shell.quit();
    expect([story, ...pids.map(processAlive)]).toEqual([story, false, false]);
    const told: string[] = [];
    for (const report of run.reports()) {
      const at = /^WATCH_TASK_SAID_(\d+)$/.exec(report.output)?.[1];
      if (at === undefined || report.outcome !== "completed") continue;
      const body = run.requests.WATCH_TASK![Number(at) - 1]!;
      const turn = turnMessages(body);
      told.push(...turn);
      const ended = body.split(ENDED).length === 3;
      expect([story, report.output, ended || turn.some((text) => text.includes("WATCH_TASK"))]).toEqual([story, report.output, true]);
    }
    if (last === "ends") for (let ask = 1; ask < asks; ask += 1) expect([story, ask, told.some((text) => text.includes(`more ${ask};`))]).toEqual([story, ask, true]);
  });
}
