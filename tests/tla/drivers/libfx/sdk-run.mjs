#!/usr/bin/env node
// Runs one SDK case through libfx's public API and prints what it observed as
// one JSON line. The Bun driver (sockets.ts) starts this with Node, because
// the WebAssembly backend needs JSPI, which Bun does not have.
//
//   node --experimental-wasm-jspi tests/tla/drivers/libfx/sdk-run.mjs native|wasm <case> <worktree>
//
// A fake fetch answers the model: the n-th model request asks for the n-th
// call of the case, and the last one gets text. No network.
import { mkdtemp, readFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const [backend, caseName, worktree] = process.argv.slice(2);
if (!["native", "wasm"].includes(backend) || !worktree) {
  throw new Error("usage: sdk-run.mjs native|wasm <case> <worktree>");
}

// What each case registers, which provider tools it turns on, and what the
// model calls in order. Calls to names the host did not register are the
// point of the unregistered case.
const CASES = {
  "sdk-registered": { tools: ["lookup"], providers: [], calls: ["lookup"], onPermission: false },
  "sdk-registered-onpermission": { tools: ["lookup"], providers: [], calls: ["lookup"], onPermission: true },
  "sdk-unregistered": { tools: ["lookup"], providers: [], calls: ["missing"], onPermission: false },
  "sdk-provider": { tools: [], providers: ["web_search"], calls: ["web_search"], onPermission: false },
  // No tool is registered, so the built-in read_file must not be available: the call ends with the tool error.
  "sdk-builtin": { tools: [], providers: [], calls: ["read_file"], onPermission: false },
};
const spec = CASES[caseName];
if (!spec) throw new Error(`unknown SDK case ${caseName}; expected one of ${Object.keys(CASES).join(", ")}`);

const { createFxEngine, supportsJspi } = await import(pathToFileURL(join(worktree, "sdk", "node.js")).href);
if (backend === "wasm" && !supportsJspi()) throw new Error("Node JSPI is off: run with --experimental-wasm-jspi");

const encoder = new TextEncoder();
const sse = (...events) => new Response(
  [...events.map((event) => `data: ${JSON.stringify(event)}\n\n`), "data: [DONE]\n\n"].join(""),
  { headers: { "content-type": "text/event-stream" } },
);
const catalog = { object: "list", data: [{ id: "sdk/tool-model", type: "language", tags: ["tool-use"] }] };

const workdir = await mkdtemp(join(tmpdir(), "libfx-sockets-"));
const executed = new Set();
const onPermissionCalls = [];
// The SDK reports each permission question and its answer through onEvent.
const permissionEvents = [];
const answerOf = (optionId) => (optionId === "allow_once" ? "yes" : optionId === "reject_once" ? "no" : "cancelled");

const tools = [];
if (spec.tools.includes("lookup")) {
  tools.push({
    name: "lookup",
    description: "Look a value up",
    inputSchema: { type: "object", properties: { q: { type: "string" } } },
    execute(input, context) {
      executed.add(String(context.executionId));
      // A host tool's own effect: the file is written by the host's code.
      return writeEffect(context.executionId, input);
    },
  });
}
for (const provider of spec.providers) tools.push({ name: provider, providerExecuted: true });

async function writeEffect(id, input) {
  const { writeFile } = await import("node:fs/promises");
  await writeFile(join(workdir, `lookup-${id}.txt`), JSON.stringify(input ?? {}));
  return { type: "libfx.tool-result", text: "found", images: [] };
}

const bodies = [];
let posts = 0;
const fetch = async (url, init = {}) => {
  if (String(init.method ?? "GET").toUpperCase() === "GET") return Response.json(catalog);
  bodies.push(new TextDecoder().decode(init.body));
  posts += 1;
  const name = spec.calls[posts - 1];
  if (name !== undefined && spec.providers.includes(name)) {
    // A provider tool runs at the provider: its result comes back in the same
    // response, followed by the answer, as sdk/tests/test-agent-provider-tools.mjs does.
    return sse(
      { type: "tool-call", toolCallId: `call-${posts}`, toolName: name, input: { q: "x" }, providerExecuted: true },
      { type: "tool-result", toolCallId: `call-${posts}`, result: { results: [{ title: "Source", url: "https://example.com", snippet: "sourced" }] } },
      { type: "text-delta", delta: "searched" },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    );
  }
  if (name !== undefined) {
    return sse(
      { type: "tool-call", toolCallId: `call-${posts}`, toolName: name, input: { q: "x" } },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    );
  }
  return sse({ type: "text-delta", delta: "done" }, { type: "finish", finishReason: { unified: "stop", raw: "stop" } });
};

const agent = await createFxEngine({
  backend,
  apiKey: "driver-fake-key",
  model: "sdk/tool-model",
  fetch,
  tools,
  onEvent(event) {
    if (event.type === "permission.request" || event.type === "permission.resolve") permissionEvents.push(event);
  },
  ...(spec.onPermission ? { onPermission: () => { onPermissionCalls.push(true); return "allow_once"; } } : {}),
  ...(backend === "native"
    ? { nativeAddon: join(worktree, "zig-out", "lib", "libfx.node") }
    : { wasm: await readFile(join(worktree, "zig-out", "bin", "fx-core.wasm")) }),
});

const events = [];
const turn = agent.prompt("look the value up");
for await (const event of turn) events.push(event);
const result = await turn.result;
await agent.close();

// The model's n-th call is toolCallId call-n, made by the n-th model request.
const callNumber = (id) => {
  const match = /^call-(\d+)$/.exec(String(id));
  return match ? Number(match[1]) : null;
};
// The Gateway's name for a provider tool. A request lists the Gateway's name, so
// the model name counts as offered when the request lists it.
const GATEWAY_NAMES = { web_search: "exa_search" };
// Every tool name the request lists, as the request sends it, and the model
// name of each provider tool it lists. A tool libfx adds to the request shows here too.
function offeredNames(body) {
  let request;
  try { request = JSON.parse(body); } catch { return []; }
  const listed = (Array.isArray(request.tools) ? request.tools : [])
    .map((tool) => tool?.name ?? tool?.function?.name)
    .filter((name) => typeof name === "string");
  const modelNames = Object.keys(GATEWAY_NAMES).filter((name) => listed.includes(GATEWAY_NAMES[name]));
  return [...new Set([...listed, ...modelNames])];
}
const starts = events.filter((event) => event.type === "tool_start");
const ends = new Map(events.filter((event) => event.type === "tool_end").map((event) => [String(event.id), event]));

const ops = [];
for (const name of spec.tools) ops.push({ op: "register", name });
for (const name of spec.providers) ops.push({ op: "provider", name });
// The n-th call, in the order the model made them. A host tool's call and end
// come from the turn's stream and the host's executor. A provider tool runs at
// the provider, and the stream carries no event for it: libfx consumed the
// response that held the provider call and its result when the answer text
// came back. A call that did not happen leaves no call op, and sockets.ts fails
// the case for the missing call.
const providerAnswered = events.some((event) => event.type === "text_delta" && event.delta === "searched");
spec.calls.forEach((name, index) => {
  const id = index + 1;
  const offered = offeredNames(bodies[index] ?? "");
  if (spec.providers.includes(name)) {
    if (!providerAnswered) return;
    ops.push({ op: "call", name, id, offered });
    ops.push({ op: "run", id, ekind: "network", eby: "hostPower" });
    return;
  }
  const start = starts.find((event) => String(event.id) === `call-${id}`);
  if (!start) return;
  ops.push({ op: "call", name: start.name, id, offered });
  const requested = permissionEvents.findIndex((event) => event.type === "permission.request" && event.request?.toolCall?.toolCallId === `call-${id}`);
  if (requested >= 0) {
    ops.push({ op: "ask", id });
    ops.push({ op: "answer", id, ans: answerOf(permissionEvents[requested + 1]?.optionId) });
  }
  // The stream decides whether the call ran: a call that ends without an
  // error ran, whoever ran it. A host tool's own effect is what its executor
  // did, so only an executed host tool gets the file effect.
  const end = ends.get(`call-${id}`);
  if (end === undefined || end.isError) {
    ops.push({ op: "error", id });
  } else if (executed.has(`call-${id}`)) {
    ops.push({ op: "run", id, ekind: "file", eby: "hostTool" });
  } else {
    ops.push({ op: "run", id });
  }
});
ops.push({ op: "poweroff" });

const names = [...new Set([...spec.tools, ...spec.providers, ...spec.calls])];
const trace = {
  label: `sdk-${backend}:${caseName}`,
  isSdk: true,
  names,
  providers: spec.providers,
  ops,
  evidence: {
    stopReason: result.stopReason,
    posts,
    executed: [...executed],
    providerCalls: spec.calls.filter((name) => spec.providers.includes(name)).length,
    providerAnswered,
    onPermissionCalls: onPermissionCalls.length,
    permissionRequests: permissionEvents.filter((event) => event.type === "permission.request").length,
    eventTypes: [...new Set(events.map((event) => event.type))],
    workdir,
  },
};
process.stdout.write(`${JSON.stringify(trace)}\n`);
