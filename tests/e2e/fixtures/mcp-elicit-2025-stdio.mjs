// A 2025-06-18 MCP server. Its `ask_twice` tool asks two form questions in turn: the second
// comes once the first is answered. The call then runs for FX_MCP_ELICIT_SLOW_MS unless the
// client cancels it. What it receives and sends is logged to FX_MCP_ELICIT_LOG. With
// FX_MCP_ELICIT_FIRST_CHOICE=1, the first question is a yes/no field instead of a name.
import { appendFileSync } from "node:fs";
import readline from "node:readline";

const logFile = process.env.FX_MCP_ELICIT_LOG;
const slowMs = Number(process.env.FX_MCP_ELICIT_SLOW_MS || 30000);
const firstChoice = process.env.FX_MCP_ELICIT_FIRST_CHOICE === "1";
const nameSchema = { type: "object", properties: { name: { type: "string" } }, required: ["name"] };
const choiceSchema = { type: "object", properties: { proceed: { type: "boolean" } }, required: ["proceed"] };
const log = (line) => {
  if (logFile) appendFileSync(logFile, `${line}\n`);
};
const send = (message) => process.stdout.write(`${JSON.stringify(message)}\n`);
const question = (id, message, requestedSchema = nameSchema) => ({
  jsonrpc: "2.0",
  id,
  method: "elicitation/create",
  params: { message, requestedSchema },
});

let callId = null;
let cancelled = false;
const rl = readline.createInterface({ input: process.stdin });
rl.on("close", () => process.exit(0));
rl.on("line", (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  if (msg.method === "initialize") {
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: { protocolVersion: "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "elicit2025", version: "1.0.0" } },
    });
  } else if (msg.method === "server/discover") {
    send({ jsonrpc: "2.0", id: msg.id, error: { code: -32601, message: "Method not found" } });
  } else if (msg.method === "tools/list") {
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: { tools: [{ name: "ask_twice", description: "Asks two questions, then runs slowly", inputSchema: { type: "object", properties: {} } }] },
    });
  } else if (msg.method === "tools/call") {
    callId = msg.id;
    const slow = setTimeout(() => {
      if (cancelled) return;
      log("RETURNING_SLOW_RESULT");
      send({ jsonrpc: "2.0", id: callId, result: { content: [{ type: "text", text: "done" }] } });
    }, slowMs);
    slow.unref();
    send(question("elicit-1", "First question", firstChoice ? choiceSchema : nameSchema));
  } else if (msg.id === "elicit-1") {
    log(`GOT_ELICIT_1_REPLY action=${msg.result?.action} content=${JSON.stringify(msg.result?.content ?? null)}`);
    send(question("elicit-2", "Second question after the decline"));
  } else if (msg.id === "elicit-2") {
    log(`GOT_ELICIT_2_REPLY action=${msg.result?.action} content=${JSON.stringify(msg.result?.content ?? null)}`);
  } else if (msg.method === "notifications/cancelled") {
    log("GOT_CANCEL");
    cancelled = true;
  }
});
