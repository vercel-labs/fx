#!/usr/bin/env node
// A model request the provider refuses (a plain HTTP 400) leaves the browser
// terminal waiting for the person, as the native terminal does. Esc must end
// that wait and give the composer back, and `abort()` must end it too, so
// the host's own work goes on after `exited`. Two lone Escs must also cancel
// a turn whose reply is still streaming and give the composer back.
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
const wasmPath = resolve(process.argv.slice(2).find((arg) => !arg.startsWith("--")) || defaultWasm);

if (!supportsJspi()) {
  console.error("Node JSPI is disabled. Run with: node --experimental-wasm-jspi sdk/tests/test-term-refused-turn.mjs");
  process.exit(2);
}

const wasm = await readFile(wasmPath);
const encoder = new TextEncoder();
const refusedStatus = "The provider rejected this request";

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

async function waitFor(predicate, label, diagnostics = () => "") {
  const deadline = performance.now() + 10000;
  while (!predicate()) {
    if (performance.now() >= deadline) throw new Error(`timed out waiting for ${label}: ${diagnostics()}`);
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

async function start(gateway) {
  const capture = createTerminalCapture();
  const runtime = await createFxTerminal({
    backend: "wasm",
    wasm,
    terminal: capture.terminal,
    env: { AI_GATEWAY_API_KEY: "term-refused-turn-key", FX_THEME: "dark" },
    fetch: gateway.fetch,
  });
  await waitFor(
    () => capture.text().includes("Run /help for commands"),
    "fx-term startup",
    () => JSON.stringify(capture.text().slice(-1000)),
  );
  return { capture, runtime };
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
  const code = await Promise.race([
    terminal.runtime.exited,
    new Promise((_, reject) => setTimeout(() => reject(new Error("timed out waiting for exit")), 5000)),
  ]);
  if (code !== 0) throw new Error(`the terminal exited with ${code}`);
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
      () => terminal.capture.text().slice(beforeEsc).includes("esc again to interrupt"),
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
    const code = await Promise.race([
      terminal.runtime.exited,
      new Promise((_, reject) => setTimeout(() => reject(new Error("timed out waiting for exit")), 5000)),
    ]);
    if (code !== 0) throw new Error(`the terminal exited with ${code}`);
  } finally {
    gateway.release();
  }
}

// abort() in the refused state settles `exited`, and the process's own work
// after it still runs. spawnSync waits without the event loop, so its
// deadline holds even when the child starves its own.
function abortScenarioInChild() {
  const flags = process.execArgv.length ? process.execArgv : ["--experimental-wasm-jspi"];
  const child = spawnSync(process.execPath, [...flags, scriptPath, "--abort-child", wasmPath], {
    encoding: "utf8",
    timeout: 30000,
    killSignal: "SIGKILL",
  });
  if (child.error) throw new Error(`the abort scenario did not finish: ${child.error.message}\nstdout=${child.stdout}\nstderr=${child.stderr}`);
  if (child.status !== 0 || !child.stdout.includes("AFTER_ABORT_WORK_RAN")) {
    throw new Error(`after abort() the process's later work did not run: status=${child.status} signal=${child.signal}\nstdout=${child.stdout}\nstderr=${child.stderr}`);
  }
}

if (abortChild) {
  await abortScenario();
} else {
  // Each scenario runs even when the other fails, so a run names every
  // broken behavior. A failed Esc scenario leaves its terminal running, so
  // the result ends the process.
  const failures = [];
  try { await escScenario(); } catch (error) { failures.push(`esc: ${error.message}`); }
  try { await heldStreamEscScenario(); } catch (error) { failures.push(`stream esc: ${error.message}`); }
  try { abortScenarioInChild(); } catch (error) { failures.push(`abort: ${error.message}`); }
  if (failures.length) {
    console.error(`term refused turn failed:\n${failures.join("\n")}`);
    process.exit(1);
  }
  console.log("term refused turn passed: esc_returns_to_composer=true, stream_esc_returns_to_composer=true, abort_keeps_event_loop=true");
}
