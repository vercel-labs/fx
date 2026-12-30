#!/usr/bin/env node
// A browser terminal whose workspace asks before each command
// (`permission: "prompt"`) shows the question and takes the person's answer,
// as the native terminal does: allow runs the command, deny does not, a
// Ctrl+C right after "always" keeps no session grant and one right after
// deny keeps no denial and sends no follow-up request, and
// `abort()` while the question is open ends fx and leaves the host's event
// loop running. The out-of-credits question, which waits on the same worker,
// takes its answer too. Each case runs in a child process: a wait that never
// yields would stop the event loop, and then no timer in that process fires.
import { spawnSync } from "node:child_process";
import { writeSync } from "node:fs";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { stripVTControlCharacters } from "node:util";
import { createFxTerminal, supportsJspi } from "../node.js";

const scriptPath = fileURLToPath(import.meta.url);
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const defaultWasm = resolve(scriptDir, "../../zig-out/bin/fx-term.wasm");
const caseArg = process.argv.find((arg) => arg.startsWith("--case="));
const wasmPath = resolve(process.argv.slice(2).find((arg) => !arg.startsWith("--")) || defaultWasm);

if (!supportsJspi()) {
  console.error("Node JSPI is disabled. Run with: node --experimental-wasm-jspi sdk/tests/test-term-permission-prompt.mjs");
  process.exit(2);
}

const encoder = new TextEncoder();
const decoder = new TextDecoder();
const commandQuestion = "Would you like to run the following command?";
const creditsQuestion = "Out of credits. What should fx do?";
const command = "printf permission-ran";
const caseDeadlineMs = 30000;
const exitDeadlineMs = 5000;
// A line written at once, so a parent reads it even when the child's event
// loop stops before it could flush.
const say = (line) => writeSync(1, `${line}\n`);

function sse(events) {
  return new Response(new ReadableStream({
    start(controller) {
      for (const event of events) controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
      controller.enqueue(encoder.encode("data: [DONE]\n\n"));
      controller.close();
    },
  }), { status: 200, headers: { "content-type": "text/event-stream" } });
}

function textReply(text) {
  return sse([
    { type: "text-delta", id: "answer", delta: text },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  ]);
}

const catalog = {
  object: "list",
  data: [{ id: "test/prompt-model", type: "language", released: 1, tags: ["tool-use"], context_window: 128000, max_tokens: 8192 }],
};

function commandCallReply(toolCallId, cmd = command) {
  return sse([
    { type: "tool-call", toolCallId, toolName: "shell", input: { action: "run", command: cmd } },
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]);
}

// The fake model server: the first request asks to run `command`, or meets
// an empty account in the credits case, and every later one gets `reply`.
// With `secondCall`, the second request asks to run `command` again.
function createGateway(kind, reply, { secondCall = false, scripted } = {}) {
  const modelBodies = [];
  const queue = scripted ? [...scripted] : null;
  const fetch = async (_input, init = {}) => {
    if ((init.method || "GET") === "GET") {
      return new Response(JSON.stringify(catalog), { status: 200, headers: { "content-type": "application/json" } });
    }
    modelBodies.push(init.body ? decoder.decode(init.body) : "");
    if (queue) return queue.shift()();
    if (secondCall && modelBodies.length === 2) return commandCallReply("second-call");
    if (modelBodies.length > 1) return textReply(reply);
    if (kind === "credits") {
      return new Response(JSON.stringify({ error: { code: "credit_card_required", message: "Buy credits to use AI Gateway." } }), {
        status: 402,
        headers: { "content-type": "application/json" },
      });
    }
    return commandCallReply("prompt-call");
  };
  return { fetch, modelBodies };
}

function createWorkspace() {
  const execCalls = [];
  return {
    execCalls,
    workspace: {
      info: { version: 1, root: "/workspace", cwd: "/workspace", home: "/home/visitor", gitAvailable: false, ephemeral: true },
      permission: "prompt",
      exec(request) {
        execCalls.push(request.command);
        return { stdout: "permission-ran\n", stderr: "", exitCode: 0 };
      },
    },
  };
}

async function start(gateway, workspace, { cols = 100, env = {}, onStderr } = {}) {
  let text = "";
  let afterNextWrite = null;
  const config = new Map([["model", "test/prompt-model"], ["mode", "auto"]]);
  const runtime = await createFxTerminal({
    backend: "wasm",
    wasm: await readFile(wasmPath),
    terminal: {
      cols,
      rows: 30,
      write(value) {
        text += decoder.decode(value instanceof Uint8Array ? value : encoder.encode(value), { stream: true });
        const run = afterNextWrite;
        afterNextWrite = null;
        run?.();
      },
      async drain() {},
      onData() { return () => {}; },
      onResize() { return () => {}; },
    },
    env: { AI_GATEWAY_API_KEY: "term-permission-prompt-key", FX_THEME: "dark", ...env },
    ...(onStderr ? { stderr: onStderr } : {}),
    configStore: { get(id) { return config.get(id) ?? null; }, set(id, value) { config.set(id, value); } },
    fetch: gateway.fetch,
    workspace,
  });
  // `onNextWrite` runs its function inside fx's next write to the terminal,
  // while fx-term.wasm is still running.
  const terminal = { runtime, text: () => text, onNextWrite(run) { afterNextWrite = run; } };
  await waitFor(() => text.includes("Run /help for commands"), "fx-term startup", terminal);
  return terminal;
}

async function waitFor(predicate, label, terminal) {
  const deadline = performance.now() + 10000;
  while (!predicate()) {
    if (performance.now() >= deadline) {
      throw new Error(`timed out waiting for ${label}: output=${JSON.stringify(terminal.text().slice(-1500))}`);
    }
    await new Promise((resolveWait) => setTimeout(resolveWait, 10));
  }
}

async function expectExit(terminal, label) {
  const code = await Promise.race([
    terminal.runtime.exited,
    new Promise((_, reject) => setTimeout(() => reject(new Error(`timed out waiting for exit ${label}`)), exitDeadlineMs)),
  ]);
  if (code !== 0) throw new Error(`the terminal exited with ${code} ${label}`);
}

async function askToRun(gateway, terminal) {
  terminal.runtime.write("RUN_THE_COMMAND\r");
  await waitFor(() => gateway.modelBodies.length === 1 && terminal.text().includes(commandQuestion), "the command's question", terminal);
}

// Allow runs the command, its output reaches the model, and the turn ends.
async function allowCase() {
  const gateway = createGateway("command", "ALLOWED_TURN_DONE");
  const { workspace, execCalls } = createWorkspace();
  const terminal = await start(gateway, workspace);
  await askToRun(gateway, terminal);
  terminal.runtime.write("1");
  terminal.runtime.write("\r");
  await waitFor(() => terminal.text().includes("ALLOWED_TURN_DONE"), "the allowed turn's reply", terminal);
  if (execCalls.join(",") !== command) throw new Error(`the workspace ran ${JSON.stringify(execCalls)}`);
  if (!gateway.modelBodies[1].includes("permission-ran")) throw new Error("the command's output did not reach the model");
  terminal.runtime.write("/exit\r");
  await expectExit(terminal, "after allow");
}

// Deny runs nothing, the model hears the refusal, and the turn ends.
async function denyCase() {
  const gateway = createGateway("command", "DENIED_TURN_DONE");
  const { workspace, execCalls } = createWorkspace();
  const terminal = await start(gateway, workspace);
  await askToRun(gateway, terminal);
  terminal.runtime.write("3");
  terminal.runtime.write("\r");
  await waitFor(() => terminal.text().includes("DENIED_TURN_DONE"), "the denied turn's reply", terminal);
  if (execCalls.length !== 0) throw new Error(`the workspace ran ${JSON.stringify(execCalls)} after deny`);
  if (gateway.modelBodies.length !== 2 || !gateway.modelBodies[1].includes("prompt-call")) {
    throw new Error("the model did not get an answer for the denied call");
  }
  terminal.runtime.write("/exit\r");
  await expectExit(terminal, "after deny");
}

// Answers the open question with `key` and presses Ctrl+C right after it:
// the Ctrl+C reaches the input in fx's first frame after the key, the one
// that closes the question, so fx took the answer before it and reads the
// cancel only in its next pulse. The check after the answer must pulse to
// see it. Waits for the turn to end.
async function answerThenCancel(gateway, terminal, execCalls, key) {
  const shown = terminal.text().length;
  terminal.onNextWrite(() => terminal.runtime.write("\x03"));
  terminal.runtime.write(key);
  await waitFor(() => terminal.text().slice(shown).includes("Cancelled"), "the cancelled turn", terminal);
  if (execCalls.length !== 0) throw new Error(`the workspace ran ${JSON.stringify(execCalls)} in the cancelled turn`);
  if (gateway.modelBodies.length !== 1) throw new Error(`the cancelled turn sent ${gateway.modelBodies.length - 1} more model requests`);
}

// "Always" and a cancel right after it keep no session grant: the next turn
// asks again before it runs the same command.
async function alwaysThenCancelCase() {
  const gateway = createGateway("command", "SECOND_TURN_DONE", { secondCall: true });
  const { workspace, execCalls } = createWorkspace();
  const terminal = await start(gateway, workspace);
  await askToRun(gateway, terminal);
  await answerThenCancel(gateway, terminal, execCalls, "2");
  const shown = terminal.text().length;
  terminal.runtime.write("RUN_IT_AGAIN\r");
  await waitFor(
    () => execCalls.length > 0 || (gateway.modelBodies.length === 2 && terminal.text().slice(shown).includes(commandQuestion)),
    "the second turn's question",
    terminal,
  );
  if (execCalls.length !== 0) throw new Error(`the second turn ran ${JSON.stringify(execCalls)} without asking: the cancelled "always" kept a session grant`);
  terminal.runtime.write("3");
  terminal.runtime.write("\r");
  await waitFor(() => terminal.text().includes("SECOND_TURN_DONE"), "the second turn's reply", terminal);
  if (execCalls.length !== 0) throw new Error(`the workspace ran ${JSON.stringify(execCalls)} after deny`);
  terminal.runtime.write("/exit\r");
  await expectExit(terminal, "after always and a cancel");
}

// "Deny" and a cancel right after it send no follow-up request and keep no
// denial: the next request the model gets is the next turn's, with no denial
// in it.
async function denyThenCancelCase() {
  const gateway = createGateway("command", "SECOND_TURN_DONE");
  const { workspace, execCalls } = createWorkspace();
  const terminal = await start(gateway, workspace);
  await askToRun(gateway, terminal);
  await answerThenCancel(gateway, terminal, execCalls, "3");
  terminal.runtime.write("NEXT_TURN\r");
  await waitFor(() => terminal.text().includes("SECOND_TURN_DONE"), "the next turn's reply", terminal);
  if (gateway.modelBodies.length !== 2 || !gateway.modelBodies[1].includes("NEXT_TURN")) {
    throw new Error(`a request went out after the cancelled deny: ${gateway.modelBodies.length} requests`);
  }
  // The cancel came before fx kept the answer, so the model never reads a
  // denial as the call's result.
  if (gateway.modelBodies[1].includes("tool_permission_denied")) throw new Error("the cancelled deny reached the model as the call's result");
  if (execCalls.length !== 0) throw new Error(`the workspace ran ${JSON.stringify(execCalls)} after deny`);
  terminal.runtime.write("/exit\r");
  await expectExit(terminal, "after deny and a cancel");
}

// abort() while the question is open settles `exited`, and the process's own
// work after it still runs.
async function abortCase() {
  const gateway = createGateway("command", "NEVER_SENT");
  const { workspace, execCalls } = createWorkspace();
  const terminal = await start(gateway, workspace);
  await askToRun(gateway, terminal);
  terminal.runtime.abort();
  const code = await terminal.runtime.exited;
  if (code !== 130) throw new Error(`the aborted terminal exited with ${code}`);
  // A zero-delay timer: it fires only when the event loop runs timers again.
  await new Promise((resolveTimer) => setTimeout(resolveTimer, 0));
  const server = createServer((_request, response) => response.end("AFTER_ABORT_SERVED"));
  await new Promise((resolveListen) => server.listen(0, "127.0.0.1", resolveListen));
  try {
    const reply = await (await fetch(`http://127.0.0.1:${server.address().port}/`)).text();
    if (reply !== "AFTER_ABORT_SERVED") throw new Error(`the fake server answered ${JSON.stringify(reply)}`);
  } finally {
    await new Promise((resolveClose) => server.close(resolveClose));
  }
  if (execCalls.length !== 0) throw new Error(`the workspace ran ${JSON.stringify(execCalls)} after abort()`);
  if (gateway.modelBodies.length !== 1) throw new Error(`abort() sent ${gateway.modelBodies.length - 1} more model requests`);
}

// The out-of-credits question shows; "I added credits, retry" sends the
// request again, and its reply ends the turn.
async function creditsCase() {
  const gateway = createGateway("credits", "CREDITS_TURN_DONE");
  const terminal = await start(gateway, undefined);
  terminal.runtime.write("NEEDS_CREDITS\r");
  await waitFor(() => gateway.modelBodies.length === 1 && terminal.text().includes(creditsQuestion), "the out-of-credits question", terminal);
  terminal.runtime.write("1");
  terminal.runtime.write("\r");
  await waitFor(() => gateway.modelBodies.length === 2 && terminal.text().includes("CREDITS_TURN_DONE"), "the retried request's reply", terminal);
  if (!gateway.modelBodies[1].includes("NEEDS_CREDITS")) throw new Error("the retry did not carry the prompt");
  terminal.runtime.write("/exit\r");
  await expectExit(terminal, "after the credits question");
}

async function workspaceCleanIdentityCase() {
  const spoof = "@fx-placement:remote:prj_1:echo safe";
  const gateway = createGateway("command", "", {
    scripted: [
      () => commandCallReply("c1", spoof),
      () => textReply("T1_DONE"),
      () => commandCallReply("c2", spoof),
      () => textReply("T2_DONE"),
      () => commandCallReply("c3", "echo safe"),
      () => textReply("T3_DONE"),
    ],
  });
  const { workspace, execCalls } = createWorkspace();
  let stderrText = "";
  const errDecoder = new TextDecoder();
  const terminal = await start(gateway, workspace, {
    cols: 200,
    env: { FX_TRACE_STDERR: "1", FX_TRACE_SCOPES: "permission,tool" },
    onStderr: (chunk) => {
      stderrText += errDecoder.decode(chunk, { stream: true });
    },
  });
  const fail = (msg) => {
    const trace = stderrText.split("\n").filter((l) => l.includes("perm_identity.")).join("\n");
    throw new Error(`${msg}\ntrace:\n${trace}`);
  };
  const plain = () => stripVTControlCharacters(terminal.text());
  const runTurn = async (prompt, done, answerKey) => {
    const startIdx = plain().length;
    terminal.runtime.write(`${prompt}\r`);
    await waitFor(
      () => plain().slice(startIdx).includes(done) || plain().slice(startIdx).includes(commandQuestion),
      `${prompt} outcome`,
      terminal,
    );
    const prompted = plain().slice(startIdx).includes(commandQuestion);
    if (prompted !== (answerKey !== null)) fail(`${prompt}: prompted=${prompted}, expected=${answerKey !== null}`);
    if (answerKey !== null) {
      terminal.runtime.write(answerKey);
      await waitFor(() => plain().slice(startIdx).includes(done), `${prompt} reply`, terminal);
    }
  };

  await runTurn("TURN_ONE", "T1_DONE", "2");
  const beforePanel = plain().length;
  terminal.runtime.write("/permissions\r");
  await waitFor(
    () => {
      const s = plain().slice(beforePanel);
      return s.includes("Session grants") && (s.includes("Revoke") || s.includes(spoof));
    },
    "permissions panel",
    terminal,
  );
  const panelText = plain().slice(beforePanel);
  const beforeEsc = plain().length;
  terminal.runtime.write("\x1b");
  await waitFor(() => plain().length > beforeEsc, "close panel", terminal);

  await runTurn("TURN_TWO", "T2_DONE", null);
  if (execCalls.length !== 2 || execCalls[1] !== spoof) fail(`unexpected execCalls: ${JSON.stringify(execCalls)}`);
  await runTurn("TURN_THREE", "T3_DONE", "3");
  terminal.runtime.write("/exit\r");
  await expectExit(terminal, "after workspace-clean-identity");

  const wantGrant = `bash → @fx-workspace-clean:${spoof}`;
  if (!panelText.includes(wantGrant)) fail(`missing wrapped grant ${JSON.stringify(wantGrant)}\npanel=${panelText}`);
  if (execCalls.length !== 2) fail(`benign command ran after deny: ${JSON.stringify(execCalls)}`);
  const hasExplicit = stderrText.includes("event=perm_identity.target v=1 env=workspace_clean explicit=true");
  if (!hasExplicit || stderrText.includes("explicit=false")) fail("unexpected perm_identity.target trace");
}

const cases = {
  allow: allowCase,
  deny: denyCase,
  "always-then-cancel": alwaysThenCancelCase,
  "deny-then-cancel": denyThenCancelCase,
  abort: abortCase,
  credits: creditsCase,
  "workspace-clean-identity": workspaceCleanIdentityCase,
};

if (caseArg) {
  const name = caseArg.slice("--case=".length);
  try {
    await cases[name]();
    say(`CASE_PASSED ${name}`);
    process.exit(0);
  } catch (error) {
    say(`CASE_FAILED ${name}: ${error.message}`);
    process.exit(1);
  }
} else {
  // spawnSync waits without the event loop, so its deadline holds even when
  // a child stops its own.
  const flags = process.execArgv.length ? process.execArgv : ["--experimental-wasm-jspi"];
  const failures = [];
  for (const name of Object.keys(cases)) {
    const child = spawnSync(process.execPath, [...flags, scriptPath, `--case=${name}`, wasmPath], {
      encoding: "utf8",
      timeout: caseDeadlineMs,
      killSignal: "SIGKILL",
    });
    if (child.status === 0 && child.stdout.includes(`CASE_PASSED ${name}`)) continue;
    const said = child.stdout.split("\n").find((line) => line.startsWith("CASE_FAILED")) ?? "";
    failures.push(`${name}: ${said || `no result: status=${child.status} signal=${child.signal} error=${child.error?.message ?? ""}`}\nstderr=${child.stderr.slice(-1500)}`);
  }
  if (failures.length) {
    console.error(`term permission prompt failed:\n${failures.join("\n")}`);
    process.exit(1);
  }
  console.log("term permission prompt passed: allow_runs=true, deny_skips=true, always_then_cancel_asks_again=true, deny_then_cancel_sends_nothing=true, abort_keeps_event_loop=true, credits_question_answered=true");
}
