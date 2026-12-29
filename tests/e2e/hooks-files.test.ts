// What a hook file does, and what the user then sees, in a real `fx ask` turn.
// Each test proves one row of area C of the hooks behavior list, with its ID in the name.
import { afterEach, describe, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, readFileSync, realpathSync, rmSync, symlinkSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { runFx } from "../evals/eval-helpers";
import { expectHookRan, HOOK_TIMEOUT, HookWorld, type AskTurn } from "./hook-harness";
import { buildChannel, FAKE_GATEWAY_MODEL, fakeGatewayFinalText, fakeShellRun, startFakeGateway, type FakeGatewayResponse } from "./tmux-helpers";

const worlds: HookWorld[] = [];

function makeWorld(settings: Record<string, unknown> = { experimental: { hooks: true } }): HookWorld {
  const world = new HookWorld(settings);
  worlds.push(world);
  return world;
}

afterEach(() => {
  for (const world of worlds.splice(0)) world.cleanup();
});

type Turn = Pick<AskTurn, "code" | "stdout" | "stderr" | "json" | "messages" | "bodies">;

function parseJson(stdout: string): AskTurn["json"] {
  try {
    return JSON.parse(stdout.trim());
  } catch {
    return null;
  }
}

function visibleText(turn: Turn): string {
  const fields = [turn.stderr, ...turn.messages];
  for (const value of Object.values(turn.json ?? {})) if (typeof value === "string") fields.push(value);
  fields.push(turn.stdout);
  return fields.join("\n");
}

function toolTurn(marker: string): FakeGatewayResponse[] {
  return [fakeShellRun("call_1", `touch '${marker}'`), fakeGatewayFinalText("done")];
}

async function askIn(world: HookWorld, cwd: string, responses: FakeGatewayResponse[]): Promise<Turn> {
  const gateway = startFakeGateway(responses);
  try {
    const result = await runFx(["ask", "--json", "--yolo", "Make the file."], {
      cwd,
      env: world.gatewayEnv(gateway),
      timeoutMs: HOOK_TIMEOUT,
    });
    const json = parseJson(result.stdout);
    return {
      code: result.code,
      stdout: result.stdout,
      stderr: result.stderr,
      json,
      messages: (json?.notices ?? []).map((notice) => notice.text),
      bodies: gateway.requests.map((request) => request.body),
    };
  } finally {
    gateway.stop();
  }
}

async function fxIn(world: HookWorld, cwd: string, args: string[]) {
  return runFx(args, {
    cwd,
    env: { HOME: world.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" },
    timeoutMs: HOOK_TIMEOUT,
  });
}

const STOP_LAST_LINE = "Fix the file, or turn hooks off: fx config unset experimental.hooks";

function occurrences(text: string, needle: string): number {
  return needle.length === 0 ? 0 : text.split(needle).length - 1;
}

function stopMessageText(turn: Turn): string {
  const candidates = [turn.stderr];
  for (const value of Object.values(turn.json ?? {})) if (typeof value === "string") candidates.push(value);
  candidates.push(turn.stdout);
  for (const candidate of candidates) if (candidate.includes("fx cannot read ")) return candidate;
  return visibleText(turn);
}

function expectStopMessage(turn: Turn, expectedFirstLine: string, why: string): string {
  expect(turn.code, `${why}: hooks v2 stops fx ask with exit 1 before any model request; today's fx does not stop`).toBe(1);
  expect(turn.bodies.length, `${why}: hooks v2 makes no model request before stopping`).toBe(0);
  const text = stopMessageText(turn);
  expect(
    occurrences(text, expectedFirstLine),
    `${why}: hooks v2 prints the exact line ${JSON.stringify(expectedFirstLine)} once`,
  ).toBe(1);
  expect(
    occurrences(text, STOP_LAST_LINE),
    `${why}: hooks v2 prints the exact Fix line once`,
  ).toBe(1);
  const lines = text.trimEnd().split("\n");
  expect(
    lines[lines.length - 1],
    `${why}: hooks v2 ends the stop message with the exact Fix line`,
  ).toBe(STOP_LAST_LINE);
  return text;
}

function expectMessageOnce(turn: Turn, expected: string, why: string): void {
  expect(
    occurrences(turn.messages.join("\n"), expected),
    `${why}: hooks v2 prints the exact message ${JSON.stringify(expected)} once`,
  ).toBe(1);
}

function ownHooksEntry(world: HookWorld, id: string, script: string) {
  writeFileSync(world.ownFile, JSON.stringify({ hooks: { PreToolUse: [{ id, tool: "shell", command: script }] } }, null, 2));
}

function editOwnFile(world: HookWorld, edit: (file: { hooks: Record<string, unknown[]> }) => void): void {
  const file = JSON.parse(readFileSync(world.ownFile, "utf8")) as { hooks: Record<string, unknown[]> };
  edit(file);
  writeFileSync(world.ownFile, JSON.stringify(file, null, 2));
}

function makeProject(world: HookWorld, name: string): string {
  const dir = join(world.top, name);
  mkdirSync(join(dir, ".fx"), { recursive: true });
  return realpathSync(dir);
}

const INVALID_JSON_ON_LINE_5 = [
  "{",
  '  "hooks": {',
  '    "PreToolUse": [',
  '      { "id": "a", "tool": "shell", "command": "true" },',
  '      { "id": "b" "tool": "shell", "command": "true" }',
  "    ]",
  "  }",
  "}",
  "",
].join("\n");

function writeGuardScript(path: string, marker: string): void {
  writeFileSync(path, `#!/bin/sh\ntouch '${marker}'\n`);
  chmodSync(path, 0o755);
}

async function trustOwnHooksOutsideProject(world: HookWorld): Promise<void> {
  const folder = makeProject(world, "trust-folder");
  const trusted = await fxIn(world, folder, ["hook", "trust"]);
  expect(trusted.code, `fx hook trust outside the project failed: ${trusted.stderr}`).toBe(0);
}

describe("[dev-experiment:hooks] the hook file", () => {
  test("[C00] control: with hooks on and no hook file, the tool runs", async () => {
    const world = makeWorld();
    const turn = await world.ask("Make the file.", toolTurn(world.toolRan));
    expect(turn.code, turn.stderr).toBe(0);
    expect(existsSync(world.toolRan), "the control turn runs the shell tool").toBe(true);
    expect(turn.messages).toEqual([]);
  }, HOOK_TIMEOUT);

  test("[C01] with hooks off no hook runs and no message shows, and the same files with hooks on run the hook", async () => {
    const world = makeWorld({});
    const script = world.script("guard");
    ownHooksEntry(world, "guard", script);

    const off = await world.ask("Make the file.", toolTurn(world.toolRan));
    expect(off.code, off.stderr).toBe(0);
    expect(existsSync(world.toolRan), "with hooks off the control tool turn still runs").toBe(true);
    expect(world.runsOf("guard").length, "with hooks off fx must not start the hook (hooks v2 rule 16)").toBe(0);
    expect(off.messages, "with hooks off fx must not read the hook file or show a message").toEqual([]);

    writeFileSync(join(world.home, ".fx", "settings.json"), JSON.stringify({ experimental: { hooks: true } }));
    await world.trust();
    const marker = join(world.workspace, "tool-ran-on");
    const on = await world.ask("Make the file.", toolTurn(marker));
    expectHookRan(world, "guard");
    expect(on.code, on.stderr).toBe(0);
    expect(existsSync(marker), "with hooks on the same hook file lets the tool run").toBe(true);
  }, HOOK_TIMEOUT);

  test("[C02] an own hook file that is not valid JSON stops fx ask with exit 1 before any model request", async () => {
    const world = makeWorld();
    world.writeOwn(INVALID_JSON_ON_LINE_5);
    const turn = await world.ask("Make the file.", toolTurn(world.toolRan));
    expectStopMessage(
      turn,
      "fx cannot read ~/.fx/hooks.json: line 5 is not valid JSON.",
      "C02",
    );
    expect(existsSync(world.toolRan), "C02: the tool must not run").toBe(false);
  }, HOOK_TIMEOUT);

  test("[C03] a repeated key in the own hook file stops fx ask and names the key", async () => {
    const world = makeWorld();
    world.writeOwn([
      "{",
      '  "hooks": {',
      '    "PreToolUse": [',
      '      { "id": "a", "id": "b", "tool": "shell", "command": "true" }',
      "    ]",
      "  }",
      "}",
      "",
    ].join("\n"));
    const turn = await world.ask("Make the file.", toolTurn(world.toolRan));
    expectStopMessage(
      turn,
      'fx cannot read ~/.fx/hooks.json: line 4 has "id" twice.',
      "C03",
    );
    expect(existsSync(world.toolRan), "C03: the tool must not run").toBe(false);
  }, HOOK_TIMEOUT);

  test("[C04] an own hook file that cannot be opened or is over 1 MiB stops fx ask with exit 1 before any model request", async () => {
    // Some machines let a process read a file with no read bits, also without root.
    const probe = join(makeWorld().home, "no-read-bits");
    writeFileSync(probe, "x");
    chmodSync(probe, 0o000);
    let readsAnything = true;
    try {
      readFileSync(probe);
    } catch {
      readsAnything = false;
    }
    const cases: Array<{ name: string; prepare: (world: HookWorld) => void; expected: string }> = [
      {
        name: "a folder at the hook file path",
        prepare: (world) => mkdirSync(world.ownFile, { recursive: true }),
        expected: "fx cannot read ~/.fx/hooks.json: it is a folder.",
      },
      {
        name: "a hook file over 1 MiB",
        prepare: (world) => writeFileSync(world.ownFile, '{"hooks":{}}' + " ".repeat(1_048_576)),
        expected: "fx cannot read ~/.fx/hooks.json: it is larger than 1 MiB.",
      },
      ...(readsAnything
        ? []
        : [{
            name: "a hook file with no read permission",
            prepare: (world: HookWorld) => {
              world.writeOwn({ hooks: {} });
              chmodSync(world.ownFile, 0o000);
            },
            expected: "fx cannot read ~/.fx/hooks.json: fx has no permission to read it.",
          }]),
    ];
    for (const entry of cases) {
      const world = makeWorld();
      entry.prepare(world);
      const turn = await world.ask("Make the file.", toolTurn(world.toolRan));
      expectStopMessage(turn, entry.expected, `C04 (${entry.name})`);
      expect(existsSync(world.toolRan), `C04 (${entry.name}): the tool must not run`).toBe(false);
    }
  }, HOOK_TIMEOUT);

  test("[C05] a trusted project hook file that is not valid stops fx ask with exit 1 before any model request", async () => {
    const world = makeWorld();
    const script = world.script("project-keep", "", join(world.workspace, ".fx"));
    world.writeProject({ hooks: { PreToolUse: [{ id: "project-keep", tool: "shell", command: script }] } });
    await world.trust();
    world.writeProject(INVALID_JSON_ON_LINE_5);
    const turn = await world.ask("Make the file.", toolTurn(world.toolRan));
    expectStopMessage(
      turn,
      "fx cannot read .fx/hooks.json: line 5 is not valid JSON.",
      "C05",
    );
    expect(existsSync(world.toolRan), "C05: the tool must not run").toBe(false);
  }, HOOK_TIMEOUT);

  test("[C06] an untrusted project hook file that is not valid shows one message and the turn works", async () => {
    const world = makeWorld();
    const script = world.script("own-keep");
    ownHooksEntry(world, "own-keep", script);
    await trustOwnHooksOutsideProject(world);
    world.writeProject(INVALID_JSON_ON_LINE_5);
    const turn = await world.ask("Make the file.", toolTurn(world.toolRan));
    expectHookRan(world, "own-keep");
    expect(
      turn.messages,
      "C06: hooks v2 shows the exact C02 message with the project file name, once",
    ).toEqual(["fx cannot read .fx/hooks.json: line 5 is not valid JSON."]);
    expect(turn.code, turn.stderr).toBe(0);
    expect(existsSync(world.toolRan), "C06: the turn works and runs the tool").toBe(true);
    expect(turn.bodies.length, "C06: the turn sends its model requests").toBe(2);
  }, HOOK_TIMEOUT);

  test("[C07] a hook on an event fx does not have shows the message and the other hook runs", async () => {
    const world = makeWorld();
    const script = world.script("keep");
    const unknown = world.script("unknown");
    ownHooksEntry(world, "keep", script);
    await world.trust();
    editOwnFile(world, (file) => {
      file.hooks.PreModelSwitch = [{ id: "no-such", command: unknown }];
    });
    const turn = await world.ask("Make the file.", toolTurn(world.toolRan));
    expectMessageOnce(
      turn,
      '~/.fx/hooks.json: fx has no event "PreModelSwitch". This hook does not run.',
      "C07",
    );
    expectHookRan(world, "keep");
    expect(world.runsOf("unknown").length, "C07: the hook on the unknown event must not run").toBe(0);
    expect(turn.code, turn.stderr).toBe(0);
    expect(existsSync(world.toolRan), "C07: the other hook runs and the turn works").toBe(true);

    const otherModel = "openai/other-model";
    const changed = await world.ask("Make the file.", toolTurn(join(world.workspace, "tool-ran-model")), {
      flags: ["--yolo", "--model", otherModel],
      gateway: {
        models: [
          { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
          { id: otherModel, type: "language", tags: ["tool-use"] },
        ],
      },
    });
    expect(changed.code, changed.stderr).toBe(0);
    expect(
      world.runsOf("unknown").length,
      "C07: the hook on the unknown event must not run on a model change either",
    ).toBe(0);
  }, HOOK_TIMEOUT);

  test("[C08] a hook with an unknown key, no id, no command, a NUL byte, or a bad timeout does not run with a message, and the other hook runs", async () => {
    const cases: Array<{
      name: string;
      bad: (script: string) => Record<string, unknown>;
      place: string;
      problem: string;
    }> = [
      {
        name: "an unknown key",
        bad: (script) => ({ id: "guard", tool: "shell", command: script, foo: true }),
        place: 'hook "guard"',
        problem: 'has an unknown key "foo"',
      },
      {
        name: "no id",
        bad: (script) => ({ tool: "shell", command: script }),
        place: "hook 2 of PreToolUse",
        problem: 'has no "id"',
      },
      {
        name: "no command",
        bad: () => ({ id: "guard", tool: "shell" }),
        place: 'hook "guard"',
        problem: 'has no "command"',
      },
      {
        name: "a NUL byte in command",
        bad: (script) => ({ id: "guard", tool: "shell", command: `${script}\u0000` }),
        place: 'hook "guard"',
        problem: 'has a NUL byte in "command"',
      },
      {
        name: "a NUL byte in id",
        bad: (script) => ({ id: "guard\u0000", tool: "shell", command: script }),
        place: "hook 2 of PreToolUse",
        problem: 'has a NUL byte in "id"',
      },
      {
        name: "a NUL byte in tool",
        bad: (script) => ({ id: "guard", tool: "shell\u0000", command: script }),
        place: 'hook "guard"',
        problem: 'has a NUL byte in "tool"',
      },
      {
        name: "a NUL byte in args",
        bad: (script) => ({ id: "guard", tool: "shell", command: script, args: ["x\u0000y"] }),
        place: 'hook "guard"',
        problem: 'has a NUL byte in "args"',
      },
      {
        name: "an id with a space",
        bad: (script) => ({ id: "my guard", tool: "shell", command: script }),
        place: "hook 2 of PreToolUse",
        problem: 'has the id "my guard", but an id has only letters, digits, ".", "_", and "-"',
      },
      {
        name: "a timeout of 0",
        bad: (script) => ({ id: "guard", tool: "shell", command: script, timeout: 0 }),
        place: 'hook "guard"',
        problem: 'has a "timeout" of 0, but it must be from 1 to 600',
      },
      {
        name: "a timeout of 601",
        bad: (script) => ({ id: "guard", tool: "shell", command: script, timeout: 601 }),
        place: 'hook "guard"',
        problem: 'has a "timeout" of 601, but it must be from 1 to 600',
      },
    ];
    for (const entry of cases) {
      const world = makeWorld();
      const keep = world.script("keep");
      const bad = world.script("bad");
      ownHooksEntry(world, "keep", keep);
      await world.trust();
      editOwnFile(world, (file) => {
        file.hooks.PreToolUse.push(entry.bad(bad));
      });
      const turn = await world.ask("Make the file.", toolTurn(world.toolRan));
      expect(
        turn.messages,
        `C08 (${entry.name}): hooks v2 prints the exact message once`,
      ).toEqual([`~/.fx/hooks.json: ${entry.place} ${entry.problem}. This hook does not run.`]);
      expectHookRan(world, "keep");
      expect(
        world.runsOf("bad").length,
        `C08 (${entry.name}): hooks v2 must not run the hook that is not valid`,
      ).toBe(0);
      expect(turn.code, turn.stderr).toBe(0);
      expect(existsSync(world.toolRan), `C08 (${entry.name}): the other hook runs and the turn works`).toBe(true);
    }
  }, HOOK_TIMEOUT);

  test("[C09] an old-format hook file stops fx ask, fx hook list prints the hooks in the new format, and no other output shows a command", async () => {
    const world = makeWorld();
    const script = world.script("keep");
    const secret = "hook-token-5f1c9a";
    const oldText = JSON.stringify({
      hooks: {
        PreToolUse: [
          { matcher: "shell", hooks: [{ type: "command", id: "keep", command: script, args: ["--token", secret] }] },
          { matcher: "Bash", hooks: [{ type: "command", id: "bash-old", command: "/usr/bin/true" }] },
        ],
        PreCompact: [{ matcher: "manual", hooks: [{ type: "command", id: "gone", command: "/usr/bin/true" }] }],
      },
    }, null, 2);
    world.writeOwn(oldText);
    const oldBytes = readFileSync(world.ownFile);

    const first = await world.ask("Make the file.", toolTurn(world.toolRan));
    const text = expectStopMessage(
      first,
      "fx cannot read ~/.fx/hooks.json: it has the old hook format, which fx does not support any more.",
      "C09",
    );
    expect(text, "C09: hooks v2 says the old format has no line number").not.toMatch(/\bline \d+/i);
    expect(
      occurrences(text, "To see the same hooks in the new format, run: fx hook list"),
      "C09: hooks v2 says once how to see the new format",
    ).toBe(1);
    // A command can hold a secret, so only fx hook list shows it.
    expect(`${first.stdout}${first.stderr}`).not.toContain(secret);
    for (const command of [["doctor"], ["doctor", "--json"], ["status", "--json"], ["hook", "trust"], ["hook", "remove", "keep"], ["hook", "add", "more", "Stop", "--", "/usr/bin/true"]]) {
      const other = await world.fx(command);
      expect(`${other.stdout}${other.stderr}`, command.join(" ")).not.toContain(secret);
    }
    const listed = await world.fx(["hook", "list"]);
    expect(listed.code, listed.stderr).toBe(0);
    const json = JSON.parse((await world.fx(["hook", "list", "--json"])).stdout);
    expect(json.problems).toHaveLength(1);
    expect(json.problems[0].message).not.toContain(secret);
    expect(
      occurrences(text, 'fx has no event "PreCompact", so its hook is not in the new file.'),
      "C09: hooks v2 prints the exact removed-event line once",
    ).toBe(1);
    expect(
      readFileSync(world.ownFile).equals(oldBytes),
      "C09: hooks v2 never changes the old hook file (rule 17)",
    ).toBe(true);
    expect(world.runsOf("keep").length, "C09: the old-format hook must not run").toBe(0);

    const printed = extractNewFormatHooks(listed.stdout);
    expect(JSON.parse(json.problems[0].new_format), "C09: --json has the same new file").toEqual(printed.parsed);
    const printedHooks = printed.parsed.hooks as Record<string, Array<Record<string, unknown>>>;
    expect(
      Object.keys(printedHooks),
      "C09: the printed new file has the convertible hook's event and does not include the removed-event hook",
    ).toEqual(["PreToolUse"]);
    expect(printedHooks.PreToolUse?.length, "C09: the printed new file has both convertible hooks").toBe(2);
    for (const converted of printedHooks.PreToolUse) {
      expect(typeof converted.id, "C09: the printed new file gives each hook an id").toBe("string");
      expect(String(converted.id).length, "C09: the printed new file gives each hook a non-empty id").toBeGreaterThan(0);
      expect(converted.tool, "C09: each printed hook has the fx tool name shell").toBe("shell");
      expect(converted.hooks, "C09: the printed new file is not the old nested hook form").toBeUndefined();
      expect(converted.matcher, "C09: the printed new file is not the old matcher form").toBeUndefined();
    }
    const convertedKeep = printedHooks.PreToolUse.find((hook) => hook.command === script);
    const convertedBash = printedHooks.PreToolUse.find((hook) => hook.command === "/usr/bin/true");
    expect(convertedKeep, "C09: the printed new file has the shell-matcher hook").toBeDefined();
    expect(convertedKeep?.args, "C09: the printed new file has the args as written").toEqual(["--token", secret]);
    expect(convertedBash, "C09: the printed new file has the Bash-matcher hook").toBeDefined();
    expect(convertedBash?.tool, "C09: the old Bash matcher is printed with the tool shell").toBe("shell");

    writeFileSync(world.ownFile, printed.text);
    await world.trust();
    const second = await world.ask("Make the file.", toolTurn(world.toolRan));
    expectHookRan(world, "keep");
    expect(second.code, second.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  const SHARED_ID = '.fx/hooks.json: the id "guard" is also in ~/.fx/hooks.json. These are two hooks. Give one another id to manage them separately.';

  test("[C10] the same id in both files: both hooks run, with one message", async () => {
    const world = makeWorld();
    const ownScript = world.script("own-hook");
    const projectScript = world.script("project-hook", "", join(world.workspace, ".fx"));
    world.writeOwn({ hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: ownScript }] } });
    world.writeProject({ hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: projectScript }] } });
    await world.trust();
    const turn = await world.ask("Make the file.", toolTurn(world.toolRan));
    expectMessageOnce(turn, SHARED_ID, "C10");
    expectHookRan(world, "own-hook");
    expectHookRan(world, "project-hook");
    expect(turn.code, turn.stderr).toBe(0);
    expect(existsSync(world.toolRan), "C10: the tool runs").toBe(true);

    // The id names both for fx hook disable.
    expect((await world.fx(["hook", "disable", "guard"])).code).toBe(0);
    await world.ask("Make the file.", toolTurn(world.toolRan));
    expect(world.runsOf("own-hook").length).toBe(1);
    expect(world.runsOf("project-hook").length).toBe(1);
  }, HOOK_TIMEOUT);

  // The own hook in each state where it gives no answer for this tool. The trusted project hook must block in all of them.
  for (const state of ["new", "changed", "trusted for another event", "changed to another event"] as const) {
    test(`[C20] an own hook with the same id that is ${state} never takes away a trusted project hook`, async () => {
      const world = makeWorld();
      const guard = world.answers("project-guard", { decision: "deny", reason: "the project says no" });
      const ownScript = world.script("own-hook");
      const own = (event: string, timeout: number) => ({
        hooks: { [event]: [{ id: "guard", command: ownScript, timeout, ...(event === "PreToolUse" ? { tool: "shell" } : {}) }] },
      });
      const last = state.endsWith("another event") ? "Notification" : "PreToolUse";
      if (state !== "new") {
        world.writeOwn(own(state === "changed to another event" ? "PreToolUse" : last, 5));
        await world.trust();
        world.writeOwn({ hooks: {} });
      }
      world.writeProject({ hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: guard }] } });
      await world.trust();
      world.writeOwn(own(last, state.startsWith("changed") ? 6 : 5));
      chmodSync(world.ownFile, 0o666);

      const turn = await world.ask("Make the file.", toolTurn(world.toolRan));
      expect(existsSync(world.toolRan), "C20: the trusted project hook blocks the tool").toBe(false);
      expectHookRan(world, "project-guard");
      expect(world.runsOf("own-hook").length, "C20: the own hook must not run").toBe(0);
      expectMessageOnce(turn, SHARED_ID, "C20");
    }, HOOK_TIMEOUT);
  }

  test("[C21] a tool pattern that can never fit gives a message, and the other hooks of the file still run", async () => {
    const world = makeWorld();
    const guard = world.script("guard");
    const wrong = ["sh*ll", "shell|read_file", "shell**"];
    world.writeOwn({
      hooks: {
        PreToolUse: [
          ...wrong.map((tool, index) => ({ id: `wrong-${index}`, tool, command: guard })),
          { id: "other-agent", tool: "Bash*", command: guard },
          { id: "right", tool: "sh*", command: world.script("right") },
          { id: "mixed", tool: ["sh*ll", "shell"], command: world.answers("mixed", { decision: "deny", reason: "mixed list" }) },
        ],
      },
    });
    await world.trust();
    const turn = await world.ask("Make the file.", toolTurn(world.toolRan));
    for (const [index, tool] of wrong.entries()) {
      expectMessageOnce(turn, `~/.fx/hooks.json: hook "wrong-${index}" has the tool "${tool}", but a tool is one name, with a "*" only at its end. This hook does not run.`, "C21");
    }
    expectMessageOnce(turn, '~/.fx/hooks.json: hook "other-agent" has the tool "Bash*", but fx calls it "shell". This hook does not run.', "C21");
    // A wrong name in a list does not take the hook's other tools away.
    expectMessageOnce(turn, '~/.fx/hooks.json: hook "mixed" has the tool "sh*ll", but a tool is one name, with a "*" only at its end. This hook runs for its other tools only.', "C21");
    expectHookRan(world, "right");
    expectHookRan(world, "mixed");
    expect(existsSync(world.toolRan)).toBe(false);
    expect(world.runsOf("guard").length).toBe(0);
  }, HOOK_TIMEOUT);

  test("[C11] \"./guard.sh\" in the own file starts from ~/.fx/ in two different project folders", async () => {
    const world = makeWorld();
    world.script("guard", "", join(world.home, ".fx"));
    world.writeOwn({ hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: "./guard.sh" }] } });
    await world.trust();
    const secondProject = makeProject(world, "project2");

    const first = await world.ask("Make the file.", toolTurn(world.toolRan));
    const secondMarker = join(secondProject, "tool-ran");
    const second = await askIn(world, secondProject, toolTurn(secondMarker));
    expectHookRan(world, "guard", 2);
    expect(first.code, first.stderr).toBe(0);
    expect(second.code, second.stderr).toBe(0);
    expect(existsSync(world.toolRan), "C11: the first project's turn works").toBe(true);
    expect(existsSync(secondMarker), "C11: the second project's turn works").toBe(true);
  }, HOOK_TIMEOUT);

  test("[C12] \"./guard.sh\" in a project file starts from .fx/ in two different project folders", async () => {
    const world = makeWorld();
    const projects = [realpathSync(world.workspace), makeProject(world, "project2")];
    for (const [index, project] of projects.entries()) {
      const marker = join(project, `hook-ran-${index}`);
      writeGuardScript(join(project, ".fx", "guard.sh"), marker);
      writeFileSync(
        join(project, ".fx", "hooks.json"),
        JSON.stringify({ hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: "./guard.sh" }] } }),
      );
      const trusted = await fxIn(world, project, ["hook", "trust"]);
      expect(trusted.code, `C12 (${project}): fx hook trust failed: ${trusted.stderr}`).toBe(0);
      const turnMarker = join(project, `tool-ran-${index}`);
      const turn = await askIn(world, project, toolTurn(turnMarker));
      expect(
        existsSync(marker),
        `C12 (${project}): hooks v2 starts "./guard.sh" from the project file's .fx folder; today's fx does not run the new-format project hook`,
      ).toBe(true);
      expect(turn.code, turn.stderr).toBe(0);
      expect(existsSync(turnMarker), `C12 (${project}): the turn works`).toBe(true);
    }
  }, HOOK_TIMEOUT);

  test("[C13] a hook runs with the project folder as its working folder in two different project folders", async () => {
    const world = makeWorld();
    const script = world.script("where");
    ownHooksEntry(world, "where", script);
    await world.trust();
    const secondProject = makeProject(world, "project2");

    const first = await world.ask("Make the file.", toolTurn(world.toolRan));
    const second = await askIn(world, secondProject, toolTurn(join(secondProject, "tool-ran")));
    expectHookRan(world, "where", 2);
    expect(first.code, first.stderr).toBe(0);
    expect(second.code, second.stderr).toBe(0);
    const cwds = world.runsOf("where").map((run) => realpathSync(run.cwd)).sort();
    expect(
      cwds,
      "C13: hooks v2 runs a hook in the project folder; today's fx does not run the new-format hook",
    ).toEqual([world.workspace, secondProject].sort());
  }, HOOK_TIMEOUT);

  test("[C14] 257 hooks in the own file stop fx ask with exit 1 before any model request, and 256 hooks all work", async () => {
    const tooMany = makeWorld();
    const hooks257 = Array.from({ length: 257 }, (_, index) => ({
      id: `h${index + 1}`,
      tool: "shell",
      command: "/usr/bin/true",
    }));
    tooMany.writeOwn({ hooks: { PreToolUse: hooks257 } });
    const stopped = await tooMany.ask("Make the file.", toolTurn(tooMany.toolRan));
    expectStopMessage(
      stopped,
      "fx cannot read ~/.fx/hooks.json: it has 257 hooks, and the limit is 256.",
      "C14 (257 hooks)",
    );
    expect(existsSync(tooMany.toolRan), "C14 (257 hooks): the tool must not run").toBe(false);

    const allowed = makeWorld();
    const countFile = join(allowed.workspace, "hook-runs.txt");
    const recordScript = join(allowed.home, ".fx", "record.sh");
    writeFileSync(recordScript, `#!/bin/sh\ncat >/dev/null\necho x >> '${countFile}'\n`);
    chmodSync(recordScript, 0o755);
    const hooks256 = Array.from({ length: 256 }, (_, index) => ({
      id: `h${index + 1}`,
      tool: "shell",
      command: recordScript,
    }));
    allowed.writeOwn({ hooks: { PreToolUse: hooks256 } });
    await allowed.trust();
    const turn = await allowed.ask("Make the file.", toolTurn(allowed.toolRan));
    expect(turn.code, turn.stderr).toBe(0);
    expect(existsSync(allowed.toolRan), "C14 (256 hooks): the turn works").toBe(true);
    const runs = existsSync(countFile) ? readFileSync(countFile, "utf8").split("\n").filter((line) => line.length > 0) : [];
    expect(runs.length, "C14 (256 hooks): all 256 hooks run").toBe(256);
  }, HOOK_TIMEOUT);

  test("[C17] a wrong hooks name or a non-object hooks stops fx ask, and an empty {} file works", async () => {
    const wrongName = makeWorld();
    wrongName.writeOwn({ hook: { PreToolUse: [] } });
    const stoppedWrongName = await wrongName.ask("Make the file.", toolTurn(wrongName.toolRan));
    expectStopMessage(
      stoppedWrongName,
      'fx cannot read ~/.fx/hooks.json: it has no "hooks".',
      "C17 (wrong name)",
    );
    expect(existsSync(wrongName.toolRan), "C17 (wrong name): the tool must not run").toBe(false);

    const list = makeWorld();
    list.writeOwn({ hooks: [] });
    const stoppedList = await list.ask("Make the file.", toolTurn(list.toolRan));
    expectStopMessage(
      stoppedList,
      'fx cannot read ~/.fx/hooks.json: its "hooks" is not an object.',
      "C17 (hooks is a list)",
    );
    expect(existsSync(list.toolRan), "C17 (hooks is a list): the tool must not run").toBe(false);

    const empty = makeWorld();
    empty.writeOwn("{}");
    const turn = await empty.ask("Make the file.", toolTurn(empty.toolRan));
    expect(turn.code, turn.stderr).toBe(0);
    expect(existsSync(empty.toolRan), "C17: a file with only {} works and runs the tool").toBe(true);
    expect(turn.bodies.length, "C17: the empty file turn sends its model requests").toBe(2);
    expect(turn.messages, "C17: the empty file shows no message").toEqual([]);
  }, HOOK_TIMEOUT);

  test("[C18] a tool name of another agent does not run and the message says the right name, and shell runs", async () => {
    const world = makeWorld();
    const keep = world.script("keep");
    const bad = world.script("bad");
    ownHooksEntry(world, "keep", keep);
    await world.trust();
    editOwnFile(world, (file) => {
      file.hooks.PreToolUse.push({ id: "guard", tool: "Bash", command: bad });
    });
    const turn = await world.ask("Make the file.", toolTurn(world.toolRan));
    expect(
      turn.messages,
      "C18: hooks v2 prints the exact message once",
    ).toEqual([
      '~/.fx/hooks.json: hook "guard" has the tool "Bash", but fx calls it "shell". This hook does not run.',
    ]);
    expectHookRan(world, "keep");
    expect(world.runsOf("bad").length, "C18: the hook with tool Bash must not run").toBe(0);
    expect(turn.code, turn.stderr).toBe(0);
    expect(existsSync(world.toolRan), "C18: the correct tool name shell runs and the turn works").toBe(true);
  }, HOOK_TIMEOUT);

  test("[C16] [guard] hooks are off and the own file is not valid JSON: the turn works with no message", async () => {
    const world = makeWorld({});
    world.writeOwn([
      "{",
      '  "hooks": {',
      '    "PreToolUse": [',
      '      { "id": "a" "tool": "shell", "command": "true" }',
      "    ]",
      "  }",
      "}",
      "",
    ].join("\n"));
    const turn = await world.ask("Make the file.", toolTurn(world.toolRan));
    expect(turn.code, turn.stderr).toBe(0);
    expect(existsSync(world.toolRan), "C16: the turn works and runs the tool").toBe(true);
    expect(turn.bodies.length, "C16: the turn sends its model requests").toBe(2);
    expect(turn.messages, "C16: with hooks off fx shows no message for the invalid own file").toEqual([]);
    expect(visibleText(turn), "C16: with hooks off fx does not read the invalid own file").not.toContain("fx cannot read");
  }, HOOK_TIMEOUT);
});

test.skipIf(buildChannel === "dev")(
  "[C15] [guard] the setting is on in a stable build: fx ask exits 1 and says that stable fx cannot use hooks",
  async () => {
    const world = makeWorld({ experimental: { hooks: true } });
    const gateway = startFakeGateway([fakeGatewayFinalText("hello")]);
    try {
      const result = await world.fx(["ask", "Say hello."], world.gatewayEnv(gateway));
      expect(result.code, `C15: stable fx ask exits 1: ${result.stderr}`).toBe(1);
      expect(gateway.requests.length, "C15: stable fx makes no model request").toBe(0);
      expect(result.stderr, "C15: stable fx says that it cannot use hooks").toMatch(/^fx: Stable fx cannot apply hooks, .*~\/\.fx\/settings\.json\. Use the dev build/m);
    } finally {
      gateway.stop();
    }
  },
  HOOK_TIMEOUT,
);

// Finds the JSON object that fx prints in the new hook-file format, and returns its text and parsed value.
function extractNewFormatHooks(text: string): { text: string; parsed: { hooks: Record<string, unknown> } } {
  for (let start = text.indexOf("{"); start !== -1; start = text.indexOf("{", start + 1)) {
    let depth = 0;
    let inString = false;
    let escaped = false;
    for (let index = start; index < text.length; index++) {
      const char = text[index];
      if (inString) {
        if (escaped) escaped = false;
        else if (char === "\\") escaped = true;
        else if (char === '"') inString = false;
        continue;
      }
      if (char === '"') {
        inString = true;
        continue;
      }
      if (char === "{") depth++;
      if (char !== "}") continue;
      depth--;
      if (depth !== 0) continue;
      const candidate = text.slice(start, index + 1);
      try {
        const parsed = JSON.parse(candidate) as { hooks?: Record<string, unknown> };
        const events = parsed && typeof parsed === "object" && parsed.hooks && typeof parsed.hooks === "object"
          ? Object.values(parsed.hooks)
          : null;
        const isNewFormat = Array.isArray(events) &&
          events.length > 0 &&
          events.every((entries) =>
            Array.isArray(entries) &&
            entries.every((entry) => entry && typeof entry === "object" && !("hooks" in entry)));
        if (isNewFormat) return { text: candidate, parsed: parsed as { hooks: Record<string, unknown> } };
      } catch {
        // Try the next brace in the text.
      }
      break;
    }
  }
  throw new Error("C09: hooks v2 did not print a valid new-format hooks JSON object in fx's output");
}


test("[C19] a home reached through a symlink loads the own hook file once", async () => {
  const world = makeWorld();
  world.writeOwn({ hooks: { Stop: [{ id: "home-stop", command: "/usr/bin/true" }] } });
  const link = join(world.top, "home-link");
  symlinkSync(world.home, link);
  const result = await runFx(["hook", "list", "--json"], {
    cwd: world.home,
    env: { HOME: link, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" },
    timeoutMs: HOOK_TIMEOUT,
  });
  expect(result.code, result.stderr).toBe(0);
  const doc = JSON.parse(result.stdout) as { hooks: Array<{ id: string; file: string }>; problems: unknown[] };
  expect(doc.problems, "the same file must not be reported as a duplicate of itself").toEqual([]);
  expect(doc.hooks.map((hook) => hook.id)).toEqual(["home-stop"]);
  expect(doc.hooks[0]!.file).toContain(".fx/hooks.json");
}, HOOK_TIMEOUT);

test("[C19] a project hook file that links to the own file loads once and reloads when the link is replaced", async () => {
  const world = makeWorld();
  world.writeOwn({ hooks: { Stop: [{ id: "home-stop", command: "/usr/bin/true" }] } });
  symlinkSync(world.ownFile, world.projectFile);
  const first = await fxIn(world, world.workspace, ["hook", "list", "--json"]);
  expect(first.code, first.stderr).toBe(0);
  const before = JSON.parse(first.stdout) as { hooks: Array<{ id: string }>; problems: unknown[] };
  expect(before.problems, "a link to the own file loads once, not as a duplicate").toEqual([]);
  expect(before.hooks.map((hook) => hook.id)).toEqual(["home-stop"]);
  unlinkSync(world.projectFile);
  world.writeProject({ hooks: { Stop: [{ id: "project-stop", command: "/usr/bin/true" }] } });
  const second = await fxIn(world, world.workspace, ["hook", "list", "--json"]);
  expect(second.code, second.stderr).toBe(0);
  const after = JSON.parse(second.stdout) as { hooks: Array<{ id: string }>; problems: unknown[] };
  expect(after.hooks.map((hook) => hook.id)).toEqual(["home-stop", "project-stop"]);
  expect(after.problems).toEqual([]);
}, HOOK_TIMEOUT);

test("[C19] fx in the home folder loads its hook file once as the own file", async () => {
  const world = makeWorld();
  world.writeOwn({ hooks: { Stop: [{ id: "home-stop", command: "/usr/bin/true" }] } });
  const listed = await fxIn(world, world.home, ["hook", "list", "--json"]);
  expect(listed.code, listed.stderr).toBe(0);
  const doc = JSON.parse(listed.stdout) as { hooks: Array<{ id: string; file: string }>; problems: unknown[] };
  expect(doc.problems).toEqual([]);
  expect(doc.hooks.map((hook) => hook.id)).toEqual(["home-stop"]);
  const gateway = startFakeGateway([fakeGatewayFinalText("hello")]);
  try {
    const result = await runFx(["ask", "--json", "--yolo", "Say hello."], {
      cwd: world.home,
      env: world.gatewayEnv(gateway),
      timeoutMs: HOOK_TIMEOUT,
    });
    expect(result.code, result.stderr).toBe(0);
    const json = parseJson(result.stdout);
    const notices = (json?.notices ?? []).map((notice) => notice.text as string);
    expect(notices.some((text) => text.includes("This folder has 1 hook")), "no project waiting message").toBe(false);
    expect(notices.some((text) => text.includes("~/.fx/hooks.json")), "the hook is announced as the own file").toBe(true);
  } finally {
    gateway.stop();
  }
}, HOOK_TIMEOUT);


test("[C12] a candidate parent that is a regular file is a problem in words", async () => {
  const world = makeWorld();
  rmSync(join(world.workspace, ".fx"), { recursive: true, force: true });
  writeFileSync(join(world.workspace, ".fx"), "not a folder");
  const turn = await askIn(world, world.workspace, toolTurn(world.toolRan));
  expect(turn.code, turn.stderr).toBe(0);
  expect(visibleText(turn)).toContain(".fx/hooks.json");
  expect(existsSync(world.toolRan)).toBe(true);
}, HOOK_TIMEOUT);

test("[C08] an old-format file with on_failure and onFailure that disagree skips the hook", async () => {
  const world = makeWorld();
  world.writeOwn(JSON.stringify({
    hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "bad", command: "/usr/bin/true", on_failure: "block", onFailure: "continue" }] }] },
  }));
  const turn = await askIn(world, world.workspace, [fakeGatewayFinalText("never")]);
  expect(turn.code, "conflicting old-format failure keys stop the turn").toBe(1);
  expect(turn.bodies).toHaveLength(0);
  expect(visibleText(turn)).toContain('hook "bad" has invalid "on_failure"');
}, HOOK_TIMEOUT);

test("[C08] an old-format hook with an unknown type is skipped and named", async () => {
  const world = makeWorld();
  world.writeOwn(JSON.stringify({
    hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "http", id: "bad", command: "/usr/bin/true" }] }] },
  }));
  const turn = await askIn(world, world.workspace, [fakeGatewayFinalText("never")]);
  expect(turn.code, "an old-format unknown type stops the turn").toBe(1);
  expect(turn.bodies).toHaveLength(0);
  expect(visibleText(turn)).toContain('hook "bad" has invalid "type"');
}, HOOK_TIMEOUT);

test("[C01] a profile and a project file both load, in run order", async () => {
  const world = makeWorld();
  world.writeOwn({ hooks: { PreToolUse: [{ id: "own", tool: "shell", command: world.answers("own", { decision: "deny", reason: "OWN" }) }] } });
  world.writeProject({ hooks: { PreToolUse: [{ id: "project", tool: "shell", command: world.answers("project", { decision: "deny", reason: "PROJECT" }) }] } });
  await world.trust();
  const turn = await askIn(world, world.workspace, [fakeShellRun("call_1", `touch '${world.toolRan}'`), fakeGatewayFinalText("done")]);
  expect(turn.messages).toEqual(["Hook own blocked shell: OWN", "Hook project blocked shell: PROJECT"]);
  expect(turn.bodies[1]).toContain("OWN");
}, HOOK_TIMEOUT);
