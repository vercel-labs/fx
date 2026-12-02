#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine, supportsJspi } from "../node.js";

const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) throw new Error("usage: test-cancelled-prompt-answer.mjs [native|wasm]");
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(scriptDir, "../../zig-out/lib/libfx.node");
const wasm = backend === "wasm"
  ? await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm"))
  : undefined;

const finish = (response) => {
  response.end([
    `data: ${JSON.stringify({ type: "text-delta", delta: "done" })}`,
    'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}',
    "data: [DONE]",
    "",
  ].join("\n\n"));
};

const server = createServer((request, response) => {
  request.resume();
  request.on("end", () => {
    if (request.method === "GET") {
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ object: "list", data: [{ id: "cancel/model", type: "language" }] }));
      return;
    }
    response.writeHead(200, { "content-type": "text/event-stream" });
    finish(response);
  });
});
await new Promise((resolveListen) => server.listen(0, "127.0.0.1", resolveListen));
const { port } = server.address();

// The raw answers the core sends, and the prompts the SDK wrote, by request id.
const written = new Set();
const answers = new Map();
let onWritten = () => {};
const observer = (event) => {
  if (event.type === "acp.send" && event.message.method === "session/prompt") {
    written.add(event.message.id);
    onWritten();
  }
  if (event.type === "acp.receive" && (event.message.result !== undefined || event.message.error !== undefined)) {
    answers.set(event.message.id, event.message);
  }
};

const agent = await createFxEngine({
  backend,
  nativeAddon: addon,
  ...(wasm ? { wasm } : {}),
  fetch,
  apiKey: "cancel-answer-key",
  gatewayChatUrl: `http://127.0.0.1:${port}/chat`,
  model: "cancel/model",
  onEvent: observer,
});

// The prompt's answer must be the core's stop reason, not an error, when the prompt reached the core.
// A prompt the SDK refused before writing it has no answer, and the SDK ends that turn itself.
function expectStopReasonAnswer(label, requestsBefore) {
  const ids = [...written].filter((id) => !requestsBefore.has(id));
  assert.ok(ids.length <= 1, `${label}: more than one prompt was written`);
  for (const id of ids) {
    const answer = answers.get(id);
    assert.ok(answer, `${label}: the core did not answer the prompt`);
    assert.equal(answer.error, undefined, `${label}: the core answered a cancelled prompt with an error: ${JSON.stringify(answer.error)}`);
    assert.equal(answer.result?.stopReason, "cancelled", `${label}: the prompt's stop reason was ${JSON.stringify(answer.result)}`);
  }
}

try {
  // Cancelled straight after the prompt starts.
  let before = new Set(written);
  const early = agent.prompt("cancel at once");
  early.cancel();
  assert.equal((await early.result).stopReason, "cancelled");
  expectStopReasonAnswer("cancelled at once", before);

  // Cancelled once the prompt has been written to the core.
  before = new Set(written);
  const sentAt = new Promise((resolveSent) => { onWritten = resolveSent; });
  const late = agent.prompt("cancel after it is sent");
  await sentAt;
  onWritten = () => {};
  late.cancel();
  assert.equal((await late.result).stopReason, "cancelled");
  expectStopReasonAnswer("cancelled after the write", before);
  console.log(`cancelled prompt answer passed (${backend})`);
} finally {
  await agent.close();
  server.close();
}
