#!/usr/bin/env node
// A model request the provider refuses (a plain HTTP 400) leaves the browser
// terminal waiting for the person, as the native terminal does. Esc must end
// that wait and give the composer back, and `abort()` must end it too, so
// the host's own work goes on after `exited`. `/exit` must end fx in that
// wait at once whether the clear probe answered or is still unanswered, with
// no extra bytes written after exit and no crash on a late cursor reply. While a
// turn waits on the model, the input's own clocks must keep running: the
// "esc again" hint ends after its window, and a stalled paste lands. Two lone
// Escs must also cancel a turn whose reply is still streaming and give the
// composer back. `abort()` while a workspace `shell.run` waits must end the
// turn with no model request after it, and with no later command or session
// save either when the step holds a second `shell.run`. A Ctrl+C that a host
// with its own interrupt key passes on while the first of two `shell.run`
// calls runs must end the step after that call, which ends normally.
import { spawnSync } from "node:child_process";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxTerminal, supportsJspi } from "../node.js";

const scriptPath = fileURLToPath(import.meta.url);
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const defaultWasm = resolve(scriptDir, "../../zig-out/bin/fx-term.wasm");
const abortChild = process.argv.includes("--abort-child");
const abortShellRunChild = process.argv.includes("--abort-shell-run-child");
const abortTwoShellRunsChild = process.argv.includes("--abort-two-shell-runs-child");
const abortTwoHeldShellRunsChild = process.argv.includes("--abort-two-held-shell-runs-child");
const wasmPath = resolve(process.argv.slice(2).find((arg) => !arg.startsWith("--")) || defaultWasm);

if (!supportsJspi()) {
  console.error("Node JSPI is disabled. Run with: node --experimental-wasm-jspi sdk/tests/test-term-refused-turn.mjs");
  process.exit(2);
}

const wasm = await readFile(wasmPath);
const encoder = new TextEncoder();
const refusedStatus = "The provider rejected this request";
// fx asks where two cells land to detect an external terminal clear without
// holding user input (`RULES.md` R2.1).
const clearProbe = "\x1b[1G\x1b[6n\x1b[2G\x1b[6n";
function matchingClearProbeReply(output) {
  const beforeProbe = output.slice(0, output.lastIndexOf(clearProbe));
  const matches = [...beforeProbe.matchAll(/\x1b\[(\d+);\d+H/g)];
  const row = matches.length ? matches[matches.length - 1][1] : "5";
  return `\x1b[${row};1R\x1b[${row};2R`;
}
const escHint = "esc again to interrupt";
const exitDeadlineMs = 5000;
// The program status clear that ends fx's exit restore.
const exitRestoreEnd = "\x1b]7501;state=clear\x1b\\";

function sseResponse(label) {
  return new Response(new ReadableStream({
    start(controller) {
      controller.enqueue(encoder.encode(`data: {"type":"text-delta","id":"answer","delta":"${label}"}\n\n`));
      controller.enqueue(encoder.encode('data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}\n\n'));
      controller.enqueue(encoder.encode("data: [DONE]\n\n"));
      controller.close();
    },
  }), { status: 200, headers: { "content-type": "text/event-stream" } });
}

// The fake model server refuses the first request with a plain 400 and
// answers every later one.
function createFakeGateway() {
  const modelBodies = [];
  const fetch = async (input, init = {}) => {
    const url = new URL(String(input));
    if (url.pathname !== "/v4/ai/language-model") return new Response("not found", { status: 404 });
    const body = init.body;
    modelBodies.push(typeof body === "string" ? body : body ? new TextDecoder().decode(body) : "");
    if (modelBodies.length === 1) return new Response("Bad Request", { status: 400 });
    return sseResponse(`REFUSED_TURN_REPLY_${modelBodies.length}`);
  };
  return { fetch, modelBodies };
}

// The fake model server holds every request open, with no answer, until fx
// aborts it, so the turn stays active.
function createHeldGateway() {
  const modelBodies = [];
  const fetch = async (input, init = {}) => {
    const url = new URL(String(input));
    if (url.pathname !== "/v4/ai/language-model") return new Response("not found", { status: 404 });
    const body = init.body;
    modelBodies.push(typeof body === "string" ? body : body ? new TextDecoder().decode(body) : "");
    return new Promise((_, reject) => {
      init.signal?.addEventListener("abort", () => reject(init.signal.reason), { once: true });
    });
  };
  return { fetch, modelBodies };
}

// The fake model server answers the first request with one workspace
// `shell.run` call for each of `commands`, in one step, and every later one
// with text. It logs each request and whether it came after `abort()`.
function createShellRunGateway(commands = ["hold-command"]) {
  const requests = [];
  let aborted = false;
  const fetch = async (input) => {
    const url = new URL(String(input));
    if (url.pathname !== "/v4/ai/language-model") return new Response("not found", { status: 404 });
    requests.push({ index: requests.length + 1, afterAbort: aborted });
    console.log(`MODEL_REQUEST index=${requests.length} after_abort=${aborted}`);
    if (requests.length > 1) return sseResponse(`SHELL_RUN_REPLY_${requests.length}`);
    const events = [
      ...commands.map((command, index) => ({
        type: "tool-call",
        toolCallId: index === 0 ? "held-run" : `run-${index + 1}`,
        toolName: "shell",
        input: { action: "run", command },
      })),
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ];
    return new Response(
      `${events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("")}data: [DONE]\n\n`,
      { status: 200, headers: { "content-type": "text/event-stream" } },
    );
  };
  return {
    fetch,
    requests,
    markAborted() { aborted = true; },
  };
}

// A browser workspace whose `shell.run` holds until fx aborts it.
function createHeldWorkspace() {
  let started = false;
  let abortSeen = false;
  return {
    workspace: {
      info: { version: 1, root: "/workspace", cwd: "/workspace", home: "/home/visitor", gitAvailable: false, ephemeral: true },
      permission: "allow-sandboxed",
      exec({ signal }) {
        started = true;
        return new Promise((resolve) => {
          signal.addEventListener("abort", () => {
            abortSeen = true;
            resolve({ stdout: "", stderr: "", exitCode: 124 });
          }, { once: true });
        });
      },
    },
    started: () => started,
    abortSeen: () => abortSeen,
  };
}

// A browser workspace whose `shell.run` holds each command that starts with
// "hold" until fx aborts it or the test releases it, and runs every other one
// at once. It logs each call and whether it came after `abort()`.
function createRecordingWorkspace() {
  const calls = [];
  const held = [];
  let aborted = false;
  return {
    workspace: {
      info: { version: 1, root: "/workspace", cwd: "/workspace", home: "/home/visitor", gitAvailable: false, ephemeral: true },
      permission: "allow-sandboxed",
      exec({ command, signal }) {
        const call = { command, afterAbort: aborted, signalAborted: signal.aborted, abortSeen: false };
        calls.push(call);
        if (!command.startsWith("hold")) return Promise.resolve({ stdout: `${command} ran\n`, stderr: "", exitCode: 0 });
        return new Promise((resolve) => {
          signal.addEventListener("abort", () => {
            call.abortSeen = true;
            resolve({ stdout: "", stderr: "", exitCode: 124 });
          }, { once: true });
          held.push(() => resolve({ stdout: `${command} ran\n`, stderr: "", exitCode: 0 }));
        });
      },
    },
    calls,
    markAborted() { aborted = true; },
    // Ends the oldest held command with an ordinary result.
    release() { held.shift()?.(); },
  };
}

// A host session store that logs each commit and whether it came after
// `abort()`.
function createRecordingSessionStore() {
  const records = new Map();
  const commits = [];
  let aborted = false;
  let serial = 0;
  return {
    store: {
      load(id) {
        const record = records.get(id);
        return record ? { bytes: record.bytes.slice(), revision: record.revision } : null;
      },
      commit(id, bytes, expectedRevision) {
        commits.push({ bytes: bytes.length, afterAbort: aborted });
        if (records.get(id)?.revision !== expectedRevision) {
          const error = new Error("session revision conflict");
          error.code = "FX_SESSION_REVISION_CONFLICT";
          throw error;
        }
        const revision = `r${++serial}`;
        records.set(id, { bytes: bytes.slice(), revision, updatedAtMs: Date.now() });
        return { revision };
      },
      list() { return [...records.entries()].map(([id, record]) => ({ id, updatedAtMs: record.updatedAtMs })); },
      remove(id) { records.delete(id); },
    },
    commits,
    markAborted() { aborted = true; },
  };
}

function countOf(text, needle) {
  return text.split(needle).length - 1;
}

// The footer's mode line as fx last drew it, without colors: the line whose
// right end shows the Esc hint.
function lastModeLine(text) {
  const rows = text.split(/\x1b\[\d+;1H/).map((row) =>
    row.split(/\x1b\[\d+;\d+H|\x1b\[\?2026l/)[0].replace(/\x1b\[[0-9;]*[mK]/g, ""));
  return rows.findLast((row) => row.startsWith("auto · ")) ?? "";
}

// The fake model server opens the first reply's stream, sends one text
// delta, and holds the rest until fx aborts the request or the test
// releases it. It answers every later request at once.
function createHeldStreamGateway() {
  const modelBodies = [];
  let held = null;
  let heldAborted = false;
  const fetch = async (input, init = {}) => {
    const url = new URL(String(input));
    if (url.pathname !== "/v4/ai/language-model") return new Response("not found", { status: 404 });
    const body = init.body;
    modelBodies.push(typeof body === "string" ? body : body ? new TextDecoder().decode(body) : "");
    if (modelBodies.length > 1) return sseResponse(`HELD_STREAM_REPLY_${modelBodies.length}`);
    return new Response(new ReadableStream({
      start(controller) {
        held = controller;
        controller.enqueue(encoder.encode('data: {"type":"text-delta","id":"answer","delta":"HELD_STREAM_PARTIAL"}\n\n'));
        init.signal?.addEventListener("abort", () => {
          heldAborted = true;
          controller.error(init.signal.reason);
        }, { once: true });
      },
    }), { status: 200, headers: { "content-type": "text/event-stream" } });
  };
  return {
    fetch,
    modelBodies,
    heldAborted: () => heldAborted,
    release() {
      if (!held || heldAborted) return;
      held.close();
    },
  };
}

function createTerminalCapture() {
  const decoder = new TextDecoder();
  let text = "";
  return {
    terminal: {
      cols: 100,
      rows: 30,
      write(value) {
        const bytes = value instanceof Uint8Array ? value : encoder.encode(value);
        text += decoder.decode(bytes, { stream: true });
      },
      async drain() {},
      onData() { return () => {}; },
      onResize() { return () => {}; },
    },
    text() { return text; },
  };
}

async function waitFor(predicate, label, diagnostics = () => "", limitMs = 10000) {
  const deadline = performance.now() + limitMs;
  while (!predicate()) {
    if (performance.now() >= deadline) throw new Error(`timed out waiting for ${label}: ${diagnostics()}`);
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

async function start(gateway, extraOptions = {}) {
  const capture = createTerminalCapture();
  const runtime = await createFxTerminal({
    backend: "wasm",
    wasm,
    terminal: capture.terminal,
    env: { AI_GATEWAY_API_KEY: "term-refused-turn-key", FX_THEME: "dark" },
    fetch: gateway.fetch,
    ...extraOptions,
  });
  await waitFor(
    () => capture.text().includes("Run /help for commands"),
    "fx-term startup",
    () => JSON.stringify(capture.text().slice(-1000)),
  );
  return { capture, runtime };
}

async function expectExit(terminal, label) {
  let deadline;
  try {
    const code = await Promise.race([
      terminal.runtime.exited,
      new Promise((_, reject) => {
        deadline = setTimeout(() => reject(new Error(`timed out waiting for exit ${label}`)), exitDeadlineMs);
      }),
    ]);
    if (code !== 0) throw new Error(`the terminal exited with ${code} ${label}`);
  } finally {
    clearTimeout(deadline);
  }
}

async function holdTurn(gateway, terminal) {
  const beforePrompt = terminal.capture.text().length;
  terminal.runtime.write("FIRST_PROMPT_HELD\r");
  await waitFor(
    () => gateway.modelBodies.length === 1 && terminal.capture.text().slice(beforePrompt).includes("Working"),
    "the held request's turn",
    () => `requests=${gateway.modelBodies.length}, output=${JSON.stringify(terminal.capture.text().slice(-1500))}`,
  );
}

async function refuseFirstTurn(gateway, terminal) {
  terminal.runtime.write("FIRST_PROMPT_REFUSED\r");
  await waitFor(
    () => gateway.modelBodies.length === 1 && terminal.capture.text().includes(refusedStatus),
    "the refused request's status",
    () => `requests=${gateway.modelBodies.length}, output=${JSON.stringify(terminal.capture.text().slice(-1500))}`,
  );
}

// Run in a child process: when the refused wait outlives `abort()`, it can
// starve the event loop, and then no timer in this process fires.
async function abortScenario() {
  const gateway = createFakeGateway();
  const terminal = await start(gateway);
  await refuseFirstTurn(gateway, terminal);
  terminal.runtime.abort();
  const code = await terminal.runtime.exited;
  if (code !== 130) throw new Error(`the aborted terminal exited with ${code}`);
  // A zero-delay timer: it fires only when the event loop runs timers again.
  await new Promise((resolve) => setTimeout(resolve, 0));
  const server = createServer((_request, response) => response.end("AFTER_ABORT_SERVED"));
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  try {
    const reply = await (await fetch(`http://127.0.0.1:${server.address().port}/`)).text();
    if (reply !== "AFTER_ABORT_SERVED") throw new Error(`the fake server answered ${JSON.stringify(reply)}`);
  } finally {
    await new Promise((resolve) => server.close(resolve));
  }
  if (gateway.modelBodies.length !== 1) throw new Error(`abort() sent ${gateway.modelBodies.length - 1} more model requests`);
  console.log("AFTER_ABORT_WORK_RAN");
}

// abort() while a workspace shell.run waits ends the turn: the run's
// cancelled result must not lead to another model request.
async function shellRunAbortScenario() {
  const gateway = createShellRunGateway();
  const held = createHeldWorkspace();
  const terminal = await start(gateway, { workspace: held.workspace });
  const diagnostics = () => `requests=${gateway.requests.length}, output=${JSON.stringify(terminal.capture.text().slice(-1500))}`;
  terminal.runtime.write("RUN_HELD_SHELL\r");
  await waitFor(held.started, "the workspace shell.run to start", diagnostics);
  gateway.markAborted();
  const beforeAbort = terminal.capture.text().length;
  terminal.runtime.abort();
  const code = await terminal.runtime.exited;
  if (code !== 130) throw new Error(`the aborted terminal exited with ${code}`);
  await waitFor(held.abortSeen, "the abort to reach the held shell.run", diagnostics);
  // fx writes its exit restore only once the turn's stack returned, so any
  // request the turn sends comes before it.
  await waitFor(
    () => terminal.capture.text().slice(beforeAbort).includes(exitRestoreEnd),
    "fx's exit restore after abort()",
    diagnostics,
  );
  const late = gateway.requests.filter((request) => request.afterAbort);
  if (late.length) throw new Error(`abort() during a workspace shell.run sent ${late.length} more model requests: ${late.map((request) => `index=${request.index} after_abort=true`).join(", ")}`);
  console.log("SHELL_RUN_ABORT_SENT_NONE");
}

// abort() while the first of two workspace `shell.run` calls in one step
// waits ends the turn there: the second command never starts, nothing is
// saved after `abort()`, and no model request follows. With `secondHolds`,
// a second command that did start would wait on a signal that no abort
// reaches, so fx's exit restore would wait for its deadline.
async function twoShellRunsAbortScenario(secondHolds) {
  const second = secondHolds ? "hold-2" : "side-effect-2";
  const gateway = createShellRunGateway(["hold-1", second]);
  const workspace = createRecordingWorkspace();
  const sessions = createRecordingSessionStore();
  const terminal = await start(gateway, { workspace: workspace.workspace, sessionStore: sessions.store });
  const diagnostics = () => `requests=${JSON.stringify(gateway.requests)}, exec=${JSON.stringify(workspace.calls)}, commits=${JSON.stringify(sessions.commits)}, output=${JSON.stringify(terminal.capture.text().slice(-1500))}`;
  terminal.runtime.write("RUN_TWO_SHELLS\r");
  await waitFor(() => workspace.calls.length === 1, "the first workspace shell.run to start", diagnostics);
  gateway.markAborted();
  workspace.markAborted();
  sessions.markAborted();
  const beforeAbort = terminal.capture.text().length;
  terminal.runtime.abort();
  const code = await terminal.runtime.exited;
  if (code !== 130) throw new Error(`the aborted terminal exited with ${code}`);
  await waitFor(() => workspace.calls[0].abortSeen, "the abort to reach the first shell.run", diagnostics);
  await waitFor(
    () => terminal.capture.text().slice(beforeAbort).includes(exitRestoreEnd),
    "fx's exit restore after abort()",
    diagnostics,
    exitDeadlineMs,
  );
  const lateExec = workspace.calls.filter((call) => call.afterAbort);
  if (lateExec.length) throw new Error(`abort() during the first shell.run started ${lateExec.length} more commands: ${diagnostics()}`);
  const lateCommits = sessions.commits.filter((commit) => commit.afterAbort);
  if (lateCommits.length) throw new Error(`abort() during the first shell.run saved the session ${lateCommits.length} more times: ${diagnostics()}`);
  const lateRequests = gateway.requests.filter((request) => request.afterAbort);
  if (lateRequests.length) throw new Error(`abort() during the first shell.run sent ${lateRequests.length} more model requests: ${diagnostics()}`);
  console.log(secondHolds ? "TWO_HELD_SHELL_RUNS_ABORT_RAN_ONE" : "TWO_SHELL_RUNS_ABORT_RAN_ONE");
}

// A host whose interrupt key is not Ctrl+C gives the person's Ctrl+C to fx as
// input only, so the first of two workspace `shell.run` calls in one step
// still ends with its ordinary result, and fx reads the Ctrl+C once that call
// is over. The cancel ends the step there: the second command never starts,
// and no model request follows.
async function twoShellRunsCtrlCScenario() {
  const gateway = createShellRunGateway(["hold-1", "side-effect-2"]);
  const workspace = createRecordingWorkspace();
  const terminal = await start(gateway, { workspace: workspace.workspace, interruptKey: "\x1c" });
  const diagnostics = () => `requests=${JSON.stringify(gateway.requests)}, exec=${JSON.stringify(workspace.calls)}, output=${JSON.stringify(terminal.capture.text().slice(-1500))}`;
  terminal.runtime.write("RUN_TWO_SHELLS\r");
  await waitFor(() => workspace.calls.length === 1, "the first workspace shell.run to start", diagnostics);
  const beforeCancel = terminal.capture.text().length;
  terminal.runtime.write("\x03");
  workspace.release();
  await waitFor(
    () => terminal.capture.text().slice(beforeCancel).includes("Cancelled"),
    "Ctrl+C to cancel the turn",
    diagnostics,
  );
  terminal.runtime.write("/exit\r");
  await expectExit(terminal, `after Ctrl+C: ${diagnostics()}`);
  if (workspace.calls[0].abortSeen) throw new Error(`the first command was aborted, not ended normally: ${diagnostics()}`);
  if (workspace.calls.length !== 1) throw new Error(`Ctrl+C during the first shell.run started ${workspace.calls.length - 1} more commands: ${diagnostics()}`);
  if (gateway.requests.length !== 1) throw new Error(`Ctrl+C during the first shell.run sent ${gateway.requests.length - 1} more model requests: ${diagnostics()}`);
}

// Esc ends the wait for the person, and the next prompt reaches the model.
async function escScenario() {
  const gateway = createFakeGateway();
  const terminal = await start(gateway);
  await refuseFirstTurn(gateway, terminal);
  const beforeEsc = terminal.capture.text().length;
  terminal.runtime.write("\x1b");
  // A lone Esc that fx never ends joins the next key, so the next prompt
  // waits for the turn's cancel to show.
  await waitFor(
    () => terminal.capture.text().slice(beforeEsc).includes("Cancelled"),
    "Esc to cancel the refused turn",
    () => `requests=${gateway.modelBodies.length}, output=${JSON.stringify(terminal.capture.text().slice(-1500))}`,
  );
  terminal.runtime.write("SECOND_PROMPT_SENT\r");
  await waitFor(
    () => gateway.modelBodies.length === 2 && terminal.capture.text().includes("REFUSED_TURN_REPLY_2"),
    "the next prompt's request and reply after Esc",
    () => `requests=${gateway.modelBodies.length}, output=${JSON.stringify(terminal.capture.text().slice(-1500))}`,
  );
  if (!gateway.modelBodies[1].includes("SECOND_PROMPT_SENT")) {
    throw new Error("the request after Esc did not carry the next prompt; Enter resent the refused request instead");
  }
  terminal.runtime.write("/exit\r");
  await expectExit(terminal, "after Esc");
}

// The clear probe never holds input (`RULES.md` R2.1, R3.8):
// (a) Once the first prompt's clear probe receives its matching reply, `/exit`
//     right after the refused status sends its pre-frame clear probe and exits
//     at once without waiting for that probe's reply or timeout, and writes no
//     extra bytes after exit.
// (b) When a clear probe is still outstanding with no reply, the prompt and
//     `/exit` both act at once without waiting for the probe timeout, with no
//     bytes written after exit.
// (c) A late cursor-position reply arriving after `/exit` neither crashes nor
//     writes extra bytes.
async function probeTimeoutExitScenario() {
  // (a) Answered first probe -> `/exit` sends its pre-frame probe and exits at
  // once without waiting for the second probe's reply, with no bytes after exit.
  {
    const gateway = createFakeGateway();
    const terminal = await start(gateway);
    const diagnostics = () => `probes=${countOf(terminal.capture.text(), clearProbe)}, requests=${gateway.modelBodies.length}, output=${JSON.stringify(terminal.capture.text().slice(-1500))}`;
    terminal.runtime.write("FIRST_PROMPT_REFUSED\r");
    await waitFor(() => countOf(terminal.capture.text(), clearProbe) === 1, "the first prompt's clear probe", diagnostics);
    terminal.runtime.write(matchingClearProbeReply(terminal.capture.text()));
    await waitFor(
      () => gateway.modelBodies.length === 1 && terminal.capture.text().includes(refusedStatus),
      "the refused request's status",
      diagnostics,
    );
    terminal.runtime.write("/exit\r");
    await expectExit(terminal, `after answered probe /exit: ${diagnostics()}`);
    if (countOf(terminal.capture.text(), clearProbe) !== 2) {
      throw new Error(`expected a pre-frame clear probe on /exit without waiting for it: ${diagnostics()}`);
    }
    const bytesAtExit = terminal.capture.text().length;
    await new Promise((resolve) => setTimeout(resolve, 40));
    if (terminal.capture.text().length !== bytesAtExit) {
      throw new Error(`fx wrote ${terminal.capture.text().length - bytesAtExit} extra bytes after exit: ${diagnostics()}`);
    }
  }

  // (b) & (c) Unanswered outstanding probe -> prompt and `/exit` both act at
  // once without waiting for timeout, and a late CPR reply after `/exit` does
  // not crash or emit extra bytes.
  {
    const gateway = createFakeGateway();
    const terminal = await start(gateway);
    const diagnostics = () => `probes=${countOf(terminal.capture.text(), clearProbe)}, requests=${gateway.modelBodies.length}, output=${JSON.stringify(terminal.capture.text().slice(-1500))}`;
    terminal.runtime.write("FIRST_PROMPT_REFUSED\r");
    await waitFor(
      () => countOf(terminal.capture.text(), clearProbe) === 1 &&
        gateway.modelBodies.length === 1 &&
        terminal.capture.text().includes(refusedStatus),
      "the refused request without any cursor probe reply",
      diagnostics,
    );
    const lateReply = matchingClearProbeReply(terminal.capture.text());
    terminal.runtime.write("/exit\r");
    await expectExit(terminal, `after unanswered probe /exit: ${diagnostics()}`);
    const bytesAtExit = terminal.capture.text().length;
    terminal.runtime.write(lateReply);
    await new Promise((resolve) => setTimeout(resolve, 40));
    if (terminal.capture.text().length !== bytesAtExit) {
      throw new Error(`fx wrote ${terminal.capture.text().length - bytesAtExit} extra bytes after late CPR reply: ${diagnostics()}`);
    }
  }

  // (b2) & (c2) `/exit` typed immediately behind an unanswered probe while it
  // is actively waiting (well before its 100 ms timeout) plus a late CPR reply
  // in the same/following stream.
  {
    const gateway = createFakeGateway();
    const terminal = await start(gateway);
    const diagnostics = () => `probes=${countOf(terminal.capture.text(), clearProbe)}, output=${JSON.stringify(terminal.capture.text().slice(-1500))}`;
    terminal.runtime.write("a");
    await waitFor(() => countOf(terminal.capture.text(), clearProbe) === 1, "the active clear probe", diagnostics);
    const lateReply = matchingClearProbeReply(terminal.capture.text());
    terminal.runtime.write(`\x15/exit\r${lateReply}`);
    await expectExit(terminal, `while clear probe is actively outstanding: ${diagnostics()}`);
    const bytesAtExit = terminal.capture.text().length;
    terminal.runtime.write(lateReply);
    await new Promise((resolve) => setTimeout(resolve, 40));
    if (terminal.capture.text().length !== bytesAtExit) {
      throw new Error(`fx wrote ${terminal.capture.text().length - bytesAtExit} extra bytes after active-probe exit: ${diagnostics()}`);
    }
  }
}

// One Esc during a turn that waits on the model arms the interrupt and shows
// the hint; the hint ends once its window passes.
async function escHintExpiryScenario() {
  const gateway = createHeldGateway();
  const terminal = await start(gateway);
  const diagnostics = () => `mode_line=${JSON.stringify(lastModeLine(terminal.capture.text()))}, output=${JSON.stringify(terminal.capture.text().slice(-1500))}`;
  await holdTurn(gateway, terminal);
  terminal.runtime.write("\x1b");
  await waitFor(() => lastModeLine(terminal.capture.text()).includes(escHint), "the first Esc's hint", diagnostics);
  await waitFor(() => !lastModeLine(terminal.capture.text()).includes(escHint), "the hint to end after its window", diagnostics);
  terminal.runtime.write("/exit\r");
  await expectExit(terminal, "during the held turn");
}

// A paste that an Esc follows at once, during a turn that waits on the model,
// lands in the composer once the Esc stays alone.
async function stalledPasteScenario() {
  const gateway = createHeldGateway();
  const terminal = await start(gateway);
  const diagnostics = () => `output=${JSON.stringify(terminal.capture.text().slice(-1500))}`;
  await holdTurn(gateway, terminal);
  const beforePaste = terminal.capture.text().length;
  terminal.runtime.write("\x1b[200~PASTED_DURING_TURN\x1b[201~\x1b");
  await waitFor(
    () => terminal.capture.text().slice(beforePaste).includes("PASTED_DURING_TURN"),
    "the stalled paste to land in the composer",
    diagnostics,
  );
  terminal.runtime.write("\x15/exit\r");
  await expectExit(terminal, "after the paste");
}

// Esc Esc cancels a turn whose reply stream is open and held, ends the held
// request, and the next prompt reaches the model.
async function heldStreamEscScenario() {
  const gateway = createHeldStreamGateway();
  const terminal = await start(gateway);
  const diagnostics = () => `requests=${gateway.modelBodies.length}, output=${JSON.stringify(terminal.capture.text().slice(-1500))}`;
  try {
    const beforePrompt = terminal.capture.text().length;
    terminal.runtime.write("FIRST_PROMPT_STREAMING\r");
    // fx shows "Generating" once it reads the reply's first text; it draws
    // the text itself only later.
    await waitFor(
      () => gateway.modelBodies.length === 1 && terminal.capture.text().slice(beforePrompt).includes("Generating"),
      "the held stream's first text",
      diagnostics,
    );
    // Active work stops on a second Esc within the gesture window; the
    // first only arms. Each Esc is a lone one, which fx ends on its own.
    const beforeEsc = terminal.capture.text().length;
    terminal.runtime.write("\x1b");
    await waitFor(
      () => terminal.capture.text().slice(beforeEsc).includes(escHint),
      "the first Esc to arm the interrupt",
      diagnostics,
    );
    const beforeSecondEsc = terminal.capture.text().length;
    terminal.runtime.write("\x1b");
    await waitFor(
      () => terminal.capture.text().slice(beforeSecondEsc).includes("Cancelled"),
      "the second Esc to cancel the streaming turn",
      diagnostics,
    );
    await waitFor(gateway.heldAborted, "the cancel to abort the held request", diagnostics);
    terminal.runtime.write("SECOND_PROMPT_AFTER_STREAM\r");
    await waitFor(
      () => gateway.modelBodies.length === 2 && terminal.capture.text().includes("HELD_STREAM_REPLY_2"),
      "the next prompt's request and reply after Esc",
      diagnostics,
    );
    if (!gateway.modelBodies[1].includes("SECOND_PROMPT_AFTER_STREAM")) {
      throw new Error("the request after Esc did not carry the next prompt");
    }
    terminal.runtime.write("/exit\r");
    await expectExit(terminal, "after streaming Esc");
  } finally {
    gateway.release();
  }
}

// abort() in the refused state settles `exited`, and the process's own work
// after it still runs. spawnSync waits without the event loop, so its
// deadline holds even when the child starves its own.
function runChildScenario(flag, marker, label) {
  const flags = process.execArgv.length ? process.execArgv : ["--experimental-wasm-jspi"];
  const child = spawnSync(process.execPath, [...flags, scriptPath, flag, wasmPath], {
    encoding: "utf8",
    timeout: 30000,
    killSignal: "SIGKILL",
  });
  if (child.error) throw new Error(`the ${label} scenario did not finish: ${child.error.message}\nstdout=${child.stdout}\nstderr=${child.stderr}`);
  if (child.status !== 0 || !child.stdout.includes(marker)) {
    throw new Error(`the ${label} scenario failed: status=${child.status} signal=${child.signal}\nstdout=${child.stdout}\nstderr=${child.stderr}`);
  }
}

function abortScenarioInChild() {
  runChildScenario("--abort-child", "AFTER_ABORT_WORK_RAN", "abort");
}

// In a child process too, so a turn that outlives `abort()` cannot starve
// this process's event loop.
function shellRunAbortScenarioInChild() {
  runChildScenario("--abort-shell-run-child", "SHELL_RUN_ABORT_SENT_NONE", "shell.run abort");
}

function twoShellRunsAbortScenarioInChild(secondHolds) {
  if (secondHolds) runChildScenario("--abort-two-held-shell-runs-child", "TWO_HELD_SHELL_RUNS_ABORT_RAN_ONE", "two held shell.run abort");
  else runChildScenario("--abort-two-shell-runs-child", "TWO_SHELL_RUNS_ABORT_RAN_ONE", "two shell.run abort");
}

if (abortChild) {
  await abortScenario();
} else if (abortShellRunChild) {
  await shellRunAbortScenario();
} else if (abortTwoShellRunsChild || abortTwoHeldShellRunsChild) {
  await twoShellRunsAbortScenario(abortTwoHeldShellRunsChild);
} else {
  // Each scenario runs even when the other fails, so a run names every
  // broken behavior. A failed Esc scenario leaves its terminal running, so
  // the result ends the process.
  const failures = [];
  try { await escScenario(); } catch (error) { failures.push(`esc: ${error.message}`); }
  try { await heldStreamEscScenario(); } catch (error) { failures.push(`stream esc: ${error.message}`); }
  try { await probeTimeoutExitScenario(); } catch (error) { failures.push(`probe exit: ${error.message}`); }
  try { await escHintExpiryScenario(); } catch (error) { failures.push(`esc hint: ${error.message}`); }
  try { await stalledPasteScenario(); } catch (error) { failures.push(`stalled paste: ${error.message}`); }
  try { abortScenarioInChild(); } catch (error) { failures.push(`abort: ${error.message}`); }
  try { shellRunAbortScenarioInChild(); } catch (error) { failures.push(`shell.run abort: ${error.message}`); }
  try { twoShellRunsAbortScenarioInChild(false); } catch (error) { failures.push(`two shell.run abort: ${error.message}`); }
  try { twoShellRunsAbortScenarioInChild(true); } catch (error) { failures.push(`two held shell.run abort: ${error.message}`); }
  try { await twoShellRunsCtrlCScenario(); } catch (error) { failures.push(`two shell.run Ctrl+C: ${error.message}`); }
  if (failures.length) {
    console.error(`term refused turn failed:\n${failures.join("\n")}`);
    process.exit(1);
  }
  console.log("term refused turn passed: esc_returns_to_composer=true, stream_esc_returns_to_composer=true, held_exit_ends_fx=true, esc_hint_expires=true, stalled_paste_lands=true, abort_keeps_event_loop=true, shell_run_abort_sends_none=true, two_shell_runs_abort_runs_one=true, two_held_shell_runs_abort_runs_one=true, two_shell_runs_ctrl_c_runs_one=true");
}
