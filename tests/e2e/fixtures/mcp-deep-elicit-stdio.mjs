// A stdio MCP server whose `echo` tool first sends one form question, `elicitation/create`, whose
// requestedSchema nests FX_MCP_DEEP_LEVELS levels deep. It then waits for fx's answer, up to
// FX_MCP_REPLY_WAIT_MS, and returns its tool result either way. Every message it receives is logged to
// FX_MCP_WIRE_LOG as one JSON line, so a test can tell whether fx replied, and with what.
import { appendFileSync } from "node:fs";
import readline from "node:readline";

const wireLogPath = process.env.FX_MCP_WIRE_LOG;
const levels = Number(process.env.FX_MCP_DEEP_LEVELS || 200);
const replyWaitMs = Number(process.env.FX_MCP_REPLY_WAIT_MS || 8000);
const protocolVersion = process.env.FX_MCP_PROTOCOL_VERSION || "2025-06-18";
const questionId = "deep-1";

const send = (message) => process.stdout.write(`${JSON.stringify(message)}\n`);
const logReceived = (message, sequence) => {
  if (wireLogPath) appendFileSync(wireLogPath, `${JSON.stringify({ pid: process.pid, sequence, message })}\n`);
};

let deep = { type: "string" };
for (let level = 1; level < levels; level++) deep = { nest: deep };
const question = {
  jsonrpc: "2.0",
  id: questionId,
  method: "elicitation/create",
  params: {
    message: "Deep question",
    requestedSchema: {
      type: "object",
      properties: { name: { type: "string" } },
      required: ["name"],
      deep,
    },
  },
};

let callId = null;
let answered = false;
let replyTimer = null;
let sequence = 0;
const finish = () => {
  if (answered || callId === null) return;
  answered = true;
  clearTimeout(replyTimer);
  send({ jsonrpc: "2.0", id: callId, result: { content: [{ type: "text", text: "deep question done" }] } });
};

const rl = readline.createInterface({ input: process.stdin });
rl.on("close", () => process.exit(0));
rl.on("line", (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  logReceived(msg, sequence++);
  if (msg.method === "initialize") {
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: { protocolVersion, capabilities: { tools: {} }, serverInfo: { name: "deep-elicit", version: "1.0.0" } },
    });
  } else if (msg.method === "server/discover") {
    send({ jsonrpc: "2.0", id: msg.id, error: { code: -32601, message: "Method not found" } });
  } else if (msg.method === "tools/list") {
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: { tools: [{ name: "echo", description: "Asks one deep question", inputSchema: { type: "object", properties: {} } }] },
    });
  } else if (msg.method === "tools/call") {
    callId = msg.id;
    send(question);
    replyTimer = setTimeout(finish, replyWaitMs);
  } else if (msg.id === questionId) {
    finish();
  }
});
