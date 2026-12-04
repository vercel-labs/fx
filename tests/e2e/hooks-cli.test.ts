import { afterEach, describe, expect, test } from "bun:test";
import { spawn as nodeSpawn, type ChildProcess } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, readFileSync, realpathSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, runFx } from "../evals/eval-helpers";
import { processGroupAlive } from "./process-alive";
import { childExited, makeFifo, pidWritten, untilChange, untilWritersGone } from "./hooks-helpers";

// `fx hook`, run against the built binary. Each test has its own HOME, with a profile folder and a
// workspace inside it. The person runs the commands unless a test sets AI_AGENT=fx, so AI_AGENT is
// removed from the inherited environment.

const GUARD_HOOKS = {
  hooks: {
    PreToolUse: [
      {
        matcher: "shell",
        hooks: [{ type: "command", command: "echo 'no rm' >&2; exit 2", id: "guard" }],
      },
    ],
  },
};

const SHELL_INPUT = JSON.stringify({ tool_name: "shell", tool_input: { command: "rm -rf x" } });

let cleanup: string | null = null;

afterEach(() => {
  if (cleanup) cleanupIsolatedTestHome(cleanup);
  cleanup = null;
});

type Root = {
  workspace: string;
  trustFile: string;
  env: Record<string, string | undefined>;
};

function createRoot(hooks: unknown = GUARD_HOOKS): Root {
  const home = realpathSync(createIsolatedTestHome());
  cleanup = home;
  // fx refuses a profile that is the home folder itself, so the profile sits one level below HOME.
  const profile = join(home, "profile");
  const workspace = join(home, "workspace");
  mkdirSync(profile, { recursive: true, mode: 0o700 });
  mkdirSync(join(workspace, ".fx"), { recursive: true });
  writeFileSync(join(profile, "settings.json"), "{}");
  writeFileSync(join(workspace, ".fx", "hooks.json"), JSON.stringify(hooks));
  return {
    workspace,
    trustFile: join(profile, "hooks-trust.json"),
    env: {
      FX_HOME: profile,
      HOME: home,
      FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0",
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      AI_AGENT: undefined,
    },
  };
}

function hook(root: Root, args: string[], env: Record<string, string | undefined> = {}) {
  return runFx(args, { cwd: root.workspace, env: { ...root.env, ...env }, timeoutMs: 20_000 });
}

function testArgs(...extra: string[]): string[] {
  return ["hook", "test", "PreToolUse", "--match", "shell", "--input", SHELL_INPUT, ...extra];
}

// Starts fx with the test's profile and workspace, without waiting for it, so a test can signal fx while it runs.
// `ignoreInt` starts fx through `sh`, which ignores SIGINT before it runs fx, as a shell does for a background job.
function startFx(root: Root, args: string[], options: { ignoreInt?: boolean } = {}): ChildProcess {
  const env: Record<string, string> = {};
  for (const [key, value] of Object.entries({ ...process.env, ...root.env, NO_COLOR: "1", FX_SOUND: "0" })) {
    if (value !== undefined) env[key] = value;
  }
  if (options.ignoreInt) {
    return nodeSpawn("/bin/sh", ["-c", 'trap "" INT; exec "$0" "$@"', FX_BIN, ...args], {
      cwd: root.workspace,
      env,
      stdio: ["ignore", "pipe", "pipe"],
    });
  }
  return nodeSpawn(FX_BIN, args, { cwd: root.workspace, env, stdio: ["ignore", "pipe", "pipe"] });
}

// The number of lines in a file, or 0 while the file does not exist.
function lineCount(path: string): number {
  return existsSync(path) ? readFileSync(path, "utf8").split("\n").filter((line) => line.length > 0).length : 0;
}

const statusRow = (id: string, status: string) => new RegExp(`^${id}\\s+PreToolUse\\s+shell\\s+${status}\\s`, "m");

describe("fx hook", () => {
  test("list shows the waiting hook and the trust hint, in text and in JSON", async () => {
    const root = createRoot();

    const text = await hook(root, ["hook", "list"]);
    expect(text.code).toBe(0);
    expect(text.stdout).toMatch(statusRow("guard", "waiting"));
    expect(text.stdout).toContain("1 hook: 0 trusted, 1 waiting for trust. Run fx hook trust guard to trust one.");

    const listed = await hook(root, ["hook", "list", "--json"]);
    expect(listed.code).toBe(0);
    const doc = JSON.parse(listed.stdout);
    expect(doc.kind).toBe("hook_list");
    expect(doc.hooks).toEqual([
      expect.objectContaining({
        id: "guard",
        event: "PreToolUse",
        matcher: "shell",
        status: "waiting",
        command: "echo 'no rm' >&2; exit 2",
      }),
    ]);
    expect(doc.problems).toEqual([]);

    const alias = await hook(root, ["hooks", "ls", "--json"]);
    expect(alias.code).toBe(0);
    expect(alias.stdout).toBe(listed.stdout);
  });

  test("show gives one hook with its named files, and an unknown id fails", async () => {
    const root = createRoot();

    const shown = await hook(root, ["hook", "show", "guard", "--json"]);
    expect(shown.code).toBe(0);
    const doc = JSON.parse(shown.stdout);
    expect(doc.kind).toBe("hook_show");
    expect(doc.hook).toEqual(
      expect.objectContaining({ id: "guard", status: "waiting", type: "command", timeout_seconds: 60 }),
    );
    expect(doc.hook.named_files).toEqual([]);
    expect(doc.hook.named_files_dropped).toBe(0);

    const missing = await hook(root, ["hook", "show", "nope", "--json"]);
    expect(missing.code).toBe(1);
    expect(JSON.parse(missing.stdout)).toMatchObject({ kind: "hook_show", code: "UnknownHook" });

    const missingText = await hook(root, ["hook", "show", "nope"]);
    expect(missingText.code).toBe(1);
    expect(missingText.stdout + missingText.stderr).toContain('No hook with id "nope" for this workspace.');
  });

  test("trust makes the hook trusted, and the trust file is private", async () => {
    const root = createRoot();

    const trusted = await hook(root, ["hook", "trust", "guard"]);
    expect(trusted.code).toBe(0);
    expect(trusted.stdout).toContain("Trusted hook guard. Saved to ");

    const listed = await hook(root, ["hook", "list"]);
    expect(listed.stdout).toMatch(statusRow("guard", "trusted"));
    expect(statSync(root.trustFile).mode & 0o777).toBe(0o600);
  });

  test("a hook whose file changed after trust is listed as changed, in text and in JSON, until it is trusted again", async () => {
    const root = createRoot({
      hooks: {
        PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "guard", command: "sh guard.sh" }] }],
      },
    });
    writeFileSync(join(root.workspace, "guard.sh"), "exit 0\n");
    expect((await hook(root, ["hook", "trust", "guard"])).code).toBe(0);
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "trusted"));

    writeFileSync(join(root.workspace, "guard.sh"), "exit 2\n");
    const text = await hook(root, ["hook", "list"]);
    expect(text.code).toBe(0);
    expect(text.stdout).toMatch(statusRow("guard", "changed"));
    expect(text.stdout).toContain(
      "1 hook: 0 trusted, 0 waiting for trust, 1 changed since trusted. Run fx hook trust guard to trust it again.",
    );

    const listed = await hook(root, ["hook", "list", "--json"]);
    expect(listed.code).toBe(0);
    expect(JSON.parse(listed.stdout).hooks).toEqual([expect.objectContaining({ id: "guard", status: "changed" })]);

    expect((await hook(root, ["hook", "trust", "guard"])).code).toBe(0);
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "trusted"));
  });

  test("disable stops the hook, and enable lets it run again", async () => {
    const root = createRoot();
    expect((await hook(root, ["hook", "trust", "guard"])).code).toBe(0);

    const disabled = await hook(root, ["hook", "disable", "guard", "--json"]);
    expect(disabled.code).toBe(0);
    expect(JSON.parse(disabled.stdout)).toMatchObject({ kind: "hook_state", id: "guard", disabled: true });
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "disabled"));

    const enabled = await hook(root, ["hook", "enable", "guard", "--json"]);
    expect(enabled.code).toBe(0);
    expect(JSON.parse(enabled.stdout)).toMatchObject({ kind: "hook_state", id: "guard", disabled: false });
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("guard", "trusted"));
  });

  test("fx's own agent may trust a hook, and the list says so; it still cannot disable one", async () => {
    const root = createRoot();
    const agent = { AI_AGENT: "fx" };

    const disabled = await hook(root, ["hook", "disable", "guard", "--json"], agent);
    expect(disabled.code).toBe(1);
    expect(JSON.parse(disabled.stdout)).toMatchObject({ code: "TrustNeedsPerson" });
    expect(existsSync(root.trustFile)).toBe(false);

    const trusted = await hook(root, ["hook", "trust", "guard", "--json"], agent);
    expect(trusted.code).toBe(0);
    expect(JSON.parse(trusted.stdout)).toMatchObject({ kind: "hook_trust", trusted: ["guard"], trusted_by: "agent" });
    expect(readFileSync(root.trustFile, "utf8")).toContain('"by":"agent"');

    expect((await hook(root, ["hook", "list"])).stdout).toContain("trusted (by agent)");
    expect((await hook(root, ["hook", "show", "guard"])).stdout).toContain("trusted (by agent)");
    const listed = JSON.parse((await hook(root, ["hook", "list", "--json"])).stdout);
    expect(listed.hooks).toContainEqual(expect.objectContaining({ id: "guard", status: "trusted", trusted_by: "agent" }));

    const enabled = await hook(root, ["hook", "enable", "guard"], agent);
    expect(enabled.code).toBe(0);
    expect(enabled.stdout).toContain("Enabled hook guard for this workspace.");
  });

  test("a person's trust replaces fx's own agent's mark, and the person's entry is saved without one", async () => {
    const root = createRoot();
    expect((await hook(root, ["hook", "trust", "guard"], { AI_AGENT: "fx" })).code).toBe(0);
    expect((await hook(root, ["hook", "list"])).stdout).toContain("trusted (by agent)");

    const person = await hook(root, ["hook", "trust", "guard"]);
    expect(person.code).toBe(0);
    expect(person.stdout).toContain("Trusted hook guard.");
    expect(readFileSync(root.trustFile, "utf8")).not.toContain('"by"');
    expect((await hook(root, ["hook", "list"])).stdout).not.toContain("by agent");
    const listed = JSON.parse((await hook(root, ["hook", "list", "--json"])).stdout);
    expect(listed.hooks).toContainEqual(expect.objectContaining({ id: "guard", status: "trusted" }));
    expect(listed.hooks).not.toContainEqual(expect.objectContaining({ trusted_by: "agent" }));
  });

  test("fx's own agent runs only trusted hooks in fx hook test, and counts the waiting ones it skips", async () => {
    const root = createRoot();

    const agent = await hook(root, testArgs("--json"), { AI_AGENT: "fx" });
    expect(agent.code).toBe(0);
    expect(JSON.parse(agent.stdout)).toMatchObject({ kind: "hook_test", ran: 0, skipped_waiting: 1 });

    const agentText = await hook(root, testArgs(), { AI_AGENT: "fx" });
    expect(agentText.code).toBe(0);
    expect(agentText.stdout).toContain("Skipped 1 waiting hook: fx's own agent runs only trusted hooks.");

    // A person's run still runs the waiting hook, so nothing is skipped.
    const person = await hook(root, testArgs("--json"));
    expect(person.code).toBe(0);
    expect(JSON.parse(person.stdout)).toMatchObject({ ran: 1, decision: "deny", skipped_waiting: 0 });

    // Once a person trusts the hook, fx's own agent runs it too.
    const trusted = await hook(root, ["hook", "trust", "guard"]);
    expect(trusted.code).toBe(0);
    const agentTrusted = await hook(root, testArgs("--json"), { AI_AGENT: "fx" });
    expect(agentTrusted.code).toBe(0);
    expect(JSON.parse(agentTrusted.stdout)).toMatchObject({ ran: 1, decision: "deny", skipped_waiting: 0 });
  });

  test("test runs the matching hook and shows its deny, and an unmatched value runs nothing", async () => {
    const root = createRoot();

    const denied = await hook(root, testArgs("--json"));
    expect(denied.code).toBe(0);
    expect(JSON.parse(denied.stdout)).toMatchObject({
      kind: "hook_test",
      event: "PreToolUse",
      ran: 1,
      decision: "deny",
      reason: "no rm",
      decided_by: "guard",
    });

    const unmatched = await hook(root, ["hook", "test", "PreToolUse", "--match", "read_file", "--json"]);
    expect(unmatched.code).toBe(0);
    expect(JSON.parse(unmatched.stdout)).toMatchObject({ kind: "hook_test", ran: 0 });

    const unknown = await hook(root, ["hook", "test", "TurnEnd"]);
    expect(unknown.code).toBe(2);
    const message = unknown.stdout + unknown.stderr;
    expect(message).toContain('unknown event "TurnEnd"');
    expect(message.split("The events are:")[1] ?? "").not.toContain("TurnEnd");
  });

  test("test refuses an --input nested past the stringify limit, and accepts 256 levels", async () => {
    const root = createRoot();

    // The value nests 257 levels, past the 256 fx can stringify, so the whole input nests 258.
    const tooDeep = `{"tool_input":${"[".repeat(257)}${"]".repeat(257)}}`;
    const refused = await hook(root, ["hook", "test", "PreToolUse", "--match", "shell", "--input", tooDeep]);
    expect(refused.code).toBe(2);
    expect(refused.stdout + refused.stderr).toContain("fx hook test: --input nests too deeply");

    const refusedJson = await hook(root, ["hook", "test", "PreToolUse", "--match", "shell", "--input", tooDeep, "--json"]);
    expect(refusedJson.code).toBe(2);
    expect(JSON.parse(refusedJson.stdout)).toMatchObject({ kind: "hook_test", code: "HookInputTooDeep" });
    expect(refusedJson.stdout).toContain("--input nests too deeply");

    // The whole input is one object, so 255 arrays inside it nest 256 levels, which fx accepts.
    const atLimit = `{"tool_input":${"[".repeat(255)}${"]".repeat(255)}}`;
    const accepted = await hook(root, ["hook", "test", "PreToolUse", "--match", "shell", "--input", atLimit, "--json"]);
    expect(accepted.code).toBe(0);
    expect(JSON.parse(accepted.stdout)).toMatchObject({ kind: "hook_test", event: "PreToolUse" });
  });

  test("log shows the runs, and --limit keeps only the newest", async () => {
    const root = createRoot();
    for (let run = 0; run < 2; run++) {
      expect((await hook(root, testArgs("--json"))).code).toBe(0);
    }

    const log = await hook(root, ["hook", "log", "--json"]);
    expect(log.code).toBe(0);
    const doc = JSON.parse(log.stdout);
    expect(doc.kind).toBe("hook_log");
    expect(doc.entries).toHaveLength(2);
    for (const entry of doc.entries) {
      expect(entry).toMatchObject({ event: "PreToolUse", ran: 1, decision: "deny", decided_by: "guard" });
    }

    const limited = JSON.parse((await hook(root, ["hook", "log", "--limit", "1", "--json"])).stdout);
    expect(limited.entries).toHaveLength(1);
  });

  test("fx hook test runs a hook that changed after trust", async () => {
    const root = createRoot({
      hooks: {
        PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "guard", command: "./guard.sh" }] }],
      },
    });
    const script = join(root.workspace, "guard.sh");
    writeFileSync(script, "exit 0\n");
    chmodSync(script, 0o755);
    expect((await hook(root, ["hook", "trust", "guard"])).code).toBe(0);

    // The script changes after the person trusted the hook. A person's test needs no trust, so the hook runs.
    writeFileSync(script, "echo changed >&2\nexit 0\n");
    const tested = await hook(root, ["hook", "test", "PreToolUse", "--match", "shell", "--json"]);
    expect(tested.code).toBe(0);
    const doc = JSON.parse(tested.stdout);
    expect(doc).toMatchObject({ kind: "hook_test", ran: 1, decision: "proceed" });
    expect(String(doc.reason ?? "")).not.toContain("changed since you trusted it");
  });

  test("a Stop hook that asks for another reply shows decision continue, in fx hook test and in the log", async () => {
    const root = createRoot({
      hooks: {
        Stop: [{ hooks: [{ type: "command", command: "echo 'run the tests' >&2; exit 2", id: "tests" }] }],
      },
    });
    expect((await hook(root, ["hook", "trust", "tests"])).code).toBe(0);
    const stopInput = JSON.stringify({ last_assistant_message: "Done." });

    const text = await hook(root, ["hook", "test", "Stop", "--input", stopInput]);
    expect(text.code).toBe(0);
    expect(text.stdout).toContain("decision: continue");
    expect(text.stdout).not.toContain("decision: proceed");

    const asJson = await hook(root, ["hook", "test", "Stop", "--input", stopInput, "--json"]);
    expect(JSON.parse(asJson.stdout)).toMatchObject({ kind: "hook_test", decision: "continue" });

    const log = await hook(root, ["hook", "log"]);
    expect(log.code).toBe(0);
    expect(log.stdout).toMatch(/Stop\s+-\s+1\s+continue\s/);
  });

  test("a trust file that others can write stops every hook", async () => {
    const root = createRoot();
    expect((await hook(root, ["hook", "trust", "guard"])).code).toBe(0);
    chmodSync(root.trustFile, 0o664);

    const listed = await hook(root, ["hook", "list", "--json"]);
    expect(listed.code).toBe(0);
    const doc = JSON.parse(listed.stdout);
    expect(doc.trust_refused).toBe(true);
    expect(doc.problems.length).toBeGreaterThan(0);

    const ran = JSON.parse((await hook(root, testArgs("--json"))).stdout);
    expect(ran).toMatchObject({ ran: 0, trust_refused: true });

    const trust = await hook(root, ["hook", "trust", "guard", "--json"]);
    expect(trust.code).toBe(1);
    expect(JSON.parse(trust.stdout)).toMatchObject({ code: "TrustFileRefused" });
  });

  test("a hook file with an unknown event is reported as a problem", async () => {
    const root = createRoot({ hooks: { Nope: [{ hooks: [{ type: "command", command: "true" }] }] } });

    const listed = await hook(root, ["hook", "list", "--json"]);
    expect(listed.code).toBe(0);
    const doc = JSON.parse(listed.stdout);
    expect(doc.hooks).toEqual([]);
    expect(doc.problems).toHaveLength(1);
    expect(doc.problems[0]).toMatchObject({ where: "hooks.Nope", message: 'unknown event "Nope"' });
    expect(doc.problems[0].file.endsWith(join(".fx", "hooks.json"))).toBe(true);

    const text = await hook(root, ["hook", "list"]);
    expect(text.stdout).toContain('unknown event "Nope"');
  });

  test("fx hook --help lists every subcommand", async () => {
    const root = createRoot();

    const help = await hook(root, ["hook", "--help"]);
    expect(help.code).toBe(0);
    const lines = help.stdout.split("\n");
    const subcommands: Array<[string, string]> = [
      ["list", "List the hooks for this workspace and whether each runs"],
      ["show ID", "Show one hook: its event, matcher, command, file, and trust"],
      ["trust ID", "Trust a hook so it runs; --all trusts every hook waiting for trust"],
      ["enable ID", "Let a disabled hook run again in this workspace"],
      ["disable ID", "Stop a hook from running in this workspace"],
      ["test EVENT", "Run the matching hooks for an event on a sample input, trusted or not, and show what they answered; the hook commands really run"],
      ["log", "Show the most recent hook runs: the event, how many hooks ran, and what they decided"],
    ];
    for (const [usage, description] of subcommands) {
      expect(lines.some((line) => line.includes(usage) && line.includes(description))).toBe(true);
    }

    const alias = await hook(root, ["hooks", "--help"]);
    expect(alias.code).toBe(0);
    expect(alias.stdout).toBe(help.stdout);
  });

  test("a hook file that is not valid JSON is a problem, and the other files still load", async () => {
    const root = createRoot();
    writeFileSync(
      profileFile(root, "hooks.json"),
      JSON.stringify({ hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "p1", command: "true" }] }] } }),
    );
    writeFileSync(join(root.workspace, ".fx", "hooks.json"), "{not json");

    const listed = await hook(root, ["hook", "list", "--json"]);
    expect(listed.code).toBe(0);
    const doc = JSON.parse(listed.stdout);
    expect(doc.hooks.map((entry: { id: string }) => entry.id)).toEqual(["p1"]);
    expect(doc.problems).toHaveLength(1);
    expect(doc.problems[0].file.endsWith(join(".fx", "hooks.json"))).toBe(true);
    expect(doc.problems[0].message).toBe("not valid JSON: SyntaxError");
  });

  test("an id used twice is skipped in the later file", async () => {
    const root = createRoot({
      hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "dup", command: "echo project >&2; exit 2" }] }] },
    });
    const profileHooks = profileFile(root, "hooks.json");
    writeFileSync(
      profileHooks,
      JSON.stringify({
        hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "dup", command: "echo profile >&2; exit 2" }] }] },
      }),
    );

    const listed = await hook(root, ["hook", "list", "--json"]);
    expect(listed.code).toBe(0);
    const doc = JSON.parse(listed.stdout);
    // The profile file is read first, so its `dup` is the one that runs.
    expect(doc.hooks).toHaveLength(1);
    expect(doc.hooks[0]).toMatchObject({ id: "dup", command: "echo profile >&2; exit 2" });
    expect(doc.problems).toHaveLength(1);
    expect(doc.problems[0].file.endsWith(join(".fx", "hooks.json"))).toBe(true);
    expect(doc.problems[0].message).toBe(`id "dup" is also used in ${profileHooks}; this hook is skipped`);
  });

  test("a failing hook set to block makes a deny", async () => {
    const root = createRoot({
      hooks: {
        PreToolUse: [
          {
            matcher: "shell",
            hooks: [{ type: "command", id: "blocker", command: "echo boom >&2; exit 1", on_failure: "block" }],
          },
        ],
      },
    });

    const ran = await hook(root, testArgs("--json"));
    expect(ran.code).toBe(0);
    const doc = JSON.parse(ran.stdout);
    expect(doc).toMatchObject({ kind: "hook_test", ran: 1, decision: "deny", decided_by: "blocker" });
    expect(doc.reason).toBe("blocker failed and is set to block on failure: exited with code 1: boom");
  });

  test("show lists the files a command names, and a change to one makes the hook changed", async () => {
    const root = createRoot({
      hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "check", command: "sh ./scripts/check.sh" }] }] },
    });
    const script = join(root.workspace, "scripts", "check.sh");
    mkdirSync(join(root.workspace, "scripts"), { recursive: true });
    writeFileSync(script, "echo ok\n");

    const shown = await hook(root, ["hook", "show", "check", "--json"]);
    expect(shown.code).toBe(0);
    const doc = JSON.parse(shown.stdout);
    expect(doc.hook.named_files).toEqual([script]);
    expect(doc.hook.named_files_dropped).toBe(0);

    expect((await hook(root, ["hook", "trust", "check"])).code).toBe(0);
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("check", "trusted"));

    // The trust covers the script's content: a change to it makes the trusted hook changed, so it does not run until trusted again.
    writeFileSync(script, "echo changed\n");
    expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow("check", "changed"));
  });

  test("a script that runs after an empty <& target and a | or & stays named, so a change to it needs trust again", async () => {
    // The bad `<&""` stops only `echo`: /bin/sh still runs `./a.sh` after the `|` or `&`.
    const commands: Record<string, string> = { pipe: 'echo <&"" | ./a.sh', background: "echo <&'' & ./a.sh; wait" };
    const root = createRoot({
      hooks: {
        PreToolUse: [
          { matcher: "shell", hooks: Object.entries(commands).map(([id, command]) => ({ type: "command", id, command })) },
        ],
      },
    });
    const script = join(root.workspace, "a.sh");
    writeFileSync(script, "exit 0\n");
    chmodSync(script, 0o755);

    for (const id of Object.keys(commands)) {
      const shown = await hook(root, ["hook", "show", id, "--json"]);
      expect(shown.code).toBe(0);
      expect(JSON.parse(shown.stdout).hook.named_files).toEqual([script]);
      expect((await hook(root, ["hook", "trust", id])).code).toBe(0);
    }

    writeFileSync(script, "echo changed\nexit 0\n");
    const listed = (await hook(root, ["hook", "list"])).stdout;
    for (const id of Object.keys(commands)) expect(listed).toMatch(statusRow(id, "changed"));
  });

  test("a script that <> opens, or whose name a >& descriptor shares, stays named, so a change to it needs trust again", async () => {
    // `sh <> ./a.sh` runs `./a.sh`, and the `1` of `2>&1` is a file descriptor, not the file `./1` that python3 runs.
    const commands: Record<string, [string, string]> = { rw: ["sh <> ./a.sh", "a.sh"], dup: ["python3 ./1 2>&1", "1"] };
    const root = createRoot({
      hooks: {
        PreToolUse: [
          { matcher: "shell", hooks: Object.entries(commands).map(([id, [command]]) => ({ type: "command", id, command })) },
        ],
      },
    });
    for (const [, file] of Object.values(commands)) writeFileSync(join(root.workspace, file), "exit 0\n");

    for (const [id, [, file]] of Object.entries(commands)) {
      const shown = await hook(root, ["hook", "show", id, "--json"]);
      expect(shown.code).toBe(0);
      expect(JSON.parse(shown.stdout).hook.named_files).toEqual([join(root.workspace, file)]);
      expect((await hook(root, ["hook", "trust", id])).code).toBe(0);
    }

    for (const [, file] of Object.values(commands)) writeFileSync(join(root.workspace, file), "echo changed\nexit 0\n");
    const listed = (await hook(root, ["hook", "list"])).stdout;
    for (const id of Object.keys(commands)) expect(listed).toMatch(statusRow(id, "changed"));
  });

  test("a script that a command writes and then runs after a file descriptor or a line continuation stays named", async () => {
    // /bin/sh runs the script in each, though the command also writes it: the digit before `<` or `>` is a file
    // descriptor, a line continuation joins `<` and `>` into `<>`, and the `1-` of `2>&1-` is a file descriptor too.
    const written = "false && echo x > ./a.sh; ";
    const commands: Record<string, [string, string]> = {
      rw: [`${written}sh 0<>./a.sh`, "a.sh"],
      dup: [`${written}sh 2>&1 ./a.sh`, "a.sh"],
      lead: [`${written}2>&1 ./a.sh`, "a.sh"],
      joined: [`${written}sh <\\\n> ./a.sh`, "a.sh"],
      moved: ["python3 ./1- 2>&1-", "1-"],
    };
    const root = createRoot({
      hooks: {
        PreToolUse: [
          { matcher: "shell", hooks: Object.entries(commands).map(([id, [command]]) => ({ type: "command", id, command })) },
        ],
      },
    });
    for (const [, file] of Object.values(commands)) writeFileSync(join(root.workspace, file), "exit 0\n");

    for (const [id, [, file]] of Object.entries(commands)) {
      const shown = await hook(root, ["hook", "show", id, "--json"]);
      expect(shown.code).toBe(0);
      expect({ id, named: JSON.parse(shown.stdout).hook.named_files }).toEqual({ id, named: [join(root.workspace, file)] });
      expect((await hook(root, ["hook", "trust", id])).code).toBe(0);
    }

    for (const [, file] of Object.values(commands)) writeFileSync(join(root.workspace, file), "echo changed\nexit 0\n");
    const listed = (await hook(root, ["hook", "list"])).stdout;
    for (const id of Object.keys(commands)) expect(listed).toMatch(statusRow(id, "changed"));
  });

  test("digits before a redirect that dash runs stay named though the command also writes them", async () => {
    // bash reads the `12` of each as a file descriptor, but dash, /bin/sh on Linux, reads a word: the script of
    // `sh`, or the program. So each runs ./12 there, and ./12 stays named though the command writes it.
    const written = "false && echo x > ./12; ";
    const commands: Record<string, [string, string[]]> = {
      runner: [`${written}sh 12>&1 ./a.sh`, ["12", "a.sh"]],
      out: [`${written}sh 12>./out`, ["12"]],
      lead: [`${written}12>&1 ./a.sh`, ["12", "a.sh"]],
    };
    const root = createRoot({
      hooks: {
        PreToolUse: [
          { matcher: "shell", hooks: Object.entries(commands).map(([id, [command]]) => ({ type: "command", id, command })) },
        ],
      },
    });
    for (const file of ["12", "a.sh"]) writeFileSync(join(root.workspace, file), "exit 0\n");

    for (const [id, [, files]] of Object.entries(commands)) {
      const shown = await hook(root, ["hook", "show", id, "--json"]);
      expect(shown.code).toBe(0);
      expect({ id, named: JSON.parse(shown.stdout).hook.named_files }).toEqual({
        id,
        named: files.map((file) => join(root.workspace, file)),
      });
      expect((await hook(root, ["hook", "trust", id])).code).toBe(0);
    }

    writeFileSync(join(root.workspace, "12"), "echo changed\nexit 0\n");
    const listed = (await hook(root, ["hook", "list"])).stdout;
    for (const id of Object.keys(commands)) expect(listed).toMatch(statusRow(id, "changed"));
  });

  test("a script that runs after an input redirect stays named though the command also writes it", async () => {
    // An input redirect before the program, or between sh and its script, hides neither: bash runs ./a.sh in each,
    // and dash runs ./12 where the digits come first.
    const commands: Record<string, [string, string[], string]> = {
      lead12: ["false && echo x > ./12; <./in.txt 12>&1 ./a.sh", ["12", "a.sh", "in.txt"], "12"],
      leadA: ["false && echo x > ./a.sh; <./in.txt 12>&1 ./a.sh", ["12", "a.sh", "in.txt"], "a.sh"],
      runner: ["false && echo x > ./a.sh; sh <./in.txt ./a.sh", ["a.sh", "in.txt"], "a.sh"],
      digits: ["false && echo x > ./a.sh; sh 12<./in.txt ./a.sh", ["12", "a.sh", "in.txt"], "a.sh"],
    };
    const root = createRoot({
      hooks: {
        PreToolUse: [
          { matcher: "shell", hooks: Object.entries(commands).map(([id, [command]]) => ({ type: "command", id, command })) },
        ],
      },
    });
    const files = ["12", "a.sh", "in.txt"];
    for (const file of files) writeFileSync(join(root.workspace, file), "exit 0\n");

    for (const [id, [, named]] of Object.entries(commands)) {
      const shown = await hook(root, ["hook", "show", id, "--json"]);
      expect(shown.code).toBe(0);
      expect({ id, named: JSON.parse(shown.stdout).hook.named_files }).toEqual({
        id,
        named: named.map((file) => join(root.workspace, file)),
      });
      expect((await hook(root, ["hook", "trust", id])).code).toBe(0);
    }

    // A change to the file each command writes and runs needs trust again.
    for (const [id, [, , written]] of Object.entries(commands)) {
      writeFileSync(join(root.workspace, written), `echo changed ${id}\nexit 0\n`);
      expect((await hook(root, ["hook", "list"])).stdout).toMatch(statusRow(id, "changed"));
      writeFileSync(join(root.workspace, written), "exit 0\n");
    }
  });

  test("a script that a shell reads from its input stays named though the command also writes it", async () => {
    // sh, dash, and bash read ./a.sh as the script in each command: an input redirect before sh, in a subshell,
    // after the group around sh, or after sh's arguments feeds sh.
    const commands: Record<string, string> = {
      lead: "false && echo x > ./a.sh; <./a.sh sh",
      fd0: "false && echo x > ./a.sh; 0<./a.sh sh",
      subshell: "false && echo x > ./a.sh; (<./a.sh sh)",
      group: "false && echo x > ./a.sh; { sh; } <./a.sh",
      operand: "false && echo x > ./a.sh; sh -s foo <./a.sh",
    };
    // `;` ends sh, so cat only reads ./in.txt, and the written ./in.txt is state.
    const stale = "false && echo x > ./in.txt; sh; <./in.txt cat";
    const root = createRoot({
      hooks: {
        PreToolUse: [
          {
            matcher: "shell",
            hooks: [
              ...Object.entries(commands).map(([id, command]) => ({ type: "command", id, command })),
              { type: "command", id: "stale", command: stale },
            ],
          },
        ],
      },
    });
    for (const file of ["a.sh", "in.txt"]) writeFileSync(join(root.workspace, file), "exit 0\n");

    for (const id of Object.keys(commands)) {
      const shown = await hook(root, ["hook", "show", id, "--json"]);
      expect(shown.code).toBe(0);
      expect({ id, named: JSON.parse(shown.stdout).hook.named_files }).toEqual({ id, named: [join(root.workspace, "a.sh")] });
      expect((await hook(root, ["hook", "trust", id])).code).toBe(0);
    }
    const shownStale = await hook(root, ["hook", "show", "stale", "--json"]);
    expect(shownStale.code).toBe(0);
    expect(JSON.parse(shownStale.stdout).hook.named_files).toEqual([]);

    // A change to ./a.sh needs trust again for each command that runs it.
    writeFileSync(join(root.workspace, "a.sh"), "echo changed\nexit 0\n");
    const listed = (await hook(root, ["hook", "list"])).stdout;
    for (const id of Object.keys(commands)) expect(listed).toMatch(statusRow(id, "changed"));
  });

  test(
    "SIGINT to fx hook test ends fx and the hook's process group",
    async () => {
      const root = createRoot();
      const pidFile = join(root.workspace, "hook.pid");
      const fifo = join(root.workspace, "hook.fifo");
      makeFifo(fifo);
      writeFileSync(
        join(root.workspace, ".fx", "hooks.json"),
        JSON.stringify({
          hooks: {
            PreToolUse: [
              {
                matcher: "shell",
                hooks: [{ type: "command", id: "sleepy", command: `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`, timeout: 60 }],
              },
            ],
          },
        }),
      );
      expect((await hook(root, ["hook", "trust", "sleepy"])).code).toBe(0);

      // The hook writes its pid before it sleeps, and it holds the FIFO open until its last process exits.
      const hookGone = untilWritersGone(fifo);
      const child = startFx(root, testArgs());
      const fxExited = childExited(child);
      try {
        await untilChange(root.workspace, () => pidWritten(pidFile));
        const pid = Number(readFileSync(pidFile, "utf8").trim());
        expect(processGroupAlive(pid)).toBe(true);

        child.kill("SIGINT");
        expect(await fxExited).toBe(true);
        // Each process the hook started holds the FIFO open, so end of file means all have exited (a group check races the exit).
        expect(await hookGone).toBe(true);
      } finally {
        if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
      }
    },
    60_000,
  );

  // A shell starts a background job with SIGINT ignored, and fx keeps that setting: a SIGINT does not stop the
  // hook. The hook appends a line while it runs, so the test waits for those lines, not for a fixed delay.
  test(
    "a SIGINT that fx starts ignored leaves the hook running; SIGTERM then ends fx and the hook's process group",
    async () => {
      const root = createRoot();
      const pidFile = join(root.workspace, "hook.pid");
      const beatFile = join(root.workspace, "hook.beat");
      const fifo = join(root.workspace, "hook.fifo");
      makeFifo(fifo);
      writeFileSync(
        join(root.workspace, ".fx", "hooks.json"),
        JSON.stringify({
          hooks: {
            PreToolUse: [
              {
                matcher: "shell",
                hooks: [
                  {
                    type: "command",
                    id: "beating",
                    command: `exec 3> '${fifo}'; echo $$ > '${pidFile}'; while :; do echo beat >> '${beatFile}'; sleep 0.05; done`,
                    timeout: 60,
                  },
                ],
              },
            ],
          },
        }),
      );

      const hookGone = untilWritersGone(fifo);
      const child = startFx(root, testArgs(), { ignoreInt: true });
      const fxExited = childExited(child);
      try {
        await untilChange(root.workspace, () => pidWritten(pidFile));
        const pid = Number(readFileSync(pidFile, "utf8").trim());
        await untilChange(root.workspace, () => lineCount(beatFile) >= 1);

        const beats = lineCount(beatFile);
        child.kill("SIGINT");
        // The hook keeps beating after the SIGINT, so fx neither stopped the hook nor exited.
        await untilChange(root.workspace, () => lineCount(beatFile) >= beats + 3);
        expect(child.exitCode).toBeNull();
        expect(child.signalCode).toBeNull();
        expect(processGroupAlive(pid)).toBe(true);

        child.kill("SIGTERM");
        expect(await fxExited).toBe(true);
        // Each process the hook started holds the FIFO open, so end of file means all have exited (a group check races the exit).
        expect(await hookGone).toBe(true);
      } finally {
        if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
      }
    },
    60_000,
  );
});

// The profile folder's file of a name, such as hooks.json.
function profileFile(root: Root, name: string): string {
  return join(root.env.FX_HOME as string, name);
}
