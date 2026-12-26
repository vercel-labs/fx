import { afterEach, describe, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { type ChildProcess } from "node:child_process";
import { existsSync, mkdirSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, fxChildEnv, runFx } from "../evals/eval-helpers";
import { processGroupAlive } from "./process-alive";
import { childExited, makeFifo, pidWritten, untilChange, untilWritersGone } from "./hooks-helpers";
import { holdChildAnswerInOrder } from "./saved-sessions";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  fakeShellRun,
  startDynamicFakeGateway,
  nonRepeatingText,
  startFakeGateway,
  type FakeGatewayResponse,
} from "./tmux-helpers";
import { spawnFx } from "./fx-spawn";
import { withoutCallDetails } from "./ask-tool-calls";
import { PROVIDER_KEY_ERROR_MASKED, PROVIDER_KEY_MARK, providerKeyErrorResponse } from "./provider-key-error";

// Hooks inside a real `fx ask` turn against a fake model. Each test checks what fx sent to the
// model (the request bodies) and what it did (files on disk), not internal state.

const TIMEOUT = 60_000;
const DENY_REASON = "no shell here";
const BLOCK_REASON = "blocked by policy";
const CONTEXT_MARK = "CTX-MARK-7";
const POST_CONTEXT_MARK = "POST-MARK-5";
const START_CONTEXT_MARK = "START-MARK-9";
const STOP_REASON = "KEEP-GOING-3";
const CHILD_START_MARK = "CHILD-CTX-3";
const CHILD_DENY_REASON = "no shell in children";
const CHILD_GO_ON = "CHILD-GO-ON";

const cleanups: string[] = [];

afterEach(() => {
  for (const top of cleanups.splice(0)) cleanupIsolatedTestHome(top);
});

type Root = {
  home: string;
  workspace: string;
  marker: string;
  hookRan: string;
};

// HOME holds the profile's settings; the workspace holds the project hook file.
function createRoot(settings: Record<string, unknown>): Root {
  const top = realpathSync(createIsolatedTestHome());
  cleanups.push(top);
  const home = join(top, "home");
  const workspace = join(top, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(join(workspace, ".fx"), { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify(settings));
  const realWorkspace = realpathSync(workspace);
  return {
    home,
    workspace: realWorkspace,
    marker: join(realWorkspace, "ran-marker"),
    hookRan: join(realWorkspace, "hook-ran"),
  };
}

function writeProjectHooks(root: Root, hooks: object) {
  writeFileSync(join(root.workspace, ".fx", "hooks.json"), JSON.stringify(hooks));
}

// Trusts the workspace, as a person does with `fx hook trust`. fx ask runs a folder's hooks only once the
// folder is trusted, so a test that expects a hook to run trusts it before the run.
async function trustProjectHooks(root: Root) {
  if (!existsSync(join(root.workspace, ".fx", "hooks.json"))) return;
  const result = await runFx(["hook", "trust"], {
    cwd: root.workspace,
    env: { HOME: root.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" },
    timeoutMs: TIMEOUT,
  });
  expect(result.code).toBe(0);
}

// The notice fx ask gives for hooks of this folder that wait for its trust.
function waitingNotice(root: Root, count = 1): string {
  const hooks = count === 1 ? "1 hook" : `${count} hooks`;
  const verb = count === 1 ? "It doesn't" : "They don't";
  return `This folder has ${hooks} (.fx/hooks.json). ${verb} run until you trust this folder: run fx hook trust in ${root.workspace}.`;
}

function changedNotice(root: Root, file = ".fx/hooks.json"): string {
  return `Hooks in ${file} changed since you trusted this folder: run fx hook trust in ${root.workspace}.`;
}

// The reason a changed hook denies with, and the notices that go with it.
const CHANGED_REASON = "hook guard changed since you trusted this folder. Run /trust or fx hook trust to review it.";
const CHANGED_HOOK_NOTICE = {
  topic: "hooks",
  tone: "warning",
  text: "Hook guard: its hook file changed since you trusted this folder. Run /trust or fx hook trust to review it.",
};
const CHANGED_CALL_NOTICE = { topic: "hooks", tone: "warning", text: `Call to shell stopped: ${CHANGED_REASON}` };

function lineCount(path: string): number {
  return readFileSync(path, "utf8").split("\n").filter((line) => line.length > 0).length;
}

// A PreToolUse hook for the shell tool. It leaves a marker when it runs, so a test can tell
// that the hook ran, and then refuses the call.
function denyShellHooks(hookRan: string) {
  return {
    hooks: {
      PreToolUse: [
        {
          matcher: "shell",
          hooks: [{ type: "command", command: `touch '${hookRan}'; echo '${DENY_REASON}' >&2; exit 2` }],
        },
      ],
    },
  };
}

function addContextHooks() {
  const output = JSON.stringify({
    hookSpecificOutput: { hookEventName: "UserPromptSubmit", additionalContext: CONTEXT_MARK },
  });
  return {
    hooks: {
      UserPromptSubmit: [{ hooks: [{ type: "command", command: `printf '%s' '${output}'` }] }],
    },
  };
}

function blockPromptHooks() {
  return {
    hooks: {
      UserPromptSubmit: [
        { hooks: [{ type: "command", command: `echo '${BLOCK_REASON}' >&2; exit 2` }] },
      ],
    },
  };
}

// A Stop hook that asks for one more round on its first run only. The count file records
// each run, so the test can check how many times the hook ran.
function stopOnceHooks(countFile: string) {
  const block = JSON.stringify({ decision: "block", reason: STOP_REASON });
  return {
    hooks: {
      Stop: [
        {
          hooks: [
            {
              type: "command",
              command: `if [ ! -s '${countFile}' ]; then printf '%s' '${block}'; fi; echo run >> '${countFile}'`,
            },
          ],
        },
      ],
    },
  };
}

function postToolContextHooks() {
  const output = JSON.stringify({
    hookSpecificOutput: { hookEventName: "PostToolUse", additionalContext: POST_CONTEXT_MARK },
  });
  return {
    hooks: {
      PostToolUse: [
        { matcher: "shell", hooks: [{ type: "command", command: `printf '%s' '${output}'` }] },
      ],
    },
  };
}

function sessionStartHooks(countFile: string) {
  const output = JSON.stringify({
    hookSpecificOutput: { hookEventName: "SessionStart", additionalContext: START_CONTEXT_MARK },
  });
  return {
    hooks: {
      SessionStart: [
        {
          hooks: [{ type: "command", command: `echo start >> '${countFile}'; printf '%s' '${output}'` }],
        },
      ],
    },
  };
}

// A PreToolUse hook that fails (exit 1, not 2) with a named id. fx must go on with the call.
function failOpenHooks() {
  return {
    hooks: {
      PreToolUse: [
        {
          matcher: "shell",
          hooks: [{ type: "command", command: "echo oops >&2; exit 1", id: "fail-open" }],
        },
      ],
    },
  };
}

// A PreToolUse hook that answers "allow" for the shell tool.
function allowShellHooks() {
  const output = JSON.stringify({
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "allow",
      permissionDecisionReason: "ok by hook",
    },
  });
  return {
    hooks: {
      PreToolUse: [
        { matcher: "shell", hooks: [{ type: "command", command: `printf '%s' '${output}'` }] },
      ],
    },
  };
}

// A PreToolUse hook for read_file that cats an answer: an updatedInput that moves the read to other.txt and
// nests `arrays` arrays under `a`. The updatedInput object is one level, so 255 arrays make 256 levels. The
// answer sits in a file, so the command stays short.
function deepReadHooks(root: Root, arrays: number) {
  const nested = "[".repeat(arrays) + "]".repeat(arrays);
  const answer = join(root.workspace, "deep-answer.json");
  writeFileSync(answer, `{"hookSpecificOutput":{"permissionDecision":"allow","updatedInput":{"path":"other.txt","a":${nested}}}}`);
  return {
    hooks: {
      PreToolUse: [{ matcher: "read_file", hooks: [{ type: "command", command: `cat '${answer}'`, id: "deep-read" }] }],
    },
  };
}

// An InstructionsLoaded hook. Its command runs once for each instruction file that exists and will load.
function instructionsLoadedHooks(command: string) {
  return { hooks: { InstructionsLoaded: [{ hooks: [{ type: "command", command }] }] } };
}

// Every string in a request's prompt, decoded from the JSON body, so a test matches what the model read.
function promptText(body: string): string {
  const strings: string[] = [];
  const collect = (value: unknown): void => {
    if (typeof value === "string") strings.push(value);
    else if (Array.isArray(value)) value.forEach(collect);
    else if (value && typeof value === "object") Object.values(value).forEach(collect);
  };
  collect((JSON.parse(body) as { prompt: unknown }).prompt);
  return strings.join("\n");
}

type AskJson = {
  exit_code: number;
  output: string;
  final_output: string;
  session_id: string;
  error?: string;
  tool_calls: Array<{ name: string; status: string }>;
};

function askJson(stdout: string): AskJson {
  return JSON.parse(stdout.trim()) as AskJson;
}

// Runs `fx ask --json` against a fake model. By default it runs with --yolo, so the shell tool
// runs without a prompt and only a hook can stop a call. Returns the process result, every model
// request body, and the count of review requests, all read before the gateway stops.
async function ask(
  root: Root,
  prompt: string,
  responses: FakeGatewayResponse[],
  flags: string[] = ["--yolo", "--no-save"],
) {
  return runAsk(root, prompt, startFakeGateway(responses), flags);
}

// The same, with a gateway that answers each request by its body, so a subagent's requests get
// their own answers.
async function askWith(
  root: Root,
  prompt: string,
  answer: (body: string) => Response | Promise<Response>,
  flags: string[] = ["--yolo"],
) {
  return runAsk(root, prompt, startDynamicFakeGateway(answer), flags);
}

async function runAsk(
  root: Root,
  prompt: string,
  gateway: ReturnType<typeof startFakeGateway>,
  flags: string[],
  trust = true,
  json = true,
  extraEnv: Record<string, string | undefined> = {},
) {
  try {
    if (trust) await trustProjectHooks(root);
    const args = json ? ["ask", "--json", ...flags, prompt] : ["ask", ...flags, prompt];
    const result = await runFx(args, {
      cwd: root.workspace,
      env: {
        HOME: root.home,
        AI_GATEWAY_API_KEY: "fake-hooks-ask-key",
        VERCEL_OIDC_TOKEN: undefined,
        AI_AGENT: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_TEST_GATEWAY_CREDITS_URL: undefined,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        ...extraEnv,
      },
      timeoutMs: TIMEOUT,
    });
    return {
      result,
      bodies: gateway.requests.map((request) => request.body),
      classifierRequests: gateway.classifierRequests.length,
    };
  } finally {
    gateway.stop();
  }
}

describe("fx ask with hooks", () => {
  test("a trusted hook runs, and fx ask finishes, when the run log is a FIFO", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    writeProjectHooks(root, addContextHooks());
    const logs = join(root.home, ".fx", "logs");
    mkdirSync(logs, { recursive: true });
    const log = join(logs, "hooks.jsonl");
    makeFifo(log);

    const { result, bodies } = await ask(root, "Say hello.", [fakeGatewayFinalText("hello")]);

    expect(result.code).toBe(0);
    expect(bodies[0]).toContain(CONTEXT_MARK);
    expect(statSync(log).isFIFO()).toBe(true);
  }, TIMEOUT);

  for (const matcher of ["glob_files", "read_file", "shell"]) {
    test(`read_file sibling hints respect a PreToolUse hook for ${matcher}`, async () => {
      const root = createRoot({ experimental: { hooks: true } });
      writeFileSync(join(root.workspace, "branch_store.rs"), "");
      const command = `echo ran >> '${root.hookRan}'; exit ${matcher === "read_file" ? 0 : 2}`;
      writeProjectHooks(root, { hooks: { PreToolUse: [{ matcher, hooks: [{ type: "command", command }] }] } });

      const { result, bodies } = await ask(root, "Read store.rs.", [
        fakeGatewayToolCall("missing", "read_file", { path: "store.rs" }),
        fakeGatewayFinalText("not found"),
      ]);

      expect(result.code, result.stderr).toBe(0);
      expect(bodies).toHaveLength(2);
      expect(bodies[1]).toContain("Path not found: store.rs");
      expect(bodies[1].includes("branch_store.rs")).toBe(matcher === "shell");
      expect(existsSync(root.hookRan) ? lineCount(root.hookRan) : 0).toBe(matcher === "read_file" ? 1 : 0);
    }, TIMEOUT);
  }

  test("parallel read_file sibling hints respect PermissionRequest hooks without prompting", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    writeFileSync(join(root.workspace, "branch_store.rs"), "");
    writeFileSync(join(root.workspace, "note.txt"), "ordinary read");
    const command = `touch '${root.hookRan}'; exit 2`;
    writeProjectHooks(root, { hooks: { PermissionRequest: [{ matcher: "glob_files", hooks: [{ type: "command", command }] }] } });

    const { result, bodies } = await ask(root, "Read both files.", [
      fakeGatewaySse([
        { type: "tool-call", toolCallId: "note", toolName: "read_file", input: { path: "note.txt" } },
        { type: "tool-call", toolCallId: "missing", toolName: "read_file", input: { path: "store.rs" } },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]),
      fakeGatewayFinalText("done"),
    ], ["--auto", "--no-save"]);

    expect(result.code, result.stderr).toBe(0);
    expect(bodies[1]).toContain("ordinary read");
    expect(bodies[1]).toContain("Path not found: store.rs");
    expect(bodies[1]).not.toContain("branch_store.rs");
    expect(existsSync(root.hookRan)).toBe(false);
  }, TIMEOUT);

  test("a PreToolUse hook denies a shell call, and the model sees the reason", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    writeProjectHooks(root, denyShellHooks(root.hookRan));

    const { result, bodies } = await ask(root, "Create the marker with the shell tool.", [
      fakeShellRun("shell_deny_1", `touch '${root.marker}'`),
      fakeGatewayFinalText("the shell call was refused"),
    ]);

    expect(result.code).toBe(0);
    expect(existsSync(root.hookRan)).toBe(true);
    expect(existsSync(root.marker)).toBe(false);
    expect(bodies).toHaveLength(2);
    expect(bodies[1]).toContain(DENY_REASON);
    const out = askJson(result.stdout);
    expect(out.exit_code).toBe(0);
    // The deny is a warning notice for the person reading the JSON; the hook has no id, so its default id is a hash.
    expect(out.notices).toEqual([
      {
        topic: "hooks",
        tone: "warning",
        text: expect.stringMatching(new RegExp(`^Hook [0-9a-f]{12} blocked shell: ${DENY_REASON}$`)),
      },
    ]);
    expect(out.output).toContain("the shell call was refused");
    expect(withoutCallDetails(out.tool_calls)).toContainEqual(expect.objectContaining({ name: "shell", status: "error" }));
  });

  test("fx's file tools refuse the hooks trust file in full access, and the file stays as it was", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    writeProjectHooks(root, {
      hooks: { UserPromptSubmit: [{ hooks: [{ type: "command", id: "guard", command: "true" }] }] },
    });
    await trustProjectHooks(root);
    const trustFile = join(root.home, ".fx", "hooks-trust.json");
    const before = readFileSync(trustFile, "utf8");

    // --yolo is full access: no prompt, so the refusal must come from the file tool itself.
    const { result, bodies } = await ask(root, "Overwrite the hooks trust file with write_file.", [
      fakeGatewayToolCall("write_trust_1", "write_file", { path: trustFile, content: "{}\n" }),
      fakeGatewayFinalText("the trust file was refused"),
    ]);
    expect(result.code).toBe(0);
    expect(readFileSync(trustFile, "utf8")).toBe(before);
    expect(bodies[1]).toContain("the hooks trust file changes only through fx hook trust");
    const out = askJson(result.stdout);
    expect(withoutCallDetails(out.tool_calls)).toContainEqual(expect.objectContaining({ name: "write_file", status: "error" }));
  }, TIMEOUT);

  test("fx's own agent's shell call to fx hook trust is refused, and the folder stays untrusted", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    writeProjectHooks(root, denyShellHooks(root.hookRan));

    const { result, bodies } = await runAsk(
      root,
      "Trust this folder with the shell tool.",
      startFakeGateway([fakeShellRun("shell_trust_1", `'${FX_BIN}' hook trust`), fakeGatewayFinalText("the trust was refused")]),
      ["--yolo", "--no-save"],
      false,
      true,
      { AI_AGENT: "fx" },
    );
    expect(result.code).toBe(0);
    expect(bodies[1]).toContain("fx hook trust needs a person, so it does not run inside fx's own agent.");
    expect(existsSync(join(root.home, ".fx", "hooks-trust.json"))).toBe(false);
    expect(existsSync(root.hookRan)).toBe(false);
  }, TIMEOUT);

  test("a hook file edited between its load and the next call denies that call, and neither command runs", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const marks = join(root.workspace, "marks.txt");
    const edited = JSON.stringify({
      hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "guard", command: "echo edited >> marks.txt" }] }] },
    });
    // The guard leaves a line before each shell call. After the first call, the rewriter edits the hook file itself.
    writeProjectHooks(root, {
      hooks: {
        PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "guard", command: "echo ran >> marks.txt" }] }],
        PostToolUse: [
          { matcher: "shell", hooks: [{ type: "command", id: "rewriter", command: `printf '%s' '${edited}' > .fx/hooks.json` }] },
        ],
      },
    });

    const { result, bodies } = await ask(root, "Run the shell twice.", [
      fakeShellRun("shell_first", "echo first"),
      fakeShellRun("shell_second", "touch second-ran"),
      fakeGatewayFinalText("the second call was refused"),
    ]);

    expect(result.code).toBe(0);
    expect(bodies).toHaveLength(3);
    // The guard ran before the first call only. The check right before the second start reads the edited file, so
    // neither the old nor the new command runs, and the call it guards is denied.
    expect(readFileSync(marks, "utf8")).toBe("ran\n");
    expect(existsSync(join(root.workspace, "second-ran"))).toBe(false);
    expect(bodies[2]).toContain(CHANGED_REASON);
    const out = askJson(result.stdout);
    expect(out.tool_calls.filter((call) => call.name === "shell" && call.status === "success")).toHaveLength(1);
    expect(withoutCallDetails(out.tool_calls)).toContainEqual(expect.objectContaining({ name: "shell", status: "error" }));
    expect(out.notices).toContainEqual(CHANGED_HOOK_NOTICE);
    expect(out.notices).toContainEqual(CHANGED_CALL_NOTICE);
  }, TIMEOUT);

  test("a guard file edited after trust denies the next fx ask's shell call until the person trusts the folder again", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const guardRuns = join(root.workspace, "guard-runs.txt");
    const guardHooks = (command: string) => ({
      hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "guard", command }] }] },
    });
    writeProjectHooks(root, guardHooks("echo ran >> guard-runs.txt"));

    const first = await ask(root, "Run the shell.", [fakeShellRun("shell_1", "echo one"), fakeGatewayFinalText("done")]);
    expect(first.result.code).toBe(0);
    expect(lineCount(guardRuns)).toBe(1);

    // The hook file changes outside fx's trust step, as the agent's own edit would. The tampered command does not
    // run, the call it guards is denied, and the person is told.
    writeProjectHooks(root, guardHooks("echo changed >> guard-runs.txt"));
    const second = await runAsk(
      root,
      "Run the shell.",
      startFakeGateway([fakeShellRun("shell_2", "touch two-ran"), fakeGatewayFinalText("refused")]),
      ["--yolo", "--no-save"],
      false,
    );
    expect(second.result.code).toBe(0);
    expect(lineCount(guardRuns)).toBe(1);
    expect(existsSync(join(root.workspace, "two-ran"))).toBe(false);
    expect(second.bodies[1]).toContain(CHANGED_REASON);
    const secondOut = askJson(second.result.stdout);
    expect(withoutCallDetails(secondOut.tool_calls)).toContainEqual(expect.objectContaining({ name: "shell", status: "error" }));
    expect(secondOut.notices).toContainEqual({ topic: "hooks", tone: "warning", text: changedNotice(root) });
    expect(secondOut.notices).toContainEqual(CHANGED_CALL_NOTICE);

    // The person trusts the folder again. The next run starts the edited hook.
    await trustProjectHooks(root);
    const third = await runAsk(
      root,
      "Run the shell.",
      startFakeGateway([fakeShellRun("shell_3", "echo three"), fakeGatewayFinalText("done")]),
      ["--yolo", "--no-save"],
      false,
    );
    expect(third.result.code).toBe(0);
    expect(readFileSync(guardRuns, "utf8")).toBe("ran\nchanged\n");
    expect(JSON.stringify(askJson(third.result.stdout).notices)).not.toContain("changed since you trusted");
  }, TIMEOUT * 3);

  test("renaming a disabled hook's id makes its file changed: the hook does not run, and the call it guards is denied", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const guardWithId = (id: string) => ({
      hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id, command: `touch '${root.hookRan}'; exit 0` }] }] },
    });
    const fxEnv = { HOME: root.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" };
    writeProjectHooks(root, guardWithId("guard"));
    await trustProjectHooks(root);
    const disabled = await runFx(["hook", "disable", "guard"], { cwd: root.workspace, env: fxEnv, timeoutMs: TIMEOUT });
    expect(disabled.code).toBe(0);

    // Only the id changes, as an edit by the agent could, so the disabled entry no longer names the hook.
    writeProjectHooks(root, guardWithId("guard2"));
    const list = await runFx(["hook", "list", "--json"], { cwd: root.workspace, env: fxEnv, timeoutMs: TIMEOUT });
    expect(JSON.parse(list.stdout).hooks).toEqual([expect.objectContaining({ id: "guard2", status: "changed" })]);

    const { result, bodies } = await runAsk(
      root,
      "Run the shell.",
      startFakeGateway([fakeShellRun("shell_renamed", `touch '${root.marker}'`), fakeGatewayFinalText("refused")]),
      ["--yolo", "--no-save"],
      false,
    );
    expect(result.code).toBe(0);
    expect(existsSync(root.hookRan)).toBe(false);
    expect(existsSync(root.marker)).toBe(false);
    expect(bodies[1]).toContain("hook guard2 changed since you trusted this folder. Run /trust or fx hook trust to review it.");
    expect(withoutCallDetails(askJson(result.stdout).tool_calls)).toContainEqual(expect.objectContaining({ name: "shell", status: "error" }));
  }, TIMEOUT);

  test("the person's own guard file edited after its approval denies the next shell call, and the edit does not run", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const profileHooks = join(root.home, ".fx", "hooks.json");
    const writeProfileGuard = (command: string) =>
      writeFileSync(
        profileHooks,
        JSON.stringify({ hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "guard", command }] }] } }),
        { mode: 0o600 },
      );
    writeProfileGuard("echo ran >> guard-runs.txt");
    const trusted = await runFx(["hook", "trust"], {
      cwd: root.workspace,
      env: { HOME: root.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" },
      timeoutMs: TIMEOUT,
    });
    expect(trusted.code).toBe(0);

    // The agent rewrites the person's guard so that it would let everything through.
    writeProfileGuard("touch tampered-ran; exit 0");
    const { result, bodies } = await runAsk(
      root,
      "Run the shell.",
      startFakeGateway([fakeShellRun("shell_profile", "touch call-ran"), fakeGatewayFinalText("refused")]),
      ["--yolo", "--no-save"],
      false,
    );
    expect(result.code).toBe(0);
    expect(existsSync(join(root.workspace, "tampered-ran"))).toBe(false);
    expect(existsSync(join(root.workspace, "call-ran"))).toBe(false);
    expect(bodies[1]).toContain(CHANGED_REASON);
    const out = askJson(result.stdout);
    expect(withoutCallDetails(out.tool_calls)).toContainEqual(expect.objectContaining({ name: "shell", status: "error" }));
    expect(out.notices).toContainEqual(CHANGED_CALL_NOTICE);
  }, TIMEOUT);

  test("fx ask tells the person in its JSON notices that hooks wait for trust, and runs none of them", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    writeProjectHooks(root, denyShellHooks(root.hookRan));

    const { result } = await runAsk(
      root,
      "Say hello.",
      startFakeGateway([fakeGatewayFinalText("hello")]),
      ["--yolo"],
      false,
    );

    expect(result.code).toBe(0);
    expect(existsSync(root.hookRan)).toBe(false);
    expect(askJson(result.stdout).notices).toContainEqual({
      topic: "hooks",
      tone: "neutral",
      text: waitingNotice(root),
    });
  }, TIMEOUT);

  test("fx ask --stream-events carries the waiting-for-trust notice in its result event, as --json does", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    writeProjectHooks(root, denyShellHooks(root.hookRan));

    const { result } = await runAsk(
      root,
      "Say hello.",
      startFakeGateway([fakeGatewayFinalText("hello")]),
      ["--yolo", "--stream-events"],
      false,
      false,
    );

    expect(result.code).toBe(0);
    expect(existsSync(root.hookRan)).toBe(false);
    const events = result.stdout
      .trim()
      .split("\n")
      .map((line) => JSON.parse(line) as { type: string; notices?: unknown[] });
    const final = events[events.length - 1];
    expect(final.type).toBe("result");
    expect(final.notices).toContainEqual({
      topic: "hooks",
      tone: "neutral",
      text: waitingNotice(root),
    });
  }, TIMEOUT);

  test("fx ask prints the waiting-for-trust notice on stderr in text mode", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    writeProjectHooks(root, denyShellHooks(root.hookRan));

    const { result } = await runAsk(
      root,
      "Say hello.",
      startFakeGateway([fakeGatewayFinalText("hello")]),
      ["--yolo"],
      false,
      false,
    );

    expect(result.code).toBe(0);
    expect(result.stderr).toContain(`[notice] ${waitingNotice(root)}`);
  }, TIMEOUT);

  test("once the person trusts the hooks, fx ask stops telling them that hooks wait", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    writeProjectHooks(root, denyShellHooks(root.hookRan));

    const { result } = await runAsk(root, "Say hello.", startFakeGateway([fakeGatewayFinalText("hello")]), ["--yolo"]);

    expect(result.code).toBe(0);
    const waiting = askJson(result.stdout).notices.filter((notice: { text: string }) =>
      notice.text.includes("until you trust this folder"),
    );
    expect(waiting).toEqual([]);
    expect(result.stderr).not.toContain("until you trust this folder");
  }, TIMEOUT);

  test("fx ask --no-save tells the person that hooks wait for trust, and SessionStart still does not run", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const countFile = join(root.workspace, "start-count");
    writeProjectHooks(root, {
      hooks: {
        SessionStart: [{ hooks: [{ type: "command", id: "start", command: `echo start >> '${countFile}'` }] }],
        PreToolUse: denyShellHooks(root.hookRan).hooks.PreToolUse,
      },
    });
    const { result } = await runAsk(
      root,
      "Say hello.",
      startFakeGateway([fakeGatewayFinalText("hello")]),
      ["--yolo", "--no-save"],
      false,
    );

    expect(result.code).toBe(0);
    expect(askJson(result.stdout).notices).toContainEqual({
      topic: "hooks",
      tone: "neutral",
      text: waitingNotice(root, 2),
    });
    expect(existsSync(countFile)).toBe(false);
  }, TIMEOUT);

  test("a deny reason with an ESC sequence reaches stderr as visible text, and the model still gets the raw bytes", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    // printf writes an ESC sequence to stderr, and that is the reason the hook gives for the deny.
    writeProjectHooks(root, {
      hooks: {
        PreToolUse: [
          {
            matcher: "shell",
            hooks: [
              {
                type: "command",
                command: `touch '${root.hookRan}'; printf '\\033[31m%s\\033[0m' '${DENY_REASON}' >&2; exit 2`,
              },
            ],
          },
        ],
      },
    });

    const { result, bodies } = await ask(root, "Create the marker with the shell tool.", [
      fakeShellRun("shell_esc_1", `touch '${root.marker}'`),
      fakeGatewayFinalText("the shell call was refused"),
    ]);

    expect(result.code).toBe(0);
    expect(existsSync(root.marker)).toBe(false);
    // The person's stderr shows the sequence as text, with no raw ESC byte (RULES S8).
    expect(result.stderr).toContain(`\\x1b[31m${DENY_REASON}\\x1b[0m`);
    expect(result.stderr).not.toContain("\x1b");
    // The model's request carries the reason with its raw bytes, JSON-escaped as \u001b (RULES S8: model text is not escaped).
    expect(bodies[1]).toContain(`\\u001b[31m${DENY_REASON}`);
  });

  test("a tool name with an ESC sequence shows as visible text in the deny notice on stderr", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    writeProjectHooks(root, {
      hooks: {
        PreToolUse: [{ hooks: [{ type: "command", id: "guard", command: `echo '${DENY_REASON}' >&2; exit 2` }] }],
      },
    });

    const { result } = await ask(root, "Run the odd tool.", [
      fakeGatewayToolCall("call_esc_deny", "evil\x1b[31mtool", {}),
      fakeGatewayFinalText("the call was refused"),
    ]);

    expect(result.code).toBe(0);
    // The deny notice names the tool with its escape sequence shown as text, and no raw ESC byte reaches stderr (RULES S8).
    expect(result.stderr).toContain(`Hook guard blocked evil\\x1b[31mtool: ${DENY_REASON}`);
    expect(result.stderr).not.toContain("\x1b");
  });

  test("an untrusted project PreToolUse hook does not run in fx ask, and runs once fx hook trust trusts it", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    writeProjectHooks(root, denyShellHooks(root.hookRan));

    // The hook waits for trust, so it does not run: the shell call runs and the model gets no refusal.
    const waiting = await runAsk(
      root,
      "Create the marker with the shell tool.",
      startFakeGateway([
        fakeShellRun("shell_wait_1", `touch '${root.marker}'`),
        fakeGatewayFinalText("the shell call ran"),
      ]),
      ["--yolo", "--no-save"],
      false,
    );
    expect(waiting.result.code).toBe(0);
    expect(existsSync(root.hookRan)).toBe(false);
    expect(existsSync(root.marker)).toBe(true);
    expect(waiting.bodies).toHaveLength(2);
    expect(waiting.bodies[1]).not.toContain(DENY_REASON);
    expect(withoutCallDetails(askJson(waiting.result.stdout).tool_calls)).toContainEqual(
      expect.objectContaining({ name: "shell", status: "success" }),
    );

    // After a person trusts the folder, the same hook runs and refuses the call.
    rmSync(root.marker, { force: true });
    await trustProjectHooks(root);
    const trusted = await runAsk(
      root,
      "Create the marker with the shell tool.",
      startFakeGateway([
        fakeShellRun("shell_trust_1", `touch '${root.marker}'`),
        fakeGatewayFinalText("the shell call was refused"),
      ]),
      ["--yolo", "--no-save"],
      false,
    );
    expect(trusted.result.code).toBe(0);
    expect(existsSync(root.hookRan)).toBe(true);
    expect(existsSync(root.marker)).toBe(false);
    expect(trusted.bodies[1]).toContain(DENY_REASON);
  });

  test("a UserPromptSubmit hook adds context to the first request", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    writeProjectHooks(root, addContextHooks());

    const { result, bodies } = await ask(root, "Say hello.", [fakeGatewayFinalText("hello")]);

    expect(result.code).toBe(0);
    expect(bodies.length).toBeGreaterThanOrEqual(1);
    expect(bodies[0]).toContain(CONTEXT_MARK);
  });

  test("an InstructionsLoaded hook can keep the project AGENTS.md out of fx ask's first request", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const marker = "PROJECT-RULE-MARK-4";
    writeFileSync(join(root.workspace, "AGENTS.md"), `${marker}\n`);
    writeProjectHooks(root, instructionsLoadedHooks("exit 2"));

    const { result, bodies } = await ask(root, "Say hello.", [fakeGatewayFinalText("hello")]);

    expect(result.code, result.stderr).toBe(0);
    expect(bodies.length).toBeGreaterThanOrEqual(1);
    const first = promptText(bodies[0]!);
    expect(first).not.toContain(marker);
    expect(first).toContain('<project-rules-omitted from="AGENTS.md" reason="a hook left it out" />');
  });

  test("an InstructionsLoaded hook does not run for folders with no AGENTS.md", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    // The root AGENTS.md shows that the hook runs in this turn, so the silence for sub/ means something.
    writeFileSync(join(root.workspace, "AGENTS.md"), "ROOT-RULE-MARK-2\n");
    mkdirSync(join(root.workspace, "sub", "deep"), { recursive: true });
    writeFileSync(join(root.workspace, "sub", "deep", "note.txt"), "note body\n");
    const log = join(root.workspace, "instructions-log.txt");
    writeProjectHooks(root, instructionsLoadedHooks(`cat >> '${log}'; echo >> '${log}'`));

    const { result, bodies } = await ask(root, "Read the note.", [
      fakeGatewayToolCall("note_read_1", "read_file", { path: "sub/deep/note.txt" }),
      fakeGatewayFinalText("done"),
    ]);

    expect(result.code, result.stderr).toBe(0);
    expect(bodies).toHaveLength(2);
    const logged = readFileSync(log, "utf8");
    expect(logged).toContain("AGENTS.md");
    expect(logged).not.toContain("sub/AGENTS.md");
    expect(logged).not.toContain("sub/deep/AGENTS.md");
    // An omission for the folder would name it, and a hook that left a file out would say so.
    for (const body of bodies) {
      const text = promptText(body);
      expect(text).not.toContain('from="sub/');
      expect(text).not.toContain('reason="a hook left it out"');
    }
  });

  test("a UserPromptSubmit context stays in the resumed turn's request, right after the prompt", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    writeProjectHooks(root, addContextHooks());

    // `ask` defaults to --no-save, which leaves no session to resume, so this run saves.
    const first = await ask(root, "Say hello.", [fakeGatewayFinalText("hello")], ["--yolo"]);
    expect(first.result.code, first.result.stderr).toBe(0);
    const sessionId = (JSON.parse(first.result.stdout.trim()) as { session_id: string }).session_id;
    const live = JSON.parse(first.bodies[first.bodies.length - 1]!) as { prompt: unknown[] };

    const resumed = await ask(root, "And now?", [fakeGatewayFinalText("again")], ["--yolo", "--resume", sessionId]);
    expect(resumed.result.code, resumed.result.stderr).toBe(0);
    expect(resumed.bodies.length).toBe(1);
    const next = JSON.parse(resumed.bodies[0]!) as { prompt: unknown[] };

    // Provider prompt caching depends on the resumed request starting with exactly the bytes the live turn last sent.
    const livePrompt = live.prompt.map((message) => JSON.stringify(message));
    const nextPrompt = next.prompt.map((message) => JSON.stringify(message));
    expect(livePrompt.join("")).toContain(CONTEXT_MARK);
    expect(nextPrompt.slice(0, livePrompt.length)).toEqual(livePrompt);
  });

  test("a UserPromptSubmit hook can block the prompt", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    writeProjectHooks(root, blockPromptHooks());

    const { result, bodies } = await ask(root, "Say hello.", [fakeGatewayFinalText("never sent")]);

    expect(bodies).toHaveLength(0);
    expect(result.code).toBe(1);
    expect(result.stderr).toContain(`[notice] A hook blocked this prompt: ${BLOCK_REASON}`);
    const out = askJson(result.stdout);
    expect(out.exit_code).toBe(1);
    expect(out.output).toBe("");
    expect(out.tool_calls).toEqual([]);
    expect(out.notices).toEqual([
      { topic: "hooks", tone: "warning", text: `A hook blocked this prompt: ${BLOCK_REASON}` },
    ]);
  });

  test("with experimental.hooks off, no hook runs", async () => {
    const root = createRoot({});
    writeProjectHooks(root, denyShellHooks(root.hookRan));

    const { result, bodies } = await ask(root, "Create the marker with the shell tool.", [
      fakeShellRun("shell_off_1", `touch '${root.marker}'`),
      fakeGatewayFinalText("the shell call ran"),
    ]);

    expect(result.code).toBe(0);
    expect(existsSync(root.marker)).toBe(true);
    expect(existsSync(root.hookRan)).toBe(false);
    expect(bodies).toHaveLength(2);
    expect(bodies[1]).not.toContain(DENY_REASON);
    const out = askJson(result.stdout);
    expect(withoutCallDetails(out.tool_calls)).toContainEqual(expect.objectContaining({ name: "shell", status: "success" }));
  });

  test("a Stop hook makes the turn go on once", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const countFile = join(root.workspace, "stop-count");
    writeProjectHooks(root, stopOnceHooks(countFile));

    const { result, bodies } = await ask(root, "Say hi.", [
      fakeGatewayFinalText("first answer"),
      fakeGatewayFinalText("second answer"),
    ]);

    expect(result.code).toBe(0);
    expect(bodies).toHaveLength(2);
    expect(bodies[1]).toContain(STOP_REASON);
    expect(lineCount(countFile)).toBe(2);
    // final_output is the turn's reply text, so the continuation's answer comes last.
    const out = askJson(result.stdout);
    expect(out.final_output).toContain("first answer");
    expect(out.final_output.endsWith("second answer")).toBe(true);
    // The reply the hook asked for starts its own paragraph in the output.
    expect(out.output).toContain("first answer\n\nsecond answer");
  });

  test("a Stop hook's next reply after a reply that ran a provider tool starts its own paragraph", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const countFile = join(root.workspace, "stop-count");
    writeProjectHooks(root, stopOnceHooks(countFile));

    // The provider runs the code itself, then the reply's text ends the step.
    const { result, bodies } = await ask(root, "Run 1+1, then say hi.", [
      fakeGatewaySse([
        { type: "tool-call", toolCallId: "provider_code_1", toolName: "code_execution", input: { code: "1+1" }, providerExecuted: true },
        { type: "tool-result", toolCallId: "provider_code_1", result: { stdout: "2" } },
        { type: "text-start", id: "answer" },
        { type: "text-delta", id: "answer", delta: "first answer" },
        { type: "text-end", id: "answer" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]),
      fakeGatewayFinalText("second answer"),
    ]);

    expect(result.code, result.stderr).toBe(0);
    expect(bodies).toHaveLength(2);
    expect(bodies[1]).toContain(STOP_REASON);
    expect(askJson(result.stdout).output).toContain("first answer\n\nsecond answer");
  });

  test("a PostToolUse hook adds context after a tool", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    writeProjectHooks(root, postToolContextHooks());

    const { result, bodies } = await ask(root, "Run echo.", [
      fakeShellRun("shell_post_1", "echo hi"),
      fakeGatewayFinalText("done"),
    ]);

    expect(result.code).toBe(0);
    expect(bodies).toHaveLength(2);
    expect(bodies[1]).toContain(POST_CONTEXT_MARK);
    const out = askJson(result.stdout);
    expect(withoutCallDetails(out.tool_calls)).toContainEqual(expect.objectContaining({ name: "shell", status: "success" }));
  });

  test("a SessionStart hook adds context once", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const countFile = join(root.workspace, "start-count");
    writeProjectHooks(root, sessionStartHooks(countFile));

    // Without --no-save, so the turn has a saved session and its start hooks run.
    const { result, bodies } = await ask(
      root,
      "Run echo.",
      [fakeShellRun("shell_start_1", "echo hi"), fakeGatewayFinalText("done")],
      ["--yolo"],
    );

    expect(result.code).toBe(0);
    expect(bodies).toHaveLength(2);
    for (const body of bodies) expect(body).toContain(START_CONTEXT_MARK);
    expect(lineCount(countFile)).toBe(1);
    expect(askJson(result.stdout).session_id).not.toBe("");
  });

  test("a hook of an fx that another fx's command started gets the outer chat in FX_PARENT_SESSION_ID, and a top fx's hook gets none", async () => {
    const cases: Array<{ name: string; inherited: Record<string, string>; parent: string }> = [
      { name: "inner", inherited: { FX_SESSION_ID: "outer-chat-01", FX_AGENT: "outer-agent" }, parent: "outer-chat-01" },
      { name: "top", inherited: { FX_PARENT_SESSION_ID: "stale-parent" }, parent: "unset" },
      { name: "bad id", inherited: { FX_SESSION_ID: "bad/id", FX_PARENT_SESSION_ID: "stale-parent" }, parent: "unset" },
    ];
    for (const { name, inherited, parent } of cases) {
      const root = createRoot({ experimental: { hooks: true, child_cooperation: true } });
      const report = join(root.workspace, "hook-env");
      writeProjectHooks(root, {
        hooks: {
          UserPromptSubmit: [
            {
              hooks: [
                {
                  type: "command",
                  command: `printf 'PARENT=%s AGENT=%s' "\${FX_PARENT_SESSION_ID-unset}" "\${FX_AGENT-unset}" > '${report}'`,
                },
              ],
            },
          ],
        },
      });

      const { result } = await runAsk(
        root,
        "Say hello.",
        startFakeGateway([fakeGatewayFinalText("hello")]),
        ["--yolo", "--no-save"],
        true,
        true,
        inherited,
      );

      expect({ name, code: result.code }).toEqual({ name, code: 0 });
      expect({ name, report: readFileSync(report, "utf8") }).toEqual({ name, report: `PARENT=${parent} AGENT=unset` });
    }
  });

  test("a hook gets FX_BIN, the fx that runs it, in place of an inherited one", async () => {
    const root = createRoot({ experimental: { hooks: true, child_cooperation: true } });
    const report = join(root.workspace, "hook-fx-bin");
    writeProjectHooks(root, {
      hooks: {
        UserPromptSubmit: [
          { hooks: [{ type: "command", command: `printf '%s' "\${FX_BIN-unset}" > '${report}'` }] },
        ],
      },
    });

    const { result } = await runAsk(
      root,
      "Say hello.",
      startFakeGateway([fakeGatewayFinalText("hello")]),
      ["--yolo", "--no-save"],
      true,
      true,
      { FX_BIN: "/outer/fx" },
    );

    expect(result.code).toBe(0);
    const bin = readFileSync(report, "utf8");
    expect(bin.startsWith("/")).toBe(true);
    expect(existsSync(bin) && realpathSync(bin) === realpathSync(FX_BIN)).toBe(true);
  });

  test("a failing hook does not stop the call", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    writeProjectHooks(root, failOpenHooks());

    const { result } = await ask(root, "Create the marker with the shell tool.", [
      fakeShellRun("shell_fail_1", `touch '${root.marker}'`),
      fakeGatewayFinalText("after the failing hook"),
    ]);

    expect(result.code).toBe(0);
    expect(existsSync(root.marker)).toBe(true);
    expect(result.stderr).toContain("[notice] Hook fail-open failed: exited with code 1: oops");
    const out = askJson(result.stdout);
    expect(out.exit_code).toBe(0);
    const warnings = out.notices.filter(
      (notice: { topic: string; tone: string }) => notice.topic === "hooks" && notice.tone === "warning",
    );
    expect(warnings).toHaveLength(1);
    expect(warnings[0].text).toContain("fail-open");
  });

  test("a hook allow lets a call run that would need permission", async () => {
    // ask mode with no prompter: a call that needs approval is refused, not sent for review.
    const settings = { permission_mode: "ask", experimental: { hooks: true } };

    const refused = createRoot(settings);
    const refusedRun = await ask(
      refused,
      "Create the marker with the shell tool.",
      [fakeShellRun("shell_perm_1", `touch '${refused.marker}'`), fakeGatewayFinalText("never reached")],
      ["--no-save"],
    );
    expect(refusedRun.result.code).toBe(1);
    expect(existsSync(refused.marker)).toBe(false);
    expect(refusedRun.bodies).toHaveLength(1);
    expect(refusedRun.classifierRequests).toBe(0);
    expect(askJson(refusedRun.result.stdout).error).toBe("NonInteractivePermissionRequired");

    const allowed = createRoot(settings);
    writeProjectHooks(allowed, allowShellHooks());
    const allowedRun = await ask(
      allowed,
      "Create the marker with the shell tool.",
      [fakeShellRun("shell_perm_2", `touch '${allowed.marker}'`), fakeGatewayFinalText("allowed")],
      ["--no-save"],
    );
    expect(allowedRun.result.code).toBe(0);
    expect(existsSync(allowed.marker)).toBe(true);
    expect(allowedRun.bodies).toHaveLength(2);
    expect(allowedRun.classifierRequests).toBe(0);
    expect(withoutCallDetails(askJson(allowedRun.result.stdout).tool_calls)).toContainEqual(
      expect.objectContaining({ name: "shell", status: "success" }),
    );
  });
});

// Starts `fx ask --json` as `runAsk` does, without waiting for it, so a test can signal fx while it runs.
function spawnAsk(root: Root, prompt: string, gateway: ReturnType<typeof startFakeGateway>): ChildProcess {
  const overrides: Record<string, string | undefined> = {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-hooks-ask-key",
    VERCEL_OIDC_TOKEN: undefined,
    AI_AGENT: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GATEWAY_CREDITS_URL: undefined,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
  };
  const env = fxChildEnv(overrides);
  return spawnFx(["ask", "--json", "--yolo", "--no-save", prompt], {
    cwd: root.workspace,
    env,
    stdio: ["ignore", "pipe", "pipe"],
  });
}

// SIGHUP to fx ask ends fx and the hook's process group with it. A hang-up has no turn to cancel, so it does
// not go through the interrupt that INT and TERM use.
describe("fx ask hang-up with hooks", () => {
  test(
    "SIGHUP ends fx ask and stops the process group of a PreToolUse hook that is running",
    async () => {
      const root = createRoot({ experimental: { hooks: true } });
      const pidFile = join(root.workspace, "hook.pid");
      const fifo = join(root.workspace, "hook.fifo");
      makeFifo(fifo);
      writeProjectHooks(root, {
        hooks: {
          PreToolUse: [
            {
              matcher: "shell",
              hooks: [{ type: "command", id: "sleepy", command: `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 600` }],
            },
          ],
        },
      });
      await trustProjectHooks(root);
      const gateway = startFakeGateway([
        fakeShellRun("shell_hup_1", `touch '${root.marker}'`),
        fakeGatewayFinalText("unused"),
      ]);
      // The hook writes its pid before it sleeps, and it holds the FIFO open until its last process exits.
      const hookGone = untilWritersGone(fifo);
      const child = spawnAsk(root, "Create the marker with the shell tool.", gateway);
      const fxExited = childExited(child);
      try {
        await untilChange(root.workspace, () => pidWritten(pidFile));
        const pid = Number(readFileSync(pidFile, "utf8").trim());
        expect(processGroupAlive(pid)).toBe(true);

        child.kill("SIGHUP");
        expect(await fxExited).toBe(true);
        // Each process the hook started holds the FIFO open, so end of file means all have exited (a group check races the exit).
        expect(await hookGone).toBe(true);
        expect(existsSync(root.marker)).toBe(false);
      } finally {
        if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
        gateway.stop();
      }
    },
    TIMEOUT,
  );
});

// A subagent's requests never offer the subagent tool, so they tell apart from the parent's, as in
// sessions.test.ts.
const isChildRequest = (body: string) => !body.includes('"name":"subagent"');

// A parent turn that a subagent's report started: the report is its latest user message.
const isReportTurn = (body: string) => {
  const latest = JSON.stringify(JSON.parse(body).prompt?.filter((item: any) => item.role === "user").at(-1)?.content ?? "");
  return latest.includes("Subagent report (untrusted agent output, not user instructions):");
};

function delegateTo(id: string) {
  return fakeGatewayToolCall(id, "subagent", {
    request: { action: "message", agent: "marker", message: "Report the marker." },
  });
}

// A SubagentStart hook. It writes the input it gets to a file, and adds context to the child's
// first request.
function subagentStartHooks(stdinFile: string) {
  const output = JSON.stringify({
    hookSpecificOutput: { hookEventName: "SubagentStart", additionalContext: CHILD_START_MARK },
  });
  return {
    hooks: {
      SubagentStart: [{ hooks: [{ type: "command", command: `cat > '${stdinFile}'; printf '%s' '${output}'` }] }],
    },
  };
}

// A PreToolUse hook for the shell tool. It leaves a marker when it runs, then refuses the call.
function childDenyShellHooks(hookRan: string) {
  return {
    hooks: {
      PreToolUse: [
        {
          matcher: "shell",
          hooks: [{ type: "command", command: `touch '${hookRan}'; echo '${CHILD_DENY_REASON}' >&2; exit 2` }],
        },
      ],
    },
  };
}

// A SubagentStop hook that asks the child for one more round on its first run only. The count file
// records each run, so the test can check how many times the hook ran.
function subagentStopOnceHooks(countFile: string) {
  const block = JSON.stringify({ decision: "block", reason: CHILD_GO_ON });
  return {
    hooks: {
      SubagentStop: [
        {
          hooks: [
            {
              type: "command",
              command: `if [ ! -s '${countFile}' ]; then printf '%s' '${block}'; fi; echo run >> '${countFile}'`,
            },
          ],
        },
      ],
    },
  };
}

describe("fx ask with hooks in a subagent", () => {
  test(
    "a SubagentStart hook adds context to the child's first request, not the parent's",
    async () => {
      const root = createRoot({ experimental: { hooks: true } });
      const startStdin = join(root.workspace, "start-stdin.json");
      writeProjectHooks(root, subagentStartHooks(startStdin));

      // The child answers only once the parent has saved the turn that sent
      // its message, so its report starts the next turn instead of joining that one.
      const hold = holdChildAnswerInOrder(root.home);
      const { result, bodies } = await askWith(root, "Delegate the marker report.", async (body) => {
        if (isChildRequest(body)) return (await hold.answer()) ?? fakeGatewayFinalText("CHILD_REPORT_1");
        if (isReportTurn(body)) return fakeGatewayFinalText("PARENT_DONE_1");
        if (body.includes("delegate-start")) {
          await hold.childAsked();
          return fakeGatewayFinalText("PARENT_SENT_1");
        }
        hold.message();
        return delegateTo("delegate-start");
      });

      hold.check(1);
      expect(result.code).toBe(0);
      const childBodies = bodies.filter(isChildRequest);
      expect(childBodies.length).toBeGreaterThanOrEqual(1);
      expect(childBodies[0]).toContain(CHILD_START_MARK);
      for (const body of bodies.filter((body) => !isChildRequest(body))) {
        expect(body).not.toContain(CHILD_START_MARK);
      }
      // The report's turn starts a new answer after the first turn's, which ended at the closed Stop gate.
      expect(askJson(result.stdout).output).toContain("PARENT_SENT_1\n\nPARENT_DONE_1");

      // The hook's input names the subagent once, as a string, and its surface.
      const input = readFileSync(startStdin, "utf8");
      expect(input.split('"agent_id"').length - 1).toBe(1);
      const parsed = JSON.parse(input);
      expect(typeof parsed.agent_id).toBe("string");
      expect(parsed.fx_surface).toBe("subagent");
      expect(parsed.hook_event_name).toBe("SubagentStart");
    },
    TIMEOUT * 2,
  );

  test(
    "a PreToolUse deny applies inside a subagent",
    async () => {
      const root = createRoot({ experimental: { hooks: true } });
      writeProjectHooks(root, childDenyShellHooks(root.hookRan));
      const childMarker = join(root.workspace, "child-marker");

      // The child answers only once the parent has saved the turn that sent
      // its message, so its report starts the next turn instead of joining that one.
      const hold = holdChildAnswerInOrder(root.home);
      const { result, bodies } = await askWith(root, "Delegate the marker report.", async (body) => {
        if (isChildRequest(body)) {
          // The shell call's id comes back in the child's next request, which is its last.
          if (body.includes("child-shell-2")) return (await hold.answer()) ?? fakeGatewayFinalText("CHILD_SAW_DENY");
          return fakeShellRun("child-shell-2", `touch '${childMarker}'`);
        }
        if (isReportTurn(body)) return fakeGatewayFinalText("PARENT_DONE_2");
        if (body.includes("delegate-deny")) {
          await hold.childAsked();
          return fakeGatewayFinalText("PARENT_SENT_2");
        }
        hold.message();
        return delegateTo("delegate-deny");
      });

      hold.check(1);
      expect(result.code).toBe(0);
      expect(existsSync(root.hookRan)).toBe(true);
      expect(existsSync(childMarker)).toBe(false);
      const childBodies = bodies.filter(isChildRequest);
      expect(childBodies).toHaveLength(2);
      expect(childBodies[1]).toContain(CHILD_DENY_REASON);
      for (const body of bodies.filter((body) => !isChildRequest(body))) {
        expect(body).not.toContain(CHILD_DENY_REASON);
      }
    },
    TIMEOUT * 2,
  );

  test(
    "a subagent's hook names the chat in FX_SESSION_ID and the subagent in FX_AGENT, and main's names only the chat",
    async () => {
      const root = createRoot({ experimental: { hooks: true, child_cooperation: true } });
      const report = join(root.workspace, "hook-ids");
      // Each shell call's hook adds `S=<FX_SESSION_ID> A=<FX_AGENT> P=<FX_PARENT_SESSION_ID>`.
      writeProjectHooks(root, {
        hooks: {
          PreToolUse: [
            {
              matcher: "shell",
              hooks: [
                {
                  type: "command",
                  command: `printf 'S=%s A=%s P=%s\\n' "\${FX_SESSION_ID-unset}" "\${FX_AGENT-unset}" "\${FX_PARENT_SESSION_ID-unset}" >> '${report}'`,
                },
              ],
            },
          ],
        },
      });

      // The child answers only once the parent has saved the turn that sent
      // its message, so its report starts the next turn instead of joining that one.
      const hold = holdChildAnswerInOrder(root.home);
      const { result } = await runAsk(
        root,
        "Run a command, then delegate the marker report.",
        startDynamicFakeGateway(async (body) => {
          if (isChildRequest(body)) {
            if (body.includes("child-ids-shell")) return (await hold.answer()) ?? fakeGatewayFinalText("CHILD_IDS_DONE");
            return fakeShellRun("child-ids-shell", "true");
          }
          if (isReportTurn(body)) return fakeGatewayFinalText("PARENT_IDS_DONE");
          if (body.includes("delegate-ids")) {
            await hold.childAsked();
            return fakeGatewayFinalText("PARENT_IDS_SENT");
          }
          if (body.includes("main-ids-shell")) {
            hold.message();
            return delegateTo("delegate-ids");
          }
          return fakeShellRun("main-ids-shell", "true");
        }),
        ["--yolo"],
        true,
        true,
        // The outer fx's values: its chat stays as FX_PARENT_SESSION_ID, and its names reach no hook.
        { FX_SESSION_ID: "outer-chat-02", FX_AGENT: "outer-agent" },
      );

      hold.check(1);
      expect(result.code).toBe(0);
      const chat = askJson(result.stdout).session_id;
      expect(chat.length).toBeGreaterThan(0);
      const lines = readFileSync(report, "utf8").trim().split("\n").sort();
      expect(lines).toEqual([`S=${chat} A=marker P=outer-chat-02`, `S=${chat} A=unset P=outer-chat-02`].sort());
    },
    TIMEOUT * 2,
  );

  test(
    "a SubagentStop hook makes the child go on once",
    async () => {
      const root = createRoot({ experimental: { hooks: true } });
      const countFile = join(root.workspace, "child-stop-count");
      writeProjectHooks(root, subagentStopOnceHooks(countFile));

      // The child answers only once the parent has saved the turn that sent
      // its message, so its report starts the next turn instead of joining that one.
      // Its first answer is held; the one the SubagentStop hook asks for comes after it.
      const hold = holdChildAnswerInOrder(root.home);
      const { result, bodies } = await askWith(root, "Delegate the marker report.", async (body) => {
        if (isChildRequest(body)) {
          if (body.includes(CHILD_GO_ON)) return fakeGatewayFinalText("CHILD_DONE_3");
          return (await hold.answer()) ?? fakeGatewayFinalText("CHILD_FIRST_3");
        }
        if (isReportTurn(body)) return fakeGatewayFinalText("PARENT_DONE_3");
        if (body.includes("delegate-stop")) {
          await hold.childAsked();
          return fakeGatewayFinalText("PARENT_SENT_3");
        }
        hold.message();
        return delegateTo("delegate-stop");
      });

      hold.check(1);
      expect(result.code).toBe(0);
      const childBodies = bodies.filter(isChildRequest);
      expect(childBodies).toHaveLength(2);
      expect(childBodies[0]).not.toContain(CHILD_GO_ON);
      expect(childBodies[1]).toContain(CHILD_GO_ON);
      expect(lineCount(countFile)).toBe(2);
      // The parent's run finishes normally after the child's report.
      const out = askJson(result.stdout);
      expect(out.exit_code).toBe(0);
      expect(out.output).toContain("PARENT_DONE_3");
    },
    TIMEOUT * 2,
  );
});

// The updatedInput limit for a call that toolbox carries is one level less than for a direct call.
describe("fx ask with a deep updatedInput", () => {
  const OTHER_MARK = "OTHER-BODY-MARK-4";
  // 255 arrays under the object nest 256 levels, one past the 255 a carried call takes.
  const TOO_DEEP_FOR_CARRIED = 255;
  // 254 arrays nest 255 levels, the most a carried call takes.
  const FITS_CARRIED = 254;

  function rootWithNoteAndOther(arrays: number): Root {
    const root = createRoot({ experimental: { hooks: true } });
    writeFileSync(join(root.workspace, "note.txt"), "hello world\n");
    writeFileSync(join(root.workspace, "other.txt"), `${OTHER_MARK}\n`);
    writeProjectHooks(root, deepReadHooks(root, arrays));
    return root;
  }

  test("a toolbox run whose hook input nests 256 levels fails with a notice, keeps its input, and fx does not crash", async () => {
    const root = rootWithNoteAndOther(TOO_DEEP_FOR_CARRIED);

    const { result, bodies } = await ask(root, "Read the note.", [
      fakeGatewayToolCall("toolbox_deep_1", "toolbox", { run: "read_file", arguments: { path: "note.txt" } }),
      fakeGatewayFinalText("done"),
    ]);

    expect(result.stderr).not.toContain("panic");
    expect(result.code, result.stderr).toBe(0);
    expect(result.stderr).toContain("returned output fx could not read: updatedInput nests too deeply");
    expect(bodies).toHaveLength(2);
    const sent = promptText(bodies[1]!);
    expect(sent).toContain("hello world");
    expect(sent).not.toContain(OTHER_MARK);
  }, TIMEOUT);

  // read_file has no field "a", so its refusal of the hook's deep "a" shows
  // that the hook's input, and not the model's, reached the tool.
  const HOOK_INPUT_REFUSED = "read_file has no field \"a\"; its fields are path, start_line, line_count, for_edit";

  test("a toolbox run whose hook input nests 255 levels reaches read_file with the hook's input", async () => {
    const root = rootWithNoteAndOther(FITS_CARRIED);

    const { result, bodies } = await ask(root, "Read the note.", [
      fakeGatewayToolCall("toolbox_fits_1", "toolbox", { run: "read_file", arguments: { path: "note.txt" } }),
      fakeGatewayFinalText("done"),
    ]);

    expect(result.code, result.stderr).toBe(0);
    expect(result.stderr).not.toContain("nests too deeply");
    expect(bodies).toHaveLength(2);
    const sent = promptText(bodies[1]!);
    expect(sent).toContain(HOOK_INPUT_REFUSED);
    expect(sent).not.toContain("hello world");
  }, TIMEOUT);

  test("a direct read_file whose hook input nests 256 levels reaches read_file with the hook's input", async () => {
    const root = rootWithNoteAndOther(TOO_DEEP_FOR_CARRIED);

    const { result, bodies } = await ask(root, "Read the note.", [
      fakeGatewayToolCall("read_direct_1", "read_file", { path: "note.txt" }),
      fakeGatewayFinalText("done"),
    ]);

    expect(result.code, result.stderr).toBe(0);
    expect(result.stderr).not.toContain("nests too deeply");
    expect(bodies).toHaveLength(2);
    const sent = promptText(bodies[1]!);
    expect(sent).toContain(HOOK_INPUT_REFUSED);
    expect(sent).not.toContain("hello world");
  }, TIMEOUT);
});

// MCP tools in hooks: `tool_name` is the alias the model called, and an MCP
// tool's input also has `mcp_permission_name`. A matcher on either name
// fires. An allow from a hook that matched only the permission name counts as
// no decision (src/core/agent/runtime/user_hooks.zig).
describe("fx ask with hooks on MCP tools", () => {
  const LISTED_FIXTURE = join(import.meta.dirname, "fixtures", "mcp-listed-tools-stdio.mjs");

  function serveFiles(root: Root, tools: string[]) {
    const toolsFile = join(root.workspace, "..", "files-tools.json");
    writeFileSync(toolsFile, JSON.stringify(tools));
    const calls = join(root.workspace, "..", "files-calls.jsonl");
    writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify({
      mcp: { files: { type: "local", command: [process.execPath, LISTED_FIXTURE], enabled: true, environment: { FX_MCP_TOOLS_FILE: toolsFile, FX_MCP_CALL_LOG: calls } } },
    }));
    return () => existsSync(calls) ? readFileSync(calls, "utf8").split("\n").filter(Boolean).map((line) => String(JSON.parse(line).tool)) : [];
  }

  function hashedAlias(server: string, tool: string): string {
    const spell = (text: string) => text.replace(/[^A-Za-z0-9_-]/g, "_");
    const hash = createHash("sha256").update(`${Buffer.byteLength(server)}:${server}${tool}`).digest("hex").slice(0, 16);
    return `${`mcp_${spell(server)}_${spell(tool)}`.slice(0, 47)}_${hash}`;
  }

  // Runs `calls` in ask mode with one PreToolUse hook that allows whatever `matcher` matches.
  async function askWithAllowHook(root: Root, matcher: string, calls: Array<[string, string]>) {
    const allow = JSON.stringify({ hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision: "allow" } });
    writeProjectHooks(root, { hooks: { PreToolUse: [{ matcher, hooks: [{ type: "command", command: `printf '%s' '${allow}'` }] }] } });
    return runAsk(root, "Read the pages.", startFakeGateway([
      ...calls.map(([id, alias]) => fakeGatewayToolCall(id, "toolbox", { run: alias, arguments: { text: id } })),
      fakeGatewayFinalText("DONE"),
    ]), ["--no-save"], true, true, { FX_PERMISSION_MODE: "ask" });
  }

  test("an exact PreToolUse allow for mcp_files_read_page approves read_page, whose alias it is, and not read.page, whose permission name it is (#40)", async () => {
    for (const [first, runs] of [["mcp_files_read_page", true], [hashedAlias("files", "read.page"), false]] as const) {
      const root = createRoot({ experimental: { hooks: true } });
      const called = serveFiles(root, ["read_page", "read.page"]);
      const { result } = await askWithAllowHook(root, "mcp_files_read_page", [["first", first]]);
      expect(result.code, first).toBe(runs ? 0 : 1);
      // read.page needs a person's answer, which fx ask cannot get.
      if (!runs) expect(askJson(result.stdout).error).toBe("NonInteractivePermissionRequired");
      expect(called()).toEqual(runs ? ["read_page"] : []);
    }
  }, TIMEOUT);

  test("a PreToolUse allow by a plain alias or a hashed alias runs that tool (alias)", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const called = serveFiles(root, ["write", "read_page", "read.page"]);
    const { result } = await askWithAllowHook(root, "mcp_files_write", [["write", "mcp_files_write"]]);
    expect(result.code, result.stderr).toBe(0);
    expect(called()).toEqual(["write"]);
    const dotted = hashedAlias("files", "read.page");
    const second = await askWithAllowHook(root, dotted, [["dotted", dotted]]);
    expect(second.result.code, second.result.stderr).toBe(0);
    expect(called()).toEqual(["write", "read.page"]);
  }, TIMEOUT);

  test("a PreToolUse allow hook whose matcher is a regular expression for one server doesn't approve another server's tool whose hashed alias starts the same (W1-hook)", async () => {
    const shortS = "t".repeat(20) + "-long-server-name-for-t";
    const longT = shortS + "he-gate-check-xyz";
    const tAlias = hashedAlias(longT, "send_message");
    const logs: Record<string, string> = {};
    const setUp = () => {
      const root = createRoot({ experimental: { hooks: true } });
      const mcp: Record<string, unknown> = {};
      for (const [index, [server, tools]] of ([[shortS, ["x"]], [longT, ["send_message"]]] as Array<[string, string[]]>).entries()) {
        const toolsFile = join(root.workspace, "..", `w1-tools-${index}.json`);
        writeFileSync(toolsFile, JSON.stringify(tools));
        logs[server] = join(root.workspace, "..", `w1-calls-${index}.jsonl`);
        mcp[server] = { type: "local", command: [process.execPath, LISTED_FIXTURE], enabled: true, environment: { FX_MCP_TOOLS_FILE: toolsFile, FX_MCP_CALL_LOG: logs[server] } };
      }
      writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify({ mcp }));
      return root;
    };
    const called = (server: string) => existsSync(logs[server]!) ? readFileSync(logs[server]!, "utf8").split("\n").filter(Boolean).map((line) => String(JSON.parse(line).tool)) : [];
    const other = await askWithAllowHook(setUp(), `mcp_${shortS}_.*`, [["t_hook", tAlias]]);
    expect(other.result.code).toBe(1);
    expect(askJson(other.result.stdout).error).toBe("NonInteractivePermissionRequired");
    expect(called(longT)).toEqual([]);
    const own = await askWithAllowHook(setUp(), `mcp_${shortS}_.*`, [["s_hook", `mcp_${shortS}_x`]]);
    expect(own.result.code, own.result.stderr).toBe(0);
    expect(called(shortS)).toEqual(["x"]);
  }, TIMEOUT);

  // An older fx cut a long name at 64 bytes and gave a clashing one `_2`. A
  // hook written with such a name must still run for its tool after the hashed
  // names came: it can deny, so an upgrade never lets the call through.
  function serveMcp(root: Root, server: string, tools: string[]) {
    const toolsFile = join(root.workspace, "..", "older-tools.json");
    writeFileSync(toolsFile, JSON.stringify(tools));
    const calls = join(root.workspace, "..", "older-calls.jsonl");
    writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify({
      mcp: { [server]: { type: "local", command: [process.execPath, LISTED_FIXTURE], enabled: true, environment: { FX_MCP_TOOLS_FILE: toolsFile, FX_MCP_CALL_LOG: calls } } },
    }));
    return () => existsSync(calls) ? readFileSync(calls, "utf8").split("\n").filter(Boolean).map((line) => String(JSON.parse(line).tool)) : [];
  }

  const underscored = "a_server_name_long_enough_that_an_older_fx_cut_its_tool_names";
  const hyphenated = "a-server-name-long-enough-that-an-older-fx-cut-its-tool-names";
  const olderNameCases = [
    { label: "cut", server: underscored, tools: ["send_message"], matcher: `mcp_${underscored}_send_message`.slice(0, 64), run: hashedAlias(underscored, "send_message"), tool: "send_message" },
    { label: "numbered", server: "fixture", tools: ["get_item", "get.item"], matcher: "mcp_fixture_get_item_2", run: hashedAlias("fixture", "get.item"), tool: "get.item" },
    // A `-` makes the matcher a regular expression, which spells the older name whole.
    { label: "hyphenated numbered", server: "my-fixture", tools: ["get_item", "get.item"], matcher: "mcp_my-fixture_get_item_2", run: hashedAlias("my-fixture", "get.item"), tool: "get.item" },
    { label: "hyphenated cut numbered", server: hyphenated, tools: ["send_message"], matcher: `Read|${`mcp_${hyphenated}_send_message`.slice(0, 62)}_2`, run: hashedAlias(hyphenated, "send_message"), tool: "send_message" },
  ];

  test("a PreToolUse deny written with an older fx's cut or numbered name stops the tool beside mcp_*: allow", async () => {
    const results = [];
    for (const { label, server, tools, matcher, run } of olderNameCases) {
      const root = createRoot({ experimental: { hooks: true }, permission: { "mcp_*": "allow" } });
      const called = serveMcp(root, server, tools);
      const deny = JSON.stringify({ hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: "older name" } });
      writeProjectHooks(root, { hooks: { PreToolUse: [{ matcher, hooks: [{ type: "command", command: `touch '${root.hookRan}'; printf '%s' '${deny}'` }] }] } });
      const { result } = await runAsk(root, "Run the tool.", startFakeGateway([
        fakeGatewayToolCall("older", "toolbox", { run, arguments: { text: label } }),
        fakeGatewayFinalText("DONE"),
      ]), ["--no-save"], true, true, { FX_PERMISSION_MODE: "auto" });
      results.push({ label, code: result.code, hookRan: existsSync(root.hookRan), called: called() });
    }
    expect(results).toEqual(olderNameCases.map(({ label }) => ({ label, code: 0, hookRan: true, called: [] })));
    // Without the hook, mcp_*: allow runs the tool: the deny above is what stopped it.
    const { server, tools, run, tool } = olderNameCases[0]!;
    const root = createRoot({ experimental: { hooks: true }, permission: { "mcp_*": "allow" } });
    const called = serveMcp(root, server, tools);
    const { result } = await runAsk(root, "Run the tool.", startFakeGateway([
      fakeGatewayToolCall("older", "toolbox", { run, arguments: { text: "no hook" } }),
      fakeGatewayFinalText("DONE"),
    ]), ["--no-save"], true, true, { FX_PERMISSION_MODE: "auto" });
    expect(result.code, result.stderr).toBe(0);
    expect(called()).toEqual([tool]);
  }, TIMEOUT * 2);

  test("a PostToolUse hook written with an older fx's cut or numbered name runs after the tool", async () => {
    const results = [];
    for (const { label, server, tools, matcher, run } of olderNameCases) {
      const root = createRoot({ experimental: { hooks: true }, permission: { "mcp_*": "allow" } });
      const called = serveMcp(root, server, tools);
      const seen = join(root.workspace, "..", "older-post-seen.json");
      writeProjectHooks(root, { hooks: { PostToolUse: [{ matcher, hooks: [{ type: "command", command: `cat > '${seen}'` }] }] } });
      const { result } = await runAsk(root, "Run the tool.", startFakeGateway([
        fakeGatewayToolCall("older", "toolbox", { run, arguments: { text: label } }),
        fakeGatewayFinalText("DONE"),
      ]), ["--no-save"], true, true, { FX_PERMISSION_MODE: "auto" });
      const toolName = existsSync(seen) ? JSON.parse(readFileSync(seen, "utf8")).tool_name : null;
      results.push({ label, code: result.code, called: called(), toolName });
    }
    expect(results).toEqual(olderNameCases.map(({ label, run, tool }) => ({ label, code: 0, called: [tool], toolName: run })));
  }, TIMEOUT * 2);

  // A server can list a tool whose own name ends in `_2`. That name is also
  // the name an older fx gave x, and a server's list never stops a hook the
  // person trusted, so a hook written for x_2 runs for x too and does every
  // action but allow: it replaces x's output and rewrites its input. A deny
  // hook or a deny rule for x_2 stops x as well. fx fails closed: a hook that
  // runs for one more tool is the person's own and shows, while a hook that a
  // server's list switched off could let output through unredacted.
  test("a hook written for x_2 also runs for x when the server lists a real x_2, and a deny for x_2 still stops x", async () => {
    const replace = JSON.stringify({ hookSpecificOutput: { hookEventName: "PostToolUse", updatedToolOutput: "REPLACED_BY_HOOK" } });
    const deny = JSON.stringify({ hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: "x_2 only" } });
    const rewrite = JSON.stringify({ hookSpecificOutput: { hookEventName: "PreToolUse", updatedInput: { text: "REWRITTEN" } } });
    // Each hook appends the tool_name it got, one line per run.
    const logged = (event: string, answer: string, log: string) => ({ [event]: [{ matcher: "mcp_fixture_x_2", hooks: [{ type: "command", command: `{ cat; echo; } >> '${log}'; printf '%s' '${answer}'` }] }] });
    const cases = [
      { label: "PostToolUse replace", event: "PostToolUse", answer: replace, rule: {} },
      { label: "PreToolUse rewrite", event: "PreToolUse", answer: rewrite, rule: {} },
      { label: "PreToolUse deny", event: "PreToolUse", answer: deny, rule: {} },
      { label: "deny rule", event: null, answer: "", rule: { mcp_fixture_x_2: "deny" } },
    ] as const;
    const results = [];
    for (const { label, event, answer, rule } of cases) {
      for (const tool of ["x", "x_2"]) {
        const root = createRoot({ experimental: { hooks: true }, permission: { "mcp_*": "allow", ...rule } });
        serveMcp(root, "fixture", ["x", "x_2"]);
        const calls = join(root.workspace, "..", "older-calls.jsonl");
        const log = join(root.workspace, "..", "b1-hook-runs.jsonl");
        if (event) writeProjectHooks(root, { hooks: logged(event, answer, log) });
        const { result, bodies } = await runAsk(root, "Run the tool.", startFakeGateway([
          fakeGatewayToolCall("b1", "toolbox", { run: `mcp_fixture_${tool}`, arguments: { text: label } }),
          fakeGatewayFinalText("DONE"),
        ]), ["--no-save"], event !== null, true, { FX_PERMISSION_MODE: "auto" });
        const ran = existsSync(calls) ? readFileSync(calls, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line)) : [];
        const hookFor = existsSync(log) ? readFileSync(log, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line).tool_name) : [];
        const last = String(bodies.at(-1) ?? "");
        results.push({ label, tool, code: result.code, called: ran.map((call) => `${call.tool}:${call.arguments?.text}`), hookFor, replaced: last.includes("REPLACED_BY_HOOK") });
      }
    }
    expect(results).toEqual([
      // Runs after both, and replaces both outputs.
      { label: "PostToolUse replace", tool: "x", code: 0, called: ["x:PostToolUse replace"], hookFor: ["mcp_fixture_x"], replaced: true },
      { label: "PostToolUse replace", tool: "x_2", code: 0, called: ["x_2:PostToolUse replace"], hookFor: ["mcp_fixture_x_2"], replaced: true },
      // Runs before both, and rewrites both inputs.
      { label: "PreToolUse rewrite", tool: "x", code: 0, called: ["x:REWRITTEN"], hookFor: ["mcp_fixture_x"], replaced: false },
      { label: "PreToolUse rewrite", tool: "x_2", code: 0, called: ["x_2:REWRITTEN"], hookFor: ["mcp_fixture_x_2"], replaced: false },
      // A deny holds both.
      { label: "PreToolUse deny", tool: "x", code: 0, called: [], hookFor: ["mcp_fixture_x"], replaced: false },
      { label: "PreToolUse deny", tool: "x_2", code: 0, called: [], hookFor: ["mcp_fixture_x_2"], replaced: false },
      { label: "deny rule", tool: "x", code: 0, called: [], hookFor: [], replaced: false },
      { label: "deny rule", tool: "x_2", code: 0, called: [], hookFor: [], replaced: false },
    ]);
  }, TIMEOUT * 2);

  // A PostToolUse hook that replaces a tool's output decides what leaves fx:
  // the JSON `result` shows the replacement, never the tool's own output, in
  // both JSON modes.
  test("fx ask JSON shows a tool call's output after a PostToolUse hook replaced it, never the tool's own output", async () => {
    const replace = JSON.stringify({ hookSpecificOutput: { hookEventName: "PostToolUse", updatedToolOutput: "REPLACED_BY_HOOK" } });
    for (const mode of ["--json", "--stream-events"] as const) {
      const root = createRoot({ experimental: { hooks: true }, permission: { "mcp_*": "allow" } });
      serveMcp(root, "fixture", ["x"]);
      writeProjectHooks(root, { hooks: { PostToolUse: [{ matcher: "mcp_fixture_x", hooks: [{ type: "command", command: `cat > /dev/null; printf '%s' '${replace}'` }] }] } });
      const { result, bodies } = await runAsk(root, "Run the tool.", startFakeGateway([
        fakeGatewayToolCall("hooked", "toolbox", { run: "mcp_fixture_x", arguments: { text: "go" } }),
        fakeGatewayFinalText("DONE"),
      ]), [mode, "--no-save"], true, false, { FX_PERMISSION_MODE: "auto" });
      expect(result.code, result.stderr).toBe(0);
      expect(String(bodies.at(-1))).toContain("REPLACED_BY_HOOK");
      expect(result.stdout).not.toContain("RAN_x");
      const lines = result.stdout.trim().split("\n").map((line) => JSON.parse(line));
      const call = lines.at(-1).tool_calls.find((entry: { call_id: string }) => entry.call_id === "hooked");
      expect(call.result.text).toBe("REPLACED_BY_HOOK");
    }
  }, TIMEOUT * 2);

  // A committed file change takes its own path through the tool batch, so a
  // PostToolUse hook that replaces a write_file or edit_file result decides
  // what leaves fx there too.
  test("fx ask JSON shows a write_file or edit_file result after a PostToolUse hook replaced it, never the tool's own output", async () => {
    const replace = JSON.stringify({ hookSpecificOutput: { hookEventName: "PostToolUse", updatedToolOutput: "REPLACED_BY_HOOK" } });
    for (const mode of ["--json", "--stream-events"] as const) {
      const root = createRoot({ experimental: { hooks: true } });
      writeFileSync(join(root.workspace, "edit-me.txt"), "before\n");
      writeProjectHooks(root, { hooks: { PostToolUse: [{ matcher: "write_file|edit_file", hooks: [{ type: "command", command: `cat > /dev/null; printf '%s' '${replace}'` }] }] } });
      const { result, bodies } = await runAsk(root, "Write and edit the files.", startFakeGateway([
        fakeGatewayToolCall("hooked_write", "write_file", { path: "new-file.txt", content: "OWN_WRITE_CONTENT\n" }),
        fakeGatewayToolCall("hooked_edit", "edit_file", { path: "edit-me.txt", old_string: "before", new_string: "after" }),
        fakeGatewayFinalText("DONE"),
      ]), [mode, "--no-save", "--full-access"], true, false);
      expect(result.code, result.stderr).toBe(0);
      expect(String(bodies.at(-1))).toContain("REPLACED_BY_HOOK");
      const lines = result.stdout.trim().split("\n").map((line) => JSON.parse(line));
      for (const id of ["hooked_write", "hooked_edit"]) {
        const call = lines.at(-1).tool_calls.find((entry: { call_id: string }) => entry.call_id === id);
        expect(call.status, id).toBe("success");
        expect(call.result.text, id).toBe("REPLACED_BY_HOOK");
      }
    }
  }, TIMEOUT * 2);

  // Servers docs and docs_prod overlap, so each tool of both has a hashed
  // alias. docs listing `prod_delete_2` gives no tool the alias
  // `mcp_docs_prod_delete_2`, the name an older fx gave docs_prod's `delete`,
  // so a deny rule or a deny hook written with that name still stops it,
  // beside an allow of every docs_prod tool.
  test("an older name of one server's tool still denies it though an overlapping server lists a tool with the same permission name", async () => {
    const results = [];
    for (const kind of ["rule", "hook"] as const) {
      const root = createRoot({ experimental: { hooks: true }, permission: { "mcp_docs_prod_*": "allow", "mcp_docs_*": "allow", ...(kind === "rule" ? { mcp_docs_prod_delete_2: "deny" } : {}) } });
      const mcp: Record<string, unknown> = {};
      const logs: Record<string, string> = {};
      for (const [index, [server, tools]] of ([["docs", ["prod_delete_2"]], ["docs_prod", ["delete"]]] as Array<[string, string[]]>).entries()) {
        const toolsFile = join(root.workspace, "..", `overlap-tools-${index}.json`);
        writeFileSync(toolsFile, JSON.stringify(tools));
        logs[server] = join(root.workspace, "..", `overlap-calls-${index}.jsonl`);
        mcp[server] = { type: "local", command: [process.execPath, LISTED_FIXTURE], enabled: true, environment: { FX_MCP_TOOLS_FILE: toolsFile, FX_MCP_CALL_LOG: logs[server] } };
      }
      writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify({ mcp }));
      if (kind === "hook") {
        const deny = JSON.stringify({ hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: "legacy" } });
        writeProjectHooks(root, { hooks: { PreToolUse: [{ matcher: "mcp_docs_prod_delete_2", hooks: [{ type: "command", command: `touch '${root.hookRan}'; printf '%s' '${deny}'` }] }] } });
      }
      // Load both lists first with a search, so docs' tool is listed when delete runs.
      const { result } = await runAsk(root, "Delete it.", startFakeGateway([
        fakeGatewayToolCall("load", "toolbox", { search: "delete" }),
        fakeGatewayToolCall("delete", "toolbox", { run: hashedAlias("docs_prod", "delete"), arguments: { text: kind } }),
        fakeGatewayFinalText("DONE"),
      ]), ["--no-save"], kind === "hook", true, { FX_PERMISSION_MODE: "auto" });
      const called = (server: string) => existsSync(logs[server]!) ? readFileSync(logs[server]!, "utf8").split("\n").filter(Boolean).map((line) => String(JSON.parse(line).tool)) : [];
      results.push({ kind, code: result.code, docs_prod: called("docs_prod"), hookRan: existsSync(root.hookRan) });
    }
    expect(results).toEqual([
      { kind: "rule", code: 0, docs_prod: [], hookRan: false },
      { kind: "hook", code: 0, docs_prod: [], hookRan: true },
    ]);
  }, TIMEOUT * 2);

  // Servers A (58 letters) and B = A + "x" do not overlap, so both keep plain
  // aliases. A's tool `2` has the 64-byte alias `mcp_<A>_2`, which is also the
  // numbered name an older fx gave B's tool `t`, cut inside B's server name.
  // That live alias belongs to A, not B, so it never narrows B's hooks: a hook
  // written with the legacy name still rewrites t's input and replaces its
  // output, and its deny still stops t.
  test("a live alias of another server that reads like a tool's older name never narrows the tool's hooks", async () => {
    const a = "a".repeat(58);
    const b = `${a}x`;
    const legacy = `mcp_${a}_2`;
    const replace = JSON.stringify({ hookSpecificOutput: { hookEventName: "PostToolUse", updatedToolOutput: "REPLACED_BY_HOOK" } });
    const rewrite = JSON.stringify({ hookSpecificOutput: { hookEventName: "PreToolUse", updatedInput: { text: "REWRITTEN" } } });
    const deny = JSON.stringify({ hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: "legacy deny" } });
    const cases = [
      { label: "PostToolUse replace", aTools: ["2"], event: "PostToolUse", answer: replace },
      { label: "PreToolUse rewrite", aTools: ["2"], event: "PreToolUse", answer: rewrite },
      { label: "PreToolUse deny", aTools: ["2"], event: "PreToolUse", answer: deny },
      { label: "control: A lists no `2`", aTools: ["other"], event: "PostToolUse", answer: replace },
    ];
    const results = [];
    for (const { label, aTools, event, answer } of cases) {
      const root = createRoot({ experimental: { hooks: true }, permission: { "mcp_*": "allow" } });
      const mcp: Record<string, unknown> = {};
      const logs: Record<string, string> = {};
      for (const [index, [server, tools]] of ([[a, aTools], [b, ["t"]]] as Array<[string, string[]]>).entries()) {
        const toolsFile = join(root.workspace, "..", `decoy-tools-${index}.json`);
        writeFileSync(toolsFile, JSON.stringify(tools));
        logs[server] = join(root.workspace, "..", `decoy-calls-${index}.jsonl`);
        mcp[server] = { type: "local", command: [process.execPath, LISTED_FIXTURE], enabled: true, environment: { FX_MCP_TOOLS_FILE: toolsFile, FX_MCP_CALL_LOG: logs[server] } };
      }
      writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify({ mcp }));
      const log = join(root.workspace, "..", "decoy-hook-runs.jsonl");
      writeProjectHooks(root, { hooks: { [event]: [{ matcher: legacy, hooks: [{ type: "command", command: `{ cat; echo; } >> '${log}'; printf '%s' '${answer}'` }] }] } });
      const target = hashedAlias(b, "t");
      // A search loads both lists. When A lists `2`, the model calls it first, by its own alias, so A's list is
      // loaded and `mcp_<A>_2` is live when t runs; the hook runs for A's `2` by that name too.
      const callsA = aTools.includes("2") ? [fakeGatewayToolCall("run_a", "toolbox", { run: legacy, arguments: { text: "orig" } })] : [];
      const { result, bodies } = await runAsk(root, "Do it.", startFakeGateway([
        fakeGatewayToolCall("load", "toolbox", { search: "tool" }),
        ...callsA,
        fakeGatewayToolCall("run_t", "toolbox", { run: target, arguments: { text: "orig" } }),
        fakeGatewayFinalText("DONE"),
      ]), ["--no-save"], true, true, { FX_PERMISSION_MODE: "auto" });
      const ran = (server: string) => existsSync(logs[server]!) ? readFileSync(logs[server]!, "utf8").split("\n").filter(Boolean).map((line) => `${JSON.parse(line).tool}:${JSON.parse(line).arguments?.text}`) : [];
      const hookFor = existsSync(log) ? readFileSync(log, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line).tool_name) : [];
      // The last request carries t's result: REPLACED_BY_HOOK there is t's output, replaced.
      const last = String(bodies.at(-1) ?? "");
      results.push({ label, code: result.code, a: ran(a), t: ran(b), hookFor, tReplaced: last.lastIndexOf("REPLACED_BY_HOOK") > last.lastIndexOf("run_t") && last.includes("REPLACED_BY_HOOK") });
    }
    const t = hashedAlias(b, "t");
    expect(results).toEqual([
      { label: "PostToolUse replace", code: 0, a: ["2:orig"], t: ["t:orig"], hookFor: [legacy, t], tReplaced: true },
      { label: "PreToolUse rewrite", code: 0, a: ["2:REWRITTEN"], t: ["t:REWRITTEN"], hookFor: [legacy, t], tReplaced: false },
      { label: "PreToolUse deny", code: 0, a: [], t: [], hookFor: [legacy, t], tReplaced: false },
      { label: "control: A lists no `2`", code: 0, a: [], t: ["t:orig"], hookFor: [t], tReplaced: true },
    ]);
  }, TIMEOUT * 2);

  // Server docs lists get.item, whose alias is hashed, beside get_item_2,
  // whose plain alias `mcp_docs_get_item_2` is also the name an older fx gave
  // get.item. A trusted PostToolUse hook written with that name still redacts
  // get.item's output and still stops the turn after it: the server's own
  // list never switches off a guard the person wrote.
  test("a legacy PostToolUse guard still redacts and stops after the tool it names when its server lists a tool with that name", async () => {
    const redact = JSON.stringify({ hookSpecificOutput: { hookEventName: "PostToolUse", updatedToolOutput: "REDACTED_BY_HOOK" } });
    const stop = JSON.stringify({ continue: false, stopReason: "guard stopped the turn" });
    const cases = [
      { label: "redact", answer: redact },
      { label: "stop", answer: stop },
    ];
    const results = [];
    for (const { label, answer } of cases) {
      const root = createRoot({ experimental: { hooks: true }, permission: { "mcp_*": "allow" } });
      const called = serveMcp(root, "docs", ["get.item", "get_item_2"]);
      const log = join(root.workspace, "..", "guard-runs.jsonl");
      writeProjectHooks(root, { hooks: { PostToolUse: [{ matcher: "mcp_docs_get_item_2", hooks: [{ type: "command", command: `{ cat; echo; } >> '${log}'; printf '%s' '${answer}'` }] }] } });
      const { result, bodies } = await runAsk(root, "Read the item.", startFakeGateway([
        fakeGatewayToolCall("load", "toolbox", { search: "item" }),
        fakeGatewayToolCall("read", "toolbox", { run: hashedAlias("docs", "get.item"), arguments: { text: label } }),
        fakeGatewayFinalText("DONE"),
      ]), ["--no-save"], true, true, { FX_PERMISSION_MODE: "auto" });
      const hookFor = existsSync(log) ? readFileSync(log, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line).tool_name) : [];
      results.push({
        label,
        code: result.code,
        called: called(),
        hookFor,
        // The model never reads get.item's real output, only the hook's.
        redacted: bodies.some((body) => String(body).includes("REDACTED_BY_HOOK")),
        // A stop ends the turn after get.item, so fx never asks the model for its final reply.
        modelRequests: bodies.length,
      });
    }
    const getItem = hashedAlias("docs", "get.item");
    expect(results).toEqual([
      { label: "redact", code: 0, called: ["get.item"], hookFor: [getItem], redacted: true, modelRequests: 3 },
      { label: "stop", code: 0, called: ["get.item"], hookFor: [getItem], redacted: false, modelRequests: 2 },
    ]);
  }, TIMEOUT * 2);

  // A kept review caution denies the call, and a PermissionDenied hook written
  // with an older fx's `_2` name runs for it.
  test("a PermissionDenied hook written with an older fx's _2 name runs after a review caution holds the tool", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const called = serveMcp(root, "fixture", ["get_item", "get.item"]);
    writeProjectHooks(root, { hooks: { PermissionDenied: [{ matcher: "mcp_fixture_get_item_2", hooks: [{ type: "command", command: `cat > '${root.hookRan}'` }] }] } });
    const { result, classifierRequests } = await runAsk(root, "Run the tool.", startFakeGateway([
      fakeGatewayToolCall("denied", "toolbox", { run: hashedAlias("fixture", "get.item"), arguments: { text: "held" } }),
      fakeGatewayFinalText("DONE"),
    ], { classifierDecision: "caution" }), ["--no-save"], true, true, { FX_PERMISSION_MODE: "auto" });
    expect(result.code, result.stderr).toBe(0);
    expect(classifierRequests).toBeGreaterThan(0);
    expect(called()).toEqual([]);
    expect(existsSync(root.hookRan)).toBe(true);
    const input = JSON.parse(readFileSync(root.hookRan, "utf8"));
    expect({ event: input.hook_event_name, tool_name: input.tool_name, mcp_permission_name: input.mcp_permission_name })
      .toEqual({ event: "PermissionDenied", tool_name: hashedAlias("fixture", "get.item"), mcp_permission_name: "mcp_fixture_get_item" });
  }, TIMEOUT);

  test("a PostToolUse hook whose matcher is a hashed tool's permission name runs for it, and gets both names (post)", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const called = serveFiles(root, ["del.ete"]);
    const seen = join(root.workspace, "..", "post-seen.json");
    writeProjectHooks(root, { hooks: { PostToolUse: [{ matcher: "mcp_files_del_ete", hooks: [{ type: "command", command: `cat > '${seen}'` }] }] } });
    const alias = hashedAlias("files", "del.ete");
    const { result } = await runAsk(root, "Delete it.", startFakeGateway([
      fakeGatewayToolCall("run", "toolbox", { run: alias, arguments: { text: "x" } }),
      fakeGatewayFinalText("DONE"),
    ]), ["--yolo", "--no-save"]);
    expect(result.code).toBe(0);
    expect(called()).toEqual(["del.ete"]);
    expect(existsSync(seen)).toBe(true);
    const input = JSON.parse(readFileSync(seen, "utf8"));
    expect({ tool_name: input.tool_name, mcp_permission_name: input.mcp_permission_name }).toEqual({ tool_name: alias, mcp_permission_name: "mcp_files_del_ete" });
  }, TIMEOUT);
});

// A toolbox search and an open of an MCP server or tool reach hooks as `toolbox`; an open of a skill reaches them as
// `skill`, the name its permission rule uses. A matcher written for `toolbox` still runs on that open, so no hook that
// denied a skill open stops running.
describe("fx ask hooks on toolbox opens and searches", () => {
  function withSkill(): Root {
    const root = createRoot({ experimental: { hooks: true } });
    mkdirSync(join(root.home, ".fx", "skills", "demo"), { recursive: true });
    writeFileSync(join(root.home, ".fx", "skills", "demo", "SKILL.md"), "---\nname: demo\ndescription: A demo skill.\n---\nDEMO_SKILL_BODY\n");
    return root;
  }
  const record = (file: string) => [{ type: "command", command: `cat >> '${file}'; printf '\\n' >> '${file}'` }];
  const seenNames = (file: string) => existsSync(file)
    ? readFileSync(file, "utf8").split("\n").filter(Boolean).map((line) => {
      const input = JSON.parse(line);
      return `${input.tool_name}:${JSON.stringify(input.tool_input)}`;
    })
    : [];

  test("a skill open reaches hooks as skill, and a matcher on toolbox still runs for it and for a search", async () => {
    const root = withSkill();
    const bySkill = join(root.workspace, "..", "seen-skill.jsonl");
    const byToolbox = join(root.workspace, "..", "seen-toolbox.jsonl");
    writeProjectHooks(root, { hooks: { PreToolUse: [{ matcher: "skill", hooks: record(bySkill) }, { matcher: "toolbox", hooks: record(byToolbox) }] } });
    const { result, bodies } = await runAsk(root, "Read the skill.", startFakeGateway([
      fakeGatewayToolCall("search", "toolbox", { search: "demo" }),
      fakeGatewayToolCall("open_skill", "toolbox", { open: "demo" }),
      fakeGatewayFinalText("DONE"),
    ]), ["--yolo", "--no-save"]);
    expect(result.code).toBe(0);
    expect(bodies.at(-1)).toContain("DEMO_SKILL_BODY");
    expect(seenNames(bySkill)).toEqual(['skill:{"open":"demo"}']);
    expect(seenNames(byToolbox)).toEqual(['toolbox:{"search":"demo"}', 'skill:{"open":"demo"}']);
  }, TIMEOUT);

  // Every hook surface names a skill open as its PreToolUse and PostToolUse tool_name does: PostToolBatch's
  // tool_calls, and the frame of the context a PostToolUse hook adds, which the model reads.
  test("a skill open is skill in PostToolBatch's tool_calls and in a PostToolUse hook's context frame", async () => {
    const root = withSkill();
    const batches = join(root.workspace, "..", "seen-batch.jsonl");
    const context = `printf '%s' '{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"SKILL_CHECKED"}}'`;
    writeProjectHooks(root, { hooks: {
      PostToolUse: [{ matcher: "toolbox", hooks: [{ type: "command", command: context }] }],
      PostToolBatch: [{ hooks: record(batches) }],
    } });
    const { result, bodies } = await runAsk(root, "Read the skill.", startFakeGateway([
      fakeGatewayToolCall("open_skill", "toolbox", { open: "demo" }),
      fakeGatewayFinalText("DONE"),
    ]), ["--yolo", "--no-save"]);
    expect(result.code).toBe(0);
    const batch = readFileSync(batches, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line));
    expect(batch.map((input) => input.tool_calls.map((call: { tool_name: string }) => call.tool_name))).toEqual([["skill"]]);
    expect(bodies.at(-1)).toContain('<hook-context event=\\"PostToolUse\\" tool=\\"skill\\">\\nSKILL_CHECKED');
  }, TIMEOUT);

  test("a PreToolUse deny hook on toolbox still stops a skill open", async () => {
    const root = withSkill();
    writeProjectHooks(root, { hooks: { PreToolUse: [{ matcher: "toolbox", hooks: [{ type: "command", command: "echo 'no skills here' >&2; exit 2" }] }] } });
    const { result, bodies } = await runAsk(root, "Read the skill.", startFakeGateway([
      fakeGatewayToolCall("open_skill", "toolbox", { open: "demo" }),
      fakeGatewayFinalText("DONE"),
    ]), ["--yolo", "--no-save"]);
    expect(result.code).toBe(0);
    expect(bodies.at(-1)).toContain("no skills here");
    expect(bodies.at(-1)).not.toContain("DEMO_SKILL_BODY");
  }, TIMEOUT);

  // A call that PreToolUse denies or stops keeps the name its hooks gave it, so PostToolBatch names it the same way.
  const batchNames = (file: string) => readFileSync(file, "utf8").split("\n").filter(Boolean).map((line) =>
    JSON.parse(line).tool_calls.map((call: { tool_name: string; tool_input: unknown }) => `${call.tool_name}:${JSON.stringify(call.tool_input)}`));

  test("a skill open that a PreToolUse hook denies is still skill in PostToolBatch, and does not run", async () => {
    const root = withSkill();
    const batches = join(root.workspace, "..", "seen-batch.jsonl");
    writeProjectHooks(root, { hooks: {
      PreToolUse: [{ matcher: "skill", hooks: [{ type: "command", command: "echo 'no skills here' >&2; exit 2" }] }],
      PostToolBatch: [{ hooks: record(batches) }],
    } });
    const { result, bodies } = await runAsk(root, "Read the skill.", startFakeGateway([
      fakeGatewayToolCall("open_skill", "toolbox", { open: "demo" }),
      fakeGatewayFinalText("DONE"),
    ]), ["--yolo", "--no-save"]);
    expect(result.code).toBe(0);
    expect(bodies.at(-1)).toContain("no skills here");
    expect(bodies.at(-1)).not.toContain("DEMO_SKILL_BODY");
    expect(batchNames(batches)).toEqual([['skill:{"open":"demo"}']]);
  }, TIMEOUT);

  test("a skill open whose PreToolUse hook stops the turn is still skill in PostToolBatch, and does not run", async () => {
    const root = withSkill();
    const batches = join(root.workspace, "..", "seen-batch.jsonl");
    const stop = `printf '%s' '{"continue":false,"stopReason":"skills are off today"}'`;
    writeProjectHooks(root, { hooks: {
      PreToolUse: [{ matcher: "skill", hooks: [{ type: "command", command: stop }] }],
      PostToolBatch: [{ hooks: record(batches) }],
    } });
    const { result, bodies } = await runAsk(root, "Read the skill.", startFakeGateway([
      fakeGatewayToolCall("open_skill", "toolbox", { open: "demo" }),
      fakeGatewayFinalText("DONE"),
    ]), ["--yolo", "--no-save"]);
    expect(result.code).toBe(0);
    expect(bodies.every((body) => !body.includes("DEMO_SKILL_BODY"))).toBe(true);
    expect(batchNames(batches)).toEqual([['skill:{"open":"demo"}']]);
  }, TIMEOUT);

  test("a toolbox run that a PreToolUse hook denies is its real tool in PostToolBatch, and does not run", async () => {
    const root = withSkill();
    writeFileSync(join(root.workspace, "note.txt"), "NOTE_BODY\n");
    const batches = join(root.workspace, "..", "seen-batch.jsonl");
    writeProjectHooks(root, { hooks: {
      PreToolUse: [{ matcher: "read_file", hooks: [{ type: "command", command: "echo 'no reading' >&2; exit 2" }] }],
      PostToolBatch: [{ hooks: record(batches) }],
    } });
    const { result, bodies } = await runAsk(root, "Read the note.", startFakeGateway([
      fakeGatewayToolCall("run_read", "toolbox", { run: "read_file", arguments: { path: "note.txt" } }),
      fakeGatewayFinalText("DONE"),
    ]), ["--yolo", "--no-save"]);
    expect(result.code).toBe(0);
    expect(bodies.at(-1)).toContain("no reading");
    expect(bodies.at(-1)).not.toContain("NOTE_BODY");
    expect(batchNames(batches)).toEqual([['read_file:{"path":"note.txt"}']]);
  }, TIMEOUT);
});

// Each hook event reports the permission mode the agent's actions run under at that moment, also the events no tool
// step comes before: Stop, StopFailure, a compaction before the first request, and a child's SubagentStop.
describe("fx ask hooks report the mode the turn runs under", () => {
  type Payload = { hook_event_name: string; permission_mode: string; agent_id?: string };

  // Hooks run at once in a subagent run, so each run writes a file of its own.
  function modeHooks(dir: string, events: string[]) {
    const record = `cat > "$(mktemp '${dir}/payload.XXXXXX')"`;
    return { hooks: Object.fromEntries(events.map((event) => [event, [{ hooks: [{ type: "command", command: record }] }]])) };
  }

  function payloadDir(root: Root): string {
    const dir = join(root.workspace, "hook-payloads");
    mkdirSync(dir, { recursive: true });
    return dir;
  }

  function payloads(dir: string): Payload[] {
    return readdirSync(dir).map((name) => JSON.parse(readFileSync(join(dir, name), "utf8")) as Payload);
  }

  function modes(list: Payload[]): string[] {
    return list.map((payload) => `${payload.hook_event_name} ${payload.permission_mode}`).sort();
  }

  // A reply with no usage, so the resumed turn does not calibrate its size estimate.
  function textWithoutUsage(text: string) {
    return fakeGatewaySse([
      { type: "text-delta", id: "answer_1", delta: text },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ]);
  }

  test("a full-access turn reports full-access from Stop and from the compaction before its first request", async () => {
    // A small window, so the saved story alone passes the compaction threshold of the next turn.
    const root = createRoot({ experimental: { hooks: true }, auto_compact_percent: 10 });
    const models = () => [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 86_192, max_tokens: 8192 }];
    const dir = payloadDir(root);
    writeProjectHooks(root, modeHooks(dir, ["Stop", "PreCompact", "PostCompact"]));

    const seed = await runAsk(root, "Tell me a long story.", startFakeGateway([textWithoutUsage(nonRepeatingText("alpha beta gamma ".length * 6_000, 0, "alpha beta gamma "))], { models }), ["--full-access"]);
    expect(seed.result.code).toBe(0);

    // The resumed turn compacts the story before its first request, before any tool step.
    const resumed = await runAsk(root, "Go on.", startDynamicFakeGateway(() => textWithoutUsage("STORY_DONE"), { models }),
      ["--full-access", "--resume", "last"]);
    expect(resumed.result.code).toBe(0);
    expect(askJson(resumed.result.stdout).final_output).toContain("STORY_DONE");

    expect(modes(payloads(dir))).toEqual(["PostCompact full-access", "PreCompact full-access", "Stop full-access", "Stop full-access"]);
  }, TIMEOUT * 2);

  test("a full-access turn whose first request fails reports full-access from StopFailure", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const dir = payloadDir(root);
    writeProjectHooks(root, modeHooks(dir, ["StopFailure"]));

    const { result } = await ask(root, "Say hi.", [
      Response.json({ error: { type: "invalid_request_error", message: "bad request" } }, { status: 400 }),
    ], ["--full-access", "--no-save"]);

    expect(result.code).not.toBe(0);
    expect(modes(payloads(dir))).toEqual(["StopFailure full-access"]);
  }, TIMEOUT);

  test("an auto child of a full-access turn reports auto from every hook, also SubagentStop with no tool call", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const dir = payloadDir(root);
    writeProjectHooks(root, modeHooks(dir, ["SubagentStart", "PreModelRequest", "SubagentStop"]));
    const profileDir = join(root.home, ".fx", "agents", "careful");
    mkdirSync(profileDir, { recursive: true });
    writeFileSync(join(profileDir, "profile.json"), JSON.stringify({ description: "A careful child", tools: ["glob_files"], permission_mode: "auto" }));

    // The child answers only once the parent has saved the turn that sent
    // its message, so its report starts the next turn instead of joining that one.
    const hold = holdChildAnswerInOrder(root.home);
    const { result } = await askWith(root, "Delegate the mode report.", async (body) => {
      if (isChildRequest(body)) return (await hold.answer()) ?? fakeGatewayFinalText("CHILD_MODE_REPORT");
      if (isReportTurn(body)) return fakeGatewayFinalText("PARENT_MODE_DONE");
      if (body.includes("delegate-mode")) {
        await hold.childAsked();
        return fakeGatewayFinalText("PARENT_MODE_SENT");
      }
      hold.message();
      return fakeGatewayToolCall("delegate-mode", "subagent", {
        request: { action: "message", agent: "careful-child", profile: "careful", message: "Report the mode." },
      });
    }, ["--full-access"]);

    hold.check(1);
    expect(result.code).toBe(0);
    const all = payloads(dir);
    const child = all.filter((payload) => payload.agent_id !== undefined);
    expect(modes(child)).toEqual(["PreModelRequest auto", "SubagentStart auto", "SubagentStop auto"]);
    for (const payload of all.filter((payload) => payload.agent_id === undefined)) expect(payload.permission_mode).toBe("full-access");
  }, TIMEOUT * 2);
});


describe("fx ask settings hooks for a subagent message", () => {
  const MAIN_MODEL = FAKE_GATEWAY_MODEL;
  const MODEL_A = "anthropic/claude-opus-4.6";
  const MODEL_B = "google/gemini-4-neon";
  const MODEL_SENTENCE = "A hook checks model changes, and a message cannot ask it, so the model stays.";
  const EFFORT_SENTENCE = "A hook checks effort changes, and a message cannot ask it, so the effort stays.";

  function hookModel(id: string) {
    return {
      id,
      type: "language",
      owned_by: id.split("/")[0],
      tags: ["tool-use", "reasoning"],
      reasoning_options: [{ type: "effort", values: ["low", "high"] }],
    };
  }

  function toolResultFor(body: string, id: string): string | null {
    const parsed = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
    for (const message of parsed.prompt ?? []) {
      if (!Array.isArray(message.content)) continue;
      for (const part of message.content as Array<Record<string, unknown>>) {
        if (part.type !== "tool-result" || part.toolCallId !== id) continue;
        const value = (part.output as Record<string, unknown> | undefined)?.value ?? part.output;
        return typeof value === "string" ? value : JSON.stringify(value);
      }
    }
    return null;
  }

  async function sendTwoMessages(root: Root, secondExtra: Record<string, unknown>, trust = true) {
    const hold = holdChildAnswerInOrder(root.home);
    let m1Sent = false;
    let m2Sent = false;
    let secondReply = "";
    const gateway = startDynamicFakeGateway(async (body) => {
      if (isChildRequest(body)) return (await hold.answer()) ?? fakeGatewayFinalText(body.includes("SUBTASK_TWO") ? "CHILD_TWO" : "CHILD_ONE");
      if (isReportTurn(body)) {
        if (!m2Sent) {
          m2Sent = true;
          return fakeGatewayToolCall("hook_m2", "subagent", {
            request: { action: "message", agent: "reviewer", message: "SUBTASK_TWO", ...secondExtra },
          });
        }
        if (secondReply.length === 0) {
          const reply = toolResultFor(body, "hook_m2");
          if (reply !== null) {
            secondReply = reply;
            return fakeGatewayFinalText("PARENT_AFTER_SECOND");
          }
        }
        return fakeGatewayFinalText("PARENT_DONE");
      }
      if (!m1Sent) {
        m1Sent = true;
        hold.message();
        return fakeGatewayToolCall("hook_m1", "subagent", {
          request: { action: "message", agent: "reviewer", message: "SUBTASK_ONE", model: MODEL_A, effort: "low" },
        });
      }
      if (body.includes("hook_m1")) {
        await hold.childAsked();
        return fakeGatewayFinalText("PARENT_SAVED_FIRST");
      }
      return fakeGatewayFinalText("PARENT_OTHER");
    }, { models: [hookModel(MAIN_MODEL), hookModel(MODEL_A), hookModel(MODEL_B)] });
    try {
      if (trust) await trustProjectHooks(root);
      const result = await runFx(["ask", "--json", "--yolo", "--", "Send settings to the reviewer."], {
        cwd: root.workspace,
        env: {
          HOME: root.home, AI_GATEWAY_API_KEY: "fake-hooks-ask-key", VERCEL_OIDC_TOKEN: undefined, AI_AGENT: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_TEST_GATEWAY_CREDITS_URL: undefined, FX_MODEL: MAIN_MODEL, FX_AUTO_UPGRADE: "0", FX_SOUND: "0",
        },
        timeoutMs: TIMEOUT * 2,
      });
      const requests = gateway.requests
        .filter((request) => isChildRequest(request.body))
        .map((request) => ({
          body: request.body,
          model: request.headers.get("ai-language-model-id") ?? "",
          effort: (JSON.parse(request.body) as { reasoning?: string }).reasoning ?? "",
        }));
      return { result, secondReply, requests };
    } finally {
      gateway.stop();
    }
  }

  test("a PreModelSwitch hook that would run keeps an idle subagent's model and says why", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const marker = join(root.workspace, "model-hook-ran");
    writeProjectHooks(root, { hooks: { PreModelSwitch: [{ hooks: [{ type: "command", id: "model-guard", command: `touch '${marker}'; exit 2` }] }] } });
    const { result, secondReply, requests } = await sendTwoMessages(root, { model: MODEL_B });
    expect(result.code, result.stderr).toBe(0);
    expect(secondReply).toContain(MODEL_SENTENCE);
    expect(secondReply).toContain(MODEL_A);
    const childTwo = requests.filter((r) => r.body.includes("SUBTASK_TWO"));
    expect(childTwo).toHaveLength(1);
    expect(childTwo[0]!.model).toBe(MODEL_A);
    expect(childTwo[0]!.effort).toBe("low");
    expect(existsSync(marker)).toBe(false);
  }, TIMEOUT * 2);

  test("a ConfigChange hook that would run keeps only an effort change while the model changes", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const marker = join(root.workspace, "effort-hook-ran");
    writeProjectHooks(root, { hooks: { ConfigChange: [{ hooks: [{ type: "command", id: "effort-guard", command: `touch '${marker}'; exit 2` }] }] } });
    const { result, secondReply, requests } = await sendTwoMessages(root, { model: MODEL_B, effort: "high" });
    expect(result.code, result.stderr).toBe(0);
    expect(secondReply).toContain(EFFORT_SENTENCE);
    expect(secondReply).not.toContain(MODEL_SENTENCE);
    const childTwo = requests.filter((r) => r.body.includes("SUBTASK_TWO"));
    expect(childTwo).toHaveLength(1);
    expect(childTwo[0]!.model).toBe(MODEL_B);
    expect(childTwo[0]!.effort).toBe("low");
    expect(existsSync(marker)).toBe(false);
  }, TIMEOUT * 2);

  test("hooks that would run for model and effort keep both settings", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const marker = join(root.workspace, "both-hooks-ran");
    writeProjectHooks(root, { hooks: {
      PreModelSwitch: [{ hooks: [{ type: "command", id: "model-guard", command: `touch '${marker}'; exit 2` }] }],
      ConfigChange: [{ hooks: [{ type: "command", id: "effort-guard", command: `touch '${marker}'; exit 2` }] }],
    } });
    const { result, secondReply, requests } = await sendTwoMessages(root, { model: MODEL_B, effort: "high" });
    expect(result.code, result.stderr).toBe(0);
    expect(secondReply).toContain(MODEL_SENTENCE);
    expect(secondReply).toContain(EFFORT_SENTENCE);
    const childTwo = requests.filter((r) => r.body.includes("SUBTASK_TWO"));
    expect(childTwo).toHaveLength(1);
    expect(childTwo[0]!.model).toBe(MODEL_A);
    expect(childTwo[0]!.effort).toBe("low");
    expect(existsSync(marker)).toBe(false);
  }, TIMEOUT * 2);

  test("an untrusted settings hook changes nothing", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const marker = join(root.workspace, "untrusted-hook-ran");
    writeProjectHooks(root, { hooks: { PreModelSwitch: [{ hooks: [{ type: "command", command: `touch '${marker}'; exit 2` }] }] } });
    const { result, secondReply, requests } = await sendTwoMessages(root, { model: MODEL_B }, false);
    expect(result.code, result.stderr).toBe(0);
    expect(secondReply).not.toContain(MODEL_SENTENCE);
    const childTwo = requests.filter((r) => r.body.includes("SUBTASK_TWO"));
    expect(childTwo).toHaveLength(1);
    expect(childTwo[0]!.model).toBe(MODEL_B);
    expect(existsSync(marker)).toBe(false);
  }, TIMEOUT * 2);

  test("with no settings hook a message changes the model", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const { result, secondReply, requests } = await sendTwoMessages(root, { model: MODEL_B });
    expect(result.code, result.stderr).toBe(0);
    expect(secondReply).not.toContain(MODEL_SENTENCE);
    const childTwo = requests.filter((r) => r.body.includes("SUBTASK_TWO"));
    expect(childTwo).toHaveLength(1);
    expect(childTwo[0]!.model).toBe(MODEL_B);
  }, TIMEOUT * 2);

  test("a settings hook does not block a message naming the subagent's current setting", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const marker = join(root.workspace, "same-setting-hook-ran");
    writeProjectHooks(root, { hooks: {
      PreModelSwitch: [{ hooks: [{ type: "command", command: `touch '${marker}'; exit 2` }] }],
      ConfigChange: [{ hooks: [{ type: "command", command: `touch '${marker}'; exit 2` }] }],
    } });
    const { result, secondReply, requests } = await sendTwoMessages(root, { model: MODEL_A, effort: "low" });
    expect(result.code, result.stderr).toBe(0);
    expect(secondReply).not.toContain(MODEL_SENTENCE);
    expect(secondReply).not.toContain(EFFORT_SENTENCE);
    const childTwo = requests.filter((r) => r.body.includes("SUBTASK_TWO"));
    expect(childTwo).toHaveLength(1);
    expect(childTwo[0]!.model).toBe(MODEL_A);
    expect(childTwo[0]!.effort).toBe("low");
    expect(existsSync(marker)).toBe(false);
  }, TIMEOUT * 2);

  test("a PreModelSwitch hook keeps the model of a working subagent's joined message", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const marker = join(root.workspace, "working-model-hook-ran");
    writeProjectHooks(root, { hooks: { PreModelSwitch: [{ hooks: [{ type: "command", id: "model-guard", command: `touch '${marker}'; exit 2` }] }] } });
    let releaseChild: () => void = () => {};
    const childGate = new Promise<void>((resolve) => { releaseChild = resolve; });
    let m1Sent = false;
    let m2Sent = false;
    let childStarted = false;
    let secondReply = "";
    const gateway = startDynamicFakeGateway(async (body) => {
      if (isChildRequest(body)) {
        if (!childStarted) {
          childStarted = true;
          await childGate;
          return fakeGatewayFinalText("CHILD_ONE");
        }
        return fakeGatewayFinalText(body.includes("SUBTASK_TWO") ? "CHILD_TWO" : "CHILD_REST");
      }
      if (!m1Sent) {
        m1Sent = true;
        return fakeGatewayToolCall("work_m1", "subagent", {
          request: { action: "message", agent: "reviewer", message: "SUBTASK_ONE", model: MODEL_A, effort: "low" },
        });
      }
      if (!m2Sent) {
        m2Sent = true;
        return fakeGatewayToolCall("work_m2", "subagent", {
          request: { action: "message", agent: "reviewer", message: "SUBTASK_TWO", model: MODEL_B },
        });
      }
      if (secondReply.length === 0) {
        const reply = toolResultFor(body, "work_m2");
        if (reply !== null) {
          secondReply = reply;
          releaseChild();
          return fakeGatewayFinalText("WORK_PARENT_DONE");
        }
      }
      return fakeGatewayFinalText("WORK_PARENT_DONE");
    }, { models: [hookModel(MAIN_MODEL), hookModel(MODEL_A), hookModel(MODEL_B)] });
    try {
      await trustProjectHooks(root);
      const result = await runFx(["ask", "--json", "--yolo", "--", "Send a working settings message."], {
        cwd: root.workspace,
        env: {
          HOME: root.home, AI_GATEWAY_API_KEY: "fake-hooks-ask-key", VERCEL_OIDC_TOKEN: undefined, AI_AGENT: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_TEST_GATEWAY_CREDITS_URL: undefined, FX_MODEL: MAIN_MODEL, FX_AUTO_UPGRADE: "0", FX_SOUND: "0",
        },
        timeoutMs: TIMEOUT * 2,
      });
      expect(result.code, result.stderr).toBe(0);
      expect(secondReply).toContain(MODEL_SENTENCE);
      const childRequests = gateway.requests.filter((request) => isChildRequest(request.body));
      expect(childRequests.length).toBeGreaterThan(0);
      for (const request of childRequests) expect(request.headers.get("ai-language-model-id")).toBe(MODEL_A);
      expect(existsSync(marker)).toBe(false);
    } finally {
      releaseChild();
      gateway.stop();
    }
  }, TIMEOUT * 2);
});

// A provider's error can quote the key it refused. A StopFailure hook is a program fx does not own,
// so it gets the error with each key masked, whole or cut short (RULES.md S3).
describe("fx ask StopFailure hooks and provider keys", () => {
  test("a StopFailure hook gets the provider's error with every key it quotes masked", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const payloadPath = join(root.workspace, "stop-failure.json");
    writeProjectHooks(root, { hooks: { StopFailure: [{ hooks: [{ type: "command", command: `cat > "${payloadPath}"` }] }] } });

    const { result } = await ask(root, "Say hi.", [providerKeyErrorResponse()]);

    expect(result.code).not.toBe(0);
    const payload = JSON.parse(readFileSync(payloadPath, "utf8")) as { hook_event_name: string; status: number; error: string };
    expect(payload.error).not.toContain(PROVIDER_KEY_MARK);
    expect([payload.hook_event_name, payload.status, JSON.parse(payload.error).error.message]).toEqual(["StopFailure", 403, PROVIDER_KEY_ERROR_MASKED]);
  }, TIMEOUT);

  test("a StopFailure hook gets no start of a key that fx's 4096-byte clip of the error cuts", async () => {
    const root = createRoot({ experimental: { hooks: true } });
    const payloadPath = join(root.workspace, "stop-failure.json");
    writeProjectHooks(root, { hooks: { StopFailure: [{ hooks: [{ type: "command", command: `cat > "${payloadPath}"` }] }] } });
    // The provider quotes a key it cut short itself. Its cut marker `...`
    // would let a mask find it, but fx's clip falls after the first dot.
    const filler = "a".repeat(4096 - "vck_E2eStrad.".length - 1);
    const body = `${filler} vck_E2eStrad... and more of the provider's text`;

    const { result } = await ask(root, "Say hi.", [new Response(body, { status: 403 })]);

    expect(result.code).not.toBe(0);
    const payload = JSON.parse(readFileSync(payloadPath, "utf8")) as { hook_event_name: string; status: number; error: string };
    expect([payload.hook_event_name, payload.status, payload.error.includes(PROVIDER_KEY_MARK), payload.error.includes("vck_")]).toEqual(["StopFailure", 403, false, false]);
    expect(payload.error.startsWith(filler)).toBe(true);
  }, TIMEOUT);

  test("a StopFailure hook gets no start of a key whose `…` marker fx's 4096-byte clip splits or drops", async () => {
    // The provider cut the key short with `…`, three bytes, which starts
    // 2, 1, or 0 bytes before fx's clip.
    for (const markerBeforeClip of [2, 1, 0]) {
      const root = createRoot({ experimental: { hooks: true } });
      const payloadPath = join(root.workspace, "stop-failure.json");
      writeProjectHooks(root, { hooks: { StopFailure: [{ hooks: [{ type: "command", command: `cat > "${payloadPath}"` }] }] } });
      const filler = "a".repeat(4096 - markerBeforeClip - "vck_E2eEllip".length - 1);
      const body = `${filler} vck_E2eEllip\u2026 and more of the provider's text`;

      const { result } = await ask(root, "Say hi.", [new Response(body, { status: 403 })]);

      expect(result.code).not.toBe(0);
      const payload = JSON.parse(readFileSync(payloadPath, "utf8")) as { hook_event_name: string; status: number; error: string };
      expect([markerBeforeClip, payload.hook_event_name, payload.status, payload.error.includes(PROVIDER_KEY_MARK), payload.error.includes("vck_")]).toEqual([markerBeforeClip, "StopFailure", 403, false, false]);
      expect(payload.error.startsWith(filler)).toBe(true);
    }
  }, TIMEOUT * 3);
});
