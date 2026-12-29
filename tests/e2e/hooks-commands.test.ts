// The `fx hook` commands and the README example, from the outside.
// Each test proves one row of area E of the hooks behavior list, with its ID in the name.
import { afterEach, describe, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { expectHookRan, HOOK_TIMEOUT, HookWorld } from "./hook-harness";
import { fakeGatewayFinalText, fakeShellRun } from "./tmux-helpers";

const REASON = "rm is not allowed here";

let world: HookWorld;
afterEach(() => world.cleanup());

const runTool = () => [fakeShellRun("call_1", `touch '${world.toolRan}'`), fakeGatewayFinalText("done")];

type FxResult = { code: number | null; stdout: string; stderr: string };

function expectOk(result: FxResult, what: string): void {
  expect(
    result.code,
    `hooks v2 is missing or incomplete: ${what} exited with ${result.code}; stderr: ${result.stderr.trim()}`,
  ).toBe(0);
}

function outputOf(result: FxResult): string {
  return `${result.stdout}${result.stderr}`;
}

async function addHook(
  world: HookWorld,
  id: string,
  event: string,
  tool: string | null,
  command: string,
  extra: string[] = [],
): Promise<FxResult> {
  const args = ["hook", "add", id, event];
  if (tool !== null) args.push("--tool", tool);
  args.push(...extra, "--", command);
  const result = await world.fx(args);
  expectOk(result, `fx hook add ${id}`);
  return result;
}

function jsonType(value: unknown): string {
  if (value === null) return "null";
  if (Array.isArray(value)) return "array";
  return typeof value;
}

function readHookFile(path: string): any {
  return JSON.parse(readFileSync(path, "utf8"));
}

const README_HOW_TO_USE = [
  "## How to use",
  "",
  "Write a script. This one stops `rm -rf`. Save it as `~/.fx/guard.sh`:",
  "",
  "```sh",
  "#!/bin/sh",
  "if grep -q 'rm -rf'; then",
  `  echo '{"decision": "deny", "reason": "rm -rf is not allowed here"}'`,
  "fi",
  "```",
  "",
  "Add it as a hook:",
  "",
  "```sh",
  "chmod +x ~/.fx/guard.sh",
  "fx hook add no-rm PreToolUse --tool shell -- ~/.fx/guard.sh",
  "```",
  "",
  "Now ask fx to run `rm -rf build`. The command does not run, and you see:",
  "",
  "```",
  "Hook no-rm blocked shell: rm -rf is not allowed here",
  "```",
  "",
  "The agent sees the same reason and looks for another way.",
].join("\n");

describe("[dev-experiment:hooks] fx hook commands", () => {
  test("[E00] control: with no hooks, the tool runs", async () => {
    world = new HookWorld();
    const turn = await world.ask("Make the file.", runTool());
    expect(turn.code, turn.stderr).toBe(0);
    expect(existsSync(world.toolRan)).toBe(true);
    expect(turn.messages).toEqual([]);
  }, HOOK_TIMEOUT);

  test("[E01] fx hook add writes the hook to ~/.fx/hooks.json, keeps other hooks and order, and it runs at once", async () => {
    world = new HookWorld();
    const oldZ = world.script("old-z");
    const oldA = world.script("old-a");
    const stop = world.script("stop");
    world.writeOwn(
      JSON.stringify(
        {
          hooks: {
            PreToolUse: [
              { id: "old-z", tool: "read_file", command: oldZ },
              { id: "old-a", tool: "read_file", command: oldA },
            ],
            Stop: [{ id: "stop", command: stop }],
          },
        },
        null,
        2,
      ),
    );
    await world.trust();
    const before = readHookFile(world.ownFile).hooks;
    const beforePre = before.PreToolUse.map((item: unknown) => structuredClone(item));
    const beforeStop = structuredClone(before.Stop);

    const guard = world.answers("no-rm", { decision: "deny", reason: REASON });
    await addHook(world, "no-rm", "PreToolUse", "shell", guard);

    const doc = readHookFile(world.ownFile);
    const entries = doc.hooks?.PreToolUse;
    expect(Array.isArray(entries), `fx hook add did not write a PreToolUse list to ${world.ownFile}`).toBe(true);
    expect(
      entries.filter((item: { id?: string }) => item.id !== "no-rm"),
      "fx hook add must keep the other hooks and their order",
    ).toEqual(beforePre);
    expect(entries[entries.length - 1].id, "fx hook add must add the new hook after the other hooks").toBe("no-rm");
    const entry = entries.find((item: { id?: string }) => item.id === "no-rm");
    expect(entry, "fx hook add did not write the hook no-rm to ~/.fx/hooks.json").toBeDefined();
    expect(entry.tool).toBe("shell");
    expect(entry.command).toBe(guard);
    expect(doc.hooks.Stop, "fx hook add must keep the other events and their order").toEqual(beforeStop);

    const turn = await world.ask("Make the file.", runTool());
    expect(turn.code, turn.stderr).toBe(0);
    expectHookRan(world, "no-rm");
    expect(existsSync(world.toolRan)).toBe(false);
    expect(turn.messages).toEqual([`Hook no-rm blocked shell: ${REASON}`]);
  }, HOOK_TIMEOUT);

  test("[E01] fx hook add creates ~/.fx and ~/.fx/hooks.json when missing", async () => {
    world = new HookWorld();
    const settings = readFileSync(join(world.home, ".fx", "settings.json"));
    rmSync(join(world.home, ".fx"), { recursive: true, force: true });
    const guard = world.answers("guard", { decision: "deny", reason: REASON }, world.workspace);
    await addHook(world, "no-rm", "PreToolUse", "shell", guard);
    expect(existsSync(join(world.home, ".fx")), "fx hook add must create ~/.fx").toBe(true);
    expect(existsSync(world.ownFile), "fx hook add must create ~/.fx/hooks.json").toBe(true);
    writeFileSync(join(world.home, ".fx", "settings.json"), settings);
    const entry = readHookFile(world.ownFile).hooks.PreToolUse.find((item: { id?: string }) => item.id === "no-rm");
    expect(entry?.tool).toBe("shell");
    expect(entry?.command).toBe(guard);

    const turn = await world.ask("Make the file.", runTool());
    expect(turn.code, turn.stderr).toBe(0);
    expectHookRan(world, "guard");
    expect(existsSync(world.toolRan)).toBe(false);
    expect(turn.messages).toEqual([`Hook no-rm blocked shell: ${REASON}`]);
  }, HOOK_TIMEOUT);

  test("[E02] fx hook add --project creates .fx and writes .fx/hooks.json with a path from the .fx folder", async () => {
    world = new HookWorld();
    rmSync(join(world.workspace, ".fx"), { recursive: true, force: true });
    await addHook(world, "no-rm", "PreToolUse", "shell", ".fx/guard.sh", ["--project"]);

    expect(existsSync(join(world.workspace, ".fx")), "fx hook add --project must create the .fx folder").toBe(true);
    expect(existsSync(world.projectFile), "fx hook add --project must create .fx/hooks.json").toBe(true);
    const guard = world.answers("guard", { decision: "deny", reason: REASON }, join(world.workspace, ".fx"));
    const doc = readHookFile(world.projectFile);
    const entries = doc.hooks?.PreToolUse;
    expect(Array.isArray(entries), "the project hook file has no PreToolUse list").toBe(true);
    const entry = entries.find((item: { id?: string }) => item.id === "no-rm");
    expect(entry, "the project hook file does not contain no-rm").toBeDefined();
    expect(entry.tool).toBe("shell");
    expect(typeof entry.command).toBe("string");
    expect(entry.command.startsWith("./"), `the project hook path must start from the .fx folder: ${entry.command}`).toBe(
      true,
    );
    expect(resolve(dirname(world.projectFile), entry.command)).toBe(guard);
    if (existsSync(world.ownFile)) {
      expect(readFileSync(world.ownFile, "utf8").includes("no-rm")).toBe(false);
    }

    expectOk(await world.fx(["hook", "trust"]), "fx hook trust");
    const turn = await world.ask("Make the file.", runTool());
    expect(turn.code, turn.stderr).toBe(0);
    const runs = expectHookRan(world, "guard");
    expect(runs[0].cwd).toBe(world.workspace);
    expect(existsSync(world.toolRan)).toBe(false);
    expect(turn.messages).toEqual([`Hook no-rm blocked shell: ${REASON}`]);
  }, HOOK_TIMEOUT);

  test("[E03] add with an existing id fails, says why, and leaves the file unchanged", async () => {
    world = new HookWorld();
    const first = world.answers("one", { decision: "deny", reason: REASON });
    await addHook(world, "no-rm", "PreToolUse", "shell", first);
    const before = readFileSync(world.ownFile);

    const result = await world.fx(["hook", "add", "no-rm", "PreToolUse", "--tool", "shell", "--", world.script("two")]);
    expect(result.code, "fx hook add with an existing id must exit with a nonzero code").not.toBe(0);
    expect(outputOf(result).includes("no-rm"), `the error must say why: ${outputOf(result)}`).toBe(true);
    expect(readFileSync(world.ownFile).equals(before), "the add error must not change ~/.fx/hooks.json").toBe(true);
  }, HOOK_TIMEOUT);

  test("[E03] add with an unknown event fails, says why, and leaves the file unchanged", async () => {
    world = new HookWorld();
    await addHook(world, "no-rm", "PreToolUse", "shell", world.answers("one", { decision: "deny", reason: REASON }));
    const before = readFileSync(world.ownFile);

    const result = await world.fx([
      "hook",
      "add",
      "bad-event",
      "PreCompact",
      "--tool",
      "shell",
      "--",
      world.script("two"),
    ]);
    expect(result.code, "fx hook add with an unknown event must exit with a nonzero code").not.toBe(0);
    expect(outputOf(result).includes("PreCompact"), `the error must say why: ${outputOf(result)}`).toBe(true);
    expect(readFileSync(world.ownFile).equals(before), "the add error must not change ~/.fx/hooks.json").toBe(true);
  }, HOOK_TIMEOUT);

  test("[E03] add with no command fails, says why, and leaves the file unchanged", async () => {
    world = new HookWorld();
    await addHook(world, "no-rm", "PreToolUse", "shell", world.answers("one", { decision: "deny", reason: REASON }));
    const before = readFileSync(world.ownFile);

    const result = await world.fx(["hook", "add", "no-command", "PreToolUse"]);
    expect(result.code, "fx hook add with no command must exit with a nonzero code").not.toBe(0);
    const text = outputOf(result);
    expect(
      /command/i.test(text) && /(missing|needs?|required|absent|nothing|empty|no command)/i.test(text),
      `the error must say that the command is missing: ${text}`,
    ).toBe(true);
    expect(readFileSync(world.ownFile).equals(before), "the add error must not change ~/.fx/hooks.json").toBe(true);
  }, HOOK_TIMEOUT);

  test("[E03] add with --tool on Stop fails, says why, and leaves the file unchanged", async () => {
    world = new HookWorld();
    await addHook(world, "no-rm", "PreToolUse", "shell", world.answers("one", { decision: "deny", reason: REASON }));
    const before = readFileSync(world.ownFile);

    const result = await world.fx(["hook", "add", "tests", "Stop", "--tool", "shell", "--", world.script("stop")]);
    expect(result.code, "fx hook add --tool on Stop must exit with a nonzero code").not.toBe(0);
    expect(outputOf(result).includes("--tool"), `the error must name --tool: ${outputOf(result)}`).toBe(true);
    expect(readFileSync(world.ownFile).equals(before), "the add error must not change ~/.fx/hooks.json").toBe(true);
  }, HOOK_TIMEOUT);

  test("[E04] add keeps the other hooks the same and trusted, and all three run", async () => {
    world = new HookWorld();
    const one = world.script("one");
    const two = world.script("two");
    const three = world.script("three");
    await addHook(world, "one", "PreToolUse", "shell", one);
    await addHook(world, "two", "PreToolUse", "shell", two);
    expectOk(await world.fx(["hook", "trust"]), "fx hook trust");
    const beforeEntries = readHookFile(world.ownFile).hooks.PreToolUse.map((entry: unknown) => structuredClone(entry));

    await addHook(world, "three", "PreToolUse", "shell", three);
    const afterEntries = readHookFile(world.ownFile).hooks.PreToolUse;
    for (const id of ["one", "two"]) {
      const before = beforeEntries.find((entry: { id?: string }) => entry.id === id);
      const after = afterEntries.find((entry: { id?: string }) => entry.id === id);
      expect(after, `the existing hook ${id} disappeared after add`).toEqual(before);
    }
    expect(afterEntries.find((entry: { id?: string }) => entry.id === "three")?.command).toBe(three);

    const turn = await world.ask("Make the file.", runTool());
    expect(turn.code, turn.stderr).toBe(0);
    expectHookRan(world, "one");
    expectHookRan(world, "two");
    expectHookRan(world, "three");
    expect(existsSync(world.toolRan)).toBe(true);
  }, HOOK_TIMEOUT);

  test("[E05] remove deletes the hook, keeps the others, and does not show the missing-hook message", async () => {
    world = new HookWorld();
    await addHook(world, "no-rm", "PreToolUse", "shell", world.answers("rm-script", { decision: "deny", reason: REASON }));
    await addHook(world, "keep", "PreToolUse", "shell", world.script("keep"));
    expectOk(await world.fx(["hook", "trust"]), "fx hook trust");
    const keepBefore = readHookFile(world.ownFile).hooks.PreToolUse.find((entry: { id?: string }) => entry.id === "keep");

    expectOk(await world.fx(["hook", "remove", "no-rm"]), "fx hook remove no-rm");
    const afterEntries = readHookFile(world.ownFile).hooks.PreToolUse;
    expect(afterEntries.map((entry: { id?: string }) => entry.id)).not.toContain("no-rm");
    expect(afterEntries.find((entry: { id?: string }) => entry.id === "keep")).toEqual(keepBefore);

    const turn = await world.ask("Make the file.", runTool());
    expect(turn.code, turn.stderr).toBe(0);
    expectHookRan(world, "keep");
    expectHookRan(world, "rm-script", 0);
    expect(turn.messages.filter((message) => message.includes("no-rm"))).toEqual([]);
    expect(existsSync(world.toolRan)).toBe(true);
  }, HOOK_TIMEOUT);

  test("[E06] disable stops the hook and enable starts it again, without changing the file", async () => {
    world = new HookWorld();
    const guard = world.answers("no-rm", { decision: "deny", reason: REASON });
    world.writeOwn({ hooks: { PreToolUse: [{ id: "no-rm", tool: "shell", command: guard }] } });
    await world.trust();
    const bytes = readFileSync(world.ownFile);

    expectOk(await world.fx(["hook", "disable", "no-rm"]), "fx hook disable no-rm");
    expect(readFileSync(world.ownFile).equals(bytes), "disable must not change the hook file").toBe(true);
    rmSync(world.toolRan, { force: true });
    let turn = await world.ask("Make the file.", runTool());
    expect(turn.code, turn.stderr).toBe(0);
    expectHookRan(world, "no-rm", 0);
    expect(existsSync(world.toolRan)).toBe(true);

    expectOk(await world.fx(["hook", "enable", "no-rm"]), "fx hook enable no-rm");
    expect(readFileSync(world.ownFile).equals(bytes), "enable must not change the hook file").toBe(true);
    rmSync(world.toolRan, { force: true });
    turn = await world.ask("Make the file.", runTool());
    expect(turn.code, turn.stderr).toBe(0);
    expectHookRan(world, "no-rm");
    expect(existsSync(world.toolRan)).toBe(false);
    expect(turn.messages).toEqual([`Hook no-rm blocked shell: ${REASON}`]);
  }, HOOK_TIMEOUT);

  test("[E07] list shows name, event, tool, state, and file for each hook; --json has tool and problems", async () => {
    world = new HookWorld();
    world.writeOwn(
      JSON.stringify(
        {
          hooks: {
            PreToolUse: [
              { id: "alpha", tool: "shell", command: world.script("alpha") },
              { id: "beta", tool: "shell", command: world.script("beta") },
              { id: "gamma", tool: "shell", command: world.script("gamma") },
            ],
          },
        },
        null,
        2,
      ),
    );
    await world.trust();
    const disabled = await world.fx(["hook", "disable", "gamma"]);

    const own = readHookFile(world.ownFile);
    const beta = own.hooks.PreToolUse.find((entry: { id?: string }) => entry.id === "beta");
    beta.command = world.script("beta2");
    own.hooks.PreCompact = [{ id: "wrong-hook", tool: "shell", command: "./missing.sh" }];
    writeFileSync(world.ownFile, JSON.stringify(own, null, 2));
    world.writeProject({
      hooks: {
        PreToolUse: [{ id: "delta", command: world.script("delta", "", join(world.workspace, ".fx")) }],
      },
    });

    const listed = await world.fx(["hook", "list"]);
    expectOk(listed, "fx hook list");
    const lines = listed.stdout.split("\n").map((line) => line.trimEnd());
    const expected = [
      { id: "alpha", tool: "shell", state: "runs", file: "~/.fx/hooks.json" },
      { id: "beta", tool: "shell", state: "changed", file: "~/.fx/hooks.json" },
      { id: "gamma", tool: "shell", state: "disabled", file: "~/.fx/hooks.json" },
      { id: "delta", tool: "-", state: "waits for trust", file: ".fx/hooks.json" },
    ];
    const rowLines = lines.filter((line) => /(?:^|\s)\S*hooks\.json$/.test(line));
    expect(
      rowLines.length,
      `hooks v2 is missing: fx hook list must have exactly ${expected.length} rows and no others; output:\n${listed.stdout}`,
    ).toBe(expected.length);
    expect(listed.stdout, "the wrong hook must not get a row").not.toMatch(/^\s*wrong-hook\s/m);
    for (const row of expected) {
      const matches = rowLines.filter((line) => new RegExp(`^\\s*${row.id}\\s+`).test(line));
      expect(
        matches.length,
        `hooks v2 is missing: fx hook list needs one row for ${row.id}; output:\n${listed.stdout}`,
      ).toBe(1);
      const match = matches[0].match(/^\s*(\S+)\s+(\S+)\s+(\S+)\s+(.*?)\s+(\S+)\s*$/);
      expect(match, `the row for ${row.id} must hold name, event, tool, state, and file: ${matches[0]}`).not.toBeNull();
      expect(match![1]).toBe(row.id);
      expect(match![2]).toBe("PreToolUse");
      expect(match![3]).toBe(row.tool);
      expect(match![4].trim()).toBe(row.state);
      expect(match![5]).toBe(row.file);
    }
    expectOk(disabled, "fx hook disable gamma");

    const jsonRun = await world.fx(["hook", "list", "--json"]);
    expectOk(jsonRun, "fx hook list --json");
    const doc = JSON.parse(jsonRun.stdout);
    expect(Array.isArray(doc.problems), "fx hook list --json must have a problems list").toBe(true);
    expect(Array.isArray(doc.hooks), "fx hook list --json must have a hooks list").toBe(true);
    expect(doc.hooks, "fx hook list --json must have exactly the expected hooks and no others").toHaveLength(
      expected.length,
    );
    expect(doc.hooks.map((hook: { id?: string }) => hook.id).sort()).toEqual(expected.map((row) => row.id).sort());
    expect(doc.problems, "fx hook list --json must have exactly one problem for the wrong hook").toHaveLength(1);
    expect(
      JSON.stringify(doc.problems[0]),
      "the one problem must name the wrong hook's event PreCompact",
    ).toContain("PreCompact");
    for (const row of expected) {
      const hook = doc.hooks.find((entry: { id?: string }) => entry.id === row.id);
      expect(hook, `fx hook list --json has no hook ${row.id}`).toBeDefined();
      expect(
        Object.prototype.hasOwnProperty.call(hook, "tool"),
        `hook ${row.id} in --json must have tool in place of matcher`,
      ).toBe(true);
      expect(
        Object.prototype.hasOwnProperty.call(hook, "matcher"),
        `hook ${row.id} in --json must have tool in place of matcher`,
      ).toBe(false);
      if (row.tool === "-") expect(hook.tool ?? null, `hook ${row.id} in --json must have no tool`).toBeNull();
      else expect(hook.tool, `hook ${row.id} in --json must have tool`).toBe(row.tool);
    }
  }, HOOK_TIMEOUT);

  test("[E08] show prints one line for each key, then event, state, and file", async () => {
    world = new HookWorld();
    world.script("guard");
    world.writeOwn(
      JSON.stringify(
        {
          hooks: {
            PreToolUse: [
              { id: "no-rm", tool: "shell", command: "./guard.sh", args: ["--check"], timeout: 10, if_broken: "continue" },
            ],
          },
        },
        null,
        2,
      ),
    );
    await world.trust();

    const shown = await world.fx(["hook", "show", "no-rm"]);
    expectOk(shown, "fx hook show no-rm");
    const lines = shown.stdout.split("\n").map((line) => line.trimEnd());
    const oneLine = (match: (line: string) => boolean, what: string): { text: string; index: number } => {
      const found = lines.map((text, index) => ({ text, index })).filter((line) => match(line.text));
      expect(
        found.length,
        `hooks v2 is missing: fx hook show needs one line for ${what}; output:\n${shown.stdout}`,
      ).toBe(1);
      return found[0];
    };
    const idLine = oneLine((line) => line === "id: no-rm", "id");
    const toolLine = oneLine((line) => line === "tool: shell", "tool");
    const commandLine = oneLine((line) => line === "command: ./guard.sh", "command");
    const argsLine = oneLine((line) => line.startsWith("args: ") && line.includes("--check"), "args");
    const timeoutLine = oneLine((line) => line.startsWith("timeout: ") && /10(?!\d)/.test(line), "timeout");
    const ifBrokenLine = oneLine((line) => line === "if_broken: continue", "if_broken");
    const eventLine = oneLine((line) => line === "event: PreToolUse", "event");
    const stateLine = oneLine((line) => line === "state: runs", "state");
    const fileLine = oneLine((line) => line === "file: ~/.fx/hooks.json", "file");
    for (const keyLine of [idLine, toolLine, commandLine, argsLine, timeoutLine, ifBrokenLine]) {
      expect(keyLine.index).toBeGreaterThanOrEqual(0);
      expect(keyLine.index).toBeLessThan(eventLine.index);
    }
    expect(eventLine.index).toBeLessThan(stateLine.index);
    expect(stateLine.index).toBeLessThan(fileLine.index);
  }, HOOK_TIMEOUT);

  test("[E09] test prints the deny line and the time, and really starts the hook", async () => {
    world = new HookWorld();
    const guard = world.script(
      "no-rm",
      `if grep -q 'rm -rf' "$INPUT"; then\n  echo '{"decision": "deny", "reason": "rm -rf is not allowed here"}'\nfi`,
    );
    await addHook(world, "no-rm", "PreToolUse", "shell", guard);

    const result = await world.fx(["hook", "test", "no-rm", "--input", '{"command": "rm -rf build"}']);
    expectOk(result, "fx hook test no-rm");
    expect(result.stdout).toMatch(/^no-rm: deny, rm -rf is not allowed here \(\d+ ms\)\s*$/m);
    const runs = expectHookRan(world, "no-rm");
    expect(runs[0].stdin, "the hook must get the test input on stdin").toContain("rm -rf build");
  }, HOOK_TIMEOUT);

  test("[E10] test with the recorded tool_input sends the same fields and the same tool_input", async () => {
    world = new HookWorld();
    world.writeOwn({ hooks: { PreToolUse: [{ id: "probe", tool: "shell", command: world.script("probe") }] } });
    await world.trust();
    const command = "echo hooks-e10";

    const turn = await world.ask("Run the command.", [fakeShellRun("call_1", command), fakeGatewayFinalText("done")]);
    expect(turn.code, turn.stderr).toBe(0);
    const realRuns = expectHookRan(world, "probe");
    const realInput = JSON.parse(realRuns[0].stdin);
    expect(Object.keys(realInput), "the real call must send tool_input").toContain("tool_input");
    const recordedToolInput = realInput.tool_input;

    const testRun = await world.fx([
      "hook",
      "test",
      "probe",
      "--input",
      JSON.stringify(recordedToolInput),
    ]);
    expectOk(testRun, "fx hook test probe");
    const runs = expectHookRan(world, "probe", 2);
    const testInput = JSON.parse(runs[1].stdin);
    const otherKeys = (value: Record<string, unknown>) =>
      Object.keys(value).filter((key) => key !== "tool_input").sort();
    const realOtherKeys = otherKeys(realInput);
    const testOtherKeys = otherKeys(testInput);
    expect(
      testOtherKeys,
      `the test call must have the same top-level fields as the real call: test ${JSON.stringify(testOtherKeys)}, real ${JSON.stringify(realOtherKeys)}`,
    ).toEqual(realOtherKeys);
    for (const key of realOtherKeys) {
      expect(jsonType(testInput[key]), `the type of top-level ${key} differs between test and real call`).toBe(
        jsonType(realInput[key]),
      );
    }
    expect(Object.keys(testInput), "the test call must send tool_input").toContain("tool_input");
    expect(testInput.cwd, "the test call must send the same cwd value as the real call").toBe(realInput.cwd);
    expect(testInput.tool_name, "the test call must send the same tool_name value as the real call").toBe(
      realInput.tool_name,
    );
    expect(testInput.tool_input, "the test call must send exactly the recorded tool_input JSON value").toEqual(
      recordedToolInput,
    );
  }, HOOK_TIMEOUT);

  test("[E11] log shows the last run's event, hook, and decision", async () => {
    world = new HookWorld();
    const guard = world.answers("no-rm", { decision: "deny", reason: REASON });
    world.writeOwn({ hooks: { PreToolUse: [{ id: "no-rm", tool: "shell", command: guard }] } });
    await world.trust();
    const turn = await world.ask("Make the file.", runTool());
    expect(turn.code, turn.stderr).toBe(0);

    const log = await world.fx(["hook", "log"]);
    expectOk(log, "fx hook log");
    const line = log.stdout.split("\n").find((item) => item.includes("PreToolUse") && item.includes("no-rm") && /deny/i.test(item));
    expect(line, `hooks v2 is missing: fx hook log must show the run's event, hook, and decision; output:\n${log.stdout}`).toBeDefined();
    expectHookRan(world, "no-rm");
    expect(existsSync(world.toolRan)).toBe(false);
  }, HOOK_TIMEOUT);

  test("[E12] remove, show, and test with an unknown name fail with an error", async () => {
    world = new HookWorld();
    world.writeOwn({ hooks: { PreToolUse: [{ id: "known", tool: "shell", command: world.script("known") }] } });
    await world.trust();
    expectOk(await world.fx(["hook", "show", "known"]), "fx hook show known");
    const before = readFileSync(world.ownFile);
    const commands = [
      ["remove", ["hook", "remove", "nope"]],
      ["show", ["hook", "show", "nope"]],
      ["test", ["hook", "test", "nope", "--input", '{"command": "true"}']],
    ] as const;
    for (const [what, args] of commands) {
      const result = await world.fx([...args]);
      expect(result.code, `fx hook ${what} with an unknown name must exit with a nonzero code`).not.toBe(0);
      expect(outputOf(result).includes("nope"), `fx hook ${what} must print an error: ${outputOf(result)}`).toBe(true);
    }
    expect(readFileSync(world.ownFile).equals(before), "the failed commands must not change the hook file").toBe(true);
  }, HOOK_TIMEOUT);

  test("[E13] the README How to use example works line by line", async () => {
    world = new HookWorld();
    const lines = README_HOW_TO_USE.split("\n");
    const blocks: Array<{ lang: string; text: string }> = [];
    let lang: string | null = null;
    let current: string[] = [];
    for (const line of lines) {
      if (line.startsWith("```")) {
        if (lang === null) {
          lang = line.slice(3).trim();
          current = [];
        } else {
          blocks.push({ lang, text: current.join("\n") });
          lang = null;
        }
      } else if (lang !== null) {
        current.push(line);
      }
    }
    const shBlocks = blocks.filter((block) => block.lang === "sh");
    const outputBlock = blocks.find((block) => block.lang === "");
    expect(shBlocks.length, "the README How to use copy needs its two sh blocks").toBe(2);
    expect(outputBlock, "the README How to use copy needs its output block").toBeDefined();
    const scriptPathText = README_HOW_TO_USE.match(/Save it as `([^`]+)`/)?.[1];
    const askCommand = README_HOW_TO_USE.match(/ask fx to run `([^`]+)`/)?.[1];
    expect(scriptPathText, "the README How to use copy needs the script path").toBeDefined();
    expect(askCommand, "the README How to use copy needs the ask command").toBeDefined();
    const expand = (path: string) =>
      path === "~" ? world.home : path.startsWith("~/") ? join(world.home, path.slice(2)) : path;
    const guardPath = expand(scriptPathText!);
    writeFileSync(guardPath, `${shBlocks[0].text}\n`);

    for (const commandLine of shBlocks[1].text
      .split("\n")
      .map((line) => line.trim())
      .filter((line) => line.length > 0)) {
      const words = commandLine.split(/\s+/).map(expand);
      if (words[0] === "chmod") {
        expect(words[1]).toBe("+x");
        chmodSync(words[2], 0o755);
      } else if (words[0] === "fx") {
        const result = await world.fx(words.slice(1));
        expectOk(result, `README line: ${commandLine}`);
      } else {
        throw new Error(`the README How to use copy has an unexpected command: ${commandLine}`);
      }
    }

    const buildDir = join(world.workspace, "build");
    mkdirSync(buildDir, { recursive: true });
    writeFileSync(join(buildDir, "keep.txt"), "keep");
    const turn = await world.ask("Run it.", [fakeShellRun("call_1", askCommand!), fakeGatewayFinalText("done")]);
    expect(turn.code, turn.stderr).toBe(0);
    expect(existsSync(join(buildDir, "keep.txt")), "the README says the command does not run").toBe(true);
    expect(turn.messages).toEqual([outputBlock!.text.trim()]);
    expect(turn.bodies).toHaveLength(2);
    expect(turn.bodies[1]).toContain("rm -rf is not allowed here");
  }, HOOK_TIMEOUT);
});
